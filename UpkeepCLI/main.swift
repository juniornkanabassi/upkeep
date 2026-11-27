// Copyright © 2026 Junior Nkana Bassi. Licensed under GPL-3.0; see LICENSE.md.
// `upkeep` (Contents/Helpers/upkeep): controls the running Upkeep over its socket, after
// Talk & Read's talkread helper. Exit codes: 0 ok, 1 Upkeep refused or failed, 2 usage,
// 3 app unavailable, 4 sandbox blocks socket, 5 busy or timeout.

import Darwin
import Foundation

// MARK: Command table (also the MCP tool list: `upkeep mcp-manifest`)

struct Param: Sendable {
  enum Kind: Sendable { case string, integer, switchFlag }
  let name: String
  let kind: Kind
  let help: String
  var required = false
  var positional = false
  var values: [String]? = nil
  var minimum: Int? = nil
  var maximum: Int? = nil
}

struct Command: Sendable {
  let name: String
  /// Short human name, served as the MCP tool title.
  let title: String
  let summary: String
  let example: String
  var params: [Param] = []
  var timeout: Double = 30
  var mcpOnly = false
}

let commands: [Command] = [
  Command(
    name: "list", title: "List apps",
    summary:
      "List the apps Upkeep found, with installed and available versions, capability (install, vendorTool, handOff, unsupported) and any running job id. Read-only.",
    example: "list --updates",
    params: [
      Param(name: "updates", kind: .switchFlag, help: "Only apps with an update waiting."),
      Param(name: "kind", kind: .string, help: "Item kind.", values: ["app", "driver", "all"]),
      Param(name: "full", kind: .switchFlag, help: "Include all available fields."),
    ],
    timeout: 60),
  Command(
    name: "check", title: "Check for updates",
    summary:
      "Check every app for updates and wait for the result (joins a check already running). Never installs by itself, but apps the person set to update automatically may update once it finishes, as after any check.",
    example: "check --refresh",
    params: [
      Param(
        name: "refresh", kind: .switchFlag, help: "Skip cached App Store and Homebrew answers."),
      Param(
        name: "wait", kind: .integer, help: "Seconds to wait for it, 0 to 50; default 45.",
        minimum: 0, maximum: 50),
    ], timeout: 55),
  Command(
    name: "update", title: "Update apps",
    summary:
      "Update one app (bundle id or path) or all. Returns a job id per app; a target already updating returns its job as inProgress, and jobs sharing a tool wait their turn. Apps that update elsewhere come back as handOff with the label unless --allow-handoff is given; Update All never hands off. A running app is only quit after the user confirms in Upkeep; otherwise the job ends as needsQuit.",
    example: "update com.example.App",
    params: [
      Param(
        name: "target", kind: .string, help: "Bundle id, app path, or all.", required: true,
        positional: true),
      Param(
        name: "allow-handoff", kind: .switchFlag,
        help:
          "Open the app's own updater (App Store, Creative Cloud, Terminal) for one hand-off app."),
    ]),
  Command(
    name: "status", title: "Job and check status",
    summary:
      "Without a job id: whether a check is running, how many updates wait, and recent jobs. With one: that job's state (waiting, running, updated, noChange, failed, needsQuit, needsPermission).",
    example: "status 3f2c…",
    params: [
      Param(name: "job", kind: .string, help: "Job id from `upkeep update`.", positional: true),
      Param(
        name: "wait", kind: .integer, help: "Wait up to 50 seconds for a job or check.", minimum: 0,
        maximum: 50),
    ], timeout: 55),
  Command(
    name: "history", title: "Update history",
    summary: "Recorded update outcomes, newest first. Read-only.",
    example: "history --limit 10",
    params: [
      Param(name: "limit", kind: .integer, help: "1 to 500; default 20.", minimum: 1, maximum: 500)
    ]),
  Command(
    name: "set", title: "Change app settings",
    summary:
      "Change an app's settings. Ignore applies to all copies of its bundle id and turns automatic updates off. Auto (off by default) updates this copy after each check while it is closed, only for apps Upkeep installs itself, so turning it on lets later checks download and replace that app. The window shows which caller changed it, with Undo.",
    example: "set com.example.App --auto on",
    params: [
      Param(
        name: "target", kind: .string, help: "Bundle id or absolute app path.", required: true,
        positional: true),
      Param(
        name: "ignore", kind: .string, help: "Ignore updates for this app.", values: ["on", "off"]),
      Param(
        name: "auto", kind: .string, help: "Update this app automatically when it is closed.",
        values: ["on", "off"]),
    ]),
  Command(
    name: "uninstall_preview", title: "Preview an uninstall",
    summary:
      "Preview removal of one app and exact leftovers. Personal data is unselected unless with-data is true. Returns a caller-bound, single-use token valid for 10 minutes. Never deletes.",
    example: "uninstall /path/App.app --dry-run",
    params: [
      Param(name: "target", kind: .string, help: "Bundle id or absolute app path.", required: true),
      Param(
        name: "with-data", kind: .switchFlag, help: "Include personal data in the removal plan."),
    ], mcpOnly: true),
  Command(
    name: "uninstall_confirm", title: "Uninstall after approval",
    summary:
      "Move exactly the previewed selection to the Bin. The user MUST confirm the exact plan before this tool is called. May display one macOS administrator prompt. Tokens expire after 10 minutes and cannot be reused.",
    example: "uninstall /path/App.app --confirm TOKEN",
    params: [
      Param(
        name: "token", kind: .string, help: "Single-use token from uninstall_preview.",
        required: true)
    ], timeout: 180, mcpOnly: true),
  Command(
    name: "uninstall", title: "Uninstall an app",
    summary: "Preview removal or confirm the exact preview after the user approves it.",
    example: "uninstall /path/App.app --dry-run",
    params: [
      Param(
        name: "target", kind: .string, help: "Bundle id or absolute app path.", required: true,
        positional: true),
      Param(name: "dry-run", kind: .switchFlag, help: "Preview only; return a token."),
      Param(name: "confirm", kind: .string, help: "Token for the user-approved preview."),
      Param(name: "with-data", kind: .switchFlag, help: "Include personal data."),
    ], timeout: 180),
]

// MARK: Output

nonisolated(unsafe) var json = false
let encoder: JSONEncoder = {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
  return encoder
}()

func printJSON(_ response: ControlResponse) {
  if let data = try? encoder.encode(response) { print(String(decoding: data, as: UTF8.self)) }
}

func stderrLine(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

func fail(_ code: String, _ message: String, exit status: Int32) -> Never {
  if json { printJSON(.failure(code, message)) } else { stderrLine("\(code): \(message)") }
  exit(status)
}

func usage(_ message: String, _ command: Command?) -> Never {
  fail("usage", message + " Try: upkeep \(command?.name ?? "") --help", exit: 2)
}

func text(_ value: JSONValue?) -> String? {
  switch value {
  case .string(let string)?: return string
  case .number(let number)?: return String(Int(number))
  case .bool(let bool)?: return bool ? "yes" : "no"
  default: return nil
  }
}

/// Short human lines; --json prints the reply as is.
func render(_ response: ControlResponse, command: String) {
  let data = response.data ?? [:]
  if let message = response.message { print(message) }
  switch command {
  case "list":
    let apps = data["apps"]?.arrayValue ?? []
    for app in apps.compactMap(\.objectValue) {
      // An unknown availability (Adobe) has no version to show: say where to look instead.
      let available: String? =
        switch text(app["availability"]) {
        case "unknown" where app["handOffLabel"] != nil:
          "→ ? (check in \(text(app["handOffLabel"]) ?? ""))"
        case "unknown", "error", "checking":
          "→ ? (\([text(app["availability"]), text(app["availabilityNote"])].compactMap { $0 }.joined(separator: ": ")))"
        default: text(app["available"]).map { "→ \($0)" }
        }
      let versions = [text(app["installed"]), available].compactMap { $0 }.joined(separator: " ")
      let notes = [
        text(app["capability"]), text(app["handOffLabel"]), text(app["jobId"]).map { "job \($0)" },
      ].compactMap { $0 }.joined(separator: ", ")
      print("\(text(app["name"]) ?? "?")  \(versions)  (\(notes))  \(text(app["path"]) ?? "")")
    }
    if apps.isEmpty { print("No apps.") }
    if data["checking"]?.boolValue == true {
      print("A check is still running; versions may change.")
    }
  case "update":
    for result in (data["results"]?.arrayValue ?? []).compactMap(\.objectValue) {
      let details = [
        text(result["jobId"]).map { "job \($0)" }, text(result["state"]), text(result["label"]),
      ]
      .compactMap { $0 }.joined(separator: ", ")
      print(
        "\(text(result["name"]) ?? "?"): \(text(result["status"]) ?? "")"
          + (details.isEmpty ? "" : " (\(details))")
          + (text(result["message"]).map { ". \($0)" } ?? ""))
    }
  case "status":
    if let job = data["job"]?.objectValue {
      print(jobLine(job))
    } else {
      print(
        "Checking: \(text(data["checking"]) ?? "no"). Updates available: \(text(data["updatesAvailable"]) ?? "0")."
      )
      for job in (data["jobs"]?.arrayValue ?? []).compactMap(\.objectValue) { print(jobLine(job)) }
    }
  case "uninstall", "uninstall_preview", "uninstall_confirm":
    if let token = data["token"]?.stringValue {
      print("Preview token: \(token) (10 minutes; requires the user's approval)")
    }
    for item in (data["items"]?.arrayValue ?? []).compactMap(\.objectValue) {
      print(
        "\(item["selected"]?.boolValue == true ? "[x]" : "[ ]") \(text(item["path"]) ?? "")  \(text(item["size"]) ?? "0") bytes"
      )
    }
    for item in (data["results"]?.arrayValue ?? []).compactMap(\.objectValue) {
      print(
        "\(text(item["status"]) ?? ""): \(text(item["path"]) ?? "") \(text(item["message"]) ?? "")")
    }
  case "set":
    print(
      "\(text(data["path"]) ?? text(data["bundleId"]) ?? "?"): ignore \(data["ignored"]?.boolValue == true ? "on" : "off")"
        + (data["autoUpdate"].map { ", auto \($0.boolValue == true ? "on" : "off")" } ?? ""))
  case "history":
    let entries = (data["entries"]?.arrayValue ?? []).compactMap(\.objectValue)
    for entry in entries {
      let change = [text(entry["from"]), text(entry["to"])].compactMap { $0 }.joined(
        separator: " → ")
      print(
        [
          text(entry["date"]), text(entry["name"]), text(entry["state"]), change,
          text(entry["message"]),
        ]
        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  "))
    }
    if entries.isEmpty { print("No history yet.") }
  default: break
  }
}

func jobLine(_ job: [String: JSONValue]) -> String {
  [
    text(job["jobId"]), text(job["name"]), text(job["state"]),
    [text(job["from"]), text(job["to"])].compactMap { $0 }.joined(separator: " → "),
    text(job["message"]),
  ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ")
}

func help(_ command: Command? = nil) {
  guard let command else {
    print(
      "upkeep <command> [options]   Control Upkeep from the shell. A closed Upkeep starts in the background with no window."
    )
    for command in commands where !command.mcpOnly {
      print(
        "  \(command.name.padding(toLength: 9, withPad: " ", startingAt: 0)) \(command.summary)")
    }
    print(
      "  mcp       Serve these commands as MCP tools on stdin and stdout, for Claude, Codex and other agents."
    )
    print(
      "  mcp-manifest  The MCP tool list as a JSON array; with --json, name, version and tools in the usual reply."
    )
    print("  help      This text; `upkeep <command> --help` for one command with an example.")
    print(
      "Global options: --json  --caller <name>  --request-id <id>  --timeout <seconds>  --help  --version"
    )
    print(
      "Exit codes: 0 ok, 1 Upkeep refused or failed, 2 usage, 3 app unavailable, 4 sandbox blocks socket, 5 busy or timeout."
    )
    return
  }
  let positional = command.params.filter(\.positional).map {
    $0.required ? "<\($0.name)>" : "[\($0.name)]"
  }
  let flags = command.params.filter { !$0.positional }.map {
    $0.kind == .switchFlag ? "[--\($0.name)]" : "[--\($0.name) <\($0.name)>]"
  }
  print((["upkeep", command.name] + positional + flags + ["[--json]"]).joined(separator: " "))
  print(command.summary)
  for param in command.params {
    print("  \(param.positional ? param.name : "--" + param.name): \(param.help)")
  }
  print("Example: upkeep \(command.example)")
}

/// The bare array is the shipped (legacy) catalogue; --json gives the 2026-07-28 one with the name
/// and version, like every reply.
func manifest() {
  let data = try! JSONSerialization.data(withJSONObject: MCPServer.tools, options: [.sortedKeys])
  guard json else { return print(String(decoding: data, as: UTF8.self)) }
  let modern =
    (try? JSONSerialization.data(withJSONObject: MCPServer.modernTools, options: [.sortedKeys]))
    ?? data
  printJSON(
    ControlResponse(
      ok: true,
      data: [
        "name": "upkeep", "version": .string(MCPServer.version),
        "tools": (try? JSONDecoder().decode(JSONValue.self, from: modern)) ?? .array([]),
      ]))
}

// MARK: Parse

let argv = Array(CommandLine.arguments.dropFirst())
json = argv.contains("--json")
let globalValueOptions: Set<String> = ["caller", "request-id", "timeout"]

/// The command is the first bare word that is not the value of a global option.
func commandName() -> String? {
  var index = 0
  while index < argv.count {
    let argument = argv[index]
    index += 1
    if argument.hasPrefix("--") {
      let name = String(argument.dropFirst(2))
      if globalValueOptions.contains(name) { index += 1 }
      continue
    }
    if argument != "-h" { return argument }
  }
  return nil
}

guard let first = commandName() else {
  if argv.isEmpty || argv.contains("--help") || argv.contains("-h") {
    help()
    exit(0)
  }
  if argv.contains("--version") {
    if json {
      printJSON(
        ControlResponse(ok: true, data: ["name": "upkeep", "version": .string(MCPServer.version)]))
    } else {
      print("upkeep \(MCPServer.version)")
    }
    exit(0)
  }
  usage("Missing command.", nil)
}
if first == "help" {
  let topic = argv.drop { $0 != "help" }.dropFirst().first
  help(topic.flatMap { name in commands.first { $0.name == name } })
  exit(0)
}
if first == "mcp" {
  MCPServer.run()
  exit(0)
}
if first == "mcp-manifest" {
  manifest()
  exit(0)
}
// sudo's askpass hook (hidden, not an MCP tool): prints the password Upkeep asked for, with
// the one-time key from Upkeep's askpass script. sudo ignores the prompt argument it passes.
if first == "askpass" {
  let key = argv.drop { $0 != "askpass" }.dropFirst().first ?? ""
  let request = ControlRequest(command: "askpass", args: ["key": key], caller: "askpass")
  guard
    let response = try? ControlClient.send(request, to: ControlPaths.socket, timeout: 330),
    response.ok, case .string(let password)? = response.data?["password"]
  else { exit(1) }
  FileHandle.standardOutput.write(Data((password + "\n").utf8))
  exit(0)
}
guard let command = commands.first(where: { $0.name == first }) else {
  usage("Unknown command \(first).", nil)
}

var wantHelp = false
var caller: String?
var requestID: String?
var timeoutOverride: Double?
var args = [String: String]()
var rest = [String]()
var seenCommand = false
var index = 0
while index < argv.count {
  let argument = argv[index]
  index += 1
  if argument == "-h" || argument == "--help" {
    wantHelp = true
    continue
  }
  guard argument.hasPrefix("--") else {
    if !seenCommand && argument == first {
      seenCommand = true
    } else {
      rest.append(argument)
    }
    continue
  }
  if argument == "--json" { continue }
  let parts = argument.dropFirst(2).split(
    separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
  let name = String(parts[0])
  var inline = parts.count == 2 ? String(parts[1]) : nil
  // Positional parameters may also come as --name=value (the MCP adapter sends them so).
  let param = command.params.first { $0.name == name }
  if param?.kind == .switchFlag {
    // A plain switch; the MCP adapter sends --name=true or --name=false.
    guard args[name] == nil else { usage("Repeated --\(name).", command) }
    switch inline?.lowercased() ?? "true" {
    case "true", "1": args[name] = "1"
    case "false", "0": break
    default: usage("--\(name) takes no value.", command)
    }
    continue
  }
  guard param != nil || globalValueOptions.contains(name) else {
    usage("Unknown option --\(name).", command)
  }
  if inline == nil {
    guard index < argv.count else { usage("Missing value for --\(name).", command) }
    inline = argv[index]
    index += 1
  }
  guard let value = inline else { usage("Missing value for --\(name).", command) }
  switch name {
  case "caller": caller = value
  case "request-id": requestID = value
  case "timeout":
    guard let seconds = Double(value), seconds > 0 else {
      usage("--timeout must be positive.", nil)
    }
    timeoutOverride = seconds
  default:
    guard args[name] == nil else { usage("Repeated --\(name).", command) }
    if param?.kind == .integer, Int(value) == nil {
      usage("--\(name) must be a whole number.", command)
    }
    args[name] = value
  }
}
if wantHelp {
  help(command)
  exit(0)
}
for param in command.params where param.positional && !rest.isEmpty {
  var value = rest.removeFirst()
  if param.name == "target", value.hasPrefix("/") || value.hasPrefix("~") || value.hasPrefix(".") {
    value = URL(fileURLWithPath: (value as NSString).expandingTildeInPath).standardizedFileURL.path
  }
  args[param.name] = value
}
if let extra = rest.first { usage("Unexpected argument \(extra).", command) }
for param in command.params {
  guard let value = args[param.name] else { continue }
  if let values = param.values, !values.contains(value) {
    usage("Invalid value for \(param.name).", command)
  }
  if let min = param.minimum, (Int(value) ?? Int.min) < min {
    usage("Value below minimum for \(param.name).", command)
  }
  if let max = param.maximum, (Int(value) ?? Int.max) > max {
    usage("Value above maximum for \(param.name).", command)
  }
}
for param in command.params where param.required && args[param.name] == nil {
  usage("Missing \(param.name).", command)
}

// MARK: Run

var wireCommand = command.name
if wireCommand == "uninstall" {
  guard (args["dry-run"] != nil) != (args["confirm"] != nil) else {
    usage("Use exactly one of --dry-run or --confirm <token>.", command)
  }
  if let token = args.removeValue(forKey: "confirm") {
    wireCommand = "uninstall_confirm"
    args["token"] = token
  } else {
    wireCommand = "uninstall_preview"
  }
  args["dry-run"] = nil
}
let request = ControlRequest(
  id: requestID ?? UUID().uuidString, command: wireCommand, args: args,
  // Stable across runs: an agent previews and confirms from separate shells.
  caller: caller ?? "cli")
let timeout = timeoutOverride ?? command.timeout

/// Whether this helper's own app (or, outside a bundle, any Upkeep) is running.
func appRunning(exact: String?) -> Bool {
  var pids = [pid_t](repeating: 0, count: 4096)
  let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
  var path = [CChar](repeating: 0, count: 4096)
  for pid in pids.prefix(max(0, count)) where pid > 0 && pid != getpid() {
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
    let running = String(cString: path)
    if let exact {
      if running == exact || running == "/private" + exact { return true }
    } else if running.hasSuffix("/Upkeep.app/Contents/MacOS/Upkeep") {
      return true
    }
  }
  return false
}

/// Starts a closed Upkeep in the background (no window, no focus) and sends once its socket
/// answers. Only `app_not_running` is retried, which means nothing was sent.
func launchAndSend(_ request: ControlRequest, timeout: Double) throws -> ControlResponse {
  let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
    .resolvingSymlinksInPath()
  let app = executable.deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
  let inBundle = app.pathExtension == "app"
  try? FileManager.default.createDirectory(
    at: ControlPaths.dataRoot, withIntermediateDirectories: true,
    attributes: [.posixPermissions: 0o700])
  // Two CLIs finding Upkeep closed at once open it one at a time; a second `open` of an app
  // that is still starting would send it a reopen, which shows the window.
  let lock = Darwin.open(
    ControlPaths.dataRoot.appendingPathComponent("cli-launch.lock").path, O_CREAT | O_RDWR, 0o600)
  guard lock >= 0, flock(lock, LOCK_EX) == 0 else {
    throw ControlError("launch_lock_failed", "Could not take the launch lock.")
  }
  let own = inBundle ? app.appendingPathComponent("Contents/MacOS/Upkeep").path : nil
  if !appRunning(exact: own) {
    let launch = Process()
    launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    launch.arguments =
      ["-g"] + (inBundle ? ["-a", app.path] : ["-b", "com.juniornkanabassi.Upkeep"])
      + ["--args", "--headless"]
    launch.standardOutput = FileHandle.nullDevice
    launch.standardError = FileHandle.nullDevice
    try launch.run()
    launch.waitUntilExit()
    guard launch.terminationStatus == 0 else {
      close(lock)
      throw ControlError("app_not_running", "Upkeep is not running and could not be started.")
    }
  }
  close(lock)
  let deadline = Date().addingTimeInterval(30)
  while true {
    do {
      return try ControlClient.send(request, to: ControlPaths.socket, timeout: timeout)
    } catch let error as ControlError where error.code == "app_not_running" && Date() < deadline {
      Thread.sleep(forTimeInterval: 0.05)
    }
  }
}

do {
  let response: ControlResponse
  do {
    response = try ControlClient.send(request, to: ControlPaths.socket, timeout: timeout)
  } catch let error as ControlError
    where error.code == "app_not_running"
    // A test root (UPKEEP_HOME) never starts the real app.
    && ProcessInfo.processInfo.environment["UPKEEP_HOME"] == nil
  {
    response = try launchAndSend(request, timeout: timeout)
  }
  if json {
    printJSON(response)
  } else if response.ok {
    render(response, command: command.name)
  } else {
    stderrLine("\(response.code ?? "error"): \(response.message ?? "The request failed.")")
    if wireCommand == "uninstall_confirm" { render(response, command: "uninstall") }
  }
  exit(response.ok ? 0 : ControlClient.exitCode(for: response.code))
} catch let error as ControlError {
  fail(error.code, error.message, exit: ControlClient.exitCode(for: error.code))
} catch {
  fail("failed", "\(error)", exit: 1)
}
