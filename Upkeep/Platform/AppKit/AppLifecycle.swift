// Copyright © 2026 Junior Nkana Bassi. Licensed under GPL-3.0; see LICENSE.md.
// Extracted from DownloadUpdateOperation so every installer Upkeep drives shares one quit path.

import AppKit
import SwiftUI

/// Quits the app at an exact URL before an install and reopens it afterwards if it was
/// running. Quit is a polite request: the app keeps its save prompts, and Upkeep never
/// force-kills. If it refuses or times out, nothing is installed.
struct AppLifecycle: Sendable {
  struct RunningApp: Sendable {
    let terminate: @MainActor @Sendable () -> Void
    let isTerminated: @MainActor @Sendable () -> Bool
  }

  var runningApps: @MainActor @Sendable (URL) -> [RunningApp]
  /// Asks the person; must return false promptly when its task is cancelled.
  var confirmQuit: @MainActor @Sendable (_ appName: String) async -> Bool
  var reopen: @MainActor @Sendable (URL) -> Void
  var timeout: Duration = .seconds(20)
  /// Checked right before quitting or installing; false stops the job with nothing changed.
  var mayProceed: @MainActor @Sendable () -> Bool = { true }
  /// Launches the app and returns once macOS has, or throws its error.
  var launch: @MainActor @Sendable (URL) async throws -> Void = { url in
    _ = try await NSWorkspace.shared.openApplication(
      at: url, configuration: NSWorkspace.OpenConfiguration())
  }
  /// Nobody answering (a job started from the CLI while away) counts as Cancel, so the job
  /// ends as needsQuit instead of holding its tool lock for ever.
  var confirmTimeout: Duration = .seconds(300)
  /// The job was stopped: an open quit prompt closes and counts as no. Prompt only.
  var isStopped: @MainActor @Sendable () -> Bool = { false }

  enum QuitAnswer: Sendable { case yes, closedElsewhere, no }

  static let live = AppLifecycle(
    runningApps: { url in
      NSWorkspace.shared.runningApplications
        .filter { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }
        .map { app in
          RunningApp(terminate: { _ = app.terminate() }, isTerminated: { app.isTerminated })
        }
    },
    confirmQuit: { await QuitPrompt.ask($0) },
    reopen: { MacApplicationWorkspace.shared.openApplication(at: $0) })

  /// Asks without blocking the main actor, which also serves the CLI. The app quitting by
  /// other means closes the prompt; Stop or no answer in `confirmTimeout` counts as no. An
  /// immediate answer wins over the first look.
  @MainActor
  func confirm(at url: URL, name: String) async -> QuitAnswer {
    let ask = confirmQuit
    let limit = confirmTimeout
    let lifecycle = self
    return await withTaskGroup(of: QuitAnswer?.self, returning: QuitAnswer.self) { group in
      group.addTask { await ask(name) ? .yes : .no }
      group.addTask {
        while true {
          do { try await Task.sleep(for: .milliseconds(200)) } catch { return nil }
          let (stopped, closed) = await MainActor.run {
            (lifecycle.isStopped(), lifecycle.isClosed(url))
          }
          if stopped { return .no }
          if closed { return .closedElsewhere }
        }
      }
      group.addTask {
        do { try await Task.sleep(for: limit) } catch { return nil }
        return .no
      }
      var result = QuitAnswer.no
      for await answer in group {
        if let answer {
          result = answer
          break
        }
      }
      group.cancelAll()
      return result
    }
  }

  @MainActor
  func isClosed(_ url: URL) -> Bool { runningApps(url).allSatisfy { $0.isTerminated() } }

  /// A yes, or the app closed by other means and still closed: one seen closed but open
  /// again was never agreed to be quit.
  @MainActor
  private func mayQuit(at url: URL, name: String) async -> Bool {
    let answer = await confirm(at: url, name: name)
    guard answer != .no, !isStopped(), mayProceed() else { return false }
    return answer == .yes || isClosed(url)
  }

  @MainActor
  func withApplicationClosed(
    at url: URL, name: String, _ install: @Sendable () async throws -> Void
  ) async throws {
    try Task.checkCancellation()
    guard mayProceed() else { throw CancellationError() }
    let wasRunning = !runningApps(url).isEmpty
    if wasRunning {
      guard await mayQuit(at: url, name: name) else { throw CancellationError() }
    }
    // Read again after the prompt, and wait on a fresh look too: a copy reopened meanwhile
    // keeps the install from starting.
    let running = runningApps(url)
    try await ApplicationQuitLifecycle.run(
      terminate: { running.forEach { $0.terminate() } },
      isTerminated: { running.allSatisfy { $0.isTerminated() } && isClosed(url) },
      reopen: {
        guard wasRunning, FileManager.default.fileExists(atPath: url.path) else { return }
        reopen(url)
      },
      install: install,
      timeout: timeout)
  }
}

extension AppLifecycle {
  /// An automatic update never asks to quit a running app, and stops unless it is still
  /// eligible (closed, not ignored, automatic updates still on) right before installing.
  func automatic(_ policy: AutomaticUpdatePolicy) -> AppLifecycle {
    var copy = self
    copy.confirmQuit = { _ in false }
    copy.mayProceed = { policy.stillEligible() }
    return copy
  }

  /// A job stopped while its quit prompt is up closes the prompt and quits nothing.
  func stopping(when stopped: @escaping @MainActor @Sendable () -> Bool) -> AppLifecycle {
    var copy = self
    copy.isStopped = stopped
    return copy
  }

  /// Quits the app for an installer that relaunches it itself (Sparkle). Throws if the
  /// user declines or the app is still open at the timeout. Never force-kills.
  /// Returns whether the app was running, so the caller can reopen it afterwards.
  @MainActor @discardableResult
  func quit(at url: URL, name: String) async throws -> Bool {
    guard mayProceed() else { throw CancellationError() }
    guard !runningApps(url).isEmpty else { return false }
    guard await mayQuit(at: url, name: name) else { throw CancellationError() }
    // Read again after the prompt, and wait on a fresh look too (a copy reopened meanwhile).
    let running = runningApps(url)
    running.forEach { $0.terminate() }
    let deadline = ContinuousClock.now + timeout
    while !(running.allSatisfy({ $0.isTerminated() }) && isClosed(url)) {
      guard ContinuousClock.now < deadline else { throw AppDownloadError.applicationStillRunning }
      try? await Task.sleep(for: .milliseconds(200))
    }
    return true
  }
}

/// Quit cannot be recalled after sending terminate(). Wait for its outcome even
/// after cancellation, then reopen the surviving app without starting an install.
@MainActor
enum ApplicationQuitLifecycle {
  static func run(
    terminate: () -> Void,
    isTerminated: @escaping @MainActor @Sendable () -> Bool,
    reopen: () -> Void,
    install: @Sendable () async throws -> Void,
    timeout: Duration = .seconds(20)
  ) async throws {
    // Stop can arrive while the quit prompt is up.
    try Task.checkCancellation()
    defer { if isTerminated() { reopen() } }
    terminate()
    let terminated = await Task { @MainActor in
      let deadline = ContinuousClock.now + timeout
      while ContinuousClock.now < deadline {
        if isTerminated() { return true }
        try? await Task.sleep(for: .milliseconds(200))
      }
      return isTerminated()
    }.value
    guard terminated else { throw AppDownloadError.applicationStillRunning }
    try Task.checkCancellation()
    try await install()
  }
}

/// The quit prompt as an ordinary panel rather than `runModal`, which would stop every other
/// main-actor job (the CLI included) until answered. The panel is non-activating so it is key
/// at once and takes the first click even while Upkeep runs in the background. Cancelling the
/// asking task closes it and answers no.
@MainActor
final class QuitPrompt {
  private var panel: NSPanel?
  private var continuation: CheckedContinuation<Bool, Never>?

  static func ask(_ name: String) async -> Bool {
    let prompt = QuitPrompt()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { prompt.show(name, $0) }
    } onCancel: {
      Task { @MainActor in prompt.answer(false) }
    }
  }

  private func show(_ name: String, _ continuation: CheckedContinuation<Bool, Never>) {
    self.continuation = continuation
    let panel = NSPanel(
      contentRect: .zero, styleMask: [.titled, .nonactivatingPanel], backing: .buffered,
      defer: false)
    panel.title = "Upkeep"
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    let content = NSHostingView(
      rootView: QuitPromptView(name: name) { [weak self] in self?.answer($0) })
    panel.contentView = content
    panel.setContentSize(content.fittingSize)
    panel.center()
    self.panel = panel
    // A hidden app (started with open -j) shows no windows at all.
    if NSApp.isHidden { NSApp.unhideWithoutActivation() }
    panel.makeKeyAndOrderFront(nil)
    panel.orderFrontRegardless()
  }

  private func answer(_ yes: Bool) {
    panel?.close()
    panel = nil
    continuation?.resume(returning: yes)
    continuation = nil
  }
}

private struct QuitPromptView: View {
  let name: String
  let answer: (Bool) -> Void

  var body: some View {
    HStack(alignment: .top, spacing: 16) {
      Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48)
      VStack(alignment: .leading, spacing: 8) {
        Text("Quit \(name) to install its update?").font(.headline)
        Text("Save your work first. The app will reopen after the update.")
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack {
          Spacer()
          Button("Cancel") { answer(false) }.keyboardShortcut(.cancelAction)
          Button("Quit and Update") { answer(true) }.keyboardShortcut(.defaultAction)
        }
        .padding(.top, 8)
      }
    }
    .padding(20)
    .frame(width: 400)
  }
}
