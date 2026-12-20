// Copyright © 2026 Junior Nkana Bassi. Licensed under GPL-3.0; see LICENSE.md.

import Foundation
import Synchronization

/// One finished update action for the app at `appPath`.
struct UpdateHistoryEntry: Codable, Equatable, Sendable {
  var date = Date()
  let appPath: String
  let bundleIdentifier: String
  /// The version and build when the action started.
  let versionNumber: String?
  let buildNumber: String?
  /// What was on disk after the attempt; a failure applies only while this is still there.
  let resultBundleIdentifier: String?
  let resultVersionNumber: String?
  let resultBuildNumber: String?
  let outcome: UpdateOutcome
  /// For a hand-off: where to, why, whether anything opened. Missing in records written
  /// before 0.7.0, which are read conservatively (nothing is claimed to have opened).
  var handOff: HandOffNote?
  /// Who asked for it (a raw control caller such as `mcp-claude-code-…`, `upkeep` for automatic
  /// updates); nil means the person at the window. Missing in records before 0.11.0.
  var caller: String?
  /// Other callers whose identical request attached to the same job.
  var followers: [String]?

  init(
    before: App.Bundle, after: App.Bundle?, outcome: UpdateOutcome, handOff: HandOffNote? = nil
  ) {
    self.handOff = handOff
    appPath = before.fileURL.path
    bundleIdentifier = before.bundleIdentifier
    versionNumber = before.version.versionNumber
    buildNumber = before.version.buildNumber
    resultBundleIdentifier = after?.bundleIdentifier
    resultVersionNumber = after?.version.versionNumber
    resultBuildNumber = after?.version.buildNumber
    self.outcome = outcome
  }

  /// Same path, product and full version as the bundle left by the attempt.
  func describes(_ bundle: App.Bundle) -> Bool {
    appPath == bundle.fileURL.path && resultBundleIdentifier == bundle.bundleIdentifier
      && resultVersionNumber == bundle.version.versionNumber
      && resultBuildNumber == bundle.version.buildNumber
  }
}

/// Append-only JSON lines in Application Support, so outcomes survive list reloads and relaunches.
final class UpdateHistoryStore: Sendable {
  /// Same root as the transaction journal: UPKEEP_HOME, a temporary folder under tests, so
  /// test runs never write Junior's real history (they did on 6 Nov 2026).
  static let shared: UpdateHistoryStore = {
    let environment = ProcessInfo.processInfo.environment
    let root: URL
    if let home = environment["UPKEEP_HOME"], !home.isEmpty {
      root = URL(fileURLWithPath: home)
    } else if environment["XCTestConfigurationFilePath"] != nil
      || NSClassFromString("XCTestCase") != nil
    {
      root = FileManager.default.temporaryDirectory.appendingPathComponent("UpkeepTestJournal")
    } else {
      root = UpkeepIdentityMigration.root(
        in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
    }
    return UpdateHistoryStore(fileURL: root.appendingPathComponent("history.jsonl"))
  }()

  /// Posted after the record and cache are committed and the history lock is released.
  static let didRecordNotification = Notification.Name("Upkeep.UpdateHistoryStore.didRecord")
  static let entryKey = "entry"

  let fileURL: URL
  /// Upkeep entry per app path, loaded from disk on first use.
  private let latest = Mutex<[String: UpdateHistoryEntry]?>(nil)

  init(fileURL: URL) { self.fileURL = fileURL }

  func record(_ entry: UpdateHistoryEntry) {
    var entry = entry
    // A finished job hands its callers to the record; setting changes name their own caller.
    if !entry.outcome.isSettingChange, let job = AgentActivity.shared.finish(entry.appPath) {
      entry.caller = entry.caller ?? job.starter.caller
      if !job.followers.isEmpty { entry.followers = job.followers.map(\.caller) }
    }
    latest.withLock { cache in
      if cache == nil { cache = Self.load(from: fileURL) }
      if !entry.outcome.isSettingChange { cache?[entry.appPath] = entry }
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      guard var line = try? encoder.encode(entry) else { return }
      line.append(0x0A)
      try? FileManager.default.createDirectory(
        at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      if let handle = try? FileHandle(forUpdating: fileURL) {
        defer { try? handle.close() }
        // Terminate a torn last line from a crash so this entry stays on its own line.
        if let end = try? handle.seekToEnd(), end > 0 {
          try? handle.seek(toOffset: end - 1)
          if (try? handle.read(upToCount: 1)) != Data([0x0A]) { line.insert(0x0A, at: 0) }
          _ = try? handle.seekToEnd()
        }
        try? handle.write(contentsOf: line)
      } else {
        try? line.write(to: fileURL)
      }
    }
    NotificationCenter.default.post(
      name: Self.didRecordNotification, object: self, userInfo: [Self.entryKey: entry])
  }

  func latestEntry(for appURL: URL) -> UpdateHistoryEntry? {
    latest.withLock { cache in
      if cache == nil { cache = Self.load(from: fileURL) }
      return cache?[appURL.path]
    }
  }

  /// Every recorded entry, newest first, read from disk (a torn last line is skipped).
  func entries(limit: Int) -> [UpdateHistoryEntry] {
    latest.withLock { _ in
      guard let data = try? Data(contentsOf: fileURL) else { return [] }
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      return data.split(separator: 0x0A).reversed().lazy
        .compactMap { try? decoder.decode(UpdateHistoryEntry.self, from: $0) }
        .prefix(limit).map { $0 }
    }
  }

  func latestEntries() -> [UpdateHistoryEntry] {
    latest.withLock { cache in
      if cache == nil { cache = Self.load(from: fileURL) }
      return cache.map { Array($0.values) } ?? []
    }
  }

  private static func load(from url: URL) -> [String: UpdateHistoryEntry] {
    guard let data = try? Data(contentsOf: url) else { return [:] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    var entries = [String: UpdateHistoryEntry]()
    // A torn final line from a crash is skipped rather than discarding the history.
    for line in data.split(separator: 0x0A) {
      if let entry = try? decoder.decode(UpdateHistoryEntry.self, from: line),
        !entry.outcome.isSettingChange
      {
        entries[entry.appPath] = entry
      }
    }
    return entries
  }
}

/// A recorded outcome that should keep showing as an error on the row.
struct UpdateOutcomeError: LocalizedError, Sendable {
  let outcome: UpdateOutcome

  init?(outcome: UpdateOutcome) {
    switch outcome {
    case .failed, .needsQuit, .needsPermission: self.outcome = outcome
    case .updated, .noChange, .handedOff, .uninstalled, .settingChanged: return nil
    }
  }

  var errorDescription: String? {
    switch outcome {
    case .failed(let reason, _): reason
    case .needsQuit: "The app did not quit when Upkeep asked, so it was not updated. It may have ignored the request (some menu bar apps do) or be waiting on a save prompt. Quit it yourself, then try again."
    case .needsPermission(let kind) where kind == "administrator":
      "This update needs administrator rights: the app belongs to another account, or Homebrew needs your password (Upkeep copies the brew command for you)."
    case .needsPermission:
      "The last attempt was blocked by App Management. Allow Upkeep in System Settings → Privacy & Security → App Management, then Retry."
    case .updated, .noChange, .handedOff, .uninstalled, .settingChanged: nil
    }
  }
}
