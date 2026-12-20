# Changelog

All notable changes to Upkeep. Versions are `MAJOR.MINOR.PATCH`; every release so far is α. The in-app notes in `Upkeep/Resources/UpkeepReleaseNotes.json` and the GitHub release notes (v1.0.1) say the same things in plainer words. Older history (Updater 0.1 to 0.12) is in the git tags.

## [Unreleased]

## [1.1.3] - 2026-12-20

α. Fixes the quit prompt freezing Upkeep. Tool names, commands, flags, JSON fields and exit codes are unchanged.

### Fixed

- The "Quit <App> to install its update?" prompt was `NSAlert.runModal()`, which stopped every other main-actor job until answered: the CLI and MCP timed out, other jobs queued behind it, and an app quit by other means left the prompt up and the job stuck. It is now a non-activating panel that waits without blocking, is key at once (first click counts with Upkeep in the background or over Screen Sharing), and closes when its job stops.
- While the prompt is up, Upkeep watches the app; if it quits by other means the prompt closes and the update carries on as if confirmed. No answer in 5 minutes still ends as needsQuit, and Upkeep still never force-quits.
- An app that ignores the quit request (menu bar apps such as SoundSource) is now reported by name in `status`, `history`, the window and History: "<App> ignored the request to quit".

## [1.1.2] - 2026-11-27

α. Corrects misleading agent guidance about checks. Tool names, commands, flags, JSON fields and exit codes are unchanged.

### Changed

- CLI and MCP (both eras): `check` no longer says it never installs. Its summary, `upkeep check --help`, `upkeep set --help`, the top-level help, `upkeep mcp-manifest` and the `initialize` catalogue now say that a finished check installs the waiting updates for closed apps the person set to update automatically. `set`/`configure` adds that turning auto on lets later checks download and replace that app. These are the descriptions the 2026-07-28 catalogue already used, so it is unchanged.
- MCP, `initialize` path and `upkeep mcp-manifest` (legacy-visible): `check` and `configure` now say `destructiveHint: true`, and `configure` says `openWorldHint: true`, as the 2026-07-28 catalogue already did. Hosts that gate destructive tools may now ask before `check` or `configure`. This closes the known gap noted in 1.1.0.
- Skill (`skill://upkeep/SKILL.md`): step 1 no longer says a check never installs; it says a finished check can replace apps set to update automatically. Its digest and size change accordingly.
- README: the background-check paragraph and the agent section no longer say Upkeep never installs on its own, and drop the stale line saying there is no per-app automatic-update setting.
- Not changed yet: Settings → General still says "Upkeep never installs on its own" under Check for updates. Correcting it needs new window snapshots and translations.
- `script/agent-conformance.baseline.json` and `script/mcp_legacy_baseline.json` recaptured for these deliberate changes only (see the final-fix report).

## [1.1.1] - 2026-11-27

α. Packaging only; the CLI and MCP contracts are unchanged from 1.1.0 apart from the version they report.

### Added

- Channel app icons (merged `channel-icons`): `build.sh` picks the orange alpha, light blue beta or white stable icon through `Scripts/channel-icon.sh` (`RELEASE_CHANNEL`/`APP_CHANNEL`, `UPKEEP_ALPHA`, `UPKEEP_BETA`; default stable). Conflicting channel and alpha or beta flags stop the build.

## [1.1.0] - 2026-11-27

α. A new agent interface, additive for existing callers: Codex 0.171 and other `initialize` clients get the same replies as 1.0.3 apart from the version and the new fields noted below.

### Added

- MCP: MCP 2026-07-28 beside `initialize` (2025-06-18, 2025-11-25). Requests that send `server/discover` or put the protocol version or client capabilities in `_meta` are served statelessly, with `resultType`, `ttlMs`/`cacheScope` (one hour, public, on the static discovery, lists and reads) and `io.modelcontextprotocol/serverInfo` in each result's `_meta`. Clients on `initialize` see no change.
- MCP: skills extension serving one `skill://upkeep/SKILL.md` (list, get, read; SHA-256 digest and size from the served bytes).
- MCP: tasks extension, only for clients that declare it. `update` of one app returns a task whose id is its job id; `tasks/cancel` stops it until installing begins, only for the server process that started it. After the MCP server restarts a task can be polled but no longer cancelled (use Stop in Upkeep).
- MCP: on the 2026-07-28 path every tool has a `title`.
- CLI: `upkeep --version` prints `upkeep 1.1.0`; with `--json`, `{"ok": true, "data": {"name": "upkeep", "version": "1.1.0"}}`. Works offline.
- CLI: new `upkeep mcp-catalogue --json` prints `{"ok": true, "data": {"name", "version", "tools"}}` with the 2026-07-28 tools. `upkeep mcp-manifest`, with or without `--json`, still prints the 1.0.3 tool array; all existing help text and every other command are byte-identical to 1.0.3.
- `script/agent-conformance.sh` runs the shared JuniorOS conformance harness on a built helper against a fake control socket, with a baseline captured from main 52ab226. `script/mcp_selftest.py` covers the new behaviour below.

### Changed

- MCP: `serverInfo.version` is the app's version (was the constant "1") in both eras. Callers that compared it to "1" must not.
- MCP: on the 2026-07-28 path (and in `upkeep mcp-catalogue`), `check` and `configure` say `destructiveHint: true` and `openWorldHint: true`. The `check` description no longer says it never installs: it says a finished check installs the waiting updates for closed apps set to update automatically. `configure` adds that turning auto on lets later checks replace that app. The `initialize` catalogue and `upkeep mcp-manifest` keep the 1.0.3 hints and descriptions, so hosts already running these tools unattended see no change; those legacy hints are a known gap.
- MCP: on the 2026-07-28 path, a request with either `_meta` key must carry both (-32602 for every method, never run as legacy); `arguments` that are not an object, null included, are -32602; a bad field is `isError` naming the field and how to fix it. None of these reach the app. The legacy path keeps its shipped answers.

## [1.0.3] - 2026-11-19

### Changed

- When a Homebrew update needs the Mac password, Upkeep asks for it in its own password box (sudo's askpass hook, one-time key) and the update carries on in the background. The password is passed to Homebrew for that update only and never saved.

## [1.0.2] - 2026-11-19

### Changed

- Homebrew updates that need a password run in a background Rex tab instead of asking for a command to be pasted into Terminal. Update All includes them; automatic updates and agents still leave them for the person.

## [1.0.1] - 2026-11-15

### Fixed

- An old Updater folder holding only a lock file, left by an outdated CLI or MCP client, no longer hides Upkeep from agents; it is cleared on launch.

## [1.0.0] - 2026-11-15

### Added

- One place for every app, driver and extension: Updates, Needs You, All Apps, Drivers & Extensions and History.
- Uninstall with leftovers after a preview, keeping sign-ins and personal data unless ticked.
- Per-app automatic updates and Ignore, with a note when an agent changed them.
- CLI: `upkeep` checks, updates, uninstalls (preview, then a single-use caller-bound token) and changes settings.
- MCP: the Swift MCP server inside the CLI (`upkeep mcp`) with the same commands as tools.
- Adobe apps follow Creative Cloud; drivers such as Rogue Amoeba ARK and Blackmagic Desktop Video are tracked.
