// Copyright © 2026 Junior Nkana Bassi. Licensed under GPL-3.0; see LICENSE.md.

import AppKit
import Synchronization
import XCTest

@testable import Upkeep

final class ReplacementTransactionTest: XCTestCase {
  /// Failure injection after the swap restores the original byte-for-byte and leaves no backup.
  func testFailedDestinationChecksRestoreTheOriginalByteForByte() throws {
    let injections = ["wrong team", "wrong signature", "wrong version", "won't launch", "wrong id"]
    for injection in injections {
      let root = try disposableDirectory()
      let original = try FixtureApp.make(in: root, version: "1.0")
      let before = try FixtureApp.digest(original)
      let stage = root.appendingPathComponent(".stage")
      try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
      let candidate = try FixtureApp.make(
        in: stage, name: "Fixture",
        identifier: injection == "wrong id" ? "com.example.other" : FixtureApp.identifier,
        version: injection == "wrong version" ? "1.0.5" : "1.1",
        launches: injection != "won't launch")
      if injection == "wrong signature" {
        // Modify the signed executable after signing; the plist stays valid.
        let executable = try FileHandle(
          forWritingTo: candidate.appendingPathComponent("Contents/MacOS/Fixture"))
        try executable.seekToEnd()
        try executable.write(contentsOf: Data([0]))
        try executable.close()
      }
      var identity = try BundleIdentity.read(at: original, validate: false)
      if injection == "wrong team" {
        identity = BundleIdentity(
          bundleIdentifier: identity.bundleIdentifier, teamIdentifier: "TEAMA12345",
          shortVersion: identity.shortVersion, bundleVersion: identity.bundleVersion)
      }
      XCTAssertThrowsError(
        try DownloadUpdateOperation.replaceItem(
          at: original, with: candidate, backupDirectory: stage
        ) { url in
          try AppDownloadUpdateOperation.verifyInstalled(
            at: url, original: identity,
            expectedVersion: Version(versionNumber: "1.1", buildNumber: "1.1"),
            requiresTeam: injection == "wrong team", launchProbe: FixtureApp.launchProbe)
        }, injection
      ) { error in
        XCTAssertTrue(error is ReplacementError, "\(injection): \(error)")
      }
      XCTAssertEqual(try FixtureApp.digest(original), before, injection)
      XCTAssertFalse(ReplacementTransaction.needsRecovery(stage), injection)
    }
  }

  func testVerifiedReplacementDiscardsTheBackup() throws {
    let root = try disposableDirectory()
    let original = try FixtureApp.make(in: root, version: "1.0")
    let stage = root.appendingPathComponent(".stage")
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
    let candidate = try FixtureApp.make(in: stage, version: "1.1")
    let expected = try FixtureApp.digest(candidate)
    let identity = try BundleIdentity.read(at: original, validate: false)
    try DownloadUpdateOperation.replaceItem(at: original, with: candidate, backupDirectory: stage) {
      try AppDownloadUpdateOperation.verifyInstalled(
        at: $0, original: identity,
        expectedVersion: Version(versionNumber: "1.1", buildNumber: "1.1"),
        requiresTeam: false, launchProbe: FixtureApp.launchProbe)
    }
    XCTAssertEqual(try FixtureApp.digest(original), expected)
    XCTAssertFalse(ReplacementTransaction.needsRecovery(stage))
  }

  /// The App Store helper path: PackageKit replaces the bundle in place, so the original is
  /// cloned aside first and put back if the result is not the same signed product.
  func testInPlaceInstallerFailureRestoresTheClonedOriginal() throws {
    let root = try disposableDirectory()
    let target = try FixtureApp.make(in: root, version: "1.0")
    let before = try FixtureApp.digest(target)
    let staging = root.appendingPathComponent("staging")
    let payload = root.appendingPathComponent("payload")
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
    let other = try FixtureApp.make(in: payload, identifier: "com.example.impostor", version: "2.0")
    let identity = try BundleIdentity.read(at: target, validate: false)
    XCTAssertThrowsError(
      try ReplacementTransaction.perform(
        at: target, backupDirectory: staging, copyingOriginal: true,
        install: {
          XCTAssertTrue(
            FileManager.default.fileExists(atPath: target.path), "original stays in place")
          try FileManager.default.removeItem(at: target)
          try FileManager.default.copyItem(at: other, to: target)
        },
        verify: { _ = try identity.verifyReplacement(at: $0, requiresTeam: false) }))
    XCTAssertEqual(try FixtureApp.digest(target), before)
    XCTAssertFalse(ReplacementTransaction.needsRecovery(staging))
  }

  /// Sol R1 + R2: the helper's App Store sequence keeps the original until the installer
  /// wrote this URL, the receipt exists, and the version is newer and at least the expected
  /// one. Every failure, including the receipt step, restores the original byte-for-byte.
  func testAppStorePackageInstallVerifiesVersionAndReceiptBeforeDiscardingTheBackup() throws {
    let scenarios: [(name: String, installs: String, expected: String, receiptFails: Bool)] = [
      ("below expected version", "1.1", "1.2", false),
      ("downgrade", "0.9", "0.9", false),
      ("unchanged", "1.0", "1.0", false),
      ("receipt write fails", "1.2", "1.2", true),
    ]
    for scenario in scenarios {
      let root = try disposableDirectory()
      let app = try FixtureApp.make(in: root, version: "1.0")
      let before = try FixtureApp.digest(app)
      let staging = root.appendingPathComponent("staging")
      try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
      let payload = try FixtureApp.make(
        in: root.appendingPathComponent("payload"), version: scenario.installs)
      XCTAssertThrowsError(
        try AppStorePackageInstall.perform(
          appURL: app, staging: staging, expectedVersion: scenario.expected, requiresTeam: false,
          runInstaller: {
            try FileManager.default.removeItem(at: app)
            try FileManager.default.copyItem(at: payload, to: app)
            return [app.standardizedFileURL.path]
          },
          writeReceipt: { receipt in
            if scenario.receiptFails { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.createDirectory(
              at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("receipt".utf8).write(to: receipt)
          }), scenario.name)
      XCTAssertEqual(try FixtureApp.digest(app), before, scenario.name)
      XCTAssertFalse(ReplacementTransaction.needsRecovery(staging), scenario.name)
    }

    // The installer registering a different copy is not an install of this URL.
    let root = try disposableDirectory()
    let app = try FixtureApp.make(in: root, version: "1.0")
    let staging = root.appendingPathComponent("staging")
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    XCTAssertThrowsError(
      try AppStorePackageInstall.perform(
        appURL: app, staging: staging, expectedVersion: "1.1", requiresTeam: false,
        runInstaller: { ["/Applications/Fixture.app"] }, writeReceipt: { _ in }))

    // Success: new version, receipt present, backup gone.
    let payload = try FixtureApp.make(in: root.appendingPathComponent("payload"), version: "1.2")
    try AppStorePackageInstall.perform(
      appURL: app, staging: staging, expectedVersion: "1.2", requiresTeam: false,
      runInstaller: {
        try FileManager.default.removeItem(at: app)
        try FileManager.default.copyItem(at: payload, to: app)
        return [app.standardizedFileURL.path]
      },
      writeReceipt: { receipt in
        try FileManager.default.createDirectory(
          at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("receipt".utf8).write(to: receipt)
      })
    XCTAssertEqual(try BundleIdentity.read(at: app, validate: false).shortVersion, "1.2")
    XCTAssertFalse(ReplacementTransaction.needsRecovery(staging))
  }

  @MainActor
  func testAppThatRefusesToQuitIsNeverReplacedOrReopened() async throws {
    let root = try disposableDirectory()
    let app = try FixtureApp.make(in: root, version: "1.0")
    let before = try FixtureApp.digest(app)
    let quitRequests = Mutex(0)
    let reopened = Mutex(0)
    let lifecycle = AppLifecycle(
      runningApps: { url in
        XCTAssertEqual(url, app)
        // Receives the quit request but stays open, as with a save prompt left unanswered.
        return [.init(terminate: { quitRequests.withLock { $0 += 1 } }, isTerminated: { false })]
      },
      confirmQuit: { _ in true },
      reopen: { _ in reopened.withLock { $0 += 1 } },
      timeout: .milliseconds(300))
    do {
      try await lifecycle.withApplicationClosed(at: app, name: "Fixture") {
        XCTFail("A running app must not be replaced")
      }
      XCTFail("Expected the refusal to cancel the update")
    } catch AppDownloadError.applicationStillRunning {}
    XCTAssertEqual(quitRequests.withLock { $0 }, 1)
    XCTAssertEqual(reopened.withLock { $0 }, 0)
    XCTAssertEqual(try FixtureApp.digest(app), before)

    // Declining the quit prompt sends no quit request at all.
    let declined = AppLifecycle(
      runningApps: { _ in
        [.init(terminate: { XCTFail("Declined quit must not terminate") }, isTerminated: { false })]
      },
      confirmQuit: { _ in false }, reopen: { _ in XCTFail("Never quit, never reopened") })
    do {
      try await declined.withApplicationClosed(at: app, name: "Fixture") { XCTFail("No install") }
      XCTFail("Expected cancellation")
    } catch is CancellationError {}
  }

  /// The app quitting by other means while the prompt is up closes the prompt and the update
  /// carries on as if confirmed. The prompt here never answers, as on an unattended Mac.
  @MainActor
  func testAppQuitElsewhereClosesThePromptAndInstalls() async throws {
    let root = try disposableDirectory()
    let app = try FixtureApp.make(in: root, version: "1.0")
    let quitElsewhere = Mutex(false)
    let promptClosed = Mutex(false)
    let installed = Mutex(false)
    let reopened = Mutex(0)
    let lifecycle = AppLifecycle(
      runningApps: { _ in [.init(terminate: {}, isTerminated: { quitElsewhere.withLock { $0 } })] },
      confirmQuit: { _ in
        try? await Task.sleep(for: .seconds(60))
        promptClosed.withLock { $0 = Task.isCancelled }
        return false
      },
      reopen: { _ in reopened.withLock { $0 += 1 } })
    Task {
      try? await Task.sleep(for: .milliseconds(300))
      quitElsewhere.withLock { $0 = true }
    }
    let start = ContinuousClock.now
    try await lifecycle.withApplicationClosed(at: app, name: "Fixture") {
      installed.withLock { $0 = true }
    }
    XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
    XCTAssertTrue(promptClosed.withLock { $0 }, "The prompt is closed, not left on screen")
    XCTAssertTrue(installed.withLock { $0 })
    XCTAssertEqual(reopened.withLock { $0 }, 1, "Reopened as after a confirmed quit")
  }

  /// Nobody answering within the limit is a decline (reported as needsQuit): the prompt is
  /// closed and the app is never asked to quit.
  @MainActor
  func testUnansweredPromptTimesOutWithoutQuitting() async throws {
    let root = try disposableDirectory()
    let app = try FixtureApp.make(in: root, version: "1.0")
    let promptClosed = Mutex(false)
    var lifecycle = AppLifecycle(
      runningApps: { _ in
        [.init(terminate: { XCTFail("Unanswered must not terminate") }, isTerminated: { false })]
      },
      confirmQuit: { _ in
        try? await Task.sleep(for: .seconds(60))
        promptClosed.withLock { $0 = Task.isCancelled }
        return false
      },
      reopen: { _ in XCTFail("Never quit, never reopened") })
    lifecycle.confirmTimeout = .milliseconds(200)
    do {
      try await lifecycle.withApplicationClosed(at: app, name: "Fixture") { XCTFail("No install") }
      XCTFail("Expected cancellation")
    } catch is CancellationError {}
    do {
      try await lifecycle.quit(at: app, name: "Fixture")
      XCTFail("Expected cancellation")
    } catch is CancellationError {}
    XCTAssertTrue(promptClosed.withLock { $0 })
  }

  /// Seen closed, then reopened before the quit: nobody agreed to quit the new copy, so it is
  /// never sent a quit request and nothing is installed.
  @MainActor
  func testAppReopenedAfterQuittingElsewhereIsNeverQuitWithoutAYes() async throws {
    let root = try disposableDirectory()
    let app = try FixtureApp.make(in: root, version: "1.0")
    let quitElsewhere = Mutex(false)
    let seenClosed = Mutex(false)
    let lifecycle = AppLifecycle(
      runningApps: { _ in
        if seenClosed.withLock({ $0 }) {
          return [.init(terminate: { XCTFail("Never agreed to quit") }, isTerminated: { false })]
        }
        guard quitElsewhere.withLock({ $0 }) else {
          return [.init(terminate: {}, isTerminated: { false })]
        }
        seenClosed.withLock { $0 = true }  // the next look finds it reopened
        return [.init(terminate: {}, isTerminated: { true })]
      },
      confirmQuit: { _ in
        try? await Task.sleep(for: .seconds(60))
        return false
      },
      reopen: { _ in XCTFail("Not quit by Upkeep, not reopened") })
    Task {
      try? await Task.sleep(for: .milliseconds(300))
      quitElsewhere.withLock { $0 = true }
    }
    do {
      try await lifecycle.withApplicationClosed(at: app, name: "Fixture") { XCTFail("No install") }
      XCTFail("Expected cancellation")
    } catch is CancellationError {}
  }

  /// Stop while the prompt is up closes it and quits nothing.
  @MainActor
  func testStopWhilePromptIsUpClosesItWithoutQuitting() async throws {
    let root = try disposableDirectory()
    let app = try FixtureApp.make(in: root, version: "1.0")
    let stopped = Mutex(false)
    let promptClosed = Mutex(false)
    let lifecycle = AppLifecycle(
      runningApps: { _ in
        [.init(terminate: { XCTFail("Stopped must not terminate") }, isTerminated: { false })]
      },
      confirmQuit: { _ in
        try? await Task.sleep(for: .seconds(60))
        promptClosed.withLock { $0 = Task.isCancelled }
        return false
      },
      reopen: { _ in XCTFail("Never quit, never reopened") }
    ).stopping { stopped.withLock { $0 } }
    Task {
      try? await Task.sleep(for: .milliseconds(300))
      stopped.withLock { $0 = true }
    }
    do {
      try await lifecycle.quit(at: app, name: "Fixture")
      XCTFail("Expected cancellation")
    } catch is CancellationError {}
    XCTAssertTrue(promptClosed.withLock { $0 })

    // A yes that arrives after Stop quits nothing either.
    let late = AppLifecycle(
      runningApps: { _ in
        [.init(terminate: { XCTFail("Stopped must not terminate") }, isTerminated: { false })]
      },
      confirmQuit: { _ in true }, reopen: { _ in }
    ).stopping { true }
    do {
      try await late.quit(at: app, name: "Fixture")
      XCTFail("Expected cancellation")
    } catch is CancellationError {}
  }

  /// The real prompt leaves the main actor free (this test's own main-actor sleep finishes
  /// while it is up; `runModal` would block it) and closes when its job stops. The test
  /// bundle keeps the panel invisible.
  @MainActor
  func testQuitPromptKeepsTheMainActorFreeAndClosesWhenStopped() async {
    let prompt: (NSWindow) -> Bool = { $0.isVisible && $0 is NSPanel && $0.title == "Upkeep" }
    let asking = Task { @MainActor in await QuitPrompt.ask("Fixture") }
    try? await Task.sleep(for: .milliseconds(300))
    XCTAssertTrue(NSApp.windows.contains(where: prompt), "The prompt panel is up")
    asking.cancel()
    let answer = await asking.value
    XCTAssertFalse(answer)
    XCTAssertFalse(NSApp.windows.contains(where: prompt), "The prompt panel is closed")
  }

  @MainActor
  func testLifecycleReopensOnlyAppsThatWereRunning() async throws {
    let root = try disposableDirectory()
    let app = try FixtureApp.make(in: root, version: "1.0")
    for wasRunning in [true, false] {
      let terminated = Mutex(false)
      let installed = Mutex(false)
      let reopened = Mutex(0)
      let lifecycle = AppLifecycle(
        runningApps: { _ in
          wasRunning
            ? [
              .init(
                terminate: { terminated.withLock { $0 = true } },
                isTerminated: { terminated.withLock { $0 } })
            ] : []
        },
        confirmQuit: { _ in
          XCTAssertTrue(wasRunning, "Only a running app is asked to quit")
          return true
        },
        reopen: { _ in reopened.withLock { $0 += 1 } })
      try await lifecycle.withApplicationClosed(at: app, name: "Fixture") {
        installed.withLock { $0 = true }
      }
      XCTAssertTrue(installed.withLock { $0 })
      XCTAssertEqual(reopened.withLock { $0 }, wasRunning ? 1 : 0)
    }
  }
}
