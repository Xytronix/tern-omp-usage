# Agent usage for Tern

A [Tern](https://github.com/stencil-hq/tern) plugin that shows which account each agent pane uses, how much of its limits is spent, and whether it will last until the reset. Works with omp, Claude Code, Codex, Copilot and Antigravity.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/dark.png">
  <img alt="The hover card's Session tab with limits, pace and saved resets, and its Accounts tab with every account" src="images/light.png">
</picture>

The accounts and numbers in the picture are made up.

## Install

You need [omp](https://github.com/can1357/oh-my-pi), signed in to your accounts, and Python 3.

```sh
tern plugin install github.com/Xytronix/tern-omp-usage
```

Then open the palette and run **Add agent usage to the widget bar**.

To update, run the install command again with `--force`. Coming from 0.8.0 or older, run the palette command once more too.

For remote panes, install the plugin where your Tern window is. Each remote host needs Python 3 and ssh access without a password prompt.

## In the bar

Each entry sits under its pane and keeps clear of your other widgets. Panes above one another share the space. When there isn't room for every pane, the focused one is kept.

The ring is the limit that will stop you first: one that is used up, else the one that runs out soonest before its reset, else the fullest. The text names it first, then the next one. When the first is used up, the text says when it is back, as in `5h back in 1h 59m`; when it won't last, when it runs out.

Hover an entry for its card:

| Tab | Shows |
| --- | --- |
| **Session** | The pane's model and account, its limits with pace and reset times, and each of the account's saved resets with its expiry |
| **Accounts** | Every account of a provider, with the limit that stops it first, when that resets, and the saved resets you can use now. **‹** and **›** go through your other providers, without switching the pane's model |
| **Settings** | What the bar and the card show, for every pane |

**Settings** has a switch for each of these:

| Setting | Choices |
| --- | --- |
| Limits in the bar | **Auto**, **Only 5h** or **Only 7d**. A pane without that window stays on **Auto**. |
| Account | The account name in the bar. Hidden by default. |
| Time left | When a limit is back or runs out, in the bar. Shown by default. |
| Details | **All** (default), or **Compact**: one line per limit with its pace and time left, and no plan, host, clock times or update row. |
| Accounts | In **Accounts**, the first limit with the time left (default), or the percentages of all limits. |
| Saved resets | Shown by default. |
| Other models' limits | Limits of model families the pane isn't using, such as Fable on an Opus pane: from 80% (default) or always. |
| Reset expires | One reminder a day before a saved reset expires, on by default. It works while an agent pane is shown. |

Saved resets come in kinds, each with its own expiry. A **Full reset** clears the 5-hour, weekly and Fable limits; a **Fable reset** only the 5-hour and Fable ones. Claude unlocks some only after another is used: **Session** lists those as locked, and **Accounts** counts them, as in `Full reset (+3 Fable)`.

**Use** spends a saved reset with `omp usage reset`, on any account in the list. It asks once more and names the reset and the account, because a spent reset can't be taken back. Nothing is ever spent without both clicks.

| Color | In the bar | In the hover card |
| --- | --- | --- |
| `ok` (green) | Not used | On pace, or at least 5 points under it |
| `warn` (yellow or orange, by theme) | A limit will run out before its reset, is at least 5 points over pace, or has no pace yet and is 90% used | The same; 90% used in **Accounts** |
| `error` (red) | A limit is used up | The same |
| Grey | The pane is not focused and nothing is wrong, or there is no usage to show | The limit is unused |

The worst limit colors the whole entry in the bar.

## Settings

All optional, in `config.json` in the plugin's data folder:

| System | Folder |
| --- | --- |
| Linux | `~/.local/state/tern/plugin-data/omp-usage` |
| macOS | `~/Library/Application Support/Tern/plugin-data/omp-usage` |
| Windows | `%LOCALAPPDATA%\Tern\plugin-data\omp-usage` |

```json
{
  "max_entries": 8,
  "colors": { "ok": "#2e9e6b", "warn": "#d98200", "error": "#d64545" },
  "usage_host": "build-box",
  "ssh_hosts": { "Studio": "studio-ssh" },
  "gateway_prefix": "my-gateway/"
}
```

| Key | Meaning |
| --- | --- |
| `max_entries` | The most agent panes shown at once, 1 to 18. Default 8. After raising it, run the palette command again. |
| `colors` | Your own CSS colors. Any you leave out follow the theme. |
| `usage_host` | ssh name of the host whose omp reports the limits. Empty: this machine. |
| `ssh_hosts` | ssh names of Tern hosts, by their name or address in Tern. By default the Tern name in lowercase is used. |
| `gateway_prefix` | Only if your omp sessions go through a gateway to the usage host's `omp auth-gateway`: what the gateway puts before `provider/model`. |

Apply a change with `tern plugin reload omp-usage`.

## What it reads

- `omp usage --json` on the usage host
- The omp session file Tern reports for a pane, or, if it reports none, the newest files in `~/.omp/agent/sessions`, matched by title and folder
- With `gateway_prefix` set, the usage host's omp logs in `~/.omp/logs`
- The account name in the login files of Claude Code (`~/.claude.json`), Codex (`~/.codex/auth.json`), Copilot (`~/.copilot/config.json`) and Antigravity (`~/.gemini/antigravity-cli/antigravity-oauth-token`), for panes running them. Some of these files also hold login tokens. The plugin does not use, store or send the tokens.

A small Python script, `probe.py`, does the reading, because Tern plugins can't read just the end of a large session file. It uses only the standard library. For a remote pane it runs on that pane's host over ssh. Account names, models and request times go over ssh between your own machines and nowhere else.

The hover card shows full account names, usually email addresses. Keep that in mind when sharing your screen.

## Limits of the account lookup

An account marked `≈` is inferred. A gateway can hide which account served a request, so the plugin compares request times with the gateway's log. It can be wrong when several accounts serve the same model at once.

An omp pane on a different host than the usage host shows no account when that provider has several accounts, unless its sessions go through the gateway set in `gateway_prefix`: account ids from one omp mean nothing to another.

### Exact accounts through a gateway (optional)

If your gateway's responses carry an `x-omp-credential-id` header, a small omp extension can record it, and the plugin then shows that account without `≈`. On every machine where you run omp through the gateway:

```sh
omp plugin install github:Xytronix/tern-omp-usage
```

The header is proposed for `omp auth-gateway` in [can1357/oh-my-pi#23871](https://github.com/can1357/oh-my-pi/pull/23871) and is not in an omp release yet. Any proxy in between has to pass it on. For each reply that has the header, the extension saves the provider, model, account id and time in the omp session. Without the header it saves nothing, and the plugin compares request times as before.

## Pace

omp versions whose usage report includes pace have it shown as reported. For others, the plugin works it out from the share used, the window's length and its reset time. It then shows no pace for monthly windows, in the first 5% of a window, or when omp gives no length or reset time.

## License

MIT
