/**
 * The text of the skills this server serves (see skills.ts). Each one is a name, a description and
 * a body; skills.ts builds the SKILL.md from them, so the frontmatter can't drift from the listing.
 *
 * Every tool and parameter named here must exist in Sources/MiniRunCore. test/skills.test.ts checks.
 */
export interface SkillSource {
  /** Also the skill's folder, so lowercase letters, digits and single hyphens. */
  name: string;
  /** What Claude reads to decide whether to load the skill: what it covers and when to use it. */
  description: string;
  /** The Markdown below the frontmatter. */
  body: string;
}

const SHOW_WORK_IN_PR: SkillSource = {
  name: "show-work-in-pr",
  description:
    "Show an app change in a pull request with minirun: clean status bar, screenshots, screen recordings as GIFs, before/after tables, where the files are stored, and taking back an upload. " +
    "Use when a PR changes something people can see, when asked for a screenshot, recording, GIF or demo to share, or before calling screenshot with share or start_recording.",
  body: `# Showing work in a PR

## 1. Get the screen ready

- Use the simulator or Mac app that \`build_and_run\` gave you for this repo + ref. Its reservation decides where the upload goes, so one that isn't reserved for an owner/name repo can only upload to the Worker.
- Simulator: \`configure_simulator {device, status_bar: "demo"}\` shows 9:41 and a full battery. \`status_bar: "clear"\` puts it back.
- Never share a screen with credentials or personal data. Use made-up accounts and content. Worker links open for anyone who has them, and a file on pr-media stays in the repo's history even after you delete it.

## 2. Share a screenshot

    screenshot {device, share: true, caption: "Settings, dark mode", folder: "TICKET-32", name: "after"}

\`caption\` becomes the alt text. \`folder\` and \`name\` only matter for a repo with a pr-media branch:

- \`folder\` is one folder name with no slashes. It defaults to the branch name.
- \`name\` is lowercase letters, digits and single dashes, with no extension. It defaults to one made from the caption.
- Sharing the same folder and name again replaces the file, but the old markdown is pinned to the old commit. Paste the new markdown.

For a Mac app, pass \`window\` to pick a window. Only that window is shared; \`menus: true\` can't be combined with \`share\`.

## 3. Or share a recording

    start_recording {device}
    (tap, swipe and type through the flow)
    stop_recording {device, caption: "Onboarding", folder: "TICKET-32", name: "onboarding"}

- Get to the starting screen before you start. Recordings stop by themselves after 60 seconds unless the Mac's settings say otherwise, and a short one gives a sharper GIF.
- \`stop_recording\` uploads unless you pass \`share: false\`. It returns a few still frames either way: look at them before you use the markdown.
- If you aren't sure the recording is safe to share, stop with \`share: false\` and check the frames. That discards the video, so record again to share it.
- Making the GIF can take a while and may continue as a background task or a job.
- A Mac app recording shows one window, without its menus, popovers or other windows. It ends if the window closes or the app quits; \`stop_recording\` still collects it.

## 4. Before and after

Name one share "before" and the other "after", in the same \`folder\`. On a pr-media branch, the second result includes a before/after table ready to paste.

Take the "before" before you change the code. If it's too late for that, build the base branch: \`build_and_run {repo, ref: "main"}\`. That uses its own simulator, so pass that UDID for the "before", and pass the same \`folder\` both times because the default differs per branch.

## 5. Put it in the description

The result says where the file went.

**pr-media branch** (a github.com link): paste the markdown into the PR description. It shows for anyone who can see the repo and doesn't expire.

**The user's Worker**: don't paste it as a PR image. The GitHub tools turn it into a plain link, and it expires (after 7 days by default). It's fine in chat. For the PR, follow the repo's own instructions for media, or offer the user a pr-media branch. Create it only if they agree, in a clone of the repo:

    git switch --orphan pr-media && git commit --allow-empty -m "PR media" && git push -u origin pr-media

Then switch back to your branch and share again. minirun can take a minute to notice the new branch. The Mac's \`gh\` account needs push access to the repo.

If the result says sharing is turned off, or \`gh\` can't push, tell the user; you can't fix either from here.

## 6. Take back a mistake

\`delete_media {id, device}\` with the id from the share result and the device you shared from. A Worker link stops working, though GitHub may show a cached copy for a while. A pr-media file leaves the branch, but links to the earlier commit still work, so tell the user if something private got out.
`,
};

const TEST_MAC_APPS: SkillSource = {
  name: "test-mac-apps",
  description:
    "Build, run and drive a native macOS or Mac Catalyst app with minirun: Mac app ids, windows, clicks, keyboard shortcuts, menus, menu bar icons, and fixing missing permissions or launch failures. " +
    "Use when the app under test runs on the Mac instead of an iOS simulator, or when a device id starts with mac-.",
  body: `# Testing macOS apps

The app runs on the Mac itself, not in a simulator, next to other sessions' apps.

## 1. Build and launch

    build_and_run {repo: "you/app", ref: "my-branch", platform: "macos"}

- Without \`platform\`, only a scheme that builds for macOS alone is treated as a Mac app. Pass it for a multiplatform app. Mac Catalyst is \`platform: "mac-catalyst"\`.
- The result gives a Mac app id like mac-3f9a2c. Pass it as \`device\` on every later call.
- Building again quits the copy launched for the same repo + ref and keeps the id. Other branches' copies keep running.
- Copies of one app share preferences and files. Pass \`isolated_home: true\` to give a non-sandboxed app its own; a sandboxed app still shares.
- To relaunch without building: \`launch_app {device, arguments, environment}\`. Repeat \`isolated_home\` if you used it.
- \`configure_simulator\`, \`press_button\` and \`install_app\` don't work here. Change how the app starts with \`launch_arguments\` and \`environment\` on \`build_and_run\`.

## 2. Look and click

- \`describe_ui {device}\` and \`screenshot {device}\` show the main window. For another one, get its index or title from \`list_windows\` and pass it as \`window\`. Coordinates are points from that window's top left, title bar included.
- \`tap\` by \`id\`, \`label\` or \`value\` presses the element through Accessibility. Right and double clicks need a point: \`tap {device, x, y, button: "right"}\` or \`count: 2\`.
- \`run_steps\` taps, types and checks in one call, and works here too. It doesn't scroll or pick menu items.
- \`scroll {device, direction: "down"}\` scrolls. \`swipe\` is a mouse drag here, and \`long_press\` holds the button down.
- \`type_text\` types any characters, so you don't need the pasteboard. \`set_pasteboard\` changes the Mac's own pasteboard, which every app and session shares.
- \`press_key {device, key: "s", modifiers: ["command"]}\` sends a shortcut.

Clicks and keys go to the app without moving the cursor or bringing it to the front. If one does nothing, try it again with \`input: "hid"\`. That uses the Mac's real cursor and keyboard and brings the app forward, so don't make it your default.

## 3. Menus

\`describe_ui {device, include_menus: true}\` lists the menu bar, with checkmarks and shortcuts. Pick an item by its path:

    press_menu_item {device, path: ["File", "New Window"]}

## 4. Menu bar icons

For an app that lives in the menu bar (NSStatusItem, MenuBarExtra), \`build_and_run\` is done once the icon appears, even with no window.

1. \`describe_ui {device, include_status_items: true}\` lists the icons and their menus. SwiftUI names an icon after its image, not its title: "Favorite" for \`star\`.
2. Pick an item: \`press_menu_item {device, menu_bar: "status", path: ["Hello", "Settings…"]}\`, where "Hello" is the icon. If the app has one icon, any name finds it.
3. To see the menu or popover, press only the icon with \`path: ["Hello"]\`, then \`screenshot {device, menus: true}\`. A popover also counts as a window, so \`tap\` and \`describe_ui\` work on it.
4. Close a menu you left open: \`press_menu_item {device, close_menus: true}\`.

## 5. Read what happened

\`app_logs {device}\` gives stdout and stderr since launch, then unified logging. It still works after the app quits or crashes.

\`run_tests {repo, ref, platform: "macos"}\` runs the scheme's tests on the Mac. Only one such run goes at a time, because UI tests take over the real mouse and keyboard, so yours may wait for another session's.

## When it doesn't work

- **Missing permission**: driving Mac apps needs Screen Recording and Accessibility for minirun, and only the user can grant them. Ask them to open the minirun menu bar app, choose Set Up minirun… → macOS apps → Request Access, turn both on in System Settings, then choose Restart minirun serve. If it worked before an update, they may need to remove minirun from both lists and add it again. \`host_info\` shows what's missing.
- **No window, no active display**: the Mac needs a logged-in user and a display or an HDMI dummy plug, and has to be awake. Ask the user.
- **The app quits at launch**: read the result and \`app_logs\`. If the build fell back to ad hoc signing, macOS kills apps whose entitlements need a provisioning profile (iCloud, push, team app groups). Leave those out of Debug builds, or ask the user to set up signing on the Mac.
- **The app stopped while you were away**: apps nobody uses for 30 minutes (by default) are quit. Launch it again.

Quit yours with \`terminate_app {device}\` when you're done. \`list_mac_apps\` shows who each app is for; leave the others alone.
`,
};

const RUN_TESTS: SkillSource = {
  name: "run-tests",
  description:
    "Run Swift package tests, iOS tests or macOS tests on the Mac with minirun: choosing swift_test or run_tests, pointing at a package or scheme, running only some tests, and reading failures and logs. " +
    "Use before the first test run in a repo, and when a run hangs, stalls, times out, finds the wrong scheme or fails without a clear reason.",
  body: `# Running tests

## 1. Pick the tool

- \`swift_test\` runs \`swift test\` on the Mac. Use it for a Swift package that builds for macOS: it's quicker and needs no simulator.
- \`run_tests\` runs an Xcode scheme's unit and UI tests. Use it for app targets and for packages that need iOS. It uses the simulator reserved for your repo + ref. Pass \`platform: "macos"\` to test a Mac app.

## 2. Say what to test

Push first: the Mac tests what's on GitHub, and each call with \`ref\` fetches the latest push.

    swift_test {repo: "you/app", ref: "my-branch", package: "Packages/Core"}
    run_tests {repo: "you/app", ref: "my-branch", scheme: "App"}
    run_tests {repo: "you/app", ref: "my-branch", project: "Packages/Core"}

- A package in a subfolder is \`package\` for \`swift_test\` but \`project\` for \`run_tests\`. Both are relative to the checkout. \`project\` also takes an .xcworkspace or .xcodeproj.
- Leave out \`path\` when you pass \`repo\`. It's only for a folder on the Mac that isn't a checkout.
- \`scheme\` is picked for you. If it picks the wrong one, \`list_schemes {repo, ref}\` shows the choices once the repo is checked out (any build, test or \`sync_repo\` does that).

## 3. Run only what you need

    swift_test {repo, ref, filter: ["CoreTests.ParserTests"]}
    run_tests {repo, ref, only_testing: ["AppTests/LoginTests/testValidLogin"]}

The opposites are \`skip\` and \`skip_testing\`. Check the test count in the result: a filter that matches nothing can look like a pass.

To see whether a test is reliable, run it several times. The result says how many of them passed:

    run_tests {repo, ref, only_testing: ["AppUITests/LoginTests"], extra_args: ["-test-iterations", "5"]}

When you fix a bug, push the new test alone first and watch it fail, then push the fix. Run everything once before you finish.

## 4. While it runs

A long run may continue as a background task whose result arrives by itself. If you get a \`job_id\` instead, call \`get_job {job_id}\` until it's done.

Quiet doesn't mean stuck, so don't start a second run. Runs in the same checkout wait for each other, and so do all macOS \`run_tests\` runs on the Mac. If you no longer need yours, \`cancel_job {job_id}\` stops it and frees the simulator.

\`run_tests\` runs tests one at a time. Leave parallel testing off: its simulator clones are a common cause of hangs. If all the tests take minutes, pass \`shards: 3\` instead: minirun builds once and splits them over up to 3 simulators of its own. Other sessions can't use those meanwhile, so don't do it for a short run. \`also_schemes: ["AppUITests"]\` tests another scheme in the same run and build.

## 5. If it hangs or won't start

- **Printed nothing, treated as hung**: this happens after \`stall_seconds\` (default 300) and is usually the Mac, not your code. Run it once more. If it hangs again, call \`host_info\` and tell the user what its checks say. Raise \`stall_seconds\` only when you know the work is that quiet.
- **Timed out**: the whole run went past \`timeout_seconds\` (default 1800 for \`run_tests\`, 1200 for \`swift_test\`). Run fewer tests, or raise it up to 7200.
- **One test fails after about 5 minutes**: \`run_tests\` stops a single test after 300 seconds, so that test is probably waiting on something.
- **The test daemon (testmanagerd) isn't running**: the user has to log in on the Mac's screen, or through Screen Sharing, for a minute. Retrying won't help. Builds and \`swift_test\` still work, so use those meanwhile.

## 6. Read the result

\`run_tests\` gives passed, failed and skipped counts, then up to 30 failures with their messages, and a picture of the screen for the first 3 UI tests that failed on a simulator. It also says how long each test took (the slowest 5 if there are more than 20). \`swift_test\` gives totals and each failure with file:line. Compile errors come back with file:line from both.

If that isn't enough, search the full log. Every result starts with its job id:

    job_log {job_id, contains: "error:"}
    job_log {job_id, lines: 500}

\`lines\` counts from the end and defaults to 200.

If the picture doesn't explain a failed UI test, look at the app: \`build_and_run\` with the same repo + ref, do the test's steps with \`run_steps\`, then read \`app_logs {device, bundle_id}\`.
`,
};

export const SKILLS: readonly SkillSource[] = [SHOW_WORK_IN_PR, TEST_MAC_APPS, RUN_TESTS];
