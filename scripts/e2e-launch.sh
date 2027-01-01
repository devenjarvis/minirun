#!/bin/bash
# `minirun ci launch --update-from … --hook …` through a real `minirun serve`: an app's data survives
# an update, and the hook can change it and check it at each stage.
#   scripts/e2e-launch.sh UDID    a booted simulator nobody else uses. Run after `swift build`.
# The serve is its own, with its settings, checkouts and reservations in a temporary folder and no
# relay, so it can run next to the Mac's real one.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${MINIRUN_BIN:-$ROOT/.build/debug/minirun}"
UDID="${1:?usage: $0 UDID}"
# Short: a socket's path may have 104 characters. pwd -P: git records the real path.
TMP=$(cd "$(mktemp -d /tmp/mrl.XXXXXX)" && pwd -P)
cleanup() { kill "${SERVE_PID:-}" 2>/dev/null || true; wait "${SERVE_PID:-}" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT
fail() { echo "FAILED: $1" >&2; echo "--- minirun serve log" >&2; tail -n 20 "$TMP/serve.log" >&2; exit 1; }
has() { [[ "$1" == *"$2"* ]] || { echo "$1" >&2; fail "expected: $2"; }; }

export MINIRUN_CONFIG="$TMP/config.json"
# Nothing of this serve may touch other simulators or checkouts.
cat > "$MINIRUN_CONFIG" <<JSON
{"relayURL": "ws://127.0.0.1:9/agent", "agentToken": "none", "workspaceRoot": "$TMP/workspaces", "gitURLTemplate": "file://$TMP/origin/{repo}",
 "idleShutdownMinutes": 0, "keepTestDaemon": false, "minFreeDiskGB": 0, "workspaceCleanupDays": 0, "preventSleep": false}
JSON

APP="$TMP/origin/you/app"
mkdir -p "$TMP/origin/you"
cp -R "$ROOT/Tests/Fixtures/HelloApp" "$APP"
rm -rf "$APP/.minirun" "$APP/HelloApp.xcodeproj"
commit() { git -C "$APP" add . && git -C "$APP" -c user.name=t -c user.email=t@t commit -qm "$1"; }
git -C "$APP" init -q -b main
git -C "$APP" config uploadpack.allowFilter true && git -C "$APP" config uploadpack.allowAnySHA1InWant true
commit old
sed -i '' 's/Tap me/Press me/' "$APP/HelloApp/HelloApp.swift"
commit new
old=$(git -C "$APP" rev-parse HEAD~1) new=$(git -C "$APP" rev-parse HEAD)

cat > "$TMP/hook.sh" <<'SH'
#!/bin/sh -e
echo "$MINIRUN_STAGE" >> "$HOOK_LOG"
[ -d "$MINIRUN_APP" ] && [ -n "$MINIRUN_UDID" ] && [ "$MINIRUN_BUNDLE_ID" = dev.minirun.HelloApp ]
note="$MINIRUN_DATA/Documents/note.txt"
case "$MINIRUN_STAGE" in
  old-installed) [ ! -e "$note" ]; echo kept > "$note" ;;
  *) grep -q kept "$note"; echo "the note is there" ;;
esac
[ "$MINIRUN_STAGE" != "${FAIL_AT:-}" ]
SH
chmod +x "$TMP/hook.sh"

"$BIN" serve > "$TMP/serve.log" 2>&1 &
SERVE_PID=$!
for _ in $(seq 1 60); do [[ -S "$TMP/control.sock" ]] && break; sleep 0.5; done
[[ -S "$TMP/control.sock" ]] || fail "minirun serve didn't start"

launch() {
  "$BIN" ci launch --repo you/app --ref ci/main --commit "$new" --update-from "$old" --device "$UDID" --settle 1 \
    --expect-old "Tap me" --expect-old "Opens: 1" --expect "Press me" --expect "Opens: 2" --hook "$TMP/hook.sh" 2>&1
}
export HOOK_LOG="$TMP/stages"
echo "--- an update keeps the data"
out=$(launch) || { echo "$out"; fail "the update should have passed"; }
echo "$out" | grep -v -E '^ +|^(builtin|CompileSwift|Swift)' | tail -n 25
has "$out" "The new build, installed over it: opened"
has "$out" "the note is there"
[[ "$(tr '\n' ' ' < "$HOOK_LOG")" == "old-installed old-opened new-installed new-opened " ]] || fail "stages: $(tr '\n' ' ' < "$HOOK_LOG")"

echo "--- a hook that fails"
: > "$HOOK_LOG"
status=0; out=$(FAIL_AT=new-installed launch) || status=$?
[[ $status -eq 1 ]] || { echo "$out"; fail "a failing hook should fail the run, not exit $status"; }
has "$out" "The hook failed (new-installed): exit status 1."
echo "$out" | tail -n 3

echo "--- not an update"
status=0; out=$("$BIN" ci launch --repo you/app --ref ci/main --commit "$new" --update-from "$new" --device "$UDID" --settle 1 2>&1) || status=$?
[[ $status -eq 1 ]] || fail "the same commit twice should fail, not exit $status"
has "$out" "there's no update to try"

echo "--- cancelled during a hook"
# Its child has to stop too: the simulator is somebody else's after this.
"$BIN" ci launch --repo you/app --ref ci/main --commit "$new" --device "$UDID" --settle 1 \
  --hook "touch $TMP/hooked; (sleep 12; touch $TMP/too-late) & wait" > "$TMP/cancelled.log" 2>&1 &
CI_PID=$!
for _ in $(seq 1 120); do [[ -e "$TMP/hooked" ]] && break; sleep 0.5; done
[[ -e "$TMP/hooked" ]] || { cat "$TMP/cancelled.log"; fail "the hook never ran"; }
kill -TERM $CI_PID
status=0; wait $CI_PID || status=$?
[[ $status -eq 1 ]] || { cat "$TMP/cancelled.log"; fail "a cancelled run should exit 1, not $status"; }
has "$(cat "$TMP/cancelled.log")" "launch check you/app@ci/main cancelled"
sleep 12
[[ ! -e "$TMP/too-late" ]] || fail "the hook's child went on after the run was cancelled"
echo "OK"
