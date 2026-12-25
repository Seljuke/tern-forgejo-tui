#!/usr/bin/env bash
# Headless regression scenarios for tern-forgejo-tui (no window, no daemon).
# Runs each tests/scenarios/*.txt with `tern plugin test` against its own mock server.
# A scenario's "# mock: ..." line holds extra tests/mock_forgejo.py arguments, and its
# "# stats: ..." line a jq condition on the mock's /__stats once the scenario has run
# (twice, in light and dark: two plugin loads against one mock).

set -euo pipefail

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TERN_BIN=${TERN_BIN:-tern}
SHOT_DIR=${TERN_FORGEJO_HEADLESS_SHOTS:-}
SANDBOX=$(mktemp -d /tmp/tern-forgejo-headless.XXXXXX)
MOCK_PID=""
FAILED=0

stop_mock() {
	if [ -n "$MOCK_PID" ]; then
		kill "$MOCK_PID" 2>/dev/null || true
		wait "$MOCK_PID" 2>/dev/null || true
		MOCK_PID=""
	fi
}
trap 'stop_mock; rm -rf "$SANDBOX"' EXIT

while IFS= read -r var; do unset "$var"; done < <(compgen -e | grep -E '^(TERN_FORGEJO_|FORGEJO_TOKEN$)' || true)
mkdir -p "$SANDBOX/home" "$SANDBOX/demo-repo"
export HOME="$SANDBOX/home" XDG_CONFIG_HOME="$SANDBOX/home/.config"
export NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost"
git -C "$SANDBOX/demo-repo" init -q
git -C "$SANDBOX/demo-repo" remote add origin "https://forgejo.mock.local/alice/demo-repo.git"
cd "$SANDBOX/demo-repo"

if [ $# -eq 0 ]; then
	set -- "$REPO_ROOT"/tests/scenarios/*.txt
fi
for scenario in "$@"; do
	case "$scenario" in /*) ;; *) scenario="$REPO_ROOT/$scenario" ;; esac
	port_file="$SANDBOX/mock.port"
	rm -f "$port_file"
	read -ra mock_args <<<"$(sed -n 's/^# mock: //p' "$scenario")"
	python3 "$REPO_ROOT/tests/mock_forgejo.py" --token mock-token-v1 --port-file "$port_file" \
		${mock_args[@]+"${mock_args[@]}"} &
	MOCK_PID=$!
	for _ in $(seq 1 40); do
		[ -s "$port_file" ] && break
		sleep 0.1
	done
	[ -s "$port_file" ] || { echo "mock_forgejo.py did not start" >&2; exit 1; }
	TERN_FORGEJO_MOCK_HOST="forgejo.mock.local" \
		TERN_FORGEJO_MOCK_ORIGIN="http://127.0.0.1:$(tr -d '\r\n' <"$port_file")" \
		TERN_FORGEJO_MOCK_TOKEN="mock-token-v1" \
		"$TERN_BIN" plugin test "$REPO_ROOT" "$scenario" --out "${SHOT_DIR:-$SANDBOX/shots}" 2>&1 | tee "$SANDBOX/run.log" || FAILED=1
	if grep -qE 'plugin handler failed|hook exceeded its budget' "$SANDBOX/run.log"; then
		echo "error: $scenario: the plugin raised errors" >&2
		FAILED=1
	fi
	want=$(sed -n 's/^# stats: //p' "$scenario")
	if [ -n "$want" ]; then
		stats=$(curl -fsS "http://127.0.0.1:$(tr -d '\r\n' <"$port_file")/__stats")
		jq -e "$want" <<<"$stats" >/dev/null || { echo "error: $scenario: stats $stats, expected $want" >&2; FAILED=1; }
	fi
	stop_mock
done
exit $FAILED
