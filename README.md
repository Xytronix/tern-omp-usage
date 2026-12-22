# Agent usage for Tern

A [Tern](https://github.com/stencil-hq/tern) plugin that shows which account each agent pane uses, how much of its limits is spent, and whether it will last until the reset. Each entry sits in the widget bar under its pane.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/dark.png">
  <img alt="Two agent panes with a usage entry under each, and the hover card of the first one" src="images/light.png">
</picture>

The accounts and numbers in the picture are made up.

It covers omp, Claude Code, Codex, Copilot and Antigravity panes, up to four in the shown tab.

## Requirements

- [omp](https://github.com/can1357/oh-my-pi), signed in to the accounts you want limits for
- Python 3 on this machine (on Windows, `py` or `python`), and `python3` on every remote host whose panes you want covered
- ssh access without a password prompt to those hosts

## Install

```sh
tern plugin install github.com/Xytronix/tern-omp-usage
```

Then run **Edit widgets…** from the palette and add **Agent usage**. Add **Agent usage 2** to **4** for tabs with several agent panes.

## Settings

None are needed when omp runs on this machine. Otherwise, create `config.json` in the plugin's data folder, `plugin-data/omp-usage` in Tern's state folder (on macOS `~/Library/Application Support/Tern/plugin-data/omp-usage`, on Windows `%LOCALAPPDATA%\Tern\plugin-data\omp-usage`):

```json
{
  "usage_host": "build-box",
  "ssh_hosts": { "Studio": "studio-ssh" },
  "gateway_prefix": "my-gateway/"
}
```

| Key | Meaning |
| --- | --- |
| `usage_host` | ssh name of the host whose omp reports the limits. Empty: this machine. |
| `ssh_hosts` | ssh names of Tern hosts, by their name or address in Tern. By default the Tern name in lowercase is used. |
| `gateway_prefix` | Only if your omp sessions go through a gateway to the usage host's `omp auth-gateway`: what the gateway puts before `provider/model`. |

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
