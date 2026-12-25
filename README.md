# tern-forgejo-tui

A native [Tern](https://stencil.so/tern) (`0.9.51+`) plugin for browsing, reviewing, and managing Forgejo Pull Requests, Forgejo Actions runs/jobs/logs, and Issues across self-hosted Forgejo instances and public hosts (`codeberg.org`) with mouse and keyboard controls.

![Forgejo pull request in Tern with a side-by-side diff and an inline review comment](screenshots/pull-request-diff.png)

<details>
<summary>More screenshots: pull requests and Forgejo Actions</summary>

![Open pull requests with filters, authors, and branches](screenshots/pull-requests.png)

![Forgejo Actions run with a staging deployment in progress and a smoke test waiting for it](screenshots/actions-run.png)

All screenshots use the local mock Forgejo server from the [end-to-end tests](#development--testing).

</details>

## Features

- **Native Tern UI (`font = "sans"`):** Full-pane drilldown from Pull Requests, Actions, and Issues lists into rich native detail screens without an embedded browser or external TUI binary.
- **Pull Requests:** Auto-detects the current repository from your pane's Git `origin` remote, with state filters (`Open`, `Merged`, `Closed`, `All`), scope filters (`Everyone`, `Reviewing`, `Assigned`, `Created`), live search (`/`), column sorting, RFC 5988 `Link` / `x-total-count` pagination, and a repository/organization switcher (`g`).
- **PR Detail:**
  - **Overview:** Review verdicts (approvals & change requests), requested reviewers, assignees, mergeability, commit status checks, safe Markdown rendering (`run = false` on code fences and remote images neutralized into links; code that contains `![` or `<img` may carry an invisible zero-width space there when it follows raw HTML, a link, math or indented code), chronological timeline + inline review threads, and system-event toggle (`s`).
  - **Changes:** Resizable file-tree split view (automatically collapses to stacked layout below 65 columns), Tern's native syntax-highlighted `diff` widget (`Auto` / `Unified` / `Split`, line wrap toggle, all-files mode), binary/renamed file handling, and a head-SHA-pinned inline review comment drawer with searchable line picker (`Ctrl+L`).
  - **Commits:** Selectable commit table with full commit message view and SHA copy.
  - **Actions / Checks:** Commit status checks summary, Actions run selector, per-job Log drawer streaming large logs into a bounded 512 KiB rolling tail, and rerun actions. Automatically falls back to `/actions/tasks` + commit statuses on Forgejo `<= 15.x` LTS.
- **PR Actions:** Quick approve / dismiss approval (`a`), full Review modal (`Shift+A` — Approve / Request Changes / Comment), comments (`c`), inline diff comments & replies, WIP/Ready toggle (`d`), Close/Reopen confirmation (`Shift+X`), and repo-policy-aware Merge (`m` — merge strategy, head SHA pin, delete source branch, auto-merge when checks succeed).
- **Forgejo Actions:** Repository runs list with status/event/ref filters, Workflow Dispatch modal (`n`, discovering `.forgejo/workflows/*.yml`), Run detail with job list, rerun (`Shift+R`), cancel (`Shift+X`), and streaming 512 KiB ANSI job logs.
- **Issues:** Repository/org/global issue lists, Issue detail with safe Markdown and chronological timeline, New Issue modal (`n`) with case-insensitive label name → integer ID resolution, comments, and Close/Reopen.
- **Configured-Host Link Routing:** Clicking a Forgejo PR (`/pulls/<n>`), Issue (`/issues/<n>`), Action Run (`/actions/runs/<n>`), or Action Job (`/actions/runs/<n>/jobs/<idx>`) URL for a **configured Forgejo host** opens it directly in a new Forgejo block beside that pane. Non-Forgejo hosts (GitHub, GitLab, etc.) and `Shift+Click` are never hijacked.
- **Remote-Host Friendly & RAM-Only Credentials:** All Forgejo API requests (`tern.fetch`), `git` remote lookups, and token lookups run strictly on the **host daemon**. Tokens stay in host-VM memory only and are never written to `tern.kv`, `save()`, or logs.

## Authentication Setup

Configure one or more trusted HTTPS Forgejo hosts using any of the supported sources (checked in precedence order; first registration per hostname wins):

### 1. Host registry config (recommended for multiple hosts / Keychain / commands)

Create `~/.config/tern-forgejo-tui/hosts.json` on macOS/Linux, or `%APPDATA%\tern-forgejo-tui\hosts.json` / `%USERPROFILE%\.config\tern-forgejo-tui\hosts.json` on Windows (or set `TERN_FORGEJO_CONFIG` to a custom path):

```json
{
  "default_host": "forgejo.example.com",
  "hosts": {
    "forgejo.example.com": {
      "api_origin": "https://forgejo.example.com",
      "auth_scheme": "token",
      "token_env": "FORGEJO_TOKEN"
    },
    "codeberg.org": {
      "keychain": {
        "service": "tern-forgejo-tui",
        "account": "codeberg.org"
      }
    }
  }
}
```

Supported per-host token sources (highest precedence first; inline plaintext `"token"` keys are ignored):
- `token_cmd`: argv array executed directly without a shell (e.g. `["security", "find-generic-password", "-s", "tern-forgejo-tui", "-a", "forgejo.example.com", "-w"]`).
- `keychain`: `{ "service": "...", "account": "..." }` (uses `/usr/bin/security` on macOS, `secret-tool` on Linux; on Windows use `token_cmd`, `token_file`, or `token_env`).
- `token_file`: path to a single-line token file (supports `~/`).
- `token_env`: environment variable name containing the token.

Optional host fields: `api_origin` (must be `https://`), `subfolder`, `ssh_host`, `auth_scheme` (`"token"` default or `"Bearer"`).

### 2. Single-host environment variables

```sh
export TERN_FORGEJO_HOST="forgejo.example.com"
export TERN_FORGEJO_TOKEN="..."   # or FORGEJO_TOKEN
```

Optional: `TERN_FORGEJO_SUBFOLDER`, `TERN_FORGEJO_AUTH_SCHEME` (`token` | `Bearer`).

### 3. Optional read-only `tea` CLI discovery

If no `hosts.json` or env profile covers a host, the plugin automatically discovers HTTPS logins from `$XDG_CONFIG_HOME/tea/config.yml`, `~/Library/Application Support/tea/config.yml` (macOS), `%APPDATA%\tea\config.yml` (Windows), `~/.config/tea/config.yml`, or `~/.tea/tea.yml` and reads tokens on demand in host memory.

### Windows with WSL shell

When running native Windows Tern with `shell` set to WSL, the Tern host daemon still runs on Windows, so it reads Windows config files and Windows environment variables rather than WSL's `~/.config` or WSL shell variables. You can either:

- Put `hosts.json` in `%APPDATA%\tern-forgejo-tui\hosts.json` (or `%USERPROFILE%\.config\tern-forgejo-tui\hosts.json`) with a Windows `token_env`/`token_file`, or pull a WSL token file via `"token_cmd": ["wsl.exe", "-e", "cat", "/home/<user>/.config/tern-forgejo-tui/token"]` (POSIX `/...` pane CWDs auto-detect Git remotes via `wsl.exe -- git`).
- Or run `tern remote serve` inside WSL and connect Tern to it so the host daemon runs directly inside WSL.

## Installation

### Quick install

```sh
tern plugin install github.com/Seljuke/tern-forgejo-tui
```

You can also paste `github.com/Seljuke/tern-forgejo-tui` into **Settings › Plugins › Install…**. To update later:

```sh
tern plugin install github.com/Seljuke/tern-forgejo-tui --force
```

### Local development link

```sh
git clone https://github.com/Seljuke/tern-forgejo-tui.git
tern plugin link ./tern-forgejo-tui
tern plugin list
```

Expected status:

```text
tern-forgejo-tui 0.1.1 Forgejo — 1 blocks, 0 lenses, window  ready
```

### Remote Tern sessions

- **Host only:** Installing on the remote host exposes **"New Forgejo block"** in Command Palette for tabs connected to that host, running all Forgejo API traffic over the remote host's network.
- **Host + local window:** Installing on your local Tern machine as well enables the `Alt+Shift+Cmd+F` (macOS) / `Ctrl+Alt+Shift+F` (Windows/Linux) shortcut and clickable Forgejo link routing in your local window (links clicked in a remote tab still open the block on that remote host).

## Usage

- Open via Command Palette: **Forgejo: Open** or **New Forgejo block**
- Default shortcut: `Alt+Shift+Cmd+F` on macOS, `Ctrl+Alt+Shift+F` on Windows/Linux (keeps `Alt+Shift+Cmd+G` free for `tern-glab-tui`)
- `Cmd+Click` (macOS) or `Ctrl+Click` (Linux/Windows) any configured Forgejo PR, Issue, Action Run, or Job link (`Shift+Click` opens in browser).

### Keyboard Shortcuts

#### Lists (`Pull Requests` / `Actions` / `Issues`)

| Key | Action |
| --- | --- |
| `Tab` / `Shift+Tab` | Cycle sections (`Pull Requests`, `Actions`, `Issues`) |
| `j` / `k` or `↓` / `↑` | Move selection |
| `Enter` / `o` | Open selected item |
| `/` | Focus search or ref filter (`Enter` submits, `Esc` blurs / clears) |
| `g` | Open repository / organization switcher |
| `1`–`4` / `1`–`5` / `1`–`3` | Switch state/status tabs |
| `n` | Dispatch workflow (`Actions`) or New Issue (`Issues`) |
| `[` / `]` | Previous / next page |
| `r` | Refresh list |
| `,` | Open settings |

#### Pull Request Detail

| Key | Action |
| --- | --- |
| `Esc` / `Backspace` | Back to list |
| `1`–`4` or `Tab` / `Shift+Tab` | Switch tabs (`Overview`, `Changes`, `Commits`, `Actions`) |
| `a` | Quick approve / dismiss my approval |
| `Shift+A` | Open full Review modal (`Approve` / `Request Changes` / `Comment`) |
| `c` | New comment (`Overview`) or inline diff comment (`Changes`) |
| `m` | Open Merge dialog |
| `d` | Toggle WIP / Ready |
| `Shift+X` | Close / Reopen PR (with confirmation) |
| `y` | Copy PR URL |
| `Shift+B` | Open PR in browser (bypasses link router) |
| `r` | Refresh PR detail |
| `s` | Toggle system timeline events (`Overview`) |
| `v` / `w` / `f` | Cycle diff layout / toggle wrap / toggle all-files (`Changes`) |
| `j` / `k` | Navigate files (`Changes`), commits (`Commits`), or jobs (`Actions`) |
| `Enter` / `l` | Open job log drawer (`Actions`) |

#### Action Run Detail & Issue Detail

| Key | Action |
| --- | --- |
| `Esc` / `Backspace` | Back to list |
| `j` / `k`, `Enter` / `l` | Select job & open job log (`Action Run Detail`) |
| `Shift+R` / `Shift+X` | Rerun / cancel Action Run (`Action Run Detail`) |
| `c`, `s`, `Shift+X` | Comment, toggle system events, close/reopen (`Issue Detail`) |
| `y` / `Shift+B` / `r` | Copy URL / open in browser / refresh |

## Environment Variables

- `TERN_FORGEJO_CONFIG` — explicit path to `hosts.json`.
- `TERN_FORGEJO_HOST`, `TERN_FORGEJO_TOKEN` (or `FORGEJO_TOKEN`), `TERN_FORGEJO_SUBFOLDER`, `TERN_FORGEJO_AUTH_SCHEME` — single-host env shorthand.
- `TERN_FORGEJO_PIN_REPO` — restrict API access to a single `owner/repo` for safety/testing.

## Development & Testing

### Isolated loopback E2E suite

Spins up a stdlib Python mock Forgejo server (`tests/mock_forgejo.py`) and an isolated sandbox Tern window under `/tmp` without touching your real Tern config, daemon, or live Forgejo servers:

```sh
bash scripts/test-e2e.sh
```

### Headless scenarios

Runs each `tests/scenarios/*.txt` with `tern plugin test`, without a window or daemon, against its own mock server. Pass scenario paths to run only those:

```sh
bash scripts/test-headless.sh
```

### Real Forgejo Docker smoke test

Starts an ephemeral local Forgejo container on `127.0.0.1` (`FORGEJO_IMAGE=codeberg.org/forgejo/forgejo:17` by default), seeds a real repository/issue/PR via Forgejo REST API v1, and verifies real wire compatibility in an isolated Tern sandbox:

```sh
bash scripts/test-docker.sh
```
