// Copyright © 2026 Junior Nkana Bassi. Licensed under GPL-3.0; see LICENSE.md.

import Foundation

/// Answers the control socket. Every action goes through the same services as the window
/// (`AppUpdating`, Update All's eligibility, the scheduler's dedup, locks and history), so the GUI
/// shows automation-started jobs live and there is no second update path.
@MainActor
final class ControlService {
  struct Dependencies {
    var apps: @MainActor () -> [App]
    var isChecking: @MainActor () -> Bool
    /// The first discovery and the first full check since launch have both finished.
    var initialCheckFinished: @MainActor () -> Bool
    var startCheck: @MainActor (_ refresh: Bool) -> Void
    var updateAllCandidates: @MainActor () -> [App]
    var updateAll: @MainActor () -> Void
    var updating: any AppUpdating
    var history: UpdateHistoryStore?
    /// Why the scheduler holds jobs back (an unreadable recovery record).
    var heldBecause: @MainActor () -> [String] = { UpdateQueue.shared.heldBecause }
    /// How long a command waits for readiness before answering not_ready.
    var readinessWait: Duration = .seconds(20)
    var setIgnored: (@MainActor (Bool, App) -> Void)? = nil
    /// Ignore and Update automatically, with the caller recorded; preferred over `setIgnored`.
    var preferences: AppPreferences? = nil
    var activity = AgentActivity.shared
  }

  private let dependencies: Dependencies
  /// Who started the jobs started here; the scheduler knows every job, this only adds a name.
  private var callers = [String: String]()
  private var startedHere = [String]()
  var uninstall: UninstallService?

  init(_ dependencies: Dependencies) { self.dependencies = dependencies }

  func handle(_ request: ControlRequest) async -> ControlResponse {
    let args = request.args
    switch request.command {
    case "list":
      let updatesOnly = Self.flag(args["updates"])
      // Versions are only known once the first check has run; names after discovery.
      if let notReady = await ready(needsCheck: updatesOnly) { return notReady }
      guard ["app", "driver", "all"].contains(args["kind"] ?? "app") else {
        return .failure("usage", "Unknown kind.")
      }
      return list(
        updatesOnly: updatesOnly, full: Self.flag(args["full"]), kind: args["kind"] ?? "app")
    case "check": return await check(args)
    case "update":
      if let notReady = await ready(needsCheck: true) { return notReady }
      return update(args, caller: request.caller)
    case "status": return await statusWaiting(args)
    case "cancel": return cancel(jobID: args["job"] ?? "", caller: request.caller)
    case "set": return configure(args, caller: request.caller)
    case "uninstall_preview", "uninstall_confirm":
      return await uninstallRequest(request)
    case "history": return history(limit: Int(args["limit"] ?? "") ?? 20)
    case "askpass":
      // Only for brew runs Upkeep started (see Askpass); never cached or logged.
      guard let casks = Askpass.casks(for: args["key"] ?? "") else {
        return .failure("askpass_refused", "No Homebrew update is waiting for a password.")
      }
      guard let password = Askpass.askPassword(for: casks) else {
        return .failure("cancelled", "The password request was cancelled.")
      }
      return ControlResponse(ok: true, data: ["password": .string(password)])
    default:
      return .failure(
        "unknown_command", "Unknown command \(request.command). Run `upkeep --help`.")
    }
  }

  // MARK: Readiness

  /// Waits (bounded) for discovery, and for the first check when versions matter. A cold
  /// start from the CLI answers not_ready instead of an empty or stale list.
  private func ready(needsCheck: Bool) async -> ControlResponse? {
    func isReady() -> Bool {
      needsCheck
        ? dependencies.initialCheckFinished()
        : !dependencies.apps().isEmpty || dependencies.initialCheckFinished()
    }
    let deadline = ContinuousClock.now + dependencies.readinessWait
    while !isReady(), ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(100))
    }
    guard !isReady() else { return nil }
    return ControlResponse(
      ok: false, code: "not_ready",
      message: "Upkeep is still running its first check since launch. Retry in a few seconds.",
      data: ["retryable": .bool(true)])
  }

  // MARK: Commands

  private func list(updatesOnly: Bool, full: Bool, kind: String) -> ControlResponse {
    let apps = dependencies.apps()
      .filter { kind == "all" || $0.bundle.kind.rawValue == kind }
      .filter { !updatesOnly || (($0.updateAvailable || $0.availabilityUnknown) && !$0.isIgnored) }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    var data: [String: JSONValue] = [
      "apps": .array(
        apps.map { app in
          guard !full, let object = describe(app).objectValue else { return describe(app) }
          let fields: Set<String> = [
            "name", "bundleId", "path", "installed", "available", "availability", "capability",
            "jobId", "handOffLabel", "ignored", "autoUpdate", "kind", "parent",
          ]
          return .object(object.filter { fields.contains($0.key) })
        }), "count": JSONValue(apps.count),
    ]
    // A check in progress means some versions may still change.
    if dependencies.isChecking() { data["checking"] = .bool(true) }
    return ControlResponse(ok: true, data: data)
  }

  private func check(_ args: [String: String]) async -> ControlResponse {
    let joined = dependencies.isChecking()
    if !joined { dependencies.startCheck(Self.flag(args["refresh"])) }
    let timeout = min(max(Double(args["wait"] ?? "") ?? 45, 0), 50)
    let deadline = Date().addingTimeInterval(timeout)
    while dependencies.isChecking(), Date() < deadline {
      try? await Task.sleep(for: .milliseconds(250))
    }
    let finished = !dependencies.isChecking()
    let waiting = dependencies.apps().filter { $0.updateAvailable && !$0.isIgnored }.count
    return ControlResponse(
      ok: true,
      message: finished
        ? "Check finished: \(waiting) update\(waiting == 1 ? "" : "s") available."
        : "The check is still running; run `upkeep status` later.",
      data: [
        "checking": .bool(!finished), "finished": .bool(finished), "joined": .bool(joined),
        "updatesAvailable": JSONValue(waiting),
      ])
  }

  private func update(_ args: [String: String], caller: String) -> ControlResponse {
    guard let target = args["target"], !target.isEmpty else {
      return .failure("usage", "Name an app by bundle id or path, or use all.")
    }
    let apps = dependencies.apps()
    if target == "all" { return updateAll(apps, caller: caller) }
    let matches =
      target.hasPrefix("/")
      ? apps.filter {
        $0.fileURL.standardizedFileURL.path == URL(fileURLWithPath: target).standardizedFileURL.path
      }
      : apps.filter { $0.bundleIdentifier == target }
    guard let app = matches.first else {
      return .failure(
        "not_found", "No app at \(target) or with that bundle id. Run `upkeep list`.")
    }
    guard matches.count == 1 else {
      // Identity is the file URL: two copies of one bundle id are two different targets.
      return ControlResponse(
        ok: false, code: "ambiguous",
        message: "\(matches.count) copies have bundle id \(target); name one by path.",
        data: ["paths": .array(matches.map { .string($0.fileURL.path) })])
    }
    let result = start(app, allowHandOff: Self.flag(args["allow-handoff"]), caller: caller)
    return ControlResponse(ok: true, data: ["results": .array([.object(result)])])
  }

  private func updateAll(_ apps: [App], caller: String) -> ControlResponse {
    var results = [JSONValue]()
    for app in apps where app.updateAvailable && !app.isIgnored {
      if let id = dependencies.updating.jobID(for: app.identifier) {
        dependencies.activity.attach(app.fileURL.path, caller: caller)
        results.append(
          .object(entry(app, "inProgress", ["jobId": .string(id), "state": state(of: app)])))
      }
    }
    let candidates = dependencies.updateAllCandidates()
    // Update All never hands off, not even from inside a job (an App Store gate fallback).
    ExternalHandOff.$allowed.withValue(false) { dependencies.updateAll() }
    for app in candidates {
      guard let id = dependencies.updating.jobID(for: app.identifier) else {
        results.append(.object(notStarted(app)))
        continue
      }
      remember(id, caller: caller)
      dependencies.activity.started(app.fileURL.path, by: caller)
      results.append(
        .object(entry(app, "started", ["jobId": .string(id), "state": state(of: app)])))
    }
    let handOffs = apps.filter {
      $0.updateAvailable && !$0.isIgnored && $0.capability == .handOff
    }
    results += handOffs.map { .object(entry($0, "handOff", ["label": .string(Self.label($0))])) }
    return ControlResponse(ok: true, data: ["results": .array(results)])
  }

  private func start(_ app: App, allowHandOff: Bool, caller: String) -> [String: JSONValue] {
    let updating = dependencies.updating
    if let id = updating.jobID(for: app.identifier) {
      // One job per app: this caller gets the running job's result.
      dependencies.activity.attach(app.fileURL.path, caller: caller)
      return entry(app, "inProgress", ["jobId": .string(id), "state": state(of: app)])
    }
    guard app.isActionable else { return entry(app, "upToDate", [:]) }
    switch app.capability {
    case .unsupported: return entry(app, "unsupported", [:])
    case .handOff where !allowHandOff:
      // Opening the App Store, Terminal or Creative Cloud is for a person to choose.
      return handOffEntry(app)
    case .handOff, .install, .vendorTool: break
    }
    // The policy travels with the job, so a fallback inside it opens nothing either.
    ExternalHandOff.$allowed.withValue(allowHandOff) { updating.update(app) }
    guard let id = updating.jobID(for: app.identifier) else {
      if app.capability == .handOff, allowHandOff {
        return entry(app, "handedOff", ["label": .string(Self.label(app))])
      }
      return notStarted(app)
    }
    remember(id, caller: caller)
    dependencies.activity.started(app.fileURL.path, by: caller)
    return entry(app, "started", ["jobId": .string(id), "state": state(of: app)])
  }

  /// Nothing was queued. If the route turned into a hand-off meanwhile (the App Store's
  /// manual preference) say so; otherwise the window has the reason.
  private func notStarted(_ app: App) -> [String: JSONValue] {
    if app.capability == .handOff { return handOffEntry(app) }
    return entry(
      app, "notQueued",
      ["message": "Not started. App Store updates may need the update helper; open Upkeep."])
  }

  private func handOffEntry(_ app: App) -> [String: JSONValue] {
    entry(
      app, "handOff",
      [
        "label": .string(Self.label(app)),
        "message": "Updates through \(Self.label(app)). Pass --allow-handoff to open it.",
      ])
  }

  private func uninstallRequest(_ request: ControlRequest) async -> ControlResponse {
    guard let uninstall else { return .failure("unsupported", "Uninstall service is unavailable.") }
    do {
      let target = request.args["target"]
      let matches =
        target.map { target in
          dependencies.apps().filter { $0.fileURL.path == target || $0.bundleIdentifier == target }
        } ?? []
      if target != nil && matches.count != 1 {
        return .failure(
          matches.isEmpty ? "not_found" : "ambiguous",
          "Name one installed app by its absolute path.")
      }
      let data: [String: JSONValue]
      if request.command == "uninstall_preview" {
        guard let app = matches.first else { return .failure("usage", "Name the app to preview.") }
        data = try uninstall.preview(
          app: app.fileURL, withData: Self.flag(request.args["with-data"]), caller: request.caller)
      } else {
        guard let token = request.args["token"] else {
          return .failure("usage", "Provide the preview token.")
        }
        data = try await uninstall.confirm(
          token: token, app: matches.first?.fileURL,
          withData: request.args["with-data"].map { Self.flag($0) }, caller: request.caller)
      }
      if data["ok"] == .bool(false) {
        return ControlResponse(
          ok: false, code: "uninstall_failed",
          message: data["message"]?.stringValue
            ?? "Some selected items could not be removed. See the per-item results.", data: data)
      }
      return ControlResponse(ok: true, data: data)
    } catch let error as ControlError { return .failure(error.code, error.message) } catch {
      return .failure("uninstall_failed", error.localizedDescription)
    }
  }

  private func configure(_ args: [String: String], caller: String) -> ControlResponse {
    let ignore = args["ignore"]
    let auto = args["auto"]
    guard let target = args["target"], ignore != nil || auto != nil,
      [ignore, auto].allSatisfy({ $0 == nil || ["on", "off"].contains($0!) })
    else {
      return .failure("usage", "Use set <target> --ignore on|off and/or --auto on|off.")
    }
    let matches = dependencies.apps().filter {
      $0.bundleIdentifier == target || $0.fileURL.path == target
    }
    guard let app = matches.first else { return .failure("not_found", "No matching app.") }
    guard matches.count == 1 else { return .failure("ambiguous", "Name a copy by absolute path.") }
    guard let preferences = dependencies.preferences else {
      guard auto == nil, let ignore, let setIgnored = dependencies.setIgnored else {
        return .failure("unsupported", "App settings are unavailable.")
      }
      setIgnored(ignore == "on", app)
      return ControlResponse(
        ok: true,
        data: ["bundleId": .string(app.bundleIdentifier), "ignored": .bool(ignore == "on")])
    }
    do {
      // Ignore first: turning it on switches automatic updates off.
      if let ignore { try preferences.set(.ignore, ignore == "on", for: app, caller: caller) }
      let current = dependencies.apps().first { $0.identifier == app.identifier } ?? app
      if let auto { try preferences.set(.autoUpdate, auto == "on", for: current, caller: caller) }
    } catch { return .failure("unsupported", error.message) }
    let current = dependencies.apps().first { $0.identifier == app.identifier } ?? app
    return ControlResponse(
      ok: true,
      data: [
        "bundleId": .string(app.bundleIdentifier), "path": .string(app.fileURL.path),
        "ignored": .bool(current.isIgnored), "autoUpdate": .bool(preferences.autoUpdates(current)),
      ])
  }

  private func statusWaiting(_ args: [String: String]) async -> ControlResponse {
    let deadline = ContinuousClock.now + .seconds(min(max(Double(args["wait"] ?? "") ?? 0, 0), 50))
    while true {
      let response = status(jobID: args["job"])
      let running: Bool
      if let job = response.data?["job"]?.objectValue {
        running = ["running", "waiting"].contains(job["state"]?.stringValue ?? "")
      } else {
        running = response.ok && dependencies.isChecking()
      }
      if !running || ContinuousClock.now >= deadline || Task.isCancelled { return response }
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  private func status(jobID: String?) -> ControlResponse {
    guard let jobID, !jobID.isEmpty else {
      let waiting = dependencies.apps().filter { $0.updateAvailable && !$0.isIgnored }.count
      let active = dependencies.apps().compactMap {
        dependencies.updating.jobID(for: $0.identifier)
      }
      let recent = startedHere.suffix(20).reversed().filter { !active.contains($0) }
      var data: [String: JSONValue] = [
        "checking": .bool(dependencies.isChecking()), "updatesAvailable": JSONValue(waiting),
        "jobs": .array((active + recent).compactMap(describeJob)),
      ]
      let held = dependencies.heldBecause()
      if !held.isEmpty { data["held"] = .array(held.map(JSONValue.string)) }
      return ControlResponse(ok: true, data: data)
    }
    guard let job = describeJob(jobID) else {
      return .failure("not_found", "No job \(jobID) since Upkeep started.")
    }
    return ControlResponse(ok: true, data: ["job": job])
  }

  /// The window's Stop for a job this caller started (MCP tasks/cancel). Once an install
  /// commits the operation ignores it and finishes, so status may still end as updated.
  private func cancel(jobID: String, caller: String) -> ControlResponse {
    guard let job = dependencies.updating.job(withID: jobID) else {
      return .failure("not_found", "No job \(jobID) since Upkeep started.")
    }
    // Several agents at once: nobody stops a job someone else (or the window) started.
    guard callers[jobID] == caller else {
      return .failure(
        "forbidden_caller",
        "Job \(jobID) was started by \(callers[jobID] ?? "the Upkeep window"); only that caller can stop it."
      )
    }
    if job.state != nil, let app = dependencies.apps().first(where: { $0.identifier == job.appURL })
    {
      dependencies.updating.cancel(app)
    }
    return status(jobID: jobID)
  }

  private func history(limit: Int) -> ControlResponse {
    let entries = dependencies.history?.entries(limit: min(max(limit, 1), 500)) ?? []
    let formatter = ISO8601DateFormatter()
    return ControlResponse(
      ok: true,
      data: [
        "entries": .array(
          entries.map { entry in
            let name = URL(fileURLWithPath: entry.appPath).deletingPathExtension()
              .lastPathComponent
            return .object(
              Self.compact(
                [
                  "date": .string(formatter.string(from: entry.date)), "name": .string(name),
                  "path": .string(entry.appPath), "bundleId": .string(entry.bundleIdentifier),
                ].merging(
                  Self.report(entry.outcome, handOff: entry.handOff, label: nil, name: name)
                ) { $1 }))
          })
      ])
  }

  // MARK: Jobs

  private func remember(_ id: String, caller: String) {
    callers[id] = caller
    startedHere.append(id)
    if startedHere.count > 200 { callers[startedHere.removeFirst()] = nil }
  }

  /// Any job id the scheduler handed out, including the window's own jobs.
  private func describeJob(_ id: String) -> JSONValue? {
    guard let job = dependencies.updating.job(withID: id) else { return nil }
    let app = dependencies.apps().first { $0.identifier == job.appURL }
    let name = app?.name ?? job.appURL.deletingPathExtension().lastPathComponent
    var object: [String: JSONValue] = [
      "jobId": .string(id), "path": .string(job.appURL.path), "name": .string(name),
      "caller": JSONValue(callers[id]),
    ]
    if let state = job.state {
      object["state"] = Self.state(state)
    } else if let record = job.record {
      object.merge(Self.result(record, label: app.map(Self.label), name: name)) { $1 }
    }
    return .object(Self.compact(object))
  }

  /// A recorded outcome decides. Without one nothing changed: a declined or unanswered quit
  /// prompt is needsQuit, a cancel is cancelled.
  private static func result(_ record: UpdateJobRecord, label: String?, name: String)
    -> [String: JSONValue]
  {
    if let outcome = record.outcome {
      return Self.report(outcome, handOff: record.handOff, label: label, name: name)
    }
    if record.quitDeclined {
      return [
        "state": "needsQuit",
        "message": "Nothing changed: the quit prompt was declined or not answered in time.",
      ]
    }
    if record.cancelled {
      return ["state": "cancelled", "message": "The update was cancelled; nothing changed."]
    }
    if let failure = record.failure { return ["state": "failed", "message": .string(failure)] }
    return ["state": "finished", "message": "The job ended without a recorded outcome."]
  }

  // MARK: Formatting

  private func describe(_ app: App) -> JSONValue {
    // Adobe-style apps: Upkeep cannot see the available version, so it is not invented.
    let (availability, availabilityNote) = Self.availability(
      of: app, checking: dependencies.isChecking())
    return .object(
      Self.compact([
        "name": .string(app.name), "bundleId": .string(app.bundleIdentifier),
        "kind": .string(app.bundle.kind.rawValue),
        "parent": JSONValue(app.bundle.parent),
        "vendor": JSONValue(app.bundle.vendor),
        "note": JSONValue(app.bundle.note),
        "path": .string(app.fileURL.path), "installed": JSONValue(Self.version(app.version)),
        "available": availability == "available" || availability == "current"
          ? JSONValue(app.remoteVersion.flatMap(Self.version)) : .null,
        "availability": .string(availability),
        "availabilityNote": JSONValue(availabilityNote),
        "updateAvailable": .bool(app.updateAvailable),
        "capability": .string(app.capability.rawValue),
        "handOffLabel": JSONValue(app.capability == .handOff ? Self.label(app) : nil),
        "ignored": app.isIgnored ? .bool(true) : .null,
        "autoUpdate": dependencies.preferences?.autoUpdates(app) == true ? .bool(true) : .null,
        // The route Upkeep chose; where it was found only when that differs.
        "source": .string(app.source.rawValue),
        "detectedBy": app.bundle.source == app.source ? .null : .string(app.bundle.source.rawValue),
        "jobId": JSONValue(dependencies.updating.jobID(for: app.identifier)),
      ]))
  }

  /// `current` only after a check that succeeded and compared; otherwise say what is known.
  static func availability(of app: App, checking: Bool) -> (String, String?) {
    if let error = app.error { return ("error", error.localizedDescription) }
    guard let remote = app.remoteVersion else { return (checking ? "checking" : "unknown", nil) }
    if app.availabilityUnknown { return ("unknown", "Only the vendor's app knows.") }
    if app.updateAvailable { return ("available", nil) }
    switch app.version.comparisonForUpdate(to: remote) {
    case .samePrecedence, .newer: return ("current", nil)
    case .older: return ("unknown", "A newer version needs a newer macOS.")
    case .unavailable: return ("unknown", "The versions cannot be compared.")
    }
  }

  private func entry(_ app: App, _ status: String?, _ extra: [String: JSONValue])
    -> [String: JSONValue]
  {
    Self.compact(
      ["name": .string(app.name), "path": .string(app.fileURL.path), "status": JSONValue(status)]
        .merging(extra) { $1 })
  }

  private func state(of app: App) -> JSONValue {
    Self.state(dependencies.updating.state(for: app.identifier))
  }

  private static func state(_ state: UpdateProgressState) -> JSONValue {
    switch state {
    case .none: "idle"
    case .pending: "waiting"
    case .initializing, .downloading, .extracting, .installing, .waitingForVendor: "running"
    case .waitingForQuit: "waitingForQuit"
    case .cancelling: "cancelling"
    case .error: "failed"
    }
  }

  /// One reading of an outcome for both `status` and `history`. handedOff only when something
  /// actually opened; otherwise where to go and why, suggesting --allow-handoff only when it
  /// would open that place. Records without a note (before 0.7.0) claim nothing opened.
  static func report(
    _ outcome: UpdateOutcome, handOff note: HandOffNote?, label: String?, name: String? = nil
  ) -> [String: JSONValue] {
    guard outcome == .handedOff else { return Self.outcome(outcome, label: label, name: name) }
    guard let note else {
      return [
        "state": "handOff", "label": JSONValue(label),
        "message":
          "Recorded before Upkeep kept hand-off details; it may not have opened anything.",
      ]
    }
    guard !note.opened else { return ["state": "handedOff", "label": .string(note.destination)] }
    return [
      "state": "handOff", "label": .string(note.destination), "reason": .string(note.reason),
      "message": .string(
        note.blockedByPolicy
          ? "Not opened: \(note.reason) Retry with --allow-handoff to open \(note.destination)."
          : "\(note.reason) Update it with \(note.destination)."),
    ]
  }

  private static func outcome(_ outcome: UpdateOutcome, label: String?, name: String?)
    -> [String: JSONValue]
  {
    switch outcome {
    case .updated(let from, let to): ["state": "updated", "from": .string(from), "to": .string(to)]
    case .noChange(let reason): ["state": "noChange", "message": JSONValue(reason)]
    case .needsPermission(let kind):
      [
        "state": "needsPermission", "permission": .string(kind),
        "message": JSONValue(UpdateOutcomeError(outcome: outcome)?.errorDescription),
      ]
    case .needsQuit:
      [
        "state": "needsQuit",
        "message": .string(
          "\(name ?? "The app") did not quit when Upkeep asked, so it was not updated. It may have ignored the request (some menu bar apps do) or be waiting on a save prompt. Quit it yourself, then try again."
        ),
      ]
    case .failed(let reason, let logPath):
      ["state": "failed", "message": .string(reason), "log": JSONValue(logPath)]
    case .uninstalled: ["state": "uninstalled"]
    case .settingChanged(let setting, let on):
      ["state": "settingChanged", "setting": .string(setting), "on": .bool(on)]
    case .handedOff: ["state": "handedOff", "label": JSONValue(label)]
    }
  }

  private static func label(_ app: App) -> String {
    if app.relaunchesToUpdate { return "a relaunch of \(app.name)" }
    if let name = app.externalUpdaterName { return name }
    switch app.source {
    case .appStore: return "the App Store"
    case .sparkle: return "the developer's website"
    default: return "the vendor's updater"
    }
  }

  private static func version(_ version: Version) -> String? {
    version.versionNumber ?? version.buildNumber
  }

  private static func compact(_ object: [String: JSONValue]) -> [String: JSONValue] {
    object.filter { $0.value != .null }
  }

  static func flag(_ value: String?) -> Bool { ["1", "true", "yes"].contains(value?.lowercased()) }
}
