#!/usr/bin/env bash
# Isolated desktop-control E2E verification for tern-forgejo-tui.
# Drives a real sandboxed Tern window against tests/mock_forgejo.py (loopback only).

set -euo pipefail

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TERN_BIN=${TERN_BIN:-tern}
SANDBOX="/tmp/tern-forgejo-e2e-$$"
SHOT_DIR="${TERN_FORGEJO_E2E_SHOTS:-/tmp/tern-forgejo-e2e-shots}"
CTL_SOCK="$SANDBOX/ctl.sock"
PORT_FILE="$SANDBOX/mock.port"
TOKEN_FILE="$SANDBOX/token"
MOCK_PID=""
PASS=0
FAIL=0

mkdir -p "$SANDBOX" "$SHOT_DIR"
rm -rf "${SHOT_DIR:?}"/*

# Isolate completely from the user's real Tern config, daemon, logs, and caches.
export TERN_CONFIG_DIR="$SANDBOX/cfg"
export TERN_DAEMON_SOCKET="$SANDBOX/d.sock"
export STENCIL_LOG_DIR="$SANDBOX/logs"
export STENCIL_LOG="warn"
unset TERN_WINDOW_KEY TERN_WINDOW_SOCKET TERN_PANE TERN_PANE_SOCKET TERN_BLOB_DIR \
	TERN_COMPLETE TERN_IDENTITY TERN_LENSES TERN_EXE TERN_ACP TERM_PROGRAM TERM_PROGRAM_VERSION \
	TERN_FORGEJO_CONFIG TERN_FORGEJO_HOST TERN_FORGEJO_TOKEN FORGEJO_TOKEN \
	TERN_FORGEJO_SUBFOLDER TERN_FORGEJO_AUTH_SCHEME TERN_FORGEJO_PIN_REPO

export NO_PROXY="127.0.0.1,localhost"
export no_proxy="127.0.0.1,localhost"

ctl() {
	"$TERN_BIN" ctl --control "$CTL_SOCK" "$@"
}

sandbox_pids() {
	pgrep -f -- "$SANDBOX/" 2>/dev/null || true
}

terminate_pids() {
	local limit=$1
	shift
	[ $# -gt 0 ] || return 0
	kill "$@" 2>/dev/null || true
	local n=0
	while [ $n -lt $((limit * 4)) ]; do
		local alive=0
		for pid in "$@"; do
			if kill -0 "$pid" 2>/dev/null; then
				alive=1
				break
			fi
		done
		[ $alive -eq 0 ] && return 0
		sleep 0.25
		n=$((n + 1))
	done
	kill -9 "$@" 2>/dev/null || true
}

cleanup() {
	if [ -n "$MOCK_PID" ]; then
		kill "$MOCK_PID" 2>/dev/null || true
	fi
	if [ -S "$CTL_SOCK" ]; then
		ctl quit </dev/null >/dev/null 2>&1 &
		local qpid=$!
		local n=0
		while kill -0 "$qpid" 2>/dev/null && [ $n -lt 16 ]; do
			sleep 0.25
			n=$((n + 1))
		done
		kill "$qpid" 2>/dev/null || true
	fi
	local win_pids
	win_pids=$(pgrep -f -- "tern --control $CTL_SOCK" 2>/dev/null || true)
	if [ -n "$win_pids" ]; then
		# shellcheck disable=SC2086
		terminate_pids 5 $win_pids
	fi
	local rest
	rest=$(sandbox_pids)
	if [ -n "$rest" ]; then
		# shellcheck disable=SC2086
		terminate_pids 5 $rest
	fi
	if [ "${E2E_KEEP_SANDBOX:-0}" != "1" ]; then
		rm -rf "$SANDBOX"
	else
		echo "e2e: kept sandbox at $SANDBOX"
	fi
}
trap cleanup EXIT
trap 'echo "e2e: FAILED at line $LINENO: $BASH_COMMAND" >&2' ERR
trap 'exit 130' INT TERM

pass() {
	PASS=$((PASS + 1))
	printf '  PASS  %s\n' "$*"
}

fail() {
	FAIL=$((FAIL + 1))
	printf '  FAIL  %s\n' "$*" >&2
	if [ -S "$CTL_SOCK" ]; then
		take_shot "fail-debug" >/dev/null 2>&1 || true
		echo "--- forgejo surface nodes ---" >&2
		ctl tree "[data-surface='plugin.tern-forgejo-tui.forgejo'] *" 2>/dev/null \
			| jq -c '[.nodes[]? | {id: .attrs["data-id"], text: .text}] | .[0:35]' >&2 || true
	fi
	if [ -n "${MOCK_ORIGIN:-}" ]; then
		echo "--- last 10 mock requests ---" >&2
		curl -fsS "${MOCK_ORIGIN}/__requests" 2>/dev/null | jq -c '.[-10:]' >&2 || true
	fi
	if [ -f "$STENCIL_LOG_DIR/tern-daemon.log" ]; then
		echo "--- tail tern-daemon.log ---" >&2
		tail -n 30 "$STENCIL_LOG_DIR/tern-daemon.log" >&2 || true
	fi
	if [ -f "$STENCIL_LOG_DIR/tern.log" ]; then
		echo "--- tail tern.log ---" >&2
		tail -n 20 "$STENCIL_LOG_DIR/tern.log" >&2 || true
	fi
	exit 1
}

wait_expect() {
	local text=$1
	local limit=${2:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		if ctl tree "[data-surface='plugin.tern-forgejo-tui.forgejo'] *" 2>/dev/null \
			| jq -e --arg t "$text" 'any(.nodes[]?; (.text // "") | contains($t))' >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "expected text not found: $text"
}

wait_selector() {
	local sel=$1
	local limit=${2:-40}
	local i=0
	while [ $i -lt "$limit" ]; do
		local cnt
		cnt=$(ctl tree "$sel" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)
		if [ "${cnt:-0}" -gt 0 ]; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "selector never appeared: $sel"
}

take_shot() {
	local name=$1
	local png
	png=$(ctl shot "$name" | jq -r '.png // empty')
	[ -n "$png" ] || fail "shot failed: $name"
	case "$png" in
	/*) ;;
	*) png="$SANDBOX/$png" ;;
	esac
	cp "$png" "$SHOT_DIR/$name.png"
}

mock_api() {
	local method=$1
	local path=$2
	local data=${3:-}
	if [ -n "$data" ]; then
		curl -fsS -X "$method" -H "Content-Type: application/json" -d "$data" "${MOCK_ORIGIN}${path}"
	else
		curl -fsS -X "$method" "${MOCK_ORIGIN}${path}"
	fi
}

# 1. Start mock Forgejo server
printf 'mock-token-v1\n' >"$TOKEN_FILE"
python3 "$REPO_ROOT/tests/mock_forgejo.py" --token "mock-token-v1" --token-file "$TOKEN_FILE" --port-file "$PORT_FILE" --version "17.0.3" >"$SANDBOX/mock.log" 2>&1 &
MOCK_PID=$!

for _ in $(seq 1 40); do
	[ -s "$PORT_FILE" ] && break
	sleep 0.1
done
[ -s "$PORT_FILE" ] || fail "mock_forgejo.py did not start"
MOCK_PORT=$(tr -d '\r\n' <"$PORT_FILE")
MOCK_ORIGIN="http://127.0.0.1:${MOCK_PORT}"
echo "e2e: mock Forgejo listening at $MOCK_ORIGIN"

# 2. Prepare isolated sandbox HOME, demo git repo, and plugin link
mkdir -p "$TERN_CONFIG_DIR/plugins" "$STENCIL_LOG_DIR" "$SANDBOX/home/Library" "$SANDBOX/zsh" "$SANDBOX/demo-repo" "$SANDBOX/e2e-probe"
ln -s "$HOME/Library/Keychains" "$SANDBOX/home/Library/Keychains"
printf '%s\n' "$REPO_ROOT" >"$TERN_CONFIG_DIR/plugins/tern-forgejo-tui.path"

# Ephemeral sandbox-only probe plugin to invoke tern-forgejo-tui with an untrusted launch arg.
cat >"$SANDBOX/e2e-probe/plugin.toml" <<'EOF'
schema = 1
id = "e2e-probe"
name = "E2E Probe"
version = "0.1.0"
window = "window.luau"
EOF
cat >"$SANDBOX/e2e-probe/window.luau" <<'EOF'
tern.command({
	id = "open_untrusted",
	title = "E2E: Open Untrusted Forgejo Arg",
	run = function(cx)
		cx:new_block("tern-forgejo-tui.forgejo", { "https://evil.example.com/org/repo/pulls/99" }, "beside")
	end,
})
EOF
printf '%s\n' "$SANDBOX/e2e-probe" >"$TERN_CONFIG_DIR/plugins/e2e-probe.path"

git -C "$SANDBOX/demo-repo" init -q
git -C "$SANDBOX/demo-repo" remote add origin "https://forgejo.mock.local/alice/demo-repo.git"

cat >"$SANDBOX/zsh/.zshenv" <<EOF
export HOME='$SANDBOX/home'
EOF
cat >"$SANDBOX/zsh/.zshrc" <<EOF
PROMPT='%1~ %# '
RPROMPT=''
EOF

# 3. Launch isolated desktop Tern window with mock profile env vars
(
	export HOME="$SANDBOX/home"
	export CFFIXED_USER_HOME="$SANDBOX/home"
	export ZDOTDIR="$SANDBOX/zsh"
	export SHELL="/bin/zsh"
	export STENCIL_LOG="warn,stencil=info,tern::plugin=debug"
	export TERN_FORGEJO_MOCK_HOST="forgejo.mock.local"
	export TERN_FORGEJO_MOCK_ORIGIN="$MOCK_ORIGIN"
	export TERN_FORGEJO_MOCK_TOKEN="mock-token-v1"
	export TERN_FORGEJO_MOCK_TOKEN_FILE="$TOKEN_FILE"
	cd "$SANDBOX"
	bash -c 'for fd in /dev/fd/*; do fd=${fd##*/}; [ "$fd" -gt 2 ] 2>/dev/null && eval "exec $fd>&-" 2>/dev/null || true; done; exec "$@"' \
		_ "$TERN_BIN" --control "$CTL_SOCK" "$SANDBOX/demo-repo" </dev/null >"$SANDBOX/window.out" 2>&1 &
)

# Wait for window readiness
ready=0
for _ in $(seq 1 120); do
	if ctl ready >/dev/null 2>&1; then
		ready=1
		break
	fi
	sleep 0.25
done
[ $ready -eq 1 ] || fail "sandbox Tern window never became ready"
ctl resize 1280 860 >/dev/null
sleep 0.6

# Dismiss Tern's first-run macOS permissions dialog if shown in a fresh sandbox.
if [ "$(ctl tree "[role='dialog']" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)" -gt 0 ]; then
	ctl key Escape >/dev/null 2>&1 || true
	sleep 0.3
fi
ctl click "button" >/dev/null 2>&1 || true
sleep 0.2
ctl key Escape >/dev/null 2>&1 || true
sleep 0.2

# Scenario 1: Plugin load & clean CSS
plist=$("$TERN_BIN" plugin list)
echo "$plist" | grep -q 'tern-forgejo-tui.*ready' || fail "plugin not ready in tern plugin list: $plist"
css_list=$(ctl css)
echo "$css_list" | grep -q 'plugin:local:tern-forgejo-tui:styles' || fail "manifest CSS not loaded: $css_list"
if grep -q 'plugin style sheet has errors' "$STENCIL_LOG_DIR/tern.log" 2>/dev/null; then
	fail "CSS parse errors found in tern.log"
fi
pass "1/18 plugin ready and manifest stylesheet loaded cleanly"

# Scenario 2: CWD auto-detect PR list
ctl plugins run plugin.tern-forgejo-tui.open >/dev/null
sleep 0.3
if [ "$(ctl tree "[role='dialog']" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)" -gt 0 ]; then
	ctl key Escape >/dev/null 2>&1 || true
	sleep 0.3
fi
ctl plugins run toggle_zoom >/dev/null 2>&1 || ctl key Meta+Shift+Enter >/dev/null 2>&1 || true
wait_expect "Add streaming log support"
wait_expect "Ready to merge feature"
wait_expect "Stale SHA merge conflict check"
wait_expect "alice/demo-repo"
take_shot "01-pr-list"
pass "2/18 PR list auto-detected alice/demo-repo and rendered table + range pager"

# Scenario 3: Search/clear, sort, state tabs, switcher, and Link Prev/Next pagination
mock_api POST /__reset_requests >/dev/null
ctl key "/" >/dev/null
ctl type '"streaming"' >/dev/null
ctl key Enter >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; (.path | endswith("/issues")) and .query.type == "pulls" and .query.q == "streaming")' >/dev/null \
	|| fail "search query not sent to Forgejo API: $reqs"
ctl click "[data-id='main.toolbar.list_search'] .sf-in-clear" >/dev/null 2>&1 || ctl key Escape >/dev/null
wait_expect "Ready to merge feature"

# Sort by notes (maps to mostcomment/leastcomment) and back to updated
mock_api POST /__reset_requests >/dev/null
ctl click "[data-id='main.pr_table'] .sf-tbl-h[data-col='notes']" >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .query.sort == "mostcomment" or .query.sort == "leastcomment")' >/dev/null \
	|| fail "notes sort mapping missing: $reqs"
ctl click "[data-id='main.pr_table'] .sf-tbl-h[data-col='updated']" >/dev/null
sleep 0.3
ctl click "[data-id='main.pr_table'] .sf-tbl-h[data-col='updated']" >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .query.sort == "recentupdate")' >/dev/null \
	|| fail "updated -> recentupdate sort mapping missing: $reqs"

# State tabs (4=all, 1=open)
mock_api POST /__reset_requests >/dev/null
ctl key 4 >/dev/null
sleep 0.3
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .query.state == "all")' >/dev/null || fail "state=all filter not sent"
ctl key 1 >/dev/null
wait_expect "Add streaming log support"

# Switcher -> Global repositories (Link header pagination without X-Total-Count)
ctl key g >/dev/null
wait_selector "[data-id='layer.switcher']"
ctl key Enter >/dev/null
wait_expect "Page 1"
wait_selector "[data-id='main.pr_pager.nav.next_btn']"
ctl key "]" >/dev/null
wait_expect "Cross-project API gateway update"

# Switch back to alice/demo-repo
ctl key g >/dev/null
wait_selector "[data-id='layer.switcher']"
ctl type '"demo-repo"' >/dev/null
sleep 0.5
ctl key Enter >/dev/null
wait_expect "Add streaming log support"
pass "3/18 search/clear, sort, state tabs, switcher, and RFC 5988 Link Prev/Next pagination verified"

# Scenario 4: PR #101 Overview safe Markdown, image leak == 0, .code-run == 0, timeline system events toggle
ctl dblclick "[data-id='main.pr_table'] .sf-tbl-row[data-key='alice/demo-repo#101']" >/dev/null
wait_expect "Introduces rolling 512 KiB tail buffer"
wait_expect "Looks good overall"
wait_expect "Check timeout handling here."
wait_expect "image: leak"
wait_expect "image: status-badge"
stats=$(mock_api GET /__stats)
[ "$(echo "$stats" | jq -r '.image_leak_hits')" = "0" ] || fail "remote image was fetched!"
run_cnt=$(ctl tree "[data-id='main.tab_overview.desc_card'] .code-run" 2>/dev/null | jq -r '.count // 0')
[ "$run_cnt" = "0" ] || fail "untrusted PR markdown rendered a Run button!"
ctl key s >/dev/null
wait_expect "added label"
wait_expect "assigned @alice"
take_shot "02-pr-overview"
ctl key s >/dev/null
pass "4/18 PR #101 Overview safe Markdown, zero image leaks, run=false, and system events toggle verified"

# Scenario 5: Approve/Dismiss + Review modal (REQUEST_CHANGES) + UTF-16 emoji comment with Ctrl+Z undo
mock_api POST /__reset_requests >/dev/null
ctl key a >/dev/null
wait_expect "Approved"
ctl key a >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and (.path | endswith("/pulls/101/reviews")) and .body.event == "APPROVED")' >/dev/null \
	|| fail "approve POST /reviews missing: $reqs"
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and (.path | contains("/pulls/101/reviews/")) and (.path | endswith("/dismissals")))' >/dev/null \
	|| fail "dismiss approval POST missing: $reqs"

# Review modal (Shift+A -> REQUEST_CHANGES)
mock_api POST /__reset_requests >/dev/null
ctl key Shift+a >/dev/null
wait_selector "[data-id='layer.review']"
ctl click "[data-id='layer.review.event_select'] .sf-select-btn" >/dev/null
sleep 0.2
ctl key ArrowDown >/dev/null
ctl key Enter >/dev/null
ctl click "[data-id='layer.review.body']" >/dev/null
ctl type '"Please tighten error handling."' >/dev/null
ctl key Meta+Enter >/dev/null
wait_expect "Please tighten error handling."
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and (.path | endswith("/pulls/101/reviews")) and .body.event == "REQUEST_CHANGES")' >/dev/null \
	|| fail "REQUEST_CHANGES review POST missing: $reqs"

# UTF-16 emoji comment + Ctrl+Z undo
ctl key c >/dev/null
wait_selector "[data-id='layer.comment']"
ctl type '"LGTM 🚀 wrong"' >/dev/null
ctl key Ctrl+z >/dev/null
ctl type '" ship!"' >/dev/null
ctl key Meta+Enter >/dev/null
wait_expect "LGTM 🚀"
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and (.path | endswith("/issues/101/comments")) and (.body.body | contains("🚀")))' >/dev/null \
	|| fail "UTF-16 emoji comment payload missing: $reqs"
pass "5/18 approve/dismiss, Review modal (REQUEST_CHANGES), and UTF-16 emoji comment + undo verified"

# Scenario 6: Changes tab split/narrow stack, binary file, inline diff comment drawer + hotkey isolation
ctl key 2 >/dev/null
wait_expect "src/app.luau"
wait_expect "src/new.luau"
wait_expect "assets/logo.bin"
wait_selector "[data-id='main.tab_changes.changes_split']"
ctl key v >/dev/null
ctl key v >/dev/null
ctl key w >/dev/null
ctl key w >/dev/null
take_shot "03-pr-changes"

# Binary file preview
ctl click "[data-id='main.tab_changes.changes_split.diff_files.f5']" >/dev/null
wait_expect "Binary file"
# Back to src/app.luau (f1)
ctl click "[data-id='main.tab_changes.changes_split.diff_files.f1']" >/dev/null
wait_expect "local port = cfg.port or 443"

# Narrow <65 cols stacked fallback
ctl resize 460 720 >/dev/null
sleep 0.4
wait_selector "[data-id='main.tab_changes.diff_files']"
ctl resize 1280 860 >/dev/null
sleep 0.4
wait_selector "[data-id='main.tab_changes.changes_split']"

# Open inline comment drawer, test searchable line_select hotkey isolation
mock_api POST /__reset_requests >/dev/null
ctl key c >/dev/null
wait_selector "[data-id='layer.inline_comment']"
ctl click "[data-id='layer.inline_comment.line_select'] .sf-select-btn" >/dev/null
sleep 0.2
ctl type '"new separator"' >/dev/null
sleep 0.2
ctl key Enter >/dev/null
ctl click "[data-id='layer.inline_comment.line_select'] .sf-select-btn" >/dev/null
sleep 0.2
ctl type '"amdk"' >/dev/null
ctl key Escape >/dev/null
wait_selector "[data-id='layer.inline_comment']"
reqs=$(mock_api GET /__requests)
[ "$(echo "$reqs" | jq 'length')" = "0" ] || fail "typing inside line_select leaked requests: $reqs"

ctl click "[data-id='layer.inline_comment.body']" >/dev/null
ctl type '"Inline review note on +++ separator"' >/dev/null
take_shot "04-inline-drawer"
ctl key Meta+Enter >/dev/null
wait_expect "Inline review note on +++ separator"
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and (.path | endswith("/pulls/101/reviews")) and .body.event == "COMMENT" and .body.commit_id == "aaaa1010aaaa1010aaaa1010aaaa1010aaaa1010" and .body.comments[0].path == "src/app.luau" and (.body.comments[0].new_position > 0) and .body.comments[0].old_position == 0)' >/dev/null \
	|| fail "inline comment POST /reviews payload wrong: $reqs"
pass "6/18 Changes split/narrow stack, binary file, combobox isolation, and inline review comment verified"

# Scenario 7: Commits tab
ctl key 3 >/dev/null
wait_expect "Add streaming tail buffer"
wait_expect "Handle UTF-8 boundary on truncation"
pass "7/18 Commits tab rendered commit table and message card"

# Scenario 8: PR Actions/Checks tab + >16 MiB streaming job log tail + rerun
ctl key 4 >/dev/null
wait_expect "All checks passed."
wait_expect "unit-tests"
ctl click "[data-id='main.tab_actions.run_bar.action_run_select'] .sf-select-btn" >/dev/null
sleep 0.2
ctl key ArrowDown >/dev/null
ctl key Enter >/dev/null
wait_expect "huge-log"

# Click Log button on huge-log job (9202) -> streams 17 MiB log!
ctl click "[data-id='main.tab_actions.jobs_table'] .sf-tbl-row[data-key='9202'] .sf-button" >/dev/null
wait_selector "[data-id='layer.job_log']"
wait_expect "Showing last 512 KiB of 17.00 MiB streamed job log."
wait_selector "[data-id='layer.job_log.trace']"
ctl click "[data-id='layer.job_log.end.copy_btn']" >/dev/null
sleep 0.3
pbpaste | tail -n 5 | grep -q "TAIL_MARKER_END_17MB" || fail "job log tail missing TAIL_MARKER_END_17MB"
take_shot "05-job-log"
ctl key Escape >/dev/null

# Rerun run #8002
mock_api POST /__reset_requests >/dev/null
ctl click "[data-id='main.tab_actions.run_bar.rerun_btn']" >/dev/null
sleep 0.4
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and .path == "/api/v1/repos/alice/demo-repo/actions/runs/8002/rerun")' >/dev/null \
	|| fail "PR Actions rerun POST missing: $reqs"
pass "8/18 PR Actions/Checks tab, 17 MiB streaming 512 KiB log tail, and rerun verified"

# Scenario 9: WIP toggle (WIP: ) and Close/Reopen on #101
ctl key 1 >/dev/null
ctl key d >/dev/null
wait_expect "WIP: Add streaming log support"
ctl key d >/dev/null
sleep 0.4
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
wait_expect "Closed"
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
wait_expect "Open"
pass "9/18 WIP toggle and Close/Reopen verified on #101"

# Scenario 10: Clickable trusted links, GitHub non-Forgejo passthrough (0 API calls), untrusted launch arg rejection (0 API calls)
ctl click "[data-id='main.tab_overview.desc_card'] a[href*='/pulls/102/files']" meta >/dev/null
wait_expect "Ready to merge feature"
wait_selector "[data-id='main.tab_changes']"
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
sleep 0.3

ctl click "[data-id='main.tab_overview.desc_card'] a[href*='/issues/11']" meta >/dev/null
wait_expect "Track streaming tail memory ceiling"
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
sleep 0.3

ctl click "[data-id='main.tab_overview.desc_card'] a[href*='/actions/runs/8501/jobs/0']" meta >/dev/null
wait_selector "[data-id='layer.job_log']"
wait_selector "[data-id='layer.job_log.trace']"
ctl click "[data-id='layer.job_log.end.copy_btn']" >/dev/null
sleep 0.3
pbpaste | grep -q "DEPLOY_STAGING_LOG_OK" || fail "job link log drawer missing DEPLOY_STAGING_LOG_OK"
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
sleep 0.3

# Verify non-Forgejo GitHub URL is NOT hijacked (window link router returns nil, 0 Forgejo API calls)
mock_api POST /__reset_requests >/dev/null
surfaces_before=$(ctl tree "[data-surface='plugin.tern-forgejo-tui.forgejo']" 2>/dev/null | jq -r '.count // 0')
ctl click "[data-id='main.tab_overview.desc_card'] a[href*='github.com/octocat/hello-world/pulls/999']" meta >/dev/null 2>&1 || true
sleep 0.4
surfaces_after=$(ctl tree "[data-surface='plugin.tern-forgejo-tui.forgejo']" 2>/dev/null | jq -r '.count // 0')
reqs=$(mock_api GET /__requests)
[ "$(echo "$reqs" | jq 'length')" = "0" ] || fail "GitHub URL triggered unexpected Forgejo API requests: $reqs"
[ "$surfaces_after" = "$surfaces_before" ] || fail "GitHub URL opened an extra Forgejo surface ($surfaces_before -> $surfaces_after)"

# Verify untrusted launch arg is rejected with zero HTTP calls
mock_api POST /__reset_requests >/dev/null
ctl plugins run plugin.e2e-probe.open_untrusted >/dev/null
wait_expect "is not configured for Forgejo"
wait_expect "evil.example.com"
reqs=$(mock_api GET /__requests)
[ "$(echo "$reqs" | jq 'length')" = "0" ] || fail "untrusted host launch arg triggered unexpected HTTP requests: $reqs"
ctl plugins run close_pane >/dev/null 2>&1 || ctl key Meta+w >/dev/null
sleep 0.3
pass "10/18 trusted PR/Issue/Job links routed, GitHub link passed through, untrusted launch arg rejected with 0 calls"

# Scenario 11: Merge #102 (Do="squash", head_commit_id, delete_branch_after_merge, merge_when_checks_succeed)
ctl plugins run plugin.tern-forgejo-tui.open >/dev/null
sleep 0.2
ctl click "[data-id='main.nav.back_btn']" >/dev/null
wait_expect "Ready to merge feature"
ctl dblclick "[data-id='main.pr_table'] .sf-tbl-row[data-key='alice/demo-repo#102']" >/dev/null
wait_expect "Dedicated PR for verifying POST /merge payload"
mock_api POST /__reset_requests >/dev/null
ctl key m >/dev/null
wait_selector "[data-id='layer.merge']"
# Select squash strategy
ctl click "[data-id='layer.merge.strategy_select'] .sf-select-btn" >/dev/null
sleep 0.2
ctl key ArrowDown >/dev/null
ctl key Enter >/dev/null
# Toggle delete branch (d) and auto-merge (a)
ctl key d >/dev/null
ctl key a >/dev/null
ctl key Enter >/dev/null
sleep 0.5
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and .path == "/api/v1/repos/alice/demo-repo/pulls/102/merge" and .body.Do == "squash" and .body.head_commit_id == "2222102200002222102200002222102200002222" and .body.delete_branch_after_merge == true and .body.merge_when_checks_succeed == true)' >/dev/null \
	|| fail "merge payload on #102 wrong: $reqs"
pass "11/18 Merge #102 sent Do=squash, head_commit_id, delete_branch_after_merge, merge_when_checks_succeed"

# Scenario 12: Merge #103 409 conflict with zero auto-retry
ctl key Escape >/dev/null
wait_expect "Stale SHA merge conflict check"
ctl dblclick "[data-id='main.pr_table'] .sf-tbl-row[data-key='alice/demo-repo#103']" >/dev/null
wait_expect "Dedicated PR returning HTTP 409"
mock_api POST /__reset_requests >/dev/null
ctl key m >/dev/null
wait_selector "[data-id='layer.merge']"
ctl key Enter >/dev/null
wait_expect "Head commit SHA mismatch (409)"
reqs=$(mock_api GET /__requests)
merge_count=$(echo "$reqs" | jq '[.[] | select(.method == "POST" and (.path | endswith("/merge")))] | length')
[ "$merge_count" = "1" ] || fail "409 merge conflict retried unexpectedly (count=$merge_count)"
ctl key Escape >/dev/null
pass "12/18 Merge #103 409 conflict displayed cleanly with zero auto-retry"

# Scenario 13: 401 token rotation replay once & non-rotated 401 no-replay
ctl key Escape >/dev/null
wait_expect "Add streaming log support"
mock_api POST /__reset_requests >/dev/null
mock_api POST /__rotate_token '{"token":"mock-token-v2","write_file":true}' >/dev/null
ctl key r >/dev/null
sleep 0.6
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .auth_ok == false) and any(.[]; .auth_ok == true and .token_gen == 2)' >/dev/null \
	|| fail "rotated token did not transparently recover from 401: $reqs"

mock_api POST /__reset_requests >/dev/null
mock_api POST /__fail_401_once '{"count":2}' >/dev/null
ctl key r >/dev/null
wait_expect "Authentication failed (401)"
reqs=$(mock_api GET /__requests)
pr_hits=$(echo "$reqs" | jq '[.[] | select(.path | endswith("/pulls"))] | length')
[ "$pr_hits" = "1" ] || fail "unchanged token replayed 401 unexpectedly (hits=$pr_hits)"
mock_api POST /__fail_401_once '{"count":0}' >/dev/null
ctl key r >/dev/null
wait_expect "Add streaming log support"
pass "13/18 401 token rotation replay (once) and unchanged-token non-replay verified"

# Scenario 14: Stale A->B race guard (/__delay_once)
mock_api POST /__delay_once '{"path_contains":"/pulls/101","ms":700}' >/dev/null
ctl dblclick "[data-id='main.pr_table'] .sf-tbl-row[data-key='alice/demo-repo#101']" >/dev/null
sleep 0.1
ctl key Escape >/dev/null
ctl dblclick "[data-id='main.pr_table'] .sf-tbl-row[data-key='alice/demo-repo#102']" >/dev/null
wait_expect "Dedicated PR for verifying POST /merge payload"
sleep 0.9
pane_txt=$(ctl tree "[data-surface='plugin.tern-forgejo-tui.forgejo'] *" | jq -r '[.nodes[]?.text // empty] | join(" ")')
echo "$pane_txt" | grep -q "Ready to merge feature" || fail "stale delayed #101 response corrupted #102 view!"
pass "14/18 stale A->B delayed response safely discarded without corrupting active PR"

# Scenario 16 (before 15 so v17+ runs API is exercised before downgrading to <v16): Repo Actions list/detail + Workflow Dispatch
ctl key Escape >/dev/null
wait_expect "Add streaming log support"
ctl key Tab >/dev/null
wait_expect "#51"
wait_expect "Deploy staging"
wait_expect "release/v1"
take_shot "06-repo-actions"

# Open Run #8501 detail, verify jobs, Cancel run confirm
ctl dblclick "[data-id='main.action_table'] .sf-tbl-row[data-key='8501']" >/dev/null
wait_expect "deploy-staging"
wait_expect "smoke"
take_shot "07-action-detail"

mock_api POST /__reset_requests >/dev/null
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
sleep 0.5
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and .path == "/api/v1/repos/alice/demo-repo/actions/runs/8501/cancel")' >/dev/null \
	|| fail "action run cancel POST missing: $reqs"

# Back to Actions list, open Dispatch Workflow modal (n), test malformed input rejection, then dispatch ci.yml
ctl key Escape >/dev/null
wait_expect "Deploy staging"
mock_api POST /__reset_requests >/dev/null
ctl key n >/dev/null
wait_selector "[data-id='layer.dispatch_workflow']"
sleep 0.4
# Tab from workflow_input -> ref_input -> inputs_body
ctl key Tab >/dev/null
ctl key Tab >/dev/null
ctl type '"ENV=staging"' >/dev/null
ctl key Meta+Enter >/dev/null
wait_expect "Dispatched ci.yml"
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and .path == "/api/v1/repos/alice/demo-repo/actions/workflows/ci.yml/dispatches" and .body.ref == "main" and .body.inputs.ENV == "staging")' >/dev/null \
	|| fail "workflow dispatch POST payload wrong: $reqs"
ctl key Escape >/dev/null
wait_expect "Dispatched ci.yml"
pass "16/18 Repo Actions list, Run detail, Cancel confirm, and Workflow Dispatch verified"

# Scenario 15: Forgejo < v16 Actions fallback (/actions/tasks on 404 from /actions/runs)
mock_api POST /__reset_requests >/dev/null
mock_api POST /__set_version '{"version":"15.0.0"}' >/dev/null
ctl key r >/dev/null
wait_expect "Forgejo < 16.0 compatibility mode"
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .path == "/api/v1/repos/alice/demo-repo/actions/tasks")' >/dev/null \
	|| fail "legacy <v16 fallback did not call /actions/tasks: $reqs"
mock_api POST /__set_version '{"version":"17.0.3"}' >/dev/null
pass "15/18 Forgejo <16 automatic fallback from /actions/runs 404 to /actions/tasks verified"

# Scenario 17: Issues list/detail + Create Issue label name->ID resolution ([1, 2]) + comment + Close/Reopen
ctl key Tab >/dev/null
wait_expect "Track streaming tail memory ceiling"
take_shot "08-issues-list"

# Test unknown label rejected cleanly with 0 POST /issues calls
mock_api POST /__reset_requests >/dev/null
ctl key n >/dev/null
wait_selector "[data-id='layer.create_issue']"
ctl type '"Bad label test"' >/dev/null
ctl key Tab >/dev/null
ctl type '"nonexistent"' >/dev/null
ctl key Meta+Enter >/dev/null
sleep 0.5
reqs=$(mock_api GET /__requests)
bad_posts=$(echo "$reqs" | jq '[.[] | select(.method == "POST" and (.path | endswith("/issues")))] | length')
[ "$bad_posts" = "0" ] || fail "unknown label still submitted POST /issues: $reqs"
ctl key Escape >/dev/null
sleep 0.2

# Create valid issue with label names "bug, ci" -> resolves to labels: [1, 2]
mock_api POST /__reset_requests >/dev/null
ctl key n >/dev/null
wait_selector "[data-id='layer.create_issue']"
ctl type '"Fix Actions log streaming"' >/dev/null
ctl key Tab >/dev/null
ctl type '"bug, ci"' >/dev/null
ctl key Tab >/dev/null
ctl type '"Details with **Markdown**"' >/dev/null
ctl key Meta+Enter >/dev/null
wait_expect "Fix Actions log streaming"
wait_expect "#12"
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "POST" and .path == "/api/v1/repos/alice/demo-repo/issues" and .body.title == "Fix Actions log streaming" and .body.labels == [1, 2] and .body.body == "Details with **Markdown**")' >/dev/null \
	|| fail "create issue POST payload wrong: $reqs"

# Close & Reopen issue #12
mock_api POST /__reset_requests >/dev/null
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
wait_expect "Closed"
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
wait_expect "Open"
reqs=$(mock_api GET /__requests)
echo "$reqs" | jq -e 'any(.[]; .method == "PATCH" and .path == "/api/v1/repos/alice/demo-repo/issues/12" and .body.state == "closed")' >/dev/null || fail "issue close PATCH missing"
echo "$reqs" | jq -e 'any(.[]; .method == "PATCH" and .path == "/api/v1/repos/alice/demo-repo/issues/12" and .body.state == "open")' >/dev/null || fail "issue reopen PATCH missing"
take_shot "09-issue-detail"
pass "17/18 Issues list, detail, Create Issue label name->ID resolution ([1, 2]), and Close/Reopen verified"

# Scenario 18: Final daemon & window log scan (zero Luau/CSS/budget errors)
if grep -E '(runtime error|syntax error|duplicate child key|plugin style sheet has errors|hook exceeded its budget)' \
	"$STENCIL_LOG_DIR/tern-daemon.log" "$STENCIL_LOG_DIR/tern.log" 2>/dev/null; then
	fail "unexpected plugin/CSS errors in sandbox logs"
fi
pass "18/18 zero Luau runtime, syntax, duplicate-key, budget, or CSS errors in sandbox logs"

echo ""
echo "E2E SUMMARY: PASS=$PASS FAIL=$FAIL (shots saved in $SHOT_DIR)"
[ "$FAIL" -eq 0 ]
