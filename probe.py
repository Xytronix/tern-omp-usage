"""Usage of the accounts serving some agent panes, as one JSON object on stdout.

stdin of `probe.py show`: [{"pane", "title", "cwd", "program", "model", "host", "session"}],
host "" for this machine, else {"name", "address"} as Tern lists it, and "session"
omp's session file if Tern knows it. Each pane's
session or login is read on the host it runs on; all usage comes from `omp usage`
on the usage host (this machine by default). The same file runs on other hosts,
sent over ssh.
"""
import base64
import concurrent.futures
import datetime
import glob
import json
import os
import shutil
import subprocess
import sys

# Defaults of `config.json` in the plugin's data folder; see README.md.
CONFIG = {
    "usage_host": "",  # ssh name of the host whose omp reports usage; "" is this machine
    "ssh_hosts": {},  # ssh names of Tern hosts whose Tern name is not one, by name or address
    "gateway_prefix": "",  # what a gateway puts before `provider/model` of the usage host's omp
}
UNTITLED = "omp"  # Tern's title for a pane whose session has none yet
SESSIONS_SCANNED = 300
SAME_TITLE_READ = 5
TAIL_BYTES = 2 * 1024 * 1024
REQUESTS_MATCHED = 12
# A gateway request is logged this long after the client starts it (ms).
EARLIEST, LATEST = -300, 3000


def tail_json(path, needle):
    """Parsed lines holding `needle` in the last TAIL_BYTES of a JSONL file."""
    with open(path, "rb") as f:
        size = f.seek(0, os.SEEK_END)
        f.seek(max(0, size - TAIL_BYTES))
        for line in f.read().splitlines():
            if needle in line:
                try:
                    yield json.loads(line)
                except ValueError:
                    pass  # the first line of the tail, or one still being written


def session_index():
    """(title, cwd, path) of the newest sessions here, newest first."""
    paths = glob.glob(os.path.expanduser("~/.omp/agent/sessions/*/*.jsonl"))
    paths.sort(key=os.path.getmtime, reverse=True)
    for path in paths[:SESSIONS_SCANNED]:
        title = cwd = None
        with open(path, encoding="utf-8", errors="replace") as f:
            for _, line in zip(range(3), f):
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if row.get("type") == "title":
                    title = row.get("title")
                elif row.get("type") == "session":
                    cwd = row.get("cwd")
        yield title or UNTITLED, cwd, path


def read_json(path):
    try:
        with open(os.path.expanduser(path), encoding="utf-8") as f:
            return json.load(f)
    except (FileNotFoundError, ValueError):
        return {}


def claude_login():
    return (read_json("~/.claude.json").get("oauthAccount") or {}).get("emailAddress")


def codex_login():
    token = (read_json("~/.codex/auth.json").get("tokens") or {}).get("id_token")
    if not token:
        return None
    claims = token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(claims + "=" * (-len(claims) % 4))).get("email")


def copilot_login():
    return (read_json("~/.copilot/config.json").get("last_logged_in_user") or {}).get("login")


def agy_login():
    return read_json("~/.gemini/antigravity-cli/antigravity-oauth-token").get("id_token_email")


# The other agents Tern runs: omp's provider id, and the account signed in here.
CLIS = {
    "claude": ("anthropic", claude_login),
    "codex": ("openai-codex", codex_login),
    "copilot": ("github-copilot", copilot_login),
    "agy": ("google-antigravity", agy_login),
}


NO_WINDOW = subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0


def same_folder(a, b):
    """Whether two paths name one folder; Windows mixes slashes and case."""
    def norm(p):
        p = os.path.expanduser(p or "")
        if os.name == "nt" and p.startswith("\\\\?\\"):
            p = p[4:]
        return os.path.normcase(os.path.normpath(p)) if p else ""
    return norm(a) == norm(b)


def program_name(program):
    """Base executable name without a Windows extension, lowercased."""
    return os.path.splitext(os.path.basename(program or ""))[0].lower()


def read_sessions(panes):
    """What each pane that ran on this machine is using, by pane id."""
    index = []
    if any(program_name(p["program"]) not in CLIS and not p.get("session") for p in panes):
        index = list(session_index())
    found = {}
    for pane in panes:
        prog = program_name(pane["program"])
        if prog in CLIS:
            provider, login = CLIS[prog]
            model = pane["model"] or prog
            found[str(pane["pane"])] = {
                "provider": provider,
                "model": prog if model.startswith("Default") else model,
                "gateway": False,
                "credentialId": None,
                "cli": prog,
                "login": login(),
            }
            continue
        if pane.get("session"):
            # omp names the file before it writes it.
            paths = [pane["session"]] if os.path.isfile(pane["session"]) else []
            session = read_session(paths, pane["model"], "omp")
            if session:
                found[str(pane["pane"])] = session
            continue
        titled = [(cwd, path) for title, cwd, path in index if title == pane["title"]]
        paths = [path for cwd, path in titled if same_folder(cwd, pane["cwd"])]
        if not paths and pane["title"] != UNTITLED:
            paths = [path for _, path in titled]
        if not paths and prog == "omp" and pane["cwd"]:
            # A title not saved yet. Among several sessions any pick could be another account's.
            here = [path for _, cwd, path in index if same_folder(cwd, pane["cwd"])]
            paths = here if len(here) == 1 else []
        session = read_session(paths[:SAME_TITLE_READ], pane["model"], prog)
        if session:
            found[str(pane["pane"])] = session
    return found


def read_session(paths, shown, program=""):
    """The newest session in `paths` that used the model Tern shows for the pane.

    `shown` is `provider/model`, maybe with a note after a space. It decides over
    the files: untitled sessions in one folder are otherwise indistinguishable.
    """
    is_omp = program == "omp"
    has_slash = bool(shown) and "/" in shown.split(" ")[0]
    if shown and not has_slash and not is_omp:
        return None  # another agent, not an omp session
    current = shown.split(" ")[0].split("/", 1) if has_slash else None
    replies, source = [], None
    for path in paths:
        all_replies, latest = [], None
        for row in tail_json(path, b'"model'):
            if row.get("type") == "message" and row["message"].get("role") == "assistant":
                all_replies.append(row["message"])
                latest = [row["message"]["provider"], row["message"]["model"]]
            elif row.get("type") == "model_change" and "/" in (row.get("model") or ""):
                latest = row["model"].split("/", 1)
        found = current is None and latest is not None
        current = current or latest
        matched = [m for m in all_replies if [m["provider"], m["model"]] == current]
        if matched:
            replies, source = matched, path
        if matched or found:
            break
    if not current:
        return None
    provider, model = current
    recorded = recorded_credential(source, current, replies[-1]["timestamp"]) if (source and replies) else None
    prefix = CONFIG["gateway_prefix"]
    gateway = bool(prefix) and model.startswith(prefix)
    if gateway:
        provider, model = model[len(prefix):].split("/", 1)
    return {
        "provider": provider,
        "model": model,
        "gateway": gateway,
        "credentialId": replies[-1].get("credentialId") if replies else None,
        "recorded": recorded,
        "requests": [m["timestamp"] for m in replies[-REQUESTS_MATCHED:]],
    }


def recorded_credential(path, current, started):
    """The credential omp-extension.ts saved for the reply started at `started` (ms).

    None without the extension or the gateway's header; an older record says
    nothing about this reply.
    """
    for row in tail_json(path, b'"tern-omp-usage.credential"'):
        data = row.get("data") or {}
        if row.get("type") == "custom" and [data.get("provider"), data.get("model")] == current and data["at"] >= started:
            return data["credentialId"]
    return None


def gateway_requests():
    """(time in ms, provider, model, credential) of the gateway's recent requests."""
    served = []
    for path in sorted(glob.glob(os.path.expanduser("~/.omp/logs/omp.*.1.log")))[-2:]:
        for row in tail_json(path, b'"auth-gateway request"'):
            if row.get("credentialId"):
                at = datetime.datetime.fromisoformat(row["timestamp"]).timestamp() * 1000
                served.append((at, row.get("resolvedProvider"), row.get("resolvedModel"), row["credentialId"]))
    return served


def infer_credential(session, served):
    """The credential whose gateway requests line up best with the session's.

    A gateway may replace the request id, so time is the only link. Each request
    splits its vote between the credentials seen in its window; newer requests
    weigh more, so a rotated credential takes over within a few requests.
    """
    target = (session["provider"], session["model"])
    votes, weight = {}, 1.0
    for start in reversed(session["requests"]):
        near = {
            credential
            for at, provider, model, credential in served
            if (provider, model) == target and EARLIEST <= at - start <= LATEST
        }
        for credential in near:
            votes[credential] = votes.get(credential, 0) + weight / len(near)
        weight *= 0.7
    if not votes:
        return None
    best = max(votes, key=votes.get)
    return best if votes[best] > 0.6 * sum(votes.values()) else None


def pace_of(used, window, at):
    """The pace of a limit read at `at` (ms), for an omp that reports none.

    Left out where it would mislead: early in a window, once it reset, and for
    monthly windows, whose reported length is often nominal.
    """
    length, resets = window.get("durationMs"), window.get("resetsAt")
    if not length or not resets or length >= 28 * 86400000 or not 0 < used < 1:
        return {}
    left = resets - at
    elapsed = length - left
    if left <= 0 or elapsed < length * 0.05:
        return {}
    eta = (1 - used) * elapsed / used
    return {
        "deltaPercent": (used - elapsed / length) * 100,
        "willLastToReset": eta >= left,
        "etaSeconds": None if eta >= left else eta / 1000,
    }


def limits_for(report, model, others=False):
    """The report's limits that apply to `model`, or only the `others`; shortest window first."""
    limits = []
    labels = [limit["label"] for limit in report["limits"]]
    for limit in report["limits"]:
        # Only Anthropic's tiers name a model family; elsewhere a tier is the plan.
        tier = limit["scope"].get("tier") if report["provider"] == "anthropic" else None
        used = limit["amount"].get("usedFraction")
        if used is None or bool(tier and tier not in model.lower()) != others:
            continue
        window = limit.get("window") or {}
        pace = limit.get("pace") or pace_of(used, window, report["fetchedAt"])
        short = window.get("id") or limit["label"]
        label = limit["label"]
        if labels.count(label) > 1 and window.get("label"):
            label += " " + window["label"]
        limits.append({
            "label": label,
            "short": f"{tier} {short}" if tier else short,
            "used": used,
            "exhausted": limit.get("status") == "exhausted",
            "resetsAt": window.get("resetsAt"),
            "delta": pace.get("deltaPercent"),
            "lasts": pace.get("willLastToReset"),
            "etaSeconds": pace.get("etaSeconds"),
            "durationMs": window.get("durationMs") or float("1e15"),
        })
    limits.sort(key=lambda limit: limit["durationMs"])
    return limits


def reset_kind(clears):
    """"Full" for a reset of the shared weekly limit, else what it is for, such as "Fable"."""
    names = [name.split(":")[1:] for name in clears or []]
    if ["7d"] in names:
        return "Full"
    families = [parts[1].capitalize() for parts in names if len(parts) == 2 and parts[0] != "reset"]
    return " and ".join(families) or ", ".join(parts[0] for parts in names if len(parts) == 1)


def resets_of(report):
    """The account's saved resets: usable ones first, then by expiry. Alike ones are counted together."""
    groups, credential = {}, report["metadata"].get("credentialId")
    for credit in (report.get("resetCredits") or {}).get("credits") or []:
        # Codex gives a status where Claude says whether a reset is usable.
        status = credit.get("status", "available")
        count = credit.get("remainingCount", 1)
        if status != "available" and "usable" not in credit or not count or not credential or not credit.get("id"):
            continue
        expires = credit.get("expiresAt")
        reset = {
            # What `omp usage reset` takes to spend exactly this one.
            "target": f"{report['provider']}/{credential}:{credit['id']}",
            "kind": reset_kind(credit.get("clears")),
            "usable": credit.get("usable", True),
            "expiresAt": expires and datetime.datetime.fromisoformat(expires.replace("Z", "+00:00")).timestamp() * 1000,
            "count": 0,
        }
        groups.setdefault((reset["kind"], reset["usable"], expires), reset)["count"] += count
    return sorted(groups.values(), key=lambda reset: (not reset["usable"], reset["expiresAt"] or float("inf")))


def account_name(report):
    meta = report["metadata"]
    return meta.get("email") or meta.get("accountId") or report["provider"]


def usage_of(session, reports, served):
    provider, model = session["provider"], session["model"]
    # The pane's provider first; others only if they report something to show.
    listed = sorted(
        (r for r in reports if r["provider"] == provider or r["limits"] or resets_of(r)),
        key=lambda r: (r["provider"] != provider, r["provider"]),
    )
    reports = [r for r in reports if r["provider"] == provider]
    credential, inferred = session["credentialId"], False
    if session.get("recorded"):
        credential = session["recorded"]
    elif session["gateway"]:
        credential, inferred = infer_credential(session, served), True
    if "cli" in session:
        login = (session["login"] or "").lower()
        report = next((r for r in reports if account_name(r).lower() == login), None)
    else:
        report = next((r for r in reports if credential and r["metadata"].get("credentialId") == credential), None)
        if report is None and len(reports) == 1:
            report, inferred = reports[0], False  # the provider's only account
    out = {
        "provider": provider,
        "model": model,
        "limits": [],
        "accounts": [
            {
                "provider": r["provider"],
                "name": account_name(r),
                "current": r is report,
                "limits": limits_for(r, model),
                "credential": f"{r['provider']}/{r['metadata'].get('credentialId')}",
                "resets": resets_of(r),
            }
            for r in listed
        ],
    }
    if report:
        out.update(
            account=account_name(report),
            inferred=inferred,
            plan=report["metadata"].get("subscriptionPlan"),
            fetchedAt=report["fetchedAt"],
            limits=limits_for(report, model),
            otherLimits=limits_for(report, model, others=True),
        )
    elif session.get("login"):
        out.update(account=session["login"], note="not signed in to omp on the usage host")
    elif "cli" in session:
        out["note"] = f"no {session['cli']} account signed in"
    return out


def omp_path():
    """omp on PATH, else where it installs itself: ssh and app PATHs are short."""
    places = [os.environ.get("PATH", os.defpath)]
    places += [os.path.expanduser(p) for p in ("~/.local/bin", "~/.bun/bin", "/opt/homebrew/bin", "/usr/local/bin")]
    if "LOCALAPPDATA" in os.environ:
        places.append(os.path.join(os.environ["LOCALAPPDATA"], "omp"))
        places.append(os.path.join(os.environ["LOCALAPPDATA"], "Tern", "omp", "bin"))
    return shutil.which("omp", path=os.pathsep.join(places)) or sys.exit("omp is not installed on the usage host")


def usage(request):
    """Runs on the usage host: usage for the given sessions and for its own panes."""
    sessions = request["sessions"]
    sessions.update(read_sessions(request["panes"]))
    if not sessions:
        return {}
    run = subprocess.run([omp_path(), "usage", "--json"], capture_output=True, text=True, timeout=40, creationflags=NO_WINDOW)
    if run.returncode:
        sys.exit("omp usage: " + run.stderr.strip()[-150:])
    reports = json.loads(run.stdout)["reports"]
    served = gateway_requests() if any(s["gateway"] and not s.get("recorded") for s in sessions.values()) else []
    return {pane: usage_of(session, reports, served) for pane, session in sessions.items()}


def spend(target):
    """Runs on the usage host: spends one saved reset. omp itself refuses a second one in a row."""
    try:
        run = subprocess.run(
            [omp_path(), "usage", "reset", target],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=75, creationflags=NO_WINDOW,
        )
    except subprocess.TimeoutExpired:
        sys.exit("omp did not answer. Check `omp usage reset` before trying again.")
    if run.returncode:
        sys.exit(run.stderr.strip()[-150:])
    return run.stdout.strip()


def ssh(host, verb, request):
    """Runs this file's `verb` on `host`; raises RuntimeError with the reason.

    The request goes over stdin with the code: a command line is public there.
    """
    payload = base64.b64encode(json.dumps({"config": CONFIG, "request": request}).encode()).decode()
    with open(__file__, encoding="utf-8") as source:
        code = f"PAYLOAD = {payload!r}\n{source.read()}"
    run = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "--", host, "python3", "-", verb],
        input=code.encode(), capture_output=True, creationflags=NO_WINDOW,
    )
    if run.returncode:
        raise RuntimeError(f"{host}: {run.stderr.decode(errors='replace').strip()[-150:]}")
    return json.loads(run.stdout)


def ssh_name(host):
    if not host:
        return ""
    names, address = CONFIG["ssh_hosts"], host["address"].split("@")[-1]
    return names.get(host["name"]) or names.get(address) or host["name"].lower()


def show(panes):
    by_host = {}
    for pane in panes:
        by_host.setdefault(ssh_name(pane["host"]), []).append(pane)
    usage_host = CONFIG["usage_host"]
    there = by_host.pop(usage_host, [])
    sessions = read_sessions(by_host.pop("", []))
    # Only the usage host's credential ids are the ones its `omp usage` reports.
    out = {}
    with concurrent.futures.ThreadPoolExecutor() as pool:
        reads = {pool.submit(ssh, host, "sessions", group): group for host, group in by_host.items()}
        for read, group in reads.items():
            try:
                sessions.update(read.result())
            except RuntimeError as error:
                out.update({str(pane["pane"]): {"error": str(error)} for pane in group})
    for session in sessions.values():
        session["credentialId"] = None
    if sessions or there:
        request = {"sessions": sessions, "panes": there}
        out.update(ssh(usage_host, "usage", request) if usage_host else usage(request))
    for pane in panes:
        out.setdefault(str(pane["pane"]), {"error": "no omp reply found for this pane yet"})
    return out


verb = sys.argv[1]
if "PAYLOAD" in globals():
    payload = json.loads(base64.b64decode(globals()["PAYLOAD"]))
    CONFIG.update(payload["config"])
    result = {"usage": usage, "sessions": read_sessions, "spend": spend}[verb](payload["request"])
else:
    try:
        CONFIG.update(read_json(os.path.join(os.environ["TERN_PLUGIN_DATA"], "config.json")))
        request = json.load(sys.stdin)
        if verb == "show":
            result = show(request)
        else:
            result = ssh(CONFIG["usage_host"], verb, request) if CONFIG["usage_host"] else spend(request)
    except RuntimeError as error:
        sys.exit(str(error))
print(json.dumps(result))
