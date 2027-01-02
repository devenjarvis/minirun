# minirun

Turn a Mac (a home Mac mini is ideal) into a runner that Claude can drive from anywhere: it
builds your iOS app, runs it in a simulator (or your macOS app on the Mac itself), taps through it, reads logs, runs tests, and streams
the simulator live to your phone or laptop's browser so you can watch and take over.

Everything runs on hardware you own plus Cloudflare's free plan. There's no domain to buy, no
open ports, and no tunnel to run.

```
 Claude (phone, web, laptop)            Your browser (phone/laptop)
        │  MCP over HTTPS + OAuth               │  live H.264 (or JPEG) + touches
        ▼                                       ▼
 ┌──────────────────── Cloudflare Worker (minirun.<you>.workers.dev) ────────────────────┐
 │  /mcp  OAuth-protected MCP endpoint      /  viewer (password login)                    │
 │                     └──────────► Durable Object relay ◄──────────┘                     │
 └──────────────────────────────────────────▲─────────────────────────────────────────────┘
                                            │ one outbound WebSocket (AGENT_TOKEN)
                                 ┌──────────┴──────────┐
                                 │  minirun serve (Mac) │  Swift daemon (launchd)
                                 │  xcodebuild · simctl │
                                 │  FBSimulatorControl  │  in-process touch, screen, accessibility
                                 └─────────────────────┘
```

## How it works

- **`minirun` (Swift, on the Mac)** links Meta's FBSimulatorControl (the framework inside idb)
  in-process for screen capture, touch/keyboard injection and accessibility trees. It uses
  AXe's vendored helpers for the hard parts, like Xcode 27's Device Hub and orientation. App
  lifecycle goes through `simctl`, and builds go through `xcodebuild`. It holds one outbound
  WebSocket to your Worker.
- **The Worker (TypeScript)** is a remote MCP server that Claude connects to as a custom
  connector, protected by OAuth that you approve with your password. Tool calls are forwarded
  to the Mac through a Durable Object. The same object fans the live screen out to browser viewers.
- **The live view is H.264.** The Mac encodes the simulator's display with VideoToolbox (the
  hardware encoder on Apple silicon), reading frames straight from the simulator's framebuffer,
  and the viewer decodes them with WebCodecs. Frames are only sent when the screen changes. A
  browser without WebCodecs gets JPEG frames instead, and so does everyone watching that simulator
  with it, since one stream serves all of a simulator's viewers.
- **The live view goes direct when it can.** With a Mac on protocol 6, the viewer first tries
  WebRTC: the Durable Object only passes the connection setup between the browser and the Mac,
  and video, touches and keys go straight between them (on the same Wi-Fi, without leaving it).
  If that hasn't connected within 8 seconds, the viewer uses the WebSocket stream above.
  `?transport=ws` on the viewer URL skips WebRTC, and the "ms" button shows which one is in use.
- **Long work runs as jobs.** `build`, `build_and_run`, `run_tests`, `swift_test` and
  `run_command` return within `wait_seconds` (default 45, max 50, under the MCP client's 60-second
  request timeout). If the work is still going they return a `job_id`, and Claude waits on it with
  `get_job`. Long builds never hit request timeouts.
- **In clients with MCP Tasks, long jobs report back by themselves.** To a client that declares
  the Tasks extension (protocol 2026-07-28), a job still running after 5 seconds is handed over as
  a task with the same id. The client checks on it and Claude gets the result, without spending
  turns on `get_job`. If the Mac goes offline meanwhile, the task stays "working" for up to 24
  hours. This needs both the Mac and the Worker on 0.13 or later; otherwise the `get_job` flow
  above applies.
- **Skills hold the details.** Clients on protocol 2026-07-28 get short instructions, and Claude
  loads a skill from the Worker when it needs one: `show-work-in-pr`, `test-mac-apps` or
  `run-tests` (`worker/src/skill-content.ts`). Older clients get everything as instructions.
- **Stuck work doesn't hold simulators.** Tests that print nothing for `stall_seconds` (default 5
  minutes; builds 15) are stopped as hung, and `cancel_job` stops a job on demand. Jobs are
  written to disk, so after a restart `get_job` says what happened to them, and anything the
  previous run left running (a hung `xcodebuild`) is stopped when minirun starts.
- **Tests keep working with you switched away.** Every test run (iOS or macOS) goes through Xcode's
  test daemon, testmanagerd, which macOS only starts for the user on the Mac's screen; at the login
  window a new one refuses ("Disallowing automation at loginwindow"). One that's already running
  keeps serving tests after you switch users, but launchd ends it when it's idle and memory is
  tight. So `minirun serve` keeps a tiny test session open (`keepTestDaemon`), and testmanagerd
  with it. After a restart, logout or Xcode update, which end it anyway, log in on the Mac (or
  Screen Sharing) for a minute and minirun starts it again; until then `run_tests` says so at once
  instead of hanging.

## Setup

On the Mac (Apple silicon, macOS 26+, Xcode 26 or 27 with an iOS simulator runtime):

```bash
git clone https://github.com/devenjarvis/minirun && cd minirun
./scripts/install.sh
```

That script:

1. Installs `xcodegen` and `gh` with Homebrew if missing.
2. Builds the FBSimulatorControl frameworks from AXe's pinned idb fork (a few minutes, once).
3. Builds `minirun` and the menu bar app, and installs them as `/Applications/minirun.app`. The
   app carries minirun itself (`minirun.app/Contents/Helpers/minirun`), the simulator frameworks
   and the prebuilt Worker. See [The menu bar app](#the-menu-bar-app).
4. Deploys the Worker to your Cloudflare account with `minirun worker deploy` (see
   [The Worker](#the-worker)). It asks for a Cloudflare API token, creates a KV namespace,
   uploads the prebuilt Worker, and generates a password and an agent token. Skip this with
   `--no-worker` and the app's setup window does it instead.
5. Installs a LaunchAgent (`minirun agent install`) so `minirun serve` starts at login and
   restarts if it crashes.

An older install in `~/.minirun/bin` is moved into the app; settings in `~/.config/minirun` and
workspaces are kept. `--no-app` installs to `~/.minirun/bin` without the app, as before.
`./scripts/install.sh --uninstall` removes the app, the LaunchAgent and the `minirun` command.

**Without building:** download `minirun-<version>.zip` from
[Releases](https://github.com/devenjarvis/minirun/releases), move `minirun.app` to
`/Applications`, run `xattr -dr com.apple.quarantine /Applications/minirun.app` (the build is
ad-hoc signed, not notarized), and open it. It sets up `minirun serve` and opens a setup window
that checks Xcode, deploys the Worker and shows how to connect Claude. You still need Xcode.
Building from source is the recommended way.

Add `--github-runner owner/repo` to also run that repository's GitHub Actions jobs on the Mac
(see [Run CI on your Mac](#run-ci-on-your-mac-optional)).

Then:

1. **Connect Claude.** In claude.ai, go to Settings → Connectors → Add custom connector and enter
   `https://minirun.<you>.workers.dev/mcp`. Approve with your minirun password. Once added it
   also works in the Claude mobile app.
2. **Watch live** at `https://minirun.<you>.workers.dev/` from any browser. Tap and swipe on the
   screen, type with the box at the bottom, and pick a stream quality (Saver, Smooth or Sharp).
   Add `?codec=jpeg` to the address to use JPEG frames instead of H.264.

   **On a phone**, the stream fills the screen and the controls open from a floating button
   (drag it up or down either side). Text typed in the controls' box goes to the app as you type.
   The device button at the top of the controls lists every booted simulator and running Mac app,
   with the app on it and the branch it's for; tap one to switch. Opened without `?device` (as
   from the Home Screen), the viewer goes back to the device you last picked, if it's running.
   For the biggest picture, add the viewer to your Home Screen (Safari: Share → Add to Home
   Screen) and open it from there: it runs without Safari's bars, and the simulator shows at about
   90% of its real size instead of about 75%. You log in once more there, because a Home Screen app
   keeps its own cookies. `?layout=compact` or `?layout=classic` picks a layout on any device.

For private repositories, run `gh auth login && gh auth setup-git` on the Mac so it can clone them.

### Permissions for macOS apps

iOS apps need nothing more. To build and drive **native macOS apps** on the Mac, macOS has to let
`minirun serve` see and control other apps' windows. It grants this per program, so the
permissions go to the daemon, `/Applications/minirun.app/Contents/Helpers/minirun`, not to the
menu bar app or Terminal:

| Permission | What it's for |
| --- | --- |
| **Screen Recording** | Screenshots and recordings of the app's window, and the live view |
| **Accessibility** | Reading the window's UI (`describe_ui`), clicks, typing, keys and menus |
| **A display** | Windows only draw on an active display |

The easy way: open the menu bar app's **Set Up minirun… → macOS apps** and choose **Request
Access**. `minirun serve` asks macOS itself, so it shows up in System Settings by name; turn it on
in the panes the step opens, then choose **Restart minirun serve** (Screen Recording takes effect
after a restart). The rows turn green once granted.

By hand: System Settings → Privacy & Security → **Screen Recording**, and then **Accessibility**:
turn on `minirun`, or click **+**, press ⇧⌘G, enter the path above and add it. Then restart
`minirun serve` (`launchctl kickstart -k gui/$(id -u)/dev.minirun.agent`).

A headless Mac mini needs a logged-in user (automatic login, System Settings → Users & Groups)
and a display: a monitor or an HDMI dummy plug.

`minirun doctor` reports all three as `Screen Recording`, `Accessibility` and `Display`. They're
optional and never fail the iOS checks. minirun's releases are ad-hoc signed, so macOS may treat
an updated minirun as a different program and quietly stop honouring the grants: if macOS apps stop
working after an update, remove minirun from both lists, add it again and restart `minirun serve`.
To stop that happening, see "Keep permissions across updates" below.

#### Keep permissions across updates

macOS ties the grants to a program's signature, and an ad-hoc signature names one exact build.
Give the Mac its own code-signing certificate named `minirun local` and minirun is signed with it
instead: `scripts/install.sh` and `scripts/install-app.sh` use it, and the menu bar app re-signs
each update with it before installing. macOS then knows every build as the same program, and the
grants stay. It's a self-signed certificate that lives only in your keychain. Once, on the Mac:

```zsh
mkdir -p ~/.minirun-signing && cd ~/.minirun-signing && umask 077
cat > cert.cnf <<'CNF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = minirun local
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config cert.cnf -keyout key.pem -out cert.pem
/usr/bin/openssl rand -hex 24 > p12-password.txt
/usr/bin/openssl pkcs12 -export -inkey key.pem -in cert.pem -name "minirun local" -out minirun-local.p12 -passout file:p12-password.txt
security import minirun-local.p12 -k ~/Library/Keychains/login.keychain-db -P "$(cat p12-password.txt)" -T /usr/bin/codesign
rm key.pem
# Lets codesign use the key without a dialog. Asks for your login password.
read -s "PW?Login password: "; echo
security set-key-partition-list -S apple-tool:,apple: -s -k "$PW" ~/Library/Keychains/login.keychain-db >/dev/null; unset PW
```

Use `/usr/bin/openssl`: a Homebrew OpenSSL 3 writes a `.p12` that `security import` can't read.
`security find-identity -p codesigning` lists the certificate as `CSSMERR_TP_NOT_TRUSTED`; that's
expected and doesn't matter. Keep `minirun-local.p12` and `p12-password.txt` somewhere safe: the
grants are tied to this certificate, so on a new Mac import the same one.

Then sign the installed app with it once (installing from a checkout with `./scripts/install.sh`
does this too) and restart `minirun serve`:

```zsh
/Applications/minirun.app/Contents/Resources/sign-app.sh /Applications/minirun.app
launchctl kickstart -k gui/$(id -u)/dev.minirun.agent
codesign -dr - /Applications/minirun.app/Contents/Helpers/minirun   # shows "certificate leaf", not "cdhash"
```

Grant Screen Recording and Accessibility one last time. First remove every old minirun entry from
both lists with **−**: an entry left over from an ad-hoc build keeps its switch on but no longer
matches, so it does nothing. Then use **Request Access**, or **+** with the path above, and restart
`minirun serve`. To sign with a different identity, set `MINIRUN_SIGN_IDENTITY` for the scripts.

### The Worker

`minirun worker deploy` deploys the Worker through the Cloudflare API, with no node or wrangler on
the Mac. It needs a Cloudflare API token:

1. Open [dash.cloudflare.com/profile/api-tokens](https://dash.cloudflare.com/profile/api-tokens)
   and choose **Create Token**.
2. Use the **Edit Cloudflare Workers** template. Under Account Resources pick your account. Zone
   Resources don't matter to minirun.
3. Paste the token when `minirun worker deploy` asks, or set `MINIRUN_CLOUDFLARE_TOKEN`.

The token, account, Worker URL and password are saved in `~/.config/minirun/worker.json`, which
only your user can read. Later deploys reuse them. Deploying is safe to repeat: it updates the
Worker to the version bundled with this build of minirun and keeps the KV namespace, the
Durable Object and the secrets.

```bash
minirun worker deploy                  # deploy, or update to this build's Worker
minirun worker deploy --subdomain me   # first Worker on the account: claim me.workers.dev
minirun worker deploy --account ID     # the token reaches several accounts
minirun worker status                  # is the deployed Worker this build's?
minirun worker password                # the password for the viewer and the connector
minirun worker forget-token            # delete the saved API token
```

#### TURN for the live view (optional)

WebRTC finds a direct path with Cloudflare's free STUN server. On some networks (mostly cellular)
there is none, and the viewer falls back to the WebSocket stream. With a Cloudflare Realtime TURN
key, those viewers relay through Cloudflare's TURN servers instead (free up to 1,000 GB a month,
then $0.05/GB):

1. In the Cloudflare dashboard, open **Realtime → TURN Server** and create a TURN key.
2. Add its ID and API token as Worker secrets:
   ```bash
   cd worker
   npx wrangler secret put TURN_KEY_ID
   npx wrangler secret put TURN_KEY_API_TOKEN
   ```
   (`worker/setup.sh` asks for them too; `./setup.sh --turn` asks again.) Deploys keep them.

The Worker turns the key into short-lived credentials for each viewer and never sends the key
itself.

Already deployed with `worker/setup.sh`? Run `minirun worker deploy` once. It adopts that Worker,
its KV namespace and its password (from `worker.env`), and the Mac manages it from then on.

For headless Mac minis, set the Mac to never sleep and to log in automatically. Simulators need
a logged-in GUI session; `minirun serve` already blocks idle sleep while it runs.

## The loop Claude follows

1. Claude edits code in its own environment and pushes a branch.
2. `build_and_run {repo: "you/app", ref: "my-branch"}` syncs, builds, installs and launches the
   app, then returns a screenshot. If the build fails, it returns the errors with `file:line`.
3. `describe_ui` gives the accessibility tree, then `tap {id: "loginButton"}`, `type_text`,
   `swipe`, and `screenshot` to look. Once it knows the screen, `run_steps` does a whole flow in
   one call (see [Flows](#flows)). `app_logs` reads the app's output.
4. `run_tests` runs the tests on the simulator and reports pass/fail with failure messages, and a
   picture of the screen as it was when a UI test failed (the first 3). For a package in a
   subfolder, `project` is its folder: `run_tests {repo: "you/app", ref: "my-branch",
   project: "Packages/Core"}`. `shards: 3` splits a long run over that many simulators (see
   [CI](#run-ci-on-your-mac-optional)). A package that builds for macOS can skip the simulator:
   `swift_test {repo: "you/app", ref: "my-branch", package: "Packages/Core"}`.
5. `build_and_run` and `boot_simulator` include a live view link for that simulator to share with
   you (`mac_status` gives it too).

### Flows

`run_steps` runs taps, typing and checks one after another on the Mac, so a flow costs Claude one
turn instead of one per tap:

```json
{"device": "…", "steps": [
  {"action": "type", "target": "emailField", "text": "me@example.com"},
  {"action": "tap", "target": "Sign In"},
  {"action": "expect", "target": "Welcome", "timeout_seconds": 10}
]}
```

The actions are `tap`, `type`, `press_key`, `swipe`, `open_url`, `expect` and `expect_gone`. A
`target` is an accessibility id, label or value. Each step waits for its target, then for the screen
to stop changing (at most 2 seconds), and reports what changed. The run stops at the first step that
goes wrong: a target that's missing, disabled or could be several elements, an `expect` that isn't
met, or the app crashing or losing the front. The result then says what was done and why it stopped,
with the closest matches, the UI tree and a screenshot. Typed text shows only as a character count,
except in that UI tree. It works on Mac apps too. A call takes up to 50 steps and 5 minutes.

## Several sessions at once

Several Claude sessions can use one Mac at the same time, whether they're on separate apps or on
different branches of the same app (for example, two worktrees). minirun keeps them apart:

- **Each repo + ref has its own checkout.** `you/app` at `feature-a` builds in
  `~/minirun/workspaces/you/app@feature-a`, with its own build folder, so one session's sync never
  swaps the source under another session's build. Builds of the same checkout wait their turn.
  Checkouts are git worktrees of one mirror per repository (`~/minirun/workspaces/.git-mirrors`),
  so a new branch only downloads what the Mac doesn't have yet. Checkouts made by older versions
  are full clones and keep working.
- **Each piece of work gets its own simulator.** `build_and_run` without `device` uses the simulator
  reserved for its repo + ref. If there isn't one, it takes an unreserved booted simulator or
  boots a separate one, creating a copy such as "iPhone 17 Pro (minirun 2)" if every simulator of
  that model is busy. If a shut-down "iPhone 17 Pro (minirun template)" of the same runtime
  exists, the copy is cloned from it, which skips the minutes-long first boot.
  `boot_simulator {label: "you/app@feature-a"}` does the same up front.
  Reservations are saved in `~/.config/minirun/simulators.json` and end when the simulator shuts down.
- **Idle simulators shut down.** A simulator nobody has used for `idleShutdownMinutes` (30 by
  default) is shut down and its reservation released. Running builds and tests, and an open live
  view, count as use. The most recently used simulator stays booted as a free spare, so the next
  session doesn't wait for a boot. Simulators you booted yourself, outside minirun, are left alone.
- **Slim simulators.** minirun boots simulators without about 140 background services an app
  under test doesn't need: Siri and Apple Intelligence, Health and Fitness, Watch pairing, Maps
  sync, Wallet, widgets, search indexing, iCloud sync, Screen Time and so on. Each one runs about
  60 processes instead of about 300 and costs the Mac about 2 GB instead of about 5 GB, so more
  fit (raise `maxBootedSimulators` to match), and it boots a little faster. It uses launchd's own
  switch, a `disabled.plist` that `launchd_sim` reads at boot (see `SlimSimulators`), so nothing
  in Xcode's runtime changes. The services MapKit, CloudKit, StoreKit testing, HealthKit and
  EventKit need stay on (`slimSimulatorKeep`). `slimSimulators: false` boots them stock again.
  A simulator minirun boots stays slim if you boot it yourself later, until that's turned off.
- **A simulator changes hands cleanly.** When a simulator another repo used is handed to a new
  one, minirun removes the old app, takes back the permissions apps were granted and clears the
  keychain, in about a second, instead of leaving the last session's data behind. A simulator
  that stays with the same repo (another branch, say) keeps its app and data, except that each
  test run starts by clearing the apps' `tmp` folders and compiled Core ML models. Simulators
  never purge those themselves, so they used to grow with every run.
- **Boots don't block each other.** A new simulator's first boot can take minutes. Other sessions
  can pick, and use, their own simulators while it runs.
- **No guessing.** Results name the simulator's UDID, and Claude passes it as `device` on later calls.
  If a call leaves out `device` while several simulators are booted, it fails with a list of
  them and who each is reserved for, rather than tapping on someone else's simulator.
- **One viewer per simulator.** Each session's live view link opens on its own simulator
  (`/?device=UDID`), and taps from that page only reach that simulator. When more than one simulator
  is booted, the viewer shows a picker to switch between them.

## macOS apps

minirun also builds and drives native macOS apps (AppKit, SwiftUI or Mac Catalyst) on the Mac
itself, with the same loop:

1. `build_and_run {repo, ref, platform: "macos"}` builds the app, quits the copy it launched for
   this repo + ref last time, launches the new build, waits for its window and returns a
   screenshot of it. Without `platform`, a scheme that only builds for macOS is detected. The
   result gives a **Mac app id** like `mac-3f9a2c`; Claude passes it as `device` on later calls.
2. `screenshot`, `describe_ui` (`include_menus` for the menu bar), `tap` (by id/label/value through
   Accessibility, or a click at a window point; `button: "right"`, `count: 2`), `swipe` and
   `long_press` (mouse drags), `scroll`, `type_text` (any characters), `press_key` with
   `modifiers`, `press_menu_item ["File", "New Window"]`, `open_url`, `app_logs` (stdout/stderr
   since launch plus unified logging), `terminate_app`. `list_windows` lists the app's windows;
   most tools take `window` (an index or title). Coordinates are window points from the window's
   top-left, title bar included.
3. Menu bar icons (status items: `NSStatusItem`, SwiftUI's `MenuBarExtra`) work through
   Accessibility too. `describe_ui {include_status_items: true}` lists the app's icons and their
   menus, with checkmarks and shortcuts. `press_menu_item {menu_bar: "status", path: ["Hello",
   "Settings…"]}` picks an item from the icon named "Hello". `path: ["Hello"]` presses the icon
   itself, which opens its menu or popover. SwiftUI names a `MenuBarExtra`'s icon after its image
   ("Favorite" for `star`), not its title; an app's only icon is found whatever name is given.
   `screenshot {menus: true}` shows the open menus and popovers (on macOS 26, without the icon
   itself, which belongs to the menu bar), and `press_menu_item {close_menus: true}` closes a menu
   that was left open. A popover is listed as a window, so `tap`, `describe_ui` and `screenshot` work on it. Only the app's own
   icons are visible to these tools, never other apps' icons.
4. `run_tests {platform: "macos"}` runs the scheme's tests on the Mac, with the same
   `stall_seconds`/`timeout_seconds`, `cancel_job` and no-parallel defaults as iOS tests.
5. The live view link shows the app's window; you can click, drag, scroll, right-click and type
   into it.

**Isolation between sessions.** Each repo + ref gets its own Mac app id, and minirun only ever
quits the process it launched for that id (it checks the pid still runs that executable). Apps are
started as plain processes, not through Launch Services, so two branches of the same app run side
by side. Keys, scrolls and drags are posted to the app's process, so they don't move your cursor
or need the window in front. A tap (or a live view click) on a button or text field presses or
focuses it through Accessibility, because SwiftUI controls ignore clicks posted to the app.
`input: "hid"` uses the real cursor and keyboard instead, for anything those don't reach. `list_mac_apps` shows every Mac app minirun launched and who it's for.
Apps nobody has used for `idleShutdownMinutes` are quit, like idle simulators. Stopped apps are
forgotten after a day (at most the 10 most recent are kept), and the menu bar app can forget them sooner.

It needs Screen Recording and Accessibility for `minirun serve`: see
[Permissions for macOS apps](#permissions-for-macos-apps).

Limitations:

- Copies of one app share its bundle id, so they share UserDefaults and containers.
  `isolated_home: true` runs a non-sandboxed app with `CFFIXED_USER_HOME` set to
  `<checkout>/.minirun/home`, which separates its preferences and files; sandboxed apps still share.
- macOS UI tests take over the Mac's real mouse and keyboard, so `run_tests` for macOS runs one at
  a time on the Mac (unit tests included, since minirun can't tell them apart up front).
- A headless Mac needs a logged-in user and a display (or an HDMI dummy plug) for windows to draw.
- If signing with the project's team fails, minirun builds again signed ad hoc and says so. macOS
  kills an ad-hoc-signed app at launch if its entitlements need a provisioning profile (iCloud,
  push, app groups with a team prefix); the result says when that's the likely cause.
- `set_pasteboard` sets the Mac's own pasteboard, shared by every app and session.
- In the browser viewer, shortcuts the browser keeps for itself (⌘W, ⌘T, ⌘Q…) never reach the app;
  Claude can send them with `press_key` or `press_menu_item`.
- Menu bar–only apps (`LSUIElement`) launch and are driven through their menu bar icon (see
  above): `build_and_run` stops waiting for a window once the icon appears. Command-line tools
  launch and log, but have no window to show.
- `screenshot {share: true}` and `start_recording` / `stop_recording` capture one window of a Mac
  app (pick it with `window`). Its menus, popovers and other windows don't show (`screenshot {menus:
  true}` captures open menus and popovers, but can't be shared), and a recording
  keeps the window's starting size if it's resized (the frames are scaled to fit). A recording
  stops by itself when the window closes or the app quits; `stop_recording` still collects it.

## Tools

| Area | Tools |
| --- | --- |
| Simulators | `list_simulators` (with what each is reserved for), `boot_simulator` (get your own), `shutdown_simulator`, `configure_simulator` (dark mode, text size including accessibility sizes, increase contrast, location, demo status bar, permissions) |
| Seeing | `screenshot` (sized so pixels = points; `share: true` also returns a link for a PR), `describe_ui` (compact text or full JSON) |
| Sharing | `start_recording`, `stop_recording` (a GIF that links to the MP4, ready to paste into a PR), `delete_media` |
| Touching | `run_steps` (a whole flow in one call, see [Flows](#flows)), `tap` (x/y or id/label/value), `swipe` (points or direction), `long_press` (also drag), `type_text`, `press_key`, `press_button`, `open_url`, `set_pasteboard` |
| Apps | `install_app`, `launch_app`, `terminate_app`, `uninstall_app`, `app_logs`, `add_media` |
| Code | `sync_repo`, `list_schemes`, `build`, `build_and_run`, `run_tests` (all three take `platform`: `ios`, `macos`, `mac-catalyst`), `swift_test` (package tests, no simulator), `run_command` (opt-in) |
| macOS apps | `list_mac_apps`, `list_windows`, `scroll`, `press_menu_item` (app menus and menu bar icons), plus the tools above with a Mac app id as `device` (see [macOS apps](#macos-apps)) |
| Jobs | `get_job`, `job_log`, `list_jobs`, `cancel_job` |
| Host | `host_info`, `mac_status` (served by the Worker) |

Try any tool locally: `minirun call describe_ui` or `minirun call tap '{"label":"General"}'`. The
`minirun` command is `/Applications/minirun.app/Contents/Helpers/minirun`; Settings → General →
Install Command Line Tool links it into `/usr/local/bin`.

See what the running `minirun serve` is doing with `minirun status`: the relay connection, the booted
simulators and who each is reserved for, and recent jobs. `minirun status --json` gives the same as
JSON. It asks the daemon over a socket at `~/.config/minirun/control.sock` that only your user can open.
`minirun doctor` checks Xcode, the simulators, the daemon and the settings, and says how to fix
each problem (`--json` for scripts). Claude gets the same checks from `host_info`, along with the
minirun version; `mac_status` says whether the Mac and the Worker run the same minirun.

### The call log

`minirun calls` shows how the tools have been used in the last 7 days (`--days N` for more): calls,
failures and times per tool, how long jobs took, what `run_command` was used for, and calls per
branch. It reads `~/Library/Logs/minirun/calls.jsonl`, where minirun adds a JSON line for each call
from Claude, CI or `minirun call`, and one for each job that ends. `--json` prints those lines.

- **Recorded:** when, the tool, who called (`agent`, `ci` or `cli`), the repo and branch, the
  simulator or Mac app, how long it took, whether it failed and the first line of the error, the job,
  and arguments from a fixed list, such as the scheme, the test filter and timeouts. `run_command`'s
  `command` is recorded in full (up to 16,000 characters), including any secret written in it.
- **Not recorded:** typed or pasted text, the labels, ids and values of what was tapped, keys,
  coordinates, menu and window titles, environment variables, launch arguments, `extra_args`, and
  the query or password in a URL. For these only the argument's name is kept, and they're cut out of
  errors, as is anything an error quotes. Results and screenshots aren't recorded, nor is anything
  done in the live view.

Only your user can read the file, and minirun sends it nowhere. At 10 MB it's moved to
`calls.1.jsonl`, replacing the previous one.

## Screenshots and recordings in PRs

`screenshot {device, share: true}`, or `start_recording` → tap around → `stop_recording`, uploads
the result and returns markdown to paste into a PR description. Where it goes depends on the repo
the simulator or Mac app is reserved for:

- **The repo's `pr-media` branch**, when the repo has one. minirun commits the file there with the
  Mac's `gh` sign-in (the REST contents API; no checkout is touched) and returns a github.com embed
  pinned to that commit: `![…](https://github.com/<owner>/<repo>/blob/<commit>/<folder>/<name>.jpg?raw=true)`.
  These render for anyone who can see the repo, private repos included, don't expire, and survive
  the GitHub tools agents post with. Pass `folder` (default: the branch name) and `name` (default:
  from the caption) to choose the path. Sharing a `before` and an `after` in one folder also returns
  a before/after table. Recordings commit only the GIF.
- **Your Worker**, otherwise. The GitHub tools strip images hosted outside github.com, so these
  links show up as plain links in a PR description, and they expire. They're for checking work and
  for chat, and the share result says so.

To opt a repo in, create the branch once (an orphan branch keeps it apart from your code):

```sh
git switch --orphan pr-media && git commit --allow-empty -m "PR media" && git push -u origin pr-media
```

Set `githubMedia` to false in `config.json` to always use the Worker, or `githubMediaBranch` to use
another branch name. A file on the branch is part of the repo's history: `delete_media` removes it
from the branch tip, but links pinned to earlier commits keep working.

What the Worker stores:

- A screenshot is a JPEG at 2x points.
- A recording is a looping GIF that links to a player page for the full MP4. GitHub won't play
  video hosted elsewhere, so the GIF shows the motion inline. It's made at 15 fps and 2x points
  (as sharp as a screenshot), stores only what changed between frames, and steps down in size
  and frame rate only when a long or busy clip won't fit the limit.
  Recordings stop by themselves after `maxRecordingSeconds` (60).

Files are stored in a `MEDIA_KV` namespace with an expiry (`mediaRetentionDays`, 7), so KV deletes
them by itself; old PRs then show a broken image. The Mac keeps a list of what it uploaded in
`~/.config/minirun/media.json` and deletes the oldest files to stay under
`mediaStorageLimitMB` (500). The menu bar app lists them, with Open, Copy link and Delete.

Worker links are long and random, but anyone who has one can open it until it expires, even for a
private repository. GitHub's image proxy may keep showing a copy for a while after you delete it.

**How large can a GIF be?** GitHub's image proxy has a size limit that isn't documented. The Worker
serves test GIFs of any size from 1 to 25 MB at `/m/probe/<n>.gif`. Paste a few into a PR
description, see which ones show, and set `mediaInlineLimitMB` (default 5) to the largest. Larger
GIFs are shrunk until they fit. A GIF committed to a repo's `pr-media` branch is served by
github.com, not the proxy, so it can be up to 10 MB (or `mediaInlineLimitMB`, if that's higher).

## The menu bar app

`/Applications/minirun.app` puts minirun in the menu bar. The icon shows whether the Mac is
connected to the relay, still connecting, has a problem, or isn't running, with the number of
running jobs beside it. The menu shows:

- The relay connection and how long it's been up, or what went wrong and how to fix it.
- Booted simulators: who each is reserved for, whether it's booting or busy, and when it was last
  used. Each has Watch live, Show in Simulator, Release reservation and Shut down.
- Running and recent jobs, with Log and Cancel.
- Live view (in a window), Copy connector URL, Copy password, Restart service, Settings… and Quit.
- When `minirun serve` isn't running, a Start button and the end of its log.
- A note when the Worker runs older code than the app, or a newer release is on GitHub.
- Shared media: how many files and how much space, the newest ten with Open, Copy link and
  Delete, and Delete all. A simulator or Mac app that's recording shows a red dot and Stop recording.

**Setup window.** It opens by itself while there's no Worker in the settings, and from the menu's
Set Up minirun…: it checks Xcode, the simulator runtime and the frameworks; takes a Cloudflare
API token, an account and (if needed) a workers.dev subdomain, and deploys the Worker with a live
checklist; shows the connector URL and password and waits for Claude's first call; offers
`gh auth login` for private repositories; and links the System Settings panes a headless Mac
mini needs (automatic login, no sleep).

**Settings (⌘,):**

- **General:** open at login, keep the Mac awake, notifications (relay down for 5 minutes, a job
  failed), install the `minirun` command, automatic updates.
- **Cloudflare:** the Worker's URL and account, bundled versus deployed version, Update Worker,
  rotate the password or agent token, and forget the saved API token.
- **Simulators:** the default device, idle shutdown minutes and the most simulators to keep booted.
- **Workspaces:** the workspace folder, and the checkouts with size and last use. Delete one, or all
  older than N days (never one a job is using).
- **Security:** `run_command`, behind a warning.
- **Diagnostics:** `minirun doctor` as a checklist, with fixes you can run in Terminal; Open log;
  Copy diagnostics (versions, state and settings without secrets); Reveal config in Finder.

**Automatic updates.** An app in `/Applications` keeps itself current, so the Mac needs no
visits: every hour it looks for a newer [release](https://github.com/devenjarvis/minirun/releases).
When it finds one, it waits until no job is running and nobody is using a simulator. Then it
downloads `minirun-<version>.zip`, checks it against the SHA-256 GitHub reports for it (or the
`.sha256` file next to it), and checks the unzipped app: the bundle id, the version, the
signature, and that its `minirun` starts. Then it swaps `/Applications/minirun.app`, restarts
`minirun serve` from the new copy and relaunches. If the new copy doesn't start, the old one is
put back. Next it updates the Worker with the saved Cloudflare API token, if the Worker runs
older code. If that fails, it tries again 15 minutes later, then twice as long each time (up to
6 hours); the menu says why the Worker is behind, and each attempt is written to `minirun.log`
(lines starting `app:`). The app turns on Open at login the first time it runs, so it comes back after a
restart. Turn automatic updates off in Settings → General; the menu then offers Install instead.
Releases aren't signed, so you're trusting whoever can push tags to this repository's GitHub
releases.

Saving writes `~/.config/minirun/config.json` and asks the daemon to reload it, so changes apply
without a restart.

The app watches and steers `minirun serve`, which runs separately under launchd: quitting the app
doesn't disconnect Claude. When the app opens, it makes sure the LaunchAgent runs its own copy of
minirun (a copy outside `/Applications`, such as an Xcode build, never takes over a working
install). It talks to the daemon over the control socket and never loads the simulator frameworks.
Build and install it on its own with `./scripts/install-app.sh` (needs `xcodegen`; add
`--with-daemon "$(swift build --show-bin-path)"` to bundle minirun). There's no Apple Developer
ID behind it, so it's ad-hoc signed and not notarized. A copy you build yourself runs without
Gatekeeper prompts.

## Configuration

`~/.config/minirun/config.json` (written by `minirun worker deploy` and `minirun setup`):

| Key | Default | |
| --- | --- | --- |
| `relayURL` | — | `wss://minirun.<you>.workers.dev/agent` |
| `agentToken` | — | Must match the Worker's `AGENT_TOKEN` secret |
| `workspaceRoot` | `~/minirun/workspaces` | Where repositories are cloned, one folder per repo + ref |
| `defaultDevice` | newest iPhone (its Pro model; never the SE or the foldable Duo) | Simulator model to boot when a session needs one, e.g. `"iPhone 18 Pro"` |
| `allowShell` | `false` | Enables `run_command`: arbitrary shell commands on your Mac |
| `preventSleep` | `true` | Blocks idle sleep while serving |
| `idleShutdownMinutes` | `30` | Shuts down simulators nobody has used for this long; `0` keeps them running |
| `maxBootedSimulators` | `4` | How many simulators minirun runs at once. Past this, a call that needs another one fails and lists the running ones |
| `shareMedia` | `true` | Lets `share: true` and `stop_recording` upload to the Worker |
| `mediaRetentionDays` | `7` | How long shared files last (1–90) |
| `mediaStorageLimitMB` | `500` | The oldest shared files are deleted to stay under this |
| `maxRecordingSeconds` | `60` | Recordings stop by themselves after this |
| `mediaInlineLimitMB` | `5` | Largest GIF to put in a PR through the Worker (10 MB on a `pr-media` branch, or this if higher); bigger ones are shrunk |
| `workspaceCleanupDays` | `3` | Deletes checkouts nobody has used for this many days; `0` keeps them |
| `minFreeDiskGB` | `30` | While free disk is under this, clears the temporary files apps left in idle simulators, then deletes the least recently used checkouts (never one a job is using or that was used in the last hour), also before making a new one; `0` turns this off |
| `keepTestDaemon` | `true` | Keeps one tiny macOS test session open (`xcodebuild test` of a package in `~/Library/Caches/minirun/test-daemon-keeper`) so Xcode's test daemon keeps running and tests still work after you switch away from the Mac's screen. See [How it works](#how-it-works) |
| `slimSimulators` | `true` | Boots simulators without the background services apps under test don't need, which roughly halves what each one costs. See [Several sessions at once](#several-sessions-at-once). Applies at each simulator's next boot |
| `slimSimulatorKeep` | MapKit, CloudKit, StoreKit, HealthKit and EventKit's services | launchd labels a slim simulator keeps running anyway, e.g. add `"com.apple.linkd"` for App Intents or `"com.apple.passd"` for Wallet. `[]` switches all of them off. The full list is `SlimSimulators.services` |
| `releaseTeams` | `[]` | The Apple teams [`minirun ci testflight`](#upload-to-testflight) may sign for. Add one with `minirun setup --release-team ID` |
| `sharedBuildCache` | `false` | Checkouts of one repository share Swift package checkouts (one folder per Package.resolved) and Xcode's compilation cache, under `<workspaceRoot>/.cache`. Experimental: see [docs/faster-ci-plan.md](docs/faster-ci-plan.md) |

After editing, run `minirun reload` (or `kill -HUP` the daemon). Every setting applies at once; a
new `relayURL` or `agentToken` makes the Mac reconnect to the relay.

## Security

- The Mac only makes outbound connections. The Worker accepts the Mac's WebSocket only with
  `AGENT_TOKEN`.
- Claude's connector uses OAuth 2.1 with PKCE (`@cloudflare/workers-oauth-provider`). Every
  approval asks for your password, even if you're already logged in to the viewer.
- Viewers log in with the same password (30-day signed cookie). They can only send touch and
  keyboard input, not run tools like `build` or `run_command`. Over WebRTC that input goes
  straight to the Mac, which applies the same limits. A peer connection can only be set up
  through a logged-in viewer's socket.
- `run_command` is off by default. Turning it on lets anyone holding a connector token run shell
  commands on your Mac, so keep the password private. Building and testing a repository
  (`build`, `run_tests`, `swift_test`) runs that repository's own code too: build scripts,
  package plugins and tests. Only point minirun at repositories you trust.
- Rotate secrets with `minirun worker deploy --new-password` or `--new-token`. A new token is
  saved on the Mac and `minirun serve` reloads its settings and reconnects with it.
- The saved Cloudflare API token can deploy and change Workers on your account. Delete it with
  `minirun worker forget-token` if you'd rather paste it for each update.
- The optional GitHub runner runs pull request code on the Mac as your user. Read
  [Run CI on your Mac](#run-ci-on-your-mac-optional) before turning it on, especially for public
  repositories.

## Run CI on your Mac (optional)

The Mac can also run your GitHub Actions jobs, using GitHub's own runner
([actions/runner](https://github.com/actions/runner)). minirun doesn't run jobs itself; the install
script only downloads, registers and starts the official runner next to it.

```bash
gh auth login --scopes repo        # once; you need admin access to the repository
./scripts/install.sh --github-runner you/app                      # repeat the flag for more repos
./scripts/github-runner.sh install you/app                        # or just the runner, no rebuild
```

For each repository, this:

1. Checks that `gh` is logged in with enough access, and checks the repository's visibility.
2. Downloads the latest macOS arm64 runner, verifies its SHA-256 against the release, and extracts
   it to `~/.minirun/github-runner/<owner>-<repo>/`.
3. Registers it as `<hostname>-minirun` with the labels `self-hosted`, `macOS`, `ARM64` and
   `minirun`, using a short-lived token from `gh`. The token is never saved or printed. Re-running
   is safe: an existing registration is kept, and a stale one of the same name is replaced.
4. Installs it as a LaunchAgent, so it starts at login like `minirun serve`. Simulators need the
   logged-in GUI session, so it's not a LaunchDaemon.

Or, in the menu bar app, open **Settings → GitHub Runners**, type `owner/repo` and choose **Add
Runner**. The app carries the same script and runs it for you. The tab lists each runner with
its service state and GitHub's view of it (idle, busy or offline). From there you can start, stop
or remove a runner, open its logs, and open its page on GitHub. For a public repository it shows
the warning below and asks before registering. Once a runner is installed, the menu shows it too,
with Start and Stop.

Target it from a workflow with:

```yaml
runs-on: [self-hosted, macOS, minirun]
```

**Security.** A self-hosted runner runs workflow code from pull requests on your Mac as your user.
Jobs can read your files, your `gh` login and minirun's secrets in `~/.config/minirun`. On a public
repository anyone can open a pull request from a fork, so the script refuses public repositories
unless you pass `--allow-public`. If you do, first set the repository's Settings → Actions →
General → "Fork pull request workflows from outside collaborators" to "Require approval for all
outside collaborators" (or stricter), and read fork PRs before approving their runs.

**Build and test through minirun.** Instead of running `xcodebuild` in the runner's own folder,
let the job hand its build or tests to `minirun serve` with the action in this repository:

```yaml
jobs:
  test:
    runs-on: [self-hosted, macOS, minirun]
    steps:
      - uses: devenjarvis/minirun/ci@main      # or pin a release tag
        with:
          command: test                        # build | test | swift-test | sync | launch
          scheme: App
          # project: App.xcworkspace, platform: macos, only-testing: |, extra-args: |, timeout, stall …
```

To test on an older iOS, add `runtime: "26.0"` (in quotes, or YAML makes it 26, which is any 26). It's for
`test` and `launch`. A simulator started for it is shut down again afterwards, so the next job doesn't
get it by accident.

**A long test run** can use several simulators at once. minirun builds once, splits the tests by how long
each took last time, and reports one result:

```yaml
        with:
          command: test
          scheme: App
          also-schemes: AppUITests             # more schemes of the same project, one per line, sharing the build
          shards: 4                            # up to this many simulators
```

It's `shards` and `also_schemes` in `run_tests`. The simulators count against `maxBootedSimulators`. The
job takes only ones that are free or that there's room to start, so on a busy Mac it runs with fewer, and
the result says so. They all run the same iOS version. They may be different iPhones when no other is free,
unless you name a model with `device`. A suite stays on one simulator unless it's longer than one's share
of the work; then its tests are divided, so they can't depend on each other's order. Once the tests have run,
minirun compares them with the list Xcode gives of the build's tests, and the job fails if any is missing.
Each simulator's own log is next to the job's, and is added to it when that simulator is done. Tests on the
Mac itself can't be split this way.

No `actions/checkout` is needed: minirun checks out the commit itself. The job builds `GITHUB_SHA`
in the checkout `ci/<branch>`, its own and the same one on every run of that branch, so its build
folder stays warm and the next run is incremental. It gets its own simulator from minirun (counted
against `maxBootedSimulators`), stall detection and cancellation like Claude's jobs, and shows up
in `list_jobs` and the menu. The log streams into the step, compiler errors and test failures
become annotations on the PR, the result goes in the job summary, and cancelling the workflow
cancels the job on the Mac. `minirun ci --help` lists the same options for a plain `run:` step.

**When a UI test fails** on a simulator, the step's `screenshot` output is the path of a picture of the
screen as it failed, taken from the recording or screenshots Xcode keeps of failed UI tests. If several
fail it's the first one's, and the log has the paths of up to 3. They stay on the Mac for about a week. To see
one on GitHub, give the step an `id` and upload it as in the example below; anyone who can read the
repository's Actions can then download it.

### Check that the app opens

`command: launch` builds the app, opens it on a simulator, and fails if it doesn't come up or doesn't
stay up. Tests mostly run a Debug build, so a Release build that crashes at launch can pass them:

```yaml
      - id: opens
        uses: devenjarvis/minirun/ci@main
        with:
          command: launch
          configuration: Release
          expect: |                            # ids, labels or values that have to be on screen
            tapButton
          settle: 5                            # and still be there this many seconds later
          # launch-args: |, expect-timeout: 30, runtime: "26.0", device …
      - if: failure() && steps.opens.outputs.screenshot
        uses: actions/upload-artifact@v4
        with: { name: screenshot, path: "${{ steps.opens.outputs.screenshot }}" }
```

Any earlier copy of the app on that simulator is deleted first, **with its data**, so every run starts
like a new install. A failure says what was on the screen and what the app printed last, and gives the crash
report if macOS wrote one. The simulator is the job's own until it ends. With `runtime`,
one that runs that version has to be free or able to boot: with every place taken by other versions the
job waits up to 10 minutes, then fails.

**Updating over an older build.** With `update-from`, the older commit's build is installed and opened
first, then the new one is installed over it, as an update does, and has to open with the data the old
one left. A `hook` can put files in the app before, and check them after:

```yaml
      - uses: actions/checkout@v5              # for the hook's script; minirun checks out both commits itself
      - uses: devenjarvis/minirun/ci@main
        with:
          command: launch
          configuration: Release
          update-from: 0123456789abcdef0123456789abcdef01234567   # e.g. the last release
          expect: tapButton
          hook: ./ci/check-update.sh
```

```bash
#!/bin/sh -e
case "$MINIRUN_STAGE" in                       # the app isn't running at any of these
  old-installed) cp sample.json "$MINIRUN_DATA/Documents/" ;;      # before the old build first opens
  old-opened) ;;
  new-installed) ;;                            # the update is in, and hasn't opened yet
  new-opened) cmp sample.json "$MINIRUN_DATA/Documents/sample.json" ;;
esac
```

`MINIRUN_APP`, `MINIRUN_UDID` and `MINIRUN_BUNDLE_ID` are there too. Without `update-from` only the two
`new-` stages come. The script runs in the GitHub job, not in `minirun serve`, and the step fails if it
does. It has 9 minutes each time.

### Upload to TestFlight

`minirun ci testflight` archives an iOS app, signs it for the App Store and checks the result.
That's a practice run, and it sends nothing. With `--upload`, or `upload: true` in the action, the
app it just checked goes to TestFlight.

It's made so the wrong Apple team can't be used, even if you can sign in to more than one:

- You name the team every time. It also has to be on this Mac's own list, which starts empty:
  `minirun setup --release-team ABCDE12345`.
- The certificate and the profile have to be that team's, which is checked before anything is built.
- It signs by hand-picked certificate and profile. An account signed in to Xcode is never used, and
  Xcode isn't allowed to make or change anything in your Apple account.
- The App Store Connect key has to see that bundle ID as the app you named, by its Apple ID. Until
  then the key is only used with tokens that can read and not change anything. One thing it can't
  rule out: with a key **and** issuer ID that are both another team's, that one look reaches them.
- It opens the signed app and stops unless its signature, certificate, profile, bundle ID and build
  number are the ones asked for. That same file is what's sent, once. It never tries again by itself.

You say every time whether a build is `internal-only`. With `true`, only internal testers can ever
get it. With `false`, you can later promote that same build in App Store Connect. minirun never does
that: it doesn't add builds to groups, submit them to Apple or set "What to Test".

It runs in the GitHub job and not in `minirun serve`. Claude has no tool for it, and its secrets
never reach the job history or a tool result. That doesn't make them safe from everything: a program
running as the same user could read them during a run, and any workflow in the repository can read
the repository's secrets. So give the key the least it needs, and revoke it if you ever doubt it.

**What you need.** Before each of these, **check that the page names the right team**.

1. In your Apple developer account, an Apple Distribution certificate, and an App Store profile for
   the app that uses it.
2. The certificate exported with its private key as a `.p12`, with a password. Include Apple's WWDR
   intermediate certificate if minirun says there's no certificate it can sign with.
3. In App Store Connect, under Users and Access → Integrations, a **team** key with the
   **Developer** role. That should be enough to upload. Apple's role table gives it no way to add
   builds to outside groups, submit them, or manage people. The same table says uploading also needs
   access to certificates, which keys have no setting for, so if Apple refuses the upload, that may
   be why.
4. In the app's repository, four Actions secrets: the `.p12` and the profile in base64
   (`base64 -i FILE | pbcopy`), the `.p12`'s password, and the key's `.p8` as it is. Keep them out of
   chats and out of the repository. The issuer ID, key ID and the app's Apple ID aren't secret.
5. In TestFlight, an internal group with automatic distribution, so builds reach testers by
   themselves.

```yaml
on:
  workflow_dispatch:
    inputs:
      upload: { description: Send it to TestFlight, type: boolean, default: false }
concurrency: { group: testflight, cancel-in-progress: false }
jobs:
  testflight:
    if: github.ref == 'refs/heads/main'
    runs-on: [self-hosted, macOS, minirun]
    steps:
      - uses: actions/checkout@v5              # it builds this checkout, not one of minirun's
      - uses: devenjarvis/minirun/ci/testflight@<commit>   # the exact commit: it gets your secrets
        with:
          upload: ${{ inputs.upload }}
          team: ABCDE12345
          bundle-id: com.example.app
          app-id: "1234567890"
          build-number: ${{ github.run_number }}.${{ github.run_attempt }}
          internal-only: "true"
          commit: ${{ github.sha }}
          issuer-id: 00000000-0000-0000-0000-000000000000
          key-id: ABCDEFGHIJ
          key: ${{ secrets.TESTFLIGHT_KEY }}
          certificate: ${{ secrets.TESTFLIGHT_CERTIFICATE }}
          certificate-password: ${{ secrets.TESTFLIGHT_CERTIFICATE_PASSWORD }}
          profile: ${{ secrets.TESTFLIGHT_PROFILE }}
```

Any trigger works, and each repository picks its own: by hand as here, on a tag, on a push, or after
CI passes. Nothing asks for confirmation, so whatever starts it with `upload: true` sends a build.
Three things to get right when it starts by itself:

- `on: workflow_run` runs with `main`'s newest commit as `github.sha`, which may not be the one CI
  tested. Check out `github.event.workflow_run.head_sha` and pass that as `commit`.
- A run number only goes up within one workflow file. Upload from one workflow, or the numbers clash,
  which minirun refuses before sending anything.
- Keep the concurrency group, so a newer run doesn't stop an upload halfway. GitHub holds one waiting
  run per group and drops the ones in between.

Later steps can use its outputs: `version`, `build-number`, `commit`, `ipa-sha256`, `state` and
`build-id`. With `keep`, the signed `.ipa` and zipped dSYMs are left in that folder, as `ipa` and
`dsyms`, for a step that stores them. It doesn't queue behind other work on the Mac: the runner takes
one job at a time, and minirun's own builds go on beside it. Set `timeout-minutes` on the job.

Do a practice run first. Without `app-id`, `issuer-id` and `key-id` it doesn't contact App Store
Connect at all. Apps with an entitlements file, extensions, an App Clip or a watch app aren't
supported yet, and it says so instead of signing them wrong.

**Sharing the Mac with Claude.** The runner takes one job at a time, but jobs run alongside
Claude's sessions on the same simulators, Xcode and disk. Jobs that go through the action above
are kept apart from Claude's sessions by minirun. A job that runs its own `xcodebuild` should act
like any other session (see [Several sessions at once](#several-sessions-at-once)): get its own simulator with
`boot_simulator {label: "ci/<run id>"}` or `xcrun simctl create`, pass that UDID as `device` on
every minirun call or `-destination id=<UDID>` to `xcodebuild`, and shut it down or delete it at the
end. Don't rely on "the booted simulator", and don't run `simctl shutdown all` or `erase all`:
those reach the simulators Claude and your viewer are using.

**Status and uninstall.**

```bash
./scripts/github-runner.sh status              # service state and GitHub's view of each runner
./scripts/github-runner.sh stop you/app        # take no jobs until started again (or the next login)
./scripts/github-runner.sh start you/app
./scripts/github-runner.sh uninstall you/app   # stops the service, deregisters, deletes the folder
```

When the Mac is asleep or offline, jobs for `[self-hosted, macOS, minirun]` wait in the queue.
GitHub-hosted runners (`runs-on: macos-26`) remain the fallback; keep a hosted job, or switch
`runs-on` back, for anything that can't wait.

## Costs (Cloudflare free plan)

Workers, one SQLite Durable Object and KV all fit in the free tier for one person. Streaming
uses Durable Object requests: each frame and its acknowledgement count as 1/20 of a request.
H.264 only sends frames while the screen changes, so a still screen costs almost nothing and
scrolling at 30 fps costs about 3 requests per second. That works out to many hours of viewing a
day within the free 100k requests. The viewer stops streaming when its tab is hidden.

Shared media uses KV's free 1 GB and 1,000 writes a day; with the defaults (500 MB, 7 days) it
stays well inside both.

## Limitations (v0.1)

- One Mac per Worker deployment. Simulators and macOS apps only for UI control (physical devices are planned).
- Each branch keeps its own checkout and build folder. Delete old ones from `~/minirun/workspaces`
  to free disk space.
- The Mac and the Worker must be updated together: the viewer's per-simulator streams need both.
  `./scripts/install.sh` updates the Worker too when this Mac deployed it.
- `type_text` types US-keyboard characters. For other text, use `set_pasteboard` and paste.
- The live view runs at up to 30 fps. Viewers that join, or fall too far behind, wait for the
  next keyframe, which the Mac sends on request.

## Development

```bash
swift test                       # MiniRunKit unit tests (any platform)
./scripts/build-frameworks.sh    # macOS: FBSimulatorControl into Vendor/
swift build && ./scripts/smoke-test.sh   # macOS: boots a simulator and drives a fixture app
./scripts/install-app.sh --build-only --with-daemon "$(swift build --show-bin-path)"   # macOS: the app (cd App && xcodegen for Xcode)
cd worker && npm ci && npm test  # Worker tests (OAuth flow, relay, viewer) in workerd
cd worker && npm run bundle      # rebuild worker/dist after changing the Worker; commit it
cd worker && npm run e2e:webrtc  # WebRTC live view in Playwright's Chromium, with wrangler dev and a page playing the Mac
```

`worker/dist` is the prebuilt Worker that `minirun worker deploy` uploads, along with a manifest
generated from `wrangler.jsonc`. CI fails if it doesn't match the source. `worker/setup.sh` still
deploys with wrangler, for working on the Worker itself.

Releases: bump `MiniRun.version` (`Sources/MiniRunKit/Version.swift`), `MARKETING_VERSION` in
`App/project.yml` and `VERSION` in `worker/src/version.ts` (then `npm run bundle`), add a section
for it to `CHANGELOG.md`, and merge. When `main`'s version has no tag yet, the Release workflow
builds the app and publishes a GitHub Release with `minirun-<version>.zip` and that changelog
section as its notes, which creates the `v<version>` tag. Pushing a tag or creating a release by
hand works too.

CI runs all of the above on GitHub's macOS runners. If a run fails, the logs are pushed to the
`ci-logs` branch.

## Credits

Simulator control builds on [AXe](https://github.com/cameroncooke/AXe) by Cameron Cooke and
[idb](https://github.com/facebook/idb) by Meta, both MIT licensed. See `THIRD_PARTY_NOTICES.md`.
