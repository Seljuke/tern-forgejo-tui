# AGENTS.md

Repository guidance for coding agents working on `tern-forgejo-tui` (a native [Tern](https://stencil.so/tern) plugin for Forgejo).

## Architecture & Layout

```text
plugin.toml                 # Tern manifest (schema = 1, block id = "forgejo")
plugin/
  host.luau                 # Host daemon half: block lifecycle, async guards, mutations, timers
  window.luau               # Window half: palette command + host-gated link router (50 ms load budget)
  styles.css                # Scoped CSS under [data-surface='plugin.tern-forgejo-tui.forgejo']
  lib/
    utf16.luau              # Pure: UTF-16 code-unit offsets for Tern input/editor
    url.luau                # Pure: RFC 3986 encoding, owner/repo & URL parsing, Link pagination, image stripping, UTC age
    diff.luau               # Pure: bounded unified diff hunk parser, snippets, and multi-file .diff splitter
    state.luau              # Pure: state shape, canonical node IDs (M.IDS), Forgejo helpers, key/event dispatcher
    auth.luau               # Host I/O: trusted host registry, RAM token cache, git remote detection, repo pin guard
    forgejo.luau            # Host I/O: Forgejo REST API v1 client over tern.fetch (v16+ runs & <=v15 tasks fallback)
    view_list.luau          # TSP view: shared chrome + PR list screen
    view_detail.luau        # TSP view: PR detail (Overview, Changes, Commits, Actions)
    view_actions.luau       # TSP view: repo Actions runs list & run detail
    view_issues.luau        # TSP view: Issues list & detail
    view_overlays.luau      # TSP view: modal dialogs & drawers
scripts/
  test-e2e.sh               # Isolated sandboxed desktop Tern E2E suite
  test-headless.sh          # Headless scenarios (tern plugin test) against the mock server
  test-docker.sh            # Ephemeral real Forgejo Docker smoke script
tests/
  mock_forgejo.py           # Stdlib Python loopback mock Forgejo REST v1 server (--flavor gitea for Gitea's Actions API)
  scenarios/*.txt           # Headless scenarios; a "# mock: ..." line passes arguments to the mock
```

### Module Boundaries
- Keep `plugin/lib/{utf16,url,diff,state}.luau` pure (zero `tern` global calls).
- Keep `plugin/window.luau` free of top-level `require(...)` calls (Tern enforces a 50 ms window-hook startup budget). Config reading inside `tern.route.link` must stay lazy and content-cached.
- All Forgejo HTTP traffic, `git` remote lookups, and token lookups execute strictly on the host daemon (`plugin/host.luau`, `auth.luau`, `forgejo.luau`).

## Security & Trust Invariants

- **Trusted host registry (`plugin/lib/auth.luau`):** Validate every host against configured HTTPS hosts (`hosts.json`, `TERN_FORGEJO_HOST` + token env, `tea` config, or loopback-only `TERN_FORGEJO_MOCK_*` triple) before resolving credentials or calling `tern.fetch`. Never trust arbitrary hosts from clicked links, saved pane state, git remotes, or launch args.
- **Host-gated link routing (`plugin/window.luau`):** Only route URLs whose hostname matches a configured Forgejo host. Never hijack GitHub, GitLab, or unknown host URLs.
- **RAM-only credentials:** Never store inline `"token"` fields from `hosts.json`, never persist tokens to `tern.kv` or `save()`, and never log tokens, `Authorization` headers, or `token_cmd`/keychain output.
- **Untrusted Markdown:** Always pass PR/Issue descriptions, comments, and inline review comments through `url.strip_remote_images(...)` when they arrive in `forgejo.luau` (views get safe text and never sanitize) and render with `tern.ui.md(text, { run = false })`.
- **401 & write safety:** Replay at most once on 401 only when forced refresh returns a **different** token AND (`method == "GET"` or `allow_401_retry == true`). Never auto-retry writes (`POST /merge`, `POST /reviews`, `PATCH /pulls`, `POST /issues`, etc.) on 401, 405, 409, 422, or timeouts.
- **Repo pin guard:** Preserve `TERN_FORGEJO_PIN_REPO` enforcement in `auth.luau` and `forgejo.luau`.

## Tern 0.9.51 SDK & Luau Constraints

- **Decoded JSON arrays:** `tern.json.decode` returns arrays with protected metatables (`table.clone` raises); copy elements explicitly and wrap empty/outgoing arrays with `tern.json.array(...)`.
- **TSP node rules:**
  - Every region root (`main`, `dock`, `layer`) must be `tern.ui.col(...)`.
  - Raw `ui.node("table", ...)` rows use a map `cells = { [colId] = Cell }`.
  - `["end"]` and `foot` props on `card`/`overlay` must name the exact full child node ID; keep in sync with `state.IDS`.
  - Never use reserved pointer action `"copy"`; use `"copy_url"`, `"copy_branch"`, `"copy_log"`, `"copy_sha"`.
  - Native `input`/`editor` offsets are UTF-16 code units (`plugin/lib/utf16.luau`).
  - `ansi` requires `max = { h = ... }` alongside `follow = true`.
  - Job log fetches stream via `tern.fetch` `opts.stream` into a 512 KiB rolling tail so >16 MiB logs never hit buffered-body limits.
- **Key precedence (`state.luau`):** Strictly `1) open select menu → 2) focused text field → 3) active modal overlay → 4) view shortcuts`.
- **Async isolation (`host.luau`):** Check `is_current(...)` before any state mutation, `cx:render()`, toast, copy, open, or timer re-arm.
- **Styles (`plugin/styles.css`):** Scope every rule under `[data-surface='plugin.tern-forgejo-tui.forgejo']`. Use Tern theme variables only; no literal hex colors, `cursor` overrides, or unsupported CSS at-rules.

## Verification

Run from the repository root:

```sh
bash scripts/test-headless.sh
bash scripts/test-e2e.sh
bash scripts/test-docker.sh
```

After editing locally while linked, reload with `tern plugin reload tern-forgejo-tui` and confirm `tern plugin list` reports `ready` with zero problems.
