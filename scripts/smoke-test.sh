#!/bin/bash
# End-to-end check on a real Mac: boots a simulator, builds the fixture app, launches it, and drives
# it through the same tools Claude uses, then does the same with a macOS app. Run after `swift build`.
#   scripts/smoke-test.sh [all | simulator | mac]   `mac` needs no simulator. CI runs the halves in parallel.
set -euo pipefail
PART="${1:-all}"
case "$PART" in all | simulator | mac) ;; *) echo "usage: $0 [all | simulator | mac]" >&2; exit 2 ;; esac
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${MINIRUN_BIN:-$ROOT/.build/debug/minirun}"
export MINIRUN_CONFIG="${MINIRUN_CONFIG:-$(mktemp -d)/config.json}"
# Each call is logged with the Mac's load average and free memory, to show what slow steps wait on.
run() { echo "+ minirun call $* [load $(sysctl -n vm.loadavg | tr -d '{}'), $(memory_pressure 2>/dev/null | sed -n 's/.*free percentage: //p') free]" >&2; "$BIN" call "$@"; }
expect() {
  local output; output=$(cat)
  grep -q -- "$1" <<< "$output" || { echo "FAILED: expected output to contain: $1" >&2; echo "--- output was:" >&2; echo "$output" >&2; exit 1; }
}

"$BIN" doctor
"$BIN" tools > /dev/null

# Deletes the smoke simulators: this one and the second session's copy. Keeps the template.
cleanup() {
  # The macOS fixture app, wherever the Mac section stopped.
  if [[ -n "${MAC_ID:-}" ]]; then "$BIN" call terminate_app "{\"device\":\"$MAC_ID\"}" >/dev/null 2>&1 || true; fi
  # A last resort on GitHub's throwaway runners only: on a shared Mac another session may be
  # running its own HelloMacApp, so there terminate_app (by the recorded pid) is all we do.
  if [[ "${RUNNER_ENVIRONMENT:-}" == "github-hosted" ]]; then pkill -x HelloMacApp 2>/dev/null || true; fi
  [[ "$PART" != mac ]] || return 0
  local sims; sims=$(xcrun simctl list devices --json | python3 -c 'import json,sys; print(" ".join(d["udid"] for ds in json.load(sys.stdin)["devices"].values() for d in ds if d["name"].startswith("minirun-smoke (minirun ") and not d["name"].endswith(" template)")))')
  for sim in ${UDID:-} $sims; do xcrun simctl shutdown "$sim" >/dev/null 2>&1 || true; xcrun simctl delete "$sim" >/dev/null 2>&1 || true; done
}
trap cleanup EXIT

if [[ "$PART" != mac ]]; then
# Checkouts: two refs of one repo are worktrees of one mirror, each with its own commit, and a
# deleted checkout comes back. A local origin and workspace root, so nothing touches the network.
# pwd -P: /var is a link to /private/var on macOS, and git records the real path.
SYNC=$(cd "$(mktemp -d)" && pwd -P)
git init -q -b main "$SYNC/origin/you/app"
(cd "$SYNC/origin/you/app" && git config uploadpack.allowFilter true &&
  echo one > a.txt && git add . && git -c user.name=t -c user.email=t@t commit -qm one &&
  git checkout -qb feature && echo two > b.txt && git add . && git -c user.name=t -c user.email=t@t commit -qm two &&
  git checkout -q main)
printf '{"workspaceRoot":"%s/root","gitURLTemplate":"file://%s/origin/{repo}"}' "$SYNC" "$SYNC" > "$SYNC/config.json"
sync_call() { MINIRUN_CONFIG="$SYNC/config.json" run sync_repo "{\"repo\":\"you/app\",\"ref\":\"$1\"}"; }
sync_call main | expect "“one”"
sync_call feature | expect "“two”"
sync_call main | expect "“one”"
for ref in main feature; do
  grep -q "gitdir: $SYNC/root/.git-mirrors/you/app.git/worktrees/" "$SYNC/root/you/app@$ref/.git" ||
    { echo "FAILED: you/app@$ref isn't a worktree of the mirror" >&2; exit 1; }
done
[[ -f "$SYNC/root/you/app@feature/b.txt" && ! -e "$SYNC/root/you/app@main/b.txt" ]] || { echo "FAILED: the refs share files" >&2; exit 1; }
rm -rf "$SYNC/root/you/app@feature"
sync_call feature | expect "“two”"
rm -rf "$SYNC"

# A fresh simulator so the test doesn't depend on runner state. It's cloned from a template that has
# already booted once (made here the first time; CI caches it), which skips the slow first boot.
TEMPLATE=$("$ROOT/scripts/sim-template.sh" ensure)
UDID=$(xcrun simctl clone "$TEMPLATE" "minirun-smoke")
echo "Cloned $UDID from the template $TEMPLATE"

run boot_simulator "{\"device\":\"$UDID\"}" | expect "Booted"
run screenshot "{\"device\":\"$UDID\"}" | expect "image saved"

# No `xcodegen generate` here: build_and_run generates HelloApp.xcodeproj from project.yml itself.
rm -rf "$ROOT/Tests/Fixtures/HelloApp/HelloApp.xcodeproj"
run build_and_run "{\"device\":\"$UDID\",\"path\":\"$ROOT/Tests/Fixtures/HelloApp\",\"scheme\":\"HelloApp\",\"wait_seconds\":600}" | tee /tmp/minirun-build.txt | expect "Installed and launched"

sleep 2
run describe_ui "{\"device\":\"$UDID\"}" | tee /tmp/minirun-ui.txt | expect "tapButton"
run tap "{\"device\":\"$UDID\",\"id\":\"tapButton\"}" | expect "Tapped"
sleep 1
run describe_ui "{\"device\":\"$UDID\"}" | expect "Taps: 1"

run tap "{\"device\":\"$UDID\",\"id\":\"nameField\"}" > /dev/null
sleep 1
run type_text "{\"device\":\"$UDID\",\"text\":\"Claude\"}" | expect "Typed"
sleep 1
run describe_ui "{\"device\":\"$UDID\"}" | expect "Hello, Claude!"
# Keep a screenshot of the result for the CI logs.
shot=$(run screenshot "{\"device\":\"$UDID\"}" | sed -n 's/.*image saved to \(.*\)]/\1/p')
mkdir -p "$ROOT/ci-logs/screens" && cp "$shot" "$ROOT/ci-logs/screens/hello-app.jpg" || true

# The same flow in one call, on a fresh launch (the steps above left a count and a name).
run launch_app "{\"device\":\"$UDID\",\"bundle_id\":\"dev.minirun.HelloApp\"}" | expect "Launched"
run run_steps "{\"device\":\"$UDID\",\"steps\":[
  {\"action\":\"expect\",\"target\":\"countLabel\",\"text\":\"Taps: 0\"},
  {\"action\":\"tap\",\"target\":\"tapButton\"},
  {\"action\":\"expect\",\"target\":\"Taps: 1\"},
  {\"action\":\"type\",\"target\":\"nameField\",\"text\":\"Claude\"},
  {\"action\":\"expect\",\"target\":\"greeting\",\"text\":\"Hello, Claude!\"},
  {\"action\":\"expect_gone\",\"target\":\"Hello!\"}]}" | tee /tmp/minirun-steps.txt | expect "All 6 steps are done"
expect '"Taps: 0" → "Taps: 1"' < /tmp/minirun-steps.txt
expect "image saved" < /tmp/minirun-steps.txt
# One that can't work stops there, says what there is instead, and leaves the rest alone.
if out=$(run run_steps "{\"device\":\"$UDID\",\"steps\":[
  {\"action\":\"tap\",\"target\":\"Tap me\"},
  {\"action\":\"tap\",\"target\":\"tapButon\",\"timeout_seconds\":1},
  {\"action\":\"tap\",\"target\":\"tapButton\"}]}"); then echo "FAILED: run_steps should stop at a target that isn't there" >&2; exit 1; fi
echo "$out" | expect "Stopped at step 2 of 3"
echo "$out" | expect "Closest: .*id=tapButton"
echo "$out" | expect "Not run: 3"
echo "$out" | expect "Taps: 2"

run swipe "{\"device\":\"$UDID\",\"direction\":\"up\"}" | expect "Swiped"
run press_button "{\"device\":\"$UDID\",\"button\":\"home\"}" | expect "Pressed"
run app_logs "{\"device\":\"$UDID\",\"bundle_id\":\"dev.minirun.HelloApp\",\"seconds\":120}" > /dev/null
run terminate_app "{\"device\":\"$UDID\",\"bundle_id\":\"dev.minirun.HelloApp\"}" | expect "Terminated"

# What `minirun ci launch` runs: an app that opens, one that crashes at once, one that crashes
# after its first screen, and one that never shows what it should.
launch() { run check_launch "{\"device\":\"$UDID\",\"path\":\"$ROOT/Tests/Fixtures/HelloApp\",\"scheme\":\"HelloApp\",\"wait_seconds\":50,$1}"; }
fails() { local output; if output=$("$@"); then echo "FAILED: should have failed: $*" >&2; echo "$output" >&2; exit 1; fi; echo "$output"; }
launch '"expect":["tapButton","Taps: 0"],"settle_seconds":2' | expect "Opened in .* showing \"tapButton\", \"Taps: 0\""
out=$(fails launch '"launch_arguments":["--crash"],"expect":["tapButton"]')
echo "$out" | expect "quit or crashed"
echo "$out" | expect "crashed on purpose"
out=$(fails launch '"launch_arguments":["--crash-later"],"expect":["tapButton"],"settle_seconds":20')
echo "$out" | expect "The app opened, then quit or crashed"
echo "$out" | expect "crashed on purpose, later"
out=$(fails launch '"expect":["HelloApp","noSuchThing"],"expect_timeout_seconds":4')
echo "$out" | expect "hadn't shown .*\"noSuchThing\""
echo "$out" | expect "Screenshot: /"
fails launch '"runtime":"9"' | expect "not iOS 9"

# run_tests, and the picture of a UI test that fails: of the app, with the two taps it got.
ui_test() { run run_tests "{\"device\":\"$UDID\",\"path\":\"$ROOT/Tests/Fixtures/HelloApp\",\"scheme\":\"HelloApp\",\"only_testing\":[\"HelloAppUITests/$1\"],\"extra_args\":[${2:-}],\"wait_seconds\":600}"; }
ui_test TapTests '"-test-iterations","2"' | tee /tmp/minirun-ui-test.txt | expect "HelloApp: passed on"
expect "TapTests/testATapCounts(): passed 2 of 2, .* each on average" < /tmp/minirun-ui-test.txt
out=$(fails ui_test FailsOnPurpose)
echo "$out" | expect "✗ FailsOnPurpose/testFails(): .*failed on purpose"
echo "$out" | expect "^Screenshot: /.*-test-.*-1\.jpg"
echo "$out" | expect "image saved"
cp "$(sed -n 's/^Screenshot: //p' <<< "$out" | head -1)" "$ROOT/ci-logs/screens/failed-ui-test.jpg" || true

# Two schemes on two simulators, built once. The first run asks Xcode for the tests to split them by, and
# the second goes by the first's times and asks afterwards. Neither may lose one.
sharded() { run run_tests "{\"device\":\"$UDID\",\"path\":\"$ROOT/Tests/Fixtures/HelloApp\",\"scheme\":\"HelloApp\",\"also_schemes\":[\"HelloUnitTests\"],\"shards\":2,$1,\"wait_seconds\":600}"; }
for _ in first second; do
  sharded '"skip_testing":["HelloAppUITests/FailsOnPurpose"]' | tee /tmp/minirun-shards.txt | expect "Schemes HelloApp and HelloUnitTests: passed on 2 simulators"
  expect "All 10 tests Xcode lists for this build ran\." < /tmp/minirun-shards.txt
  expect "9 passed, 0 failed, 1 skipped (10 total)" < /tmp/minirun-shards.txt
  ! grep "more than one simulator" /tmp/minirun-shards.txt || { echo "FAILED: a test ran twice" >&2; exit 1; }
done
[[ -s "$ROOT/Tests/Fixtures/HelloApp/.minirun/test-times.json" ]] || { echo "FAILED: the tests' times weren't kept" >&2; exit 1; }
out=$(fails sharded '"only_testing":["HelloAppUITests","HelloAppTests/NamedSuite"]')
echo "$out" | expect "✗ FailsOnPurpose/testFails(): .*failed on purpose"
echo "$out" | expect "^Screenshot: /.*-test-.*-1\.jpg"
fails sharded '"only_testing":["HelloAppTests/NamedSuite","HelloAppTests/NoSuchSuite"]' | expect "No test matches only_testing HelloAppTests/NoSuchSuite"
# The second simulator was made for this. The steps below make their own, and count what's running.
SECOND=$(sed -nE 's/^  2\. minirun-smoke \(minirun 2\) \(.*, ([0-9A-F-]{36})\): .*/\1/p' /tmp/minirun-shards.txt)
[[ -n "$SECOND" ]] || { echo "FAILED: the result doesn't name the second simulator" >&2; exit 1; }
xcrun simctl shutdown "$SECOND" || true
xcrun simctl delete "$SECOND"

# UI tests leave iOS 26 with accessibility off, unless run_tests turns it on again.
launch '"expect":["tapButton"],"settle_seconds":1' | expect "Opened in"

# Updating over an older build keeps the app's data: the fixture counts how often it has opened.
UP=$(cd "$(mktemp -d)" && pwd -P)
mkdir -p "$UP/origin/you"
cp -R "$ROOT/Tests/Fixtures/HelloApp" "$UP/origin/you/app"
(cd "$UP/origin/you/app" && rm -rf .minirun HelloApp.xcodeproj && git init -q -b main . && git config uploadpack.allowFilter true &&
  git config uploadpack.allowAnySHA1InWant true && git add . && git -c user.name=t -c user.email=t@t commit -qm old &&
  sed -i '' 's/Tap me/Press me/' HelloApp/HelloApp.swift && git -c user.name=t -c user.email=t@t commit -qam new)
printf '{"workspaceRoot":"%s/root","gitURLTemplate":"file://%s/origin/{repo}"}' "$UP" "$UP" > "$UP/config.json"
old=$(git -C "$UP/origin/you/app" rev-parse HEAD~1) new=$(git -C "$UP/origin/you/app" rev-parse HEAD)
update() { MINIRUN_CONFIG="$UP/config.json" run check_launch "{\"device\":\"$UDID\",\"repo\":\"you/app\",\"ref\":\"ci/main\",\"commit\":\"$new\",\"update_from\":\"$old\",\"settle_seconds\":1,\"wait_seconds\":50,$1}"; }
out=$(update '"expect_old":["Tap me","Opens: 1"],"expect":["Press me","Opens: 2"]')
echo "$out" | expect "The older build (${old:0:10}): opened"
echo "$out" | expect "The new build, installed over it: opened"
fails update '"expect_old":["Press me"],"expect":["Press me"],"expect_timeout_seconds":3' | expect "The older build (${old:0:10}): FAILED"
rm -rf "$UP"

# A second session on the same Mac: it gets its own simulator, nothing guesses between the two,
# and builds find the simulator reserved for their workspace.
run boot_simulator '{"device":"minirun-smoke","label":"smoke/second"}' | tee /tmp/minirun-boot2.txt | expect "Created minirun-smoke (minirun 2) from the template"
UDID2=$(sed -n 's/^Simulator: .*, UDID \([0-9A-Fa-f-]*\)\..*/\1/p' /tmp/minirun-boot2.txt | head -1)
[[ -n "$UDID2" && "$UDID2" != "$UDID" ]] || { echo "FAILED: no second simulator UDID" >&2; exit 1; }
run boot_simulator '{"label":"smoke/second"}' | expect "$UDID2"
if out=$("$BIN" call tap '{"x":10,"y":10}'); then echo "FAILED: tap without device should refuse to guess" >&2; exit 1; fi
echo "$out" | expect "simulators are booted"
run list_simulators '{"include_shutdown":false}' | expect "smoke/second"
run build_and_run "{\"path\":\"$ROOT/Tests/Fixtures/HelloApp\",\"scheme\":\"HelloApp\",\"wait_seconds\":600}" | expect "UDID $UDID"
run shutdown_simulator "{\"device\":\"$UDID2\"}" | expect "Shut down"
fi

if [[ "$PART" != simulator ]]; then
# macOS apps: build HelloMacApp, run it on this Mac, read its output, drive it and quit it. Reading
# its UI and sending input need Accessibility, and screenshots need Screen Recording, granted to
# the process running minirun; host_info says whether they are, and steps without them are skipped.
echo "--- macOS app"
MAC_FIXTURE="$ROOT/Tests/Fixtures/HelloMacApp"
rm -rf "$MAC_FIXTURE/HelloMacApp.xcodeproj"
run build_and_run "{\"path\":\"$MAC_FIXTURE\",\"scheme\":\"HelloMacApp\",\"platform\":\"macos\",\"isolated_home\":true,\"wait_seconds\":600}" | tee /tmp/minirun-mac-build.txt | expect "Launched HelloMacApp"
MAC_ID=$(sed -n 's/^Mac app: .*, id \(mac-[0-9a-f]*\)\..*/\1/p' /tmp/minirun-mac-build.txt | head -1)
[[ -n "$MAC_ID" ]] || { echo "FAILED: no Mac app id in the build_and_run result" >&2; exit 1; }
[[ -d "$MAC_FIXTURE/.minirun/home" ]] || { echo "FAILED: isolated_home didn't make $MAC_FIXTURE/.minirun/home" >&2; exit 1; }
run list_mac_apps | expect "$MAC_ID"
run list_windows "{\"device\":\"$MAC_ID\"}" || true
mac_logs() { run app_logs "{\"device\":\"$MAC_ID\",\"seconds\":60,\"contains\":\"HelloMacApp:\"}"; }
mac_logs | expect "HelloMacApp: launched"
# minirun launches apps responsible for themselves, so the app doesn't get minirun's Screen
# Recording grant (CI grants it to minirun, and GitHub's runners to /bin/bash).
mac_logs | expect "HelloMacApp: screen-capture-access=false"
if out=$("$BIN" call press_button "{\"device\":\"$MAC_ID\",\"button\":\"home\"}"); then echo "FAILED: press_button should refuse a Mac app" >&2; exit 1; fi
echo "$out" | expect "press_key"

HOST=$(run host_info)
grep -E "(Screen Recording|Accessibility|Display) \(for macOS apps\)" <<< "$HOST" || true
# CI grants them first (scripts/ci-grant-tcc.sh) and sets this, so a lost grant fails rather than skips.
if [[ -n "${MINIRUN_SMOKE_REQUIRE_MAC_GRANTS:-}" ]]; then
  for check in "Accessibility" "Screen Recording" "Display"; do
    grep -q "✓ $check (for macOS apps)" <<< "$HOST" || { echo "FAILED: $check isn't available to minirun, but MINIRUN_SMOKE_REQUIRE_MAC_GRANTS is set" >&2; exit 1; }
  done
fi
if grep -q "✓ Accessibility (for macOS apps)" <<< "$HOST"; then
  run describe_ui "{\"device\":\"$MAC_ID\"}" | tee /tmp/minirun-mac-ui.txt | expect "incrementButton"
  run tap "{\"device\":\"$MAC_ID\",\"id\":\"incrementButton\"}" | expect "Pressed"
  sleep 1
  mac_logs | expect "HelloMacApp: count=1"
  # The button's center in window points.
  at=$(run describe_ui "{\"device\":\"$MAC_ID\",\"format\":\"json\"}" | python3 -c '
import json, sys
def find(nodes):
    for n in nodes:
        if n.get("AXIdentifier") == "incrementButton": return n
        found = find(n.get("children", []))
        if found: return found
f = find(json.load(sys.stdin))["frame"]
print(json.dumps({"x": f["x"] + f["width"] / 2, "y": f["y"] + f["height"] / 2})[1:-1])')
  # A tap at the button's window point presses it through Accessibility (SwiftUI controls ignore
  # clicks posted to the app); with input hid it's a real click.
  run tap "{\"device\":\"$MAC_ID\",$at}" | expect "through Accessibility"
  sleep 1
  mac_logs | expect "HelloMacApp: count=2"
  run tap "{\"device\":\"$MAC_ID\",$at,\"input\":\"hid\"}" | expect "moved the real cursor"
  sleep 1
  mac_logs | expect "HelloMacApp: count=3"
  run press_menu_item "{\"device\":\"$MAC_ID\",\"path\":[\"Counter\",\"Reset Counter\"]}" | expect "Picked Counter > Reset Counter"
  sleep 1
  mac_logs | expect "HelloMacApp: reset count=0"
  # The menu bar icon (a MenuBarExtra): open it, read and see its menu, pick from it, close it.
  # What the icon looks like to Accessibility and the window server, for the log either way.
  run describe_ui "{\"device\":\"$MAC_ID\",\"include_status_items\":true}" | tee /tmp/minirun-mac-status-before.txt | grep -A8 "Menu bar icons" >&2 || true
  run press_menu_item "{\"device\":\"$MAC_ID\",\"menu_bar\":\"status\",\"path\":[\"Hello Extra\"]}" | expect "Pressed the"
  sleep 1
  run describe_ui "{\"device\":\"$MAC_ID\",\"include_status_items\":true}" | tee /tmp/minirun-mac-status-ui.txt | expect "Add One"
  if grep -q "✓ Screen Recording (for macOS apps)" <<< "$HOST" && grep -q "✓ Display (for macOS apps)" <<< "$HOST"; then
    run screenshot "{\"device\":\"$MAC_ID\",\"menus\":true}" | tee /tmp/minirun-mac-menu-shot.txt | expect "open menus"
    shot=$(sed -n 's/.*image saved to \(.*\)]/\1/p' /tmp/minirun-mac-menu-shot.txt)
    mkdir -p "$ROOT/ci-logs/screens" && cp "$shot" "$ROOT/ci-logs/screens/hello-mac-app-menu.jpg" || true
  fi
  run press_menu_item "{\"device\":\"$MAC_ID\",\"menu_bar\":\"status\",\"path\":[\"Hello Extra\",\"Pinned\"]}" | expect "Picked"
  sleep 1
  mac_logs | expect "HelloMacApp: pinned=true"
  # With its menu closed again.
  run press_menu_item "{\"device\":\"$MAC_ID\",\"menu_bar\":\"status\",\"path\":\"Hello Extra > Add One\"}" | expect "Picked"
  sleep 1
  mac_logs | expect "HelloMacApp: menu-bar-add count=1"
  run press_menu_item "{\"device\":\"$MAC_ID\",\"menu_bar\":\"status\"}" | expect "Pressed the"
  sleep 1
  run describe_ui "{\"device\":\"$MAC_ID\",\"include_status_items\":true}" | expect "\"Pinned\".* checked"
  run press_menu_item "{\"device\":\"$MAC_ID\",\"close_menus\":true}" | expect "Closed"
  run press_menu_item "{\"device\":\"$MAC_ID\",\"path\":[\"Counter\",\"Reset Counter\"]}" | expect "Picked"
  sleep 1
  run tap "{\"device\":\"$MAC_ID\",\"id\":\"nameField\"}" > /dev/null
  sleep 1
  run type_text "{\"device\":\"$MAC_ID\",\"text\":\"Claude\"}" | expect "Typed"
  sleep 1
  if ! mac_logs | grep -q "HelloMacApp: name=Claude"; then
    # Some setups drop keyboard events posted to a process; the HID path is the fallback.
    echo "NOTE: typing posted to the app's pid didn't reach the field; trying input: hid" >&2
    run tap "{\"device\":\"$MAC_ID\",\"id\":\"nameField\"}" > /dev/null
    run type_text "{\"device\":\"$MAC_ID\",\"text\":\"Claude\",\"input\":\"hid\"}" | expect "moved the real cursor"
    sleep 1
    mac_logs | expect "HelloMacApp: name=Claude"
  fi
  run describe_ui "{\"device\":\"$MAC_ID\"}" | expect "Hello, Claude"
  # A flow in one call, from a count of 0. No typing: see the note above.
  run press_menu_item "{\"device\":\"$MAC_ID\",\"path\":[\"Counter\",\"Reset Counter\"]}" | expect "Picked"
  run run_steps "{\"device\":\"$MAC_ID\",\"steps\":[
    {\"action\":\"expect\",\"target\":\"countLabel\",\"text\":\"Count: 0\"},
    {\"action\":\"tap\",\"target\":\"incrementButton\"},
    {\"action\":\"expect\",\"target\":\"Count: 1\"},
    {\"action\":\"tap\",\"target\":\"Increment\"},
    {\"action\":\"expect\",\"target\":\"countLabel\",\"text\":\"Count: 2\"},
    {\"action\":\"expect_gone\",\"text\":\"Count: 0\"}]}" | tee /tmp/minirun-mac-steps.txt | expect "All 6 steps are done"
  expect '"Count: 0" → "Count: 1"' < /tmp/minirun-mac-steps.txt
  if out=$(run run_steps "{\"device\":\"$MAC_ID\",\"steps\":[
    {\"action\":\"tap\",\"target\":\"incrementButton\"},
    {\"action\":\"expect\",\"target\":\"countLabel\",\"text\":\"Count: 9\",\"timeout_seconds\":1},
    {\"action\":\"tap\",\"target\":\"incrementButton\"}]}"); then echo "FAILED: run_steps should stop at an expect that isn't met" >&2; exit 1; fi
  echo "$out" | expect "Stopped at step 2 of 3"
  echo "$out" | expect "It's StaticText \"Count: 3\""
  echo "$out" | expect "Not run: 3"
  run press_key "{\"device\":\"$MAC_ID\",\"key\":\"r\",\"modifiers\":[\"command\"]}" | expect "Pressed command+r"
  run scroll "{\"device\":\"$MAC_ID\",\"direction\":\"down\"}" | expect "Scrolled"
  run swipe "{\"device\":\"$MAC_ID\",\"direction\":\"left\"}" | expect "Dragged"
else
  echo "Skipping describe_ui, tap, menus and typing on HelloMacApp: no Accessibility grant on this runner."
fi
if grep -q "✓ Screen Recording (for macOS apps)" <<< "$HOST" && grep -q "✓ Display (for macOS apps)" <<< "$HOST"; then
  run screenshot "{\"device\":\"$MAC_ID\"}" | tee /tmp/minirun-mac-shot.txt | expect "title bar included"
  shot=$(sed -n 's/.*image saved to \(.*\)]/\1/p' /tmp/minirun-mac-shot.txt)
  mkdir -p "$ROOT/ci-logs/screens" && cp "$shot" "$ROOT/ci-logs/screens/hello-mac-app.jpg" || true
else
  echo "Skipping the HelloMacApp screenshot: no Screen Recording grant (or no display) on this runner."
fi

run terminate_app "{\"device\":\"$MAC_ID\"}" | expect "Quit HelloMacApp"
if out=$("$BIN" call tap "{\"device\":\"$MAC_ID\",\"x\":10,\"y\":10}"); then echo "FAILED: tap on a quit Mac app should fail" >&2; exit 1; fi
echo "$out" | expect "isn't running"
run run_tests "{\"path\":\"$MAC_FIXTURE\",\"scheme\":\"HelloMacApp\",\"platform\":\"macos\",\"wait_seconds\":600}" | expect "passed on this Mac"
fi
echo "Smoke test passed."
