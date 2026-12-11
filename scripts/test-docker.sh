#!/usr/bin/env bash
# Throwaway real Forgejo Docker wire-compatibility smoke test for tern-forgejo-tui.
# Starts an ephemeral Forgejo container on 127.0.0.1, seeds a real repo/issue/PR via Forgejo REST API v1,
# and verifies the plugin inside an isolated sandboxed Tern window.

set -euo pipefail

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TERN_BIN=${TERN_BIN:-tern}
FORGEJO_IMAGE=${FORGEJO_IMAGE:-codeberg.org/forgejo/forgejo:17}
SANDBOX="/tmp/tern-forgejo-docker-$$"
CTL_SOCK="$SANDBOX/ctl.sock"
CONTAINER_NAME="tern-forgejo-smoke-$$"
PASS=0
FAIL=0

if ! command -v docker >/dev/null 2>&1; then
	echo "docker-smoke: ERROR: docker CLI not found in PATH." >&2
	exit 1
fi
if ! docker info >/dev/null 2>&1; then
	echo "docker-smoke: ERROR: Docker daemon is not running or unreachable (docker info failed)." >&2
	exit 1
fi

mkdir -p "$SANDBOX"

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
	docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
	if [ "${E2E_KEEP_SANDBOX:-0}" != "1" ]; then
		rm -rf "$SANDBOX"
	else
		echo "docker-smoke: kept sandbox at $SANDBOX"
	fi
}
trap cleanup EXIT
trap 'echo "docker-smoke: FAILED at line $LINENO: $BASH_COMMAND" >&2' ERR
trap 'exit 130' INT TERM

pass() {
	PASS=$((PASS + 1))
	printf '  PASS  %s\n' "$*"
}

fail() {
	FAIL=$((FAIL + 1))
	printf '  FAIL  %s\n' "$*" >&2
	if [ -S "$CTL_SOCK" ]; then
		echo "--- toasts & layer ---" >&2
		ctl tree ".toast, [data-id^='layer.']" 2>/dev/null | jq -c '[.nodes[]? | {id: .attrs["data-id"], text: .text}]' >&2 || true
		echo "--- forgejo non-empty ids ---" >&2
		ctl tree "[data-surface='plugin.tern-forgejo-tui.forgejo'] [data-id]" 2>/dev/null \
			| jq -c '[.nodes[]? | {id: .attrs["data-id"], text: (.text // "" | .[0:80])}]' >&2 || true
	fi
	if [ -n "${FORGEJO_ORIGIN:-}" ] && [ -n "${RAW_TOKEN:-}" ]; then
		echo "--- forgejo PR #2 reviews ---" >&2
		curl -sS -H "Authorization: token ${RAW_TOKEN}" "${FORGEJO_ORIGIN}/api/v1/repos/alice/smoke-repo/pulls/2/reviews" >&2 || true
		echo "" >&2
	fi
	if [ -f "$STENCIL_LOG_DIR/tern-daemon.log" ]; then
		tail -n 30 "$STENCIL_LOG_DIR/tern-daemon.log" >&2 || true
	fi
	if [ -f "$STENCIL_LOG_DIR/tern.log" ]; then
		tail -n 20 "$STENCIL_LOG_DIR/tern.log" >&2 || true
	fi
	exit 1
}

wait_expect() {
	local text=$1
	local limit=${2:-48}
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
	local limit=${2:-48}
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

wait_gone() {
	local sel=$1
	local limit=${2:-48}
	local i=0
	while [ $i -lt "$limit" ]; do
		local cnt
		cnt=$(ctl tree "$sel" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)
		if [ "${cnt:-0}" -eq 0 ]; then
			return 0
		fi
		sleep 0.25
		i=$((i + 1))
	done
	fail "selector never disappeared: $sel"
}

if ! docker image inspect "$FORGEJO_IMAGE" >/dev/null 2>&1; then
	echo "docker-smoke: pulling $FORGEJO_IMAGE..."
	mkdir -p "$SANDBOX/docker-cfg"
	IMG_REG="${FORGEJO_IMAGE%%/*}"
	if [[ "$IMG_REG" == *.* || "$IMG_REG" == *:* ]]; then
		printf '{"auths":{"%s":{}},"credHelpers":{"%s":""}}\n' "$IMG_REG" "$IMG_REG" >"$SANDBOX/docker-cfg/config.json"
	else
		printf '{"auths":{}}\n' >"$SANDBOX/docker-cfg/config.json"
	fi
	ACTIVE_DH="${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)}"
	if [ -n "$ACTIVE_DH" ]; then
		DOCKER_HOST="$ACTIVE_DH" DOCKER_CONFIG="$SANDBOX/docker-cfg" docker pull "$FORGEJO_IMAGE" >/dev/null
	else
		DOCKER_CONFIG="$SANDBOX/docker-cfg" docker pull "$FORGEJO_IMAGE" >/dev/null
	fi
fi

echo "docker-smoke: starting ephemeral Forgejo container ($FORGEJO_IMAGE)..."
docker run -d --name "$CONTAINER_NAME" \
	-p 127.0.0.1::3000 \
	-e USER_UID=1000 \
	-e USER_GID=1000 \
	-e FORGEJO__database__DB_TYPE=sqlite3 \
	-e FORGEJO__security__INSTALL_LOCK=true \
	-e FORGEJO__actions__ENABLED=true \
	-e FORGEJO__server__DOMAIN=127.0.0.1 \
	-e FORGEJO__server__HTTP_PORT=3000 \
	-e FORGEJO__server__ROOT_URL=http://127.0.0.1:3000/ \
	"$FORGEJO_IMAGE" >/dev/null

PORT_MAP=$(docker port "$CONTAINER_NAME" 3000/tcp | head -n 1)
HOST_PORT=${PORT_MAP##*:}
[ -n "$HOST_PORT" ] || fail "could not determine mapped host port for Forgejo container"
FORGEJO_ORIGIN="http://127.0.0.1:${HOST_PORT}"

echo "docker-smoke: waiting for $FORGEJO_ORIGIN/api/v1/version..."
ver_json=""
for _ in $(seq 1 120); do
	if ver_json=$(curl -fsS "${FORGEJO_ORIGIN}/api/v1/version" 2>/dev/null); then
		break
	fi
	sleep 0.5
done
[ -n "$ver_json" ] || fail "Forgejo container did not respond on /api/v1/version"
SERVER_VER=$(echo "$ver_json" | jq -r '.version // "unknown"')
MAJOR_VER=$(echo "$SERVER_VER" | sed -E 's/^v?([0-9]+).*/\1/')
echo "docker-smoke: Forgejo $SERVER_VER ready at $FORGEJO_ORIGIN (major=$MAJOR_VER)"

# Create admin user and PAT inside container as git user (never as root).
docker exec -u git "$CONTAINER_NAME" forgejo admin user create \
	--username alice \
	--email alice@example.local \
	--password 'SmokePassword123!' \
	--admin \
	--must-change-password=false >/dev/null

RAW_TOKEN=$(docker exec -u git "$CONTAINER_NAME" forgejo admin user generate-access-token \
	--username alice \
	--token-name tern-smoke \
	--scopes all \
	--raw | tr -d '\r\n')
[ -n "$RAW_TOKEN" ] || fail "failed to generate Forgejo access token"

api_call() {
	local method=$1
	local path=$2
	local body=${3:-}
	if [ -n "$body" ]; then
		curl -fsS -X "$method" \
			-H "Authorization: token ${RAW_TOKEN}" \
			-H "Content-Type: application/json" \
			-d "$body" \
			"${FORGEJO_ORIGIN}/api/v1${path}"
	else
		curl -fsS -X "$method" \
			-H "Authorization: token ${RAW_TOKEN}" \
			"${FORGEJO_ORIGIN}/api/v1${path}"
	fi
}

# Seed alice/smoke-repo, labels bug & ci, issue #1, feature branch commit, and PR #2.
api_call POST /user/repos '{"name":"smoke-repo","auto_init":true,"default_branch":"main","description":"Docker smoke repo"}' >/dev/null
api_call POST /repos/alice/smoke-repo/labels '{"name":"bug","color":"#ee0701"}' >/dev/null
api_call POST /repos/alice/smoke-repo/labels '{"name":"ci","color":"#0052cc"}' >/dev/null
api_call POST /repos/alice/smoke-repo/issues '{"title":"Initial smoke issue","body":"Seeded issue for Docker smoke test."}' >/dev/null

FILE_B64=$(printf 'line one\nline two\nline three\n' | base64 | tr -d '\r\n')
api_call POST /repos/alice/smoke-repo/contents/smoke.txt \
	"{\"content\":\"${FILE_B64}\",\"message\":\"Add smoke.txt\",\"new_branch\":\"feat/smoke\"}" >/dev/null

api_call POST /repos/alice/smoke-repo/pulls \
	'{"title":"Add smoke file","body":"Real Forgejo PR wire compatibility smoke test.","head":"feat/smoke","base":"main"}' >/dev/null
pass "seeded real Forgejo $SERVER_VER with alice/smoke-repo, labels, issue #1, and PR #2"

# Prepare isolated Tern sandbox pointed at loopback Docker Forgejo
mkdir -p "$TERN_CONFIG_DIR/plugins" "$STENCIL_LOG_DIR" "$SANDBOX/home/Library" "$SANDBOX/zsh" "$SANDBOX/smoke-repo"
ln -s "$HOME/Library/Keychains" "$SANDBOX/home/Library/Keychains"
printf '%s\n' "$REPO_ROOT" >"$TERN_CONFIG_DIR/plugins/tern-forgejo-tui.path"

git -C "$SANDBOX/smoke-repo" init -q
git -C "$SANDBOX/smoke-repo" remote add origin "https://forgejo.docker.local/alice/smoke-repo.git"

cat >"$SANDBOX/zsh/.zshenv" <<EOF
export HOME='$SANDBOX/home'
EOF
cat >"$SANDBOX/zsh/.zshrc" <<EOF
PROMPT='%1~ %# '
RPROMPT=''
EOF

(
	export HOME="$SANDBOX/home"
	export CFFIXED_USER_HOME="$SANDBOX/home"
	export ZDOTDIR="$SANDBOX/zsh"
	export SHELL="/bin/zsh"
	export STENCIL_LOG="warn,stencil=info,tern::plugin=debug"
	export TERN_FORGEJO_MOCK_HOST="forgejo.docker.local"
	export TERN_FORGEJO_MOCK_ORIGIN="$FORGEJO_ORIGIN"
	export TERN_FORGEJO_MOCK_TOKEN="$RAW_TOKEN"
	cd "$SANDBOX"
	bash -c 'for fd in /dev/fd/*; do fd=${fd##*/}; [ "$fd" -gt 2 ] 2>/dev/null && eval "exec $fd>&-" 2>/dev/null || true; done; exec "$@"' \
		_ "$TERN_BIN" --control "$CTL_SOCK" "$SANDBOX/smoke-repo" </dev/null >"$SANDBOX/window.out" 2>&1 &
)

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

if [ "$(ctl tree "[role='dialog']" 2>/dev/null | jq -r '.count // 0' 2>/dev/null || echo 0)" -gt 0 ]; then
	ctl key Escape >/dev/null 2>&1 || true
	sleep 0.3
fi
ctl click "button" >/dev/null 2>&1 || true
sleep 0.2
ctl key Escape >/dev/null 2>&1 || true
sleep 0.2

# Open plugin and verify PR list
ctl plugins run plugin.tern-forgejo-tui.open >/dev/null
sleep 0.3
ctl plugins run toggle_zoom >/dev/null 2>&1 || ctl key Meta+Shift+Enter >/dev/null 2>&1 || true
wait_expect "Add smoke file"
wait_expect "alice/smoke-repo"
pass "PR list rendered PR #2 from live Docker Forgejo"

# Open PR #2 -> Overview, Changes unified diff split, inline review comment, Commits, WIP toggle, Merge
ctl dblclick "[data-id='main.pr_table'] .sf-tbl-row[data-key='alice/smoke-repo#2']" >/dev/null
wait_expect "Real Forgejo PR wire compatibility smoke test."

ctl key 2 >/dev/null
wait_expect "smoke.txt"
wait_selector "[data-id='main.tab_changes.changes_split']"
wait_expect "line one"

# Post inline review comment against real Forgejo API!
ctl key c >/dev/null
wait_selector "[data-id='layer.inline_comment']"
sleep 0.3
ctl click "[data-id='layer.inline_comment.body']" >/dev/null
ctl type '"Inline review comment against real Forgejo"' >/dev/null
ctl key Meta+Enter >/dev/null
wait_gone "[data-id='layer.inline_comment']"
wait_expect "Inline review comment against real Forgejo"
pass "PR #2 Changes unified diff split and real Forgejo inline review comment verified"

# Commits tab
ctl key 3 >/dev/null
wait_expect "Add smoke.txt"
pass "PR #2 Commits tab verified against real Forgejo"

# Actions tab probe (adapt assertion to probed Forgejo major version)
ctl key 4 >/dev/null
if [ "${MAJOR_VER:-0}" -lt 16 ] 2>/dev/null; then
	wait_expect "Forgejo < 16.0 compatibility mode"
	pass "PR #2 Actions tab detected Forgejo <16 legacy compatibility mode"
else
	wait_expect "No Actions runs"
	pass "PR #2 Actions tab queried Forgejo >=16 /actions/runs cleanly"
fi

# WIP toggle + ready + Merge PR #2
ctl key 1 >/dev/null
ctl key d >/dev/null
wait_expect "WIP: Add smoke file"
ctl key d >/dev/null
wait_expect "Mark WIP"
ctl key m >/dev/null
wait_selector "[data-id='layer.merge']"
ctl key Enter >/dev/null
wait_gone "[data-id='layer.merge']"
wait_expect "Merged"
pass "PR #2 WIP toggle and real Merge verified"

# Issues list -> Create Issue with label name->ID resolution ("bug, ci") -> Close Issue
ctl key Escape >/dev/null
wait_expect "alice/smoke-repo"
ctl key Tab >/dev/null
sleep 0.2
ctl key Tab >/dev/null
wait_expect "Initial smoke issue"

ctl key n >/dev/null
wait_selector "[data-id='layer.create_issue']"
ctl type '"Docker created issue"' >/dev/null
ctl key Tab >/dev/null
ctl type '"bug, ci"' >/dev/null
ctl key Tab >/dev/null
ctl type '"Created via real Forgejo REST API."' >/dev/null
ctl key Meta+Enter >/dev/null
wait_gone "[data-id='layer.create_issue']"
wait_expect "Docker created issue"
wait_expect "bug"
wait_expect "ci"
ctl key Shift+x >/dev/null
wait_selector "[data-id='layer.confirm']"
ctl key Enter >/dev/null
wait_expect "Closed"
pass "Issues list, Create Issue with real label ID resolution (bug, ci), and Close Issue verified"

# Final log check
if grep -E '(runtime error|syntax error|duplicate child key|plugin style sheet has errors|hook exceeded its budget)' \
	"$STENCIL_LOG_DIR/tern-daemon.log" "$STENCIL_LOG_DIR/tern.log" 2>/dev/null; then
	fail "unexpected plugin/CSS errors in Docker smoke logs"
fi
pass "zero Luau runtime, syntax, duplicate-key, budget, or CSS errors in Docker smoke logs"

echo ""
echo "DOCKER SMOKE SUMMARY (Forgejo $SERVER_VER): PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
