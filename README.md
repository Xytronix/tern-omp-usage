# Agent usage for Tern

A [Tern](https://github.com/stencil-hq/tern) plugin that shows which account each agent pane uses, how much of its limits is spent, and whether it will last until the reset. Each entry sits in the widget bar under its pane.

## Install

1. Install [omp](https://github.com/can1357/oh-my-pi) and sign in to the accounts you want limits for.
2. Install Python 3 if you don't have it: `python3 --version`, or `py -3 --version` on Windows, shows it. On Windows get it from [python.org](https://www.python.org/downloads/) or with `winget install Python.Python.3.12`. The plugin needs no Python packages.
3. On the computer whose Tern window you look at, not on a remote host, run:

   ```sh
   tern plugin install github.com/Xytronix/tern-omp-usage
   ```

4. Open the palette and run **Add agent usage to the widget bar**.

That adds four widgets, one per agent pane; unused ones stay empty. To place them by hand instead, run **Edit widgets…** and drag **Agent usage** and **Agent usage 2** to **4** from the Plugins section at the bottom. With fewer of them in the bar, the focused pane is shown first.

Each entry sits under its pane and keeps clear of your other widgets. Panes above one another share the space. When there isn't room for every pane, the focused one is kept.

To update, run the install command again with `--force`.

For remote panes, each host also needs `python3` and ssh access without a password prompt.

### Why Python?

A small script, `probe.py`, matches each pane to its session or login and asks omp for the limits. Tern plugins can't read just the end of a large session file or tell which file is newest, and for a remote pane the same script runs on that host over ssh, with nothing to install there. It uses only Python's standard library.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/dark.png">
  <img alt="Two agent panes with a usage entry under each, and the hover card of the first one" src="images/light.png">
</picture>

The accounts and numbers in the picture are made up.

It covers omp, Claude Code, Codex, Copilot and Antigravity panes, up to four in the shown tab.

## Settings

Settings are optional. To change one, or when omp runs on another machine, create `config.json` in the plugin's data folder, `plugin-data/omp-usage` in Tern's state folder (on macOS `~/Library/Application Support/Tern/plugin-data/omp-usage`, on Windows `%LOCALAPPDATA%\Tern\plugin-data\omp-usage`):

```json
{
  "usage_host": "build-box",
  "ssh_hosts": { "Studio": "studio-ssh" },
  "gateway_prefix": "my-gateway/",
  "colors": { "ok": "#2e9e6b", "warn": "#d98200", "error": "#d64545" }
}
```

| Key | Meaning |
| --- | --- |
| `usage_host` | ssh name of the host whose omp reports the limits. Empty: this machine. |
| `ssh_hosts` | ssh names of Tern hosts, by their name or address in Tern. By default the Tern name in lowercase is used. |
| `gateway_prefix` | Only if your omp sessions go through a gateway to the usage host's `omp auth-gateway`: what the gateway puts before `provider/model`. |
| `colors` | Your own colors, each optional, as CSS colors. The theme's colors are used for the rest. Press **Refresh** in the hover card after a change. |

## Colors

| Color | In the bar | In the hover card |
| --- | --- | --- |
| `ok` (green) | Not used | On pace, or at least 5 points under it |
| `warn` (yellow or orange, by theme) | A limit will run out before its reset, is at least 5 points over pace, or has no pace yet and is 90% used | The same; 90% used in **All accounts** |
| `error` (red) | A limit is used up | The same |
| Grey | The pane is not focused and nothing is wrong, or there is no usage to show | The limit is unused |

The worst limit colors the whole entry in the bar.

## What it reads

- `omp usage --json` on the usage host
- The newest omp session files in `~/.omp/agent/sessions`, to match a pane to its session
- With `gateway_prefix` set, the usage host's omp logs in `~/.omp/logs`
- The account name in the login files of Claude Code (`~/.claude.json`), Codex (`~/.codex/auth.json`), Copilot (`~/.copilot/config.json`) and Antigravity (`~/.gemini/antigravity-cli/antigravity-oauth-token`), for panes running them. Some of these files also hold login tokens. The plugin does not use, store or send the tokens.

For a remote pane, it runs its script on that pane's host over ssh. Account names, models and request times go over ssh between your own machines and nowhere else.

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
