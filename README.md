# Upkeep

Upkeep 0.12.0 uses the `com.juniornkanabassi.Upkeep` identity, the Upkeep Xcode project and schemes, and the `upkeep` command. Settings and history migrate on first launch. App Management, helper approval and notification permissions must be granted again. See [identity migration](docs/Identity-migration.md). The old `updater` command alias is no longer installed.

Upkeep is a macOS app that finds and installs updates for the apps on a Mac, whether they came from the App Store, Sparkle feeds or Homebrew. It targets macOS 26 and later and is a personal project by Junior Nkana Bassi; it has no public releases yet.

It is based on [Latest](https://github.com/mangerlahn/Latest) by Max Langer and the [Ertyoii fork](https://github.com/Ertyoii/Latest) of it, and is licensed under [GPL-3.0](LICENSE.md). Upstream and dependency notices are retained, and the full GPL and Sparkle notices are available offline in Help → Licenses.

![Upkeep](upkeep.png)

## Development

Requires Xcode 26.5 or later and `ripgrep`. Development and CI use `main`; CI uses Xcode 26.6. Open the `Upkeep` scheme in `Upkeep.xcodeproj`, or run:

```sh
brew install ripgrep
./script/build_and_run.sh
./script/test.sh
./script/check.sh # full offscreen UI, integration, light/dark snapshots and grid gate
./script/format.sh --check
./script/lint.sh
```

`build_and_run.sh --help` lists launch, debugger, and logging options. Add `--signed` after a mode for an Apple Development build; the App Store installation helper requires the app and helper to share a valid signing identity.

`test.sh` runs script regressions, architecture checks, and the **unhosted** `Upkeep Unit Tests` target under `xctest`. Set `UPKEEP_BUILD_DIR` (for example `/private/tmp/upkeep-build/test`) to keep build products out of iCloud-synced folders. It compiles the same production domain, snapshot, progress-presentation, and bounded-executor sources directly into the test bundle. It has no application dependency or `TEST_HOST`: `main.swift`, SwiftUI scenes, live discovery, and network services are outside its source membership. Preference tests use disposable suites, and filesystem tests use temporary fixtures. Focus a function with `-only-testing:'Upkeep Unit Tests/VersionParserTest/testBuildNumberParsing'`. Coverage is opt-in with `--coverage`; run `./script/format.sh` to apply the pinned formatting rules.

`lint.sh` downloads and verifies the pinned SwiftLint 0.65.1 portable binary on first use, then runs the focused correctness rules in `.swiftlint.yml` with warnings treated as failures. Formatting stays with Apple `swift-format`; naming and length preferences are not lint gates. Literal release-note regexes have a documented, scoped `force_try` exception.

`./script/lint.sh --analyze` makes fresh isolated unsigned builds of both schemes and reports unused-declaration candidates as advisory warnings. It compiles hosted, unhosted, and opt-in audit callers without running tests or opening apps. Confirmed runtime, binding, and cross-module false positives have documented declaration-level exceptions; new findings require review before deletion. `unused_import` is disabled because SourceKit reports circular references in the conditional audit on Swift 6.4; analyzer errors still fail the command. CI runs formatting, strict lint, declaration analysis, and the existing test gates, preserving analysis/build logs under `build/`.

`./script/test.sh --integration` runs the application-hosted `Upkeep Tests` target in a background host: platform adapters, service lifecycles, storage, offscreen layout, and WebKit compatibility. The host suppresses production startup and activation. Focus it with `--integration -only-testing:'Upkeep Tests/UpdateQueueTest'`. `./script/test.sh --ui` selects hosted production-window, input, accessibility, and screenshot checks; their windows stay transparent and the app stays inactive. These instantiate production views/scenes in the host; this project has no external XCUIAutomation target. `--all` runs unit, integration, then UI checks sequentially. Benchmarks and live catalog audits keep their separate commands.

In Xcode, choose the `Upkeep Unit Tests` scheme for app-free tests. The `Upkeep` scheme defaults to the `UpkeepIntegration` test plan; select `UpkeepUI` explicitly for invisible window checks. Dedicated benchmark plans preserve the Release runners. CI runs all three correctness lanes. For another host OS, see [testing on macOS 26](docs/macos26-testing.md).

Both test bundles compile the shared `Tests/TestOffscreen` guard. It makes ordered-in windows transparent and click-through and blocks application activation before tests begin. Hosted tests also install the invisible-window observer before constructing scenes. Input fixtures deliver events within the test process without activating another app. Existing appearance references remain unchanged. WindowServer capture checks explicitly skip because fully transparent windows cannot supply those frames; native input checks skip when the inactive host cannot acquire a local key window. Offscreen rendering, direct control tests and event-independent checks still run.

Apple documents [`TEST_HOST`](https://developer.apple.com/documentation/xcode/build-settings-reference) as the executable receiving an injected test bundle and supports [test plans](https://developer.apple.com/documentation/xcode/organizing-tests-to-improve-feedback) for different workflows. The source-membership split is this repository's engineering choice: a library is unnecessary for these independent sources, and retaining hosted tests preserves actual platform integration. Apple recommends [Swift Testing for new Swift unit/integration tests](https://developer.apple.com/documentation/xcode/adding-tests-to-your-xcode-project); existing XCTest coverage remains supported. [Swift Testing supports incremental coexistence](https://github.com/swiftlang/swift-testing), so changing assertion frameworks is independent of removing the app host. Apple's [testing guidance](https://developer.apple.com/videos/play/wwdc2018/417/) also emphasizes fast, isolated behavior checks alongside fewer integration/UI checks.

## Reading the code

The [development guide](docs/Development.md) gives a reading order, design rationale, and links to Swift and SwiftUI guidance.

| Directory | Responsibility |
| --- | --- |
| `Upkeep/App` | Assembly, scenes, commands, and lifecycle |
| `Upkeep/Domain` | Immutable app metadata and version rules |
| `Upkeep/Features` | SwiftUI presentation and feature state |
| `Upkeep/Services` | Discovery, update checking, and release notes |
| `Upkeep/Platform` | AppKit, WebKit compatibility, update sources, and installers |
| `Upkeep/Support` | Preferences, presentation helpers, and shared infrastructure |
| `Tests` | Behavior, integration, visual, and performance contracts |
| `script` | Local build, validation, measurement, and audit commands |

SwiftUI owns the scenes, search, rows, settings, and detail controls. macOS 26 and 27 share `UpdatesScrollList`, including row geometry, selection, keyboard navigation, and context menus. A small AppKit bridge keeps section headers pinned in the native table; the table owns scrolling and hit testing. Release notes use WebKit for text selection and scrolling; native services and window hooks remain at platform boundaries.

Discovery publishes apps promptly while update providers run. During a scan, visible apps share the neutral Installed Apps section and retain their previous/discovery order as versions and dates resolve. Apps with unresolved update sources show Checking rather than an unsupported indicator. Completed scans apply the usual sections and displayed-date sorting once. Search and explicit preferences remain usable, refresh retains known results until replaced, and selection stays attached to the installed path. Remote release-note catalog refresh runs alongside discovery using the bundled catalog initially. Keyboard selection updates the detail header immediately and waits for selection to settle before hashing and loading notes; mouse selection loads notes immediately.

List visibility lives in View → Show: Needs You, Up to Date, Other Apps and Ignored. The existing saved choices and keyboard shortcuts are retained. The menu bar uses the same Ready to Update and Needs You groups as the sidebar; its badge counts only updates with a known newer version.

## Background, menu bar and permissions

Each watched folder has a recursive FSEvents stream with a 2 second latency. A change inside a known app re-reads only that app; a new or removed app rescans the folder. Upkeep checks on launch, after wake and on a timer (Settings: off, 1, 4, 12 or 24 hours; 4 by default), skips a check while one runs, and installs nothing on its own except the apps the person set to update automatically (closed ones, after each finished check). After each check it records the waiting updates; after a background or folder-triggered check (not a manual one) it posts one summary notification for updates it has not announced before, asking for permission the first time. The menu bar item (it can be hidden in Settings) shows the waiting count and list, Update All with the window's rules, Check for Updates, Open Upkeep and Quit; while it shows, closing the window leaves Upkeep running. Settings → Permissions shows App Management, the update helper, notifications and Full Disk Access, each with its state and a button to its System Settings pane. A failure recorded as needing App Management offers Open Settings next to Retry; the refusal shows as history ("Last attempt was blocked by App Management"), not as the current state. Casks that need administrator rights run `brew upgrade --cask` in a background tab of the Rex session `agents` (one tab for several, included in Update All but never in automatic or agent updates). When brew's `sudo` needs the Mac password it runs Upkeep's askpass script, and Upkeep asks for it in its own password box; the password answers that one request and is never saved. Without Rex, Upkeep copies the command and opens Terminal.

## Updating applications

Features call `AppUpdating`; platform adapters own the update mechanism. Sparkle is pinned through Swift Package Manager. Native Mac App Store apps update within Upkeep; macOS 26.1+ uses a privileged helper. Wrapped iOS apps open the App Store. Before downloading, Upkeep verifies signing, approval, and a live response from the bundled helper. Legacy helper registrations migrate to one stable fork-specific launchd label, rebuilding their parent-app association without resetting other background items. Migration and repair share the same active-installation protections. An unreachable or outdated daemon gets one registration refresh followed by bounded readiness checks. A persistent setup sheet offers repair, System Settings approval, cancellation, and an App Store fallback; pending updates resume only after readiness succeeds. Readiness is checked again when a queued update starts. Helper refresh is blocked while Upkeep is installing another app, and an installation is never automatically replayed after a lost connection.

If a Sparkle app declines to quit, the update stays active and its Retry control sends another quit request. Save your work before retrying. Installation remains protected from cancellation once Sparkle takes over.

Signed standalone bundle replacement supports Docker Desktop, Telegram Desktop, Zed, Chrome, Bruno, 1Password, and Delta. Homebrew downloads require the expected bundle identifier and cask. Each install fetches fresh metadata, verifies available checksums, signing identity, architecture, and minimum OS, and keeps the original until replacement succeeds. Running apps require confirmation to quit and reopen; package installers and companion services use separate paths. Discord updates open Discord's native updater, which manages its host-version database and cached bundles together; replacing only its application bundle can trigger a rollback on launch.

Obsidian's installed version comes from its ASAR payload; Delta's comes from validated metadata in its main executable, since its plist and bundled CLI can report older versions. Obsidian public payload updates verify the vendor checksum and RSA signature. Early-access preferences are respected: authenticated updates open Obsidian, and incompatible launchers open the official installer page. Ghostty uses its official Sparkle feed.

## Appearance snapshots

`./script/test.sh --integration` writes light and dark fixture PNGs for the main content,
detail states, Settings tabs, About and Licences to `$UPKEEP_BUILD_DIR/snapshots`
(default `build/snapshots`). The runner forwards this path to the test host.
Direct Xcode runs render the same checks without saving PNGs unless `UPKEEP_BUILD_DIR` is set.
The main-window fixture uses the production split view and detail surface with disposable data.
The full council gate is `./script/check.sh`: it runs all three test lanes, requires all 30
surfaces in both appearances, and rejects incomplete or corrupt snapshot output.
Every test host uses a disposable home and control-data directory; filesystem fixtures own unique temporary paths. Design rules are in [docs/DESIGN.md](docs/DESIGN.md). Offscreen captures cannot establish active-window
appearance or keyboard behaviour. Keep existing visual baselines until a same-system
original/candidate comparison has been reviewed.

## Command line and AI assistants

Upkeep includes an `upkeep` command and an MCP server so Claude, Codex and other assistants can use it. Both talk to the running app over a socket in `~/Library/Application Support/Upkeep/control.sock` that only your own user account can open. If Upkeep is closed, a command starts it in the background with no window. Every action goes through the same scheduler as the window, so the window shows a job started from the command line as it runs.

`install.sh` links the command into `~/.local/bin`. By hand:

```sh
mkdir -p ~/.local/bin
ln -s "/Applications/JuniorOS Apps/Upkeep.app/Contents/Helpers/upkeep" ~/.local/bin/upkeep
```

```sh
upkeep --help                      # every command; upkeep <command> --help for one
upkeep --version                   # upkeep 1.1.2 (add --json for {"ok": true, "data": {name, version}})
upkeep list --updates              # apps with an update waiting
upkeep check --refresh             # check now and wait for the result
upkeep update com.example.App      # or a path, or all; prints a job id
upkeep status <job-id>             # waiting, running, updated, noChange, failed, needsQuit…
upkeep history --limit 10
```

Add `--json` for one line of JSON: `{"version": 1, "ok": true, "data": {…}}` on success, `{"version": 1, "ok": false, "code": "…", "message": "…"}` on failure. Exit codes: 0 ok, 1 Upkeep refused or failed, 2 usage, 3 Upkeep is not running and could not be started, 4 the sandbox blocks the socket, 5 busy or timed out (`not_ready`, `busy`, `timeout`).

- A second request for an app that is already updating gets the same job id back as `inProgress`. Jobs that share a tool (brew, msupdate, the App Store helper) wait their turn and show as `waiting`.
- Apps that update somewhere else (App Store page, Creative Cloud, a Terminal command, a Chrome relaunch) come back as `handOff` with the place named. Only `update <app> --allow-handoff` opens it, and that also covers a job that falls back to a hand-off while it runs (an App Store install that cannot prove its target, a Sparkle item that turned informational). `update all` never hands off.
- A running app is quit only after you click Quit and Update in Upkeep's prompt. If nobody answers within five minutes, or you cancel, the job ends as `needsQuit` and nothing changes.
- Jobs the window started can be looked up by the job id `upkeep list` shows.
- Just after Upkeep starts, commands that need the first check (`list --updates`, `update`) answer `not_ready` for a short while; retry. A list taken while a check runs says `checking`.
- `list` gives each app's `availability`: `available`, `current` (only after a check that succeeded and could compare versions), `checking`, `error` (with the check's error) or `unknown`. Where only the vendor's app knows (Adobe), the command prints "check in Creative Cloud" instead of a version.
- `handedOff` means Upkeep opened the other updater. `handOff` means it did not: the reply names where to update and why, and suggests `--allow-handoff` only when that would open it.
- A request retried with the same `--request-id` within five minutes acts once and gets the first answer again. Nothing is ever sent or published.

To connect the built-in MCP server to Claude Code:

```sh
claude mcp add -s user upkeep -- "/Applications/JuniorOS Apps/Upkeep.app/Contents/Helpers/upkeep" mcp
```

For Codex, add this to `~/.codex/config.toml`:

```toml
[mcp_servers.upkeep]
command = "/Applications/JuniorOS Apps/Upkeep.app/Contents/Helpers/upkeep"
args = ["mcp"]
tool_timeout_sec = 180
```

The tools (`list`, `check`, `update`, `status`, `history`, `configure`, `uninstall_preview`, `uninstall_confirm`) come from `upkeep mcp-manifest`, so they always match the command. `upkeep mcp-manifest` prints the tool array as `initialize` clients see it (also with `--json`, as in 1.0.3). `upkeep mcp-catalogue --json` prints `{"ok": true, "data": {name, version, tools}}` with the 2026-07-28 tools. Both work offline.

## Apps from the Homebrew catalogue

Apps the Homebrew catalogue knows but brew did not install can be updated by Upkeep itself, only when every rule holds; otherwise they keep their own route (usually "open the app"):

1. Exactly one catalogue entry names the app's bundle ID as identifier evidence (an app artifact, `uninstall quit:` or zap path). Name-only matches and duplicates keep their route.
2. That entry, fetched fresh before deciding and again before installing, has one `app` artifact (plus optional zap and a quit of this app), no other dependencies than macOS or architecture, a real version and a real SHA-256, and an HTTPS download.
3. The download's SHA-256 matches; it is a zip, disk image or tar archive with exactly one outer app with the same bundle ID.
4. The new app passes strict signature checks including embedded code, macOS Gatekeeper (`spctl`) accepts it, its Team ID equals the installed app's, and it is newer.
5. Its folder is writable without an administrator and no other copy of the app is on the Mac, checked again after staging and after the quit prompt, right before replacement. Discord keeps its own updater.

The original stays until the new app verifies, and is put back on any failure.

Under the rules above, two catalogue entries that are channels of one product (`notion` and `notion@beta`) are told apart only when the installed copy names its channel (in its bundle ID, name or version); a plain release with no channel word takes the plain cask. A cask without a published checksum (`sha256 :no_check`) installs only from the vendor's own domain and only when every trust check passes.

## Interrupted updates

Every route that moves or clones an app (direct downloads, Sparkle, Homebrew with its Caskroom record, vendor tools, the App Store helper) first writes a record to `~/Library/Application Support/Upkeep/transactions/` and keeps the original in `~/Library/Application Support/Upkeep/Backups/` (or a `.Upkeep Backups` folder beside the app when it is on another volume). The record is flushed at each step and removed once the attempt settles. At launch, before the window, the CLI or MCP can start anything, Upkeep waits for any installer named in a record to stop (the row says it is recovering, and jobs on that app or tool wait), then puts things right: a missing or damaged app gets its original back, a verified new version keeps it and drops the backup, and anything unclear keeps both copies and says where they are.

## Release notes

`Upkeep/Resources/UpkeepReleaseNotes.json` supplies version-matched offline notes inherited from the Ertyoii fork. Upkeep does not update itself yet: it has no appcast or public key configured, and no menu item that opens a releases page.

Notes can load even if update checking fails. A failed or metadata-only source falls back to the vendor catalog. Notes target the available update or installed version; broad-version and latest-section fallbacks retain a degraded quality rating. Preparation, display, and new cache entries share immutable semantic text; older RTF caches use a narrow compatibility reader. Only genuine, nonempty notes are reused from the rendered cache; degraded fallbacks are retried so a recovered source can replace them.

```sh
./script/audit_release_notes.sh
./script/audit_release_notes.sh --installed
./script/audit_release_notes.sh --catalog /path/to/cask.json
```

The default audit is offline. Live audits save reports and HTML under `build/` and use an isolated cache. `audit_release_note_coverage.sh` checks source routes, not whether the remote notes are usable.

## Performance and visual checks

```sh
./script/benchmark_complexity.sh
./script/benchmark_app.sh current
```

Optional Release benchmarks measure data processing, startup, selection, release notes, and memory. Compare results on the same hardware and workload. Reports and test output go under `build/`.

The UI lane checks keyboard navigation, focus, selection, scrolling, accessibility, and appearance. Performance measurements supplement these behavior checks.

Tests keep every window transparent and click-through and never activate an app. Real-app checks launch the binary directly with `--agent-screen`, which also suppresses notification prompts and banners. Visual tests capture the inactive production window with offline data. Images in `build/production-visuals/main-window-scene` compare pixel-for-pixel with same-host originals in `build/production-visual-reference/main-window-scene`; the test skips explicitly when originals are absent. Preserve those originals and their provenance. The macOS 26 [component references](Tests/VisualBaselines/macos-26/README.md) are checked in separately.

Build products, logs, and captures can be regenerated. Keep visual references and any configured macOS 26 VM when cleaning `build/`.

## Build and install

```sh
./build.sh              # signed Release build, verified, zipped into ../Outputs/Upkeep-<version>.zip
./install.sh            # installs into /Applications/JuniorOS Apps (override with UPKEEP_INSTALL_ROOT)
```

Both use the Apple Development identity for team M6L2VW4W5Z and build under `/private/tmp/upkeep-build`. `build.sh` also checks that the helper launch constraint names that team. The install helper reads the team from the `DEVELOPMENT_TEAM` build setting through `UpkeepTeamIdentifier` in both Info.plists, and the two helper launchd plists in `UpdateInstaller/` hard-code it (launch constraints cannot use substitution).

## Licence

Based on [Latest by Max Langer and contributors](https://github.com/mangerlahn/Latest) and the [Ertyoii fork](https://github.com/Ertyoii/Latest). Modifications © 2026 Junior Nkana Bassi; upstream and dependency notices are retained. Full GPL and Sparkle notices are available offline in Help → Licenses.

Distributed under [GPL version 3](LICENSE.md). Binary distributions must include corresponding source. This software comes without warranty.

The MCP server is built into the Swift CLI and needs no Node installation. It negotiates
2025-11-25 or 2025-06-18 through `initialize` exactly as before, returns structured results, and accepts cancellation of waits.

It also speaks MCP 2026-07-28 to clients that send `server/discover` or put the version and capabilities in each request's `_meta` (Claude Code 2.1.331 does; Codex 0.171 uses `initialize`). Those requests are stateless, carry `resultType`, use the new error numbers (-32602 for unknown resources and tasks, -32021 for a missing client capability, -32022 for an unsupported version) and have `ttlMs` and `cacheScope` on discovery, lists and reads. On that path the server adds two extensions:

- Skills (`io.modelcontextprotocol/skills`): `skills/list`, `skills/get` and `resources/read` serve one `skill://upkeep/SKILL.md`, the safe order for agents (check, update, status with wait, preview before `uninstall_confirm`). Its SHA-256 digest and size are computed from the bytes served.
- Tasks (`io.modelcontextprotocol/tasks`): only for a client that declares it, an `update` of one app that starts or joins its job returns a task whose id is that job id. `tasks/get` maps waiting and running to `working`, a cancelled job to `cancelled`, and every other ending to `completed` with the usual tool result inside. `tasks/cancel` is the window's Stop, refused unless the same caller started the job, and ignored once installing has begun. Ownership belongs to the MCP server process, so after it restarts the task can still be polled but not cancelled; use the app's Stop instead. `update all`, hand-offs and every other tool still answer at once. Clients without the extension see no change.

Since 1.1.0 both eras report the app's own version as `serverInfo` (it was "1"). On the 2026-07-28 path every tool has a `title`, and `check` and `configure` are marked destructive and open-world, because a finished check runs the automatic updates the person turned on and `configure` can turn them on. Since 1.1.2 the `initialize` catalogue, `upkeep mcp-manifest`, the CLI help and the skill say the same; before that they kept 1.0.3's "Never installs". On the 2026-07-28 path a request carrying either `_meta` key must carry both (-32602 otherwise, for every method), `arguments` that are not an object (null included) are -32602, and a bad field is `isError` naming the field and the fix; none of these reach the app. The legacy path answers exactly as before. `zsh script/agent-conformance.sh <built Upkeep.app/Contents/Helpers/upkeep>` runs the shared JuniorOS conformance harness against a fake socket, with the baseline recaptured at 1.1.2 for those description changes only.

Uninstall stays preview then confirm; the server does not ask for confirmation through elicitation, because hosts such as the Agent SDK cancel elicitation requests. `script/mcp_selftest.py <upkeep binary>` checks both eras against a fake app socket.
Use `upkeep status <job> --wait 50` to await an update. `check` waits at most 50 seconds
(default 45) and returns `checking: true` when more time is needed. Cancelling a wait
never cancels an already accepted update.

`list` is compact by default; use `--full` for source details. `--kind app|driver|all`
selects the item kind.
`upkeep set <target> --ignore on|off` changes the same bundle-id preference as the GUI, and `--auto on|off` turns Update automatically on or off for that copy (MCP `configure` with `ignored` and `autoUpdate`). Automatic updates are off by default and only offered for apps Upkeep installs itself; after each check, switched-on apps that are closed go through the same scheduler as Update All. Ignoring an app turns its automatic updates off. The window credits agent changes ("Turned on by Claude at 11:05. Undo") and History records them.
MCP uses `configure {target, ignored, autoUpdate}`, `list {updatesOnly, fields: "full"}` and
`status {jobId, wait}`.
Exit codes: 0 success, 1 refused/failed, 2 usage, 3 app unavailable,
4 socket blocked by sandbox, 5 busy/timeout (retryable).

## Uninstall preview and confirmation

```sh
upkeep uninstall /path/to/Example.app --dry-run
upkeep uninstall /path/to/Example.app --confirm TOKEN
```

Add `--with-data` to the preview to select Application Support and container data;
they are unselected by default. Confirmation must use the same selection. Preview
tokens are tied to their caller, expire after 10 minutes and allow one attempt.
MCP exposes `uninstall_preview {target, with_data}` and `uninstall_confirm {token}`.
The person must approve the exact preview before confirmation. The server sends an
advisory `anthropic/requiresUserInteraction` hint, but the real gate is the client's own
per-tool approval: leave `uninstall_confirm` on "ask" in Claude Code. For Codex, add:

```toml
[mcp_servers.upkeep.tools.uninstall_confirm]
approval_mode = "prompt"
```

Files go to the Bin, never permanent deletion. Root-owned items use one macOS
administrator prompt before any service is stopped or file is moved. Cancelling
or denying it leaves all items in place and returns the items needing admin rights.
Services are stopped before any files move; individual file failures are reported
per item. Running apps, Upkeep, Apple system apps and apps in
`/Applications/JuniorOS Apps` are refused. With another installed copy, only the
selected app bundle is included. Paths are revalidated before removal. Per-item
results and `uninstall.log` record what happened; a removed app records `uninstalled`
in history. Leftover matching is adapted from [Mole](https://github.com/tw93/Mole)
(GPL-3.0-or-later). The GUI uninstall sheet is a later round.

## Drivers and companion apps

Discovery includes audio drivers in `/Library/Audio/Plug-Ins/HAL`, activated extension
bundles in `/Library/SystemExtensions`, and legacy kernel extensions in
`/Library/Extensions`. Driver rows include their vendor, path and parent where known.
Extensions associated with a discovered host app use that app's version and say
"Updates with" the host. Legacy kernel extensions have no automatic update route.
Known helpers, uninstallers and SDK sample apps carry a `parent` in control output
and cannot be updated independently.

ARK's available version is the newest `arkinstaller` embedded in a discovered
Rogue Amoeba app. Its update runs through the shared queue and one macOS administrator
prompt. The privileged command validates a private copy of the installer against
Rogue Amoeba's signature before running `install --silent`; success requires the
installed driver's version to increase. Audio applications may briefly lose sound.
Blackmagic Resolve and Desktop Video use Blackmagic's version catalogue and hand off
to its download page. Desktop Video's drivers follow the package version; installation
and macOS extension approval remain with the user. Edits' HTML consent response is
reported explicitly instead of as a malformed feed.
