#!/bin/bash
# `minirun ci test --shards 2` through a real `minirun serve`: one build tested on two simulators, and
# what happens when one of them hangs, or the run is cancelled: it fails, and both are let go.
#   scripts/e2e-shards.sh UDID    a booted simulator nobody else uses. Run after `swift build`.
# A second one is started if there's none of the same model and iOS version that's free, and put back after. The serve is its
# own, as in e2e-launch.sh, and doesn't know of the real one's reservations.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${MINIRUN_BIN:-$ROOT/.build/debug/minirun}"
UDID="${1:?usage: $0 UDID}"
TMP=$(cd "$(mktemp -d /tmp/mrs.XXXXXX)" && pwd -P)
BEFORE=$(xcrun simctl list devices)
cleanup() {
  kill "${SERVE_PID:-}" 2>/dev/null || true; wait "${SERVE_PID:-}" 2>/dev/null || true
  # The second simulator goes back to how it was: deleted if it was made for this, shut down if it was off.
  if [[ -n "${SECOND:-}" ]] && ! grep -F "$SECOND" <<< "$BEFORE" | grep -q "(Booted)"; then
    xcrun simctl shutdown "$SECOND" || true
    grep -qF "$SECOND" <<< "$BEFORE" || xcrun simctl delete "$SECOND" || true
  fi
  rm -rf "$TMP" 2>/dev/null || true
}
trap cleanup EXIT
fail() { echo "FAILED: $1" >&2; echo "--- minirun serve log" >&2; tail -n 20 "$TMP/serve.log" >&2; exit 1; }
has() { [[ "$1" == *"$2"* ]] || { tail -n 60 <<< "$1" >&2; fail "expected: $2"; }; }

export MINIRUN_CONFIG="$TMP/config.json"
cat > "$MINIRUN_CONFIG" <<JSON
{"relayURL": "ws://127.0.0.1:9/agent", "agentToken": "none", "workspaceRoot": "$TMP/workspaces", "gitURLTemplate": "file://$TMP/origin/{repo}",
 "maxBootedSimulators": ${MINIRUN_E2E_MAX_BOOTED:-4}, "idleShutdownMinutes": 0, "keepTestDaemon": false, "minFreeDiskGB": 0, "workspaceCleanupDays": 0, "preventSleep": false}
JSON
APP="$TMP/origin/you/app"
mkdir -p "$TMP/origin/you"
cp -R "$ROOT/Tests/Fixtures/HelloApp" "$APP"
rm -rf "$APP/.minirun" "$APP/HelloApp.xcodeproj"
git -C "$APP" init -q -b main
git -C "$APP" config uploadpack.allowFilter true && git -C "$APP" config uploadpack.allowAnySHA1InWant true
git -C "$APP" add . && git -C "$APP" -c user.name=t -c user.email=t@t commit -qm one
COMMIT=$(git -C "$APP" rev-parse HEAD)

"$BIN" serve > "$TMP/serve.log" 2>&1 &
SERVE_PID=$!
for _ in $(seq 1 60); do [[ -S "$TMP/control.sock" ]] && break; sleep 0.5; done
[[ -S "$TMP/control.sock" ]] || fail "minirun serve didn't start"

# The second simulator's UDID from a result's "  2. name (iOS 27.2, UDID): 5 tests in 37s".
second_of() { sed -nE 's/^  2\. .*, ([0-9A-F-]{36})\): .*/\1/p' <<< "$1" | tail -1; }
# exec: always run in a subshell, so that a signal to it reaches minirun.
sharded() {
  exec "$BIN" ci test --repo you/app --ref ci/main --commit "$COMMIT" --platform ios --device "$UDID" --scheme HelloUnitTests --also-scheme HelloApp \
    --skip-testing HelloAppUITests/FailsOnPurpose --shards 2 "$@"
}
let_go() {
  for _ in $(seq 1 20); do
    if ! grep -q '"label"' "$TMP/simulators.json" && ! pgrep -f "xcodebuild.*$TMP" > /dev/null; then return 0; fi
    sleep 1
  done
  grep '"label"' "$TMP/simulators.json" >&2 || true
  fail "$1: a simulator is still reserved, or its xcodebuild still runs"
}
# Waits until both shards test, and gives the log of the run.
both_testing() {
  for _ in $(seq 1 240); do
    [[ $(pgrep -f "xcodebuild test-without-building.*$TMP.*resultBundlePath" | wc -l) -ge 2 ]] && return 0
    sleep 0.5
  done
  tail -n 40 "$1" >&2
  fail "two shards never started"
}

echo "--- two shards"
out=$(sharded 2>&1) || { tail -n 80 <<< "$out"; fail "the run should have passed"; }
SECOND=$(second_of "$out")
[[ -n "$SECOND" ]] || fail "the result doesn't name the second simulator"
has "$out" "passed on 2 simulators"
has "$out" "All 10 tests Xcode lists for this build ran."
let_go "after a run that passed"

echo "--- one hangs"
sharded --stall 60 > "$TMP/hang.log" 2>&1 &
CI_PID=$!
both_testing "$TMP/hang.log"
kill -STOP $(pgrep -f "xcodebuild test-without-building.*$UDID.*resultBundlePath")
status=0; wait $CI_PID || status=$?
[[ $status -eq 1 ]] || { tail -n 60 "$TMP/hang.log"; fail "a run with a hung shard should exit 1, not $status"; }
out=$(cat "$TMP/hang.log")
has "$out" "FAILED on 2 simulators"
has "$out" "printed nothing for 1 min, so it was treated as hung"
has "$out" "tests didn't run: "
tail -n 25 "$TMP/hang.log" | cut -c1-200
let_go "after a shard hung"

echo "--- cancelled"
sharded > "$TMP/cancelled.log" 2>&1 &
CI_PID=$!
both_testing "$TMP/cancelled.log"
kill -TERM $CI_PID
status=0; wait $CI_PID || status=$?
[[ $status -eq 1 ]] || fail "a cancelled run should exit 1, not $status"
has "$(cat "$TMP/cancelled.log")" "tests you/app@ci/main cancelled"
let_go "after it was cancelled"
echo "OK"
