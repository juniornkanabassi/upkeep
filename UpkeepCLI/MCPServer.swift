import CoreFoundation
// Copyright © 2026 Junior Nkana Bassi. Licensed under GPL-3.0; see LICENSE.md.
import CryptoKit
import Foundation

/// Newline-delimited stdio transport; updates remain owned by the app after a call is cancelled.
/// Two eras side by side: `initialize` (2025-06-18, 2025-11-25) answers exactly as before, and
/// any request carrying 2026-07-28 `_meta` (or `server/discover`) is served statelessly, with
/// the skills extension and, for clients that declare it, the tasks extension.
final class MCPServer: @unchecked Sendable {
  private let lock = NSLock()
  private let pending = DispatchGroup()
  private var tasks: [String: Task<Void, Never>] = [:]
  /// `mcp-<client>-<uuid>`: the client name from initialize lets the window say "Claude" or "Codex".
  private var caller = "mcp-" + UUID().uuidString
  /// Modern requests name the client each time; one id per process keeps uninstall tokens,
  /// which are bound to the caller, valid from preview to confirm.
  private let modernID = UUID().uuidString
  /// shortcut: creation times live only in this process, so a restarted server reports a
  /// task's createdAt as now; store them in the app's job record if a client ever relies on it.
  private var taskCreated: [String: Date] = [:]

  static let instructions =
    "Upkeep manages installed Mac apps. Check, list, update, then use status with wait for jobs. A running app may need a person's quit confirmation; needsQuit is not a reason to retry automatically. Hand-offs open another app only when explicitly requested. Uninstall previews never delete; uninstall confirmation requires the user's approval of the exact plan. Cancelling a call stops waiting, not an update already accepted by the app."

  static let modernVersion = "2026-07-28"
  static let skillsExtension = "io.modelcontextprotocol/skills"
  static let tasksExtension = "io.modelcontextprotocol/tasks"
  /// The enclosing Upkeep.app's version (this helper ships in Contents/Helpers), so the app, the
  /// CLI and both MCP eras share one MARKETING_VERSION. A bare build outside a bundle says "unknown".
  static let version: String = {
    let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
      .resolvingSymlinksInPath()
    let info = executable.deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Info.plist")
    return NSDictionary(contentsOf: info)?["CFBundleShortVersionString"] as? String ?? "unknown"
  }()
  static var serverInfo: [String: String] { ["name": "upkeep", "version": version] }
  /// Tasks still in progress; anything else is a finished job. `idle` is a live job between
  /// states (as `status --wait` treats it), so the client polls again.
  static let workingStates: Set<String> = [
    "waiting", "running", "waitingForQuit", "cancelling", "idle",
  ]

  static let skillURI = "skill://upkeep/SKILL.md"
  static let skillDescription =
    "Check, update and uninstall Mac apps safely with Upkeep's MCP tools. Use when asked which apps need updating, to update apps, or to remove an app."
  /// Served byte for byte; the digest and size below are computed from these same bytes.
  static let skill = Data(
    """
    ---
    name: upkeep
    description: \(skillDescription)
    ---

    # Using Upkeep

    Upkeep updates the apps on this Mac. Every tool goes through the same scheduler as its window, so the window shows what you start.

    1. `check` first. It waits up to 50 seconds and never installs; `checking: true` means it needs longer, so call `status` with `wait: 50`.
    2. `list` with `updatesOnly: true` shows what is waiting. `capability` says what `update` can do: `install` and `vendorTool` update in place, `handOff` only names another updater, `unsupported` cannot be updated here.
    3. `update` one bundle id or app path, or `all`. Each app gets a job id. A target already updating returns its running job as `inProgress`, so never retry just to make sure.
    4. `status` with `jobId` and `wait: 50` until the state is no longer `waiting` or `running`. Only `updated` means the version on disk changed; `noChange`, `failed` and `needsPermission` mean nothing was replaced.
    5. `needsQuit` means the app was open and the person did not agree to quit it. Tell them; do not retry automatically.
    6. Hand-offs (App Store, Creative Cloud, Terminal) open another app only with `allow-handoff`, and only when the person asked for that.

    ## Uninstalling

    1. `uninstall_preview` with `target`. It never deletes anything. Personal data stays unselected unless `with_data` is true.
    2. Show the person the exact plan, every item and its size, and wait for their yes.
    3. Only then call `uninstall_confirm` with the token. A token works once, for 10 minutes, and only for the caller that made the preview. macOS may ask once for an administrator password.

    ## Settings and stopping

    `configure` with `ignored` or `autoUpdate` changes one app's settings, and the window credits the change to you with Undo. Change settings only when asked.

    Cancelling a tool call stops waiting, not an update the app already accepted. A client with the tasks extension gets `update` as a task and can stop an update it started with `tasks/cancel`; once installing begins the job finishes anyway, so an app is never left half replaced.

    """.utf8)
  static var skillEntry: [String: Any] {
    [
      "uri": skillURI, "frontmatter": ["name": "upkeep", "description": skillDescription],
      "resources": [
        [
          "uri": skillURI, "size": skill.count,
          "digest": "sha256:"
            + SHA256.hash(data: skill).map { String(format: "%02x", $0) }.joined(),
        ]
      ],
    ]
  }

  static var tools: [[String: Any]] {
    commands.filter { $0.name != "uninstall" }.map { command in
      let name = command.name == "set" ? "configure" : command.name
      var properties: [String: Any] = [:]
      for param in command.params {
        let key =
          param.name == "with-data"
          ? "with_data"
          : param.name == "job"
            ? "jobId"
            : param.name == "updates"
              ? "updatesOnly"
              : param.name == "full"
                ? "fields"
                : param.name == "ignore"
                  ? "ignored" : param.name == "auto" ? "autoUpdate" : param.name
        var schema: [String: Any] = [
          "type": param.kind == .integer
            ? "integer"
            : param.kind == .switchFlag || key == "ignored" || key == "autoUpdate"
              ? "boolean" : "string", "description": param.help,
        ]
        if let values = param.values, key != "ignored", key != "autoUpdate" {
          schema["enum"] = values
        }
        if key == "fields" { schema = ["type": "string", "enum": ["compact", "full"]] }
        if let minimum = param.minimum { schema["minimum"] = minimum }
        if let maximum = param.maximum { schema["maximum"] = maximum }
        properties[key] = schema
      }
      let readOnly = ["list", "status", "history", "uninstall_preview"].contains(name)
      var tool: [String: Any] = [
        "name": name, "description": command.summary,
        "inputSchema": [
          "type": "object", "properties": properties,
          "required": command.params.filter(\.required).map(\.name), "additionalProperties": false,
        ],
        "outputSchema": [
          "type": "object",
          "properties": [
            "ok": ["type": "boolean"], "data": ["type": "object"], "code": ["type": "string"],
            "message": ["type": "string"], "version": ["type": "integer"],
          ], "required": ["ok", "version"],
        ],
        "annotations": [
          "readOnlyHint": readOnly,
          "destructiveHint": name == "update" || name == "uninstall_confirm",
          "idempotentHint": name != "uninstall_confirm",
          "openWorldHint": ["update", "check"].contains(name),
        ],
      ]
      if name == "uninstall_confirm" { tool["_meta"] = ["anthropic/requiresUserInteraction": true] }
      return tool
    }
  }

  /// The 2026-07-28 descriptions for check and configure: a finished check runs the automatic updates
  /// the person turned on, and configure can turn them on, so both may replace bundles and reach
  /// vendors' servers. Check's 1.0.3 summary says it never installs, so it is replaced, not extended.
  static let modernDescriptions = [
    "check":
      "Check every app for updates and wait for the result (joins a check already running). When the check finishes, Upkeep installs the waiting updates for closed apps the person set to update automatically, so it can download and replace those apps.",
    "configure": (commands.first { $0.name == "set" }?.summary ?? "")
      + " Turning auto on lets later checks download and replace that app.",
  ]

  /// The 2026-07-28 catalogue: the same tools with titles, and truthful hints and descriptions for
  /// check and configure. The initialize catalogue stays exactly as 1.0.3 served it, so hosts already
  /// running these tools unattended see no change.
  static var modernTools: [[String: Any]] {
    tools.map { tool in
      var tool = tool
      let name = tool["name"] as? String ?? ""
      tool["title"] =
        commands.first { $0.name == (name == "configure" ? "set" : name) }?.title ?? name
      guard let description = modernDescriptions[name] else { return tool }
      tool["description"] = description
      var notes = tool["annotations"] as? [String: Any] ?? [:]
      notes["destructiveHint"] = true
      notes["openWorldHint"] = true
      tool["annotations"] = notes
      return tool
    }
  }

  static func run() {
    let server = MCPServer()
    while let line = readLine() { server.receive(line) }
    server.pending.wait()
  }

  private func send(_ object: [String: Any]) {
    lock.withLock {
      guard
        let data = try? JSONSerialization.data(
          withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed])
      else { return }
      FileHandle.standardOutput.write(data + Data([10]))
    }
  }

  private func receive(_ line: String) {
    guard let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
    else {
      send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
      return
    }
    guard request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String else {
      send([
        "jsonrpc": "2.0", "id": request["id"] ?? NSNull(),
        "error": ["code": -32600, "message": "Invalid request"],
      ])
      return
    }
    let params = request["params"] as? [String: Any] ?? [:]
    if method == "notifications/cancelled" {
      if let id = params["requestId"] {
        lock.withLock { tasks[Self.requestKey(id) ?? ""]?.cancel() }
      }
      return
    }
    guard let id = request["id"] else { return }  // a notification: no reply
    guard let requestID = Self.requestKey(id) else {
      send([
        "jsonrpc": "2.0", "id": NSNull(),
        "error": ["code": -32600, "message": "Invalid request id"],
      ])
      return
    }
    func result(_ value: [String: Any]) { send(["jsonrpc": "2.0", "id": id, "result": value]) }
    let meta = params["_meta"] as? [String: Any] ?? [:]
    // Either modern key makes the request modern, so a half-formed one is refused, never run as legacy.
    if method == "server/discover" || meta["io.modelcontextprotocol/protocolVersion"] != nil
      || meta["io.modelcontextprotocol/clientCapabilities"] != nil
    {
      return receiveModern(method, id: id, requestID: requestID, params: params, meta: meta)
    }
    switch method {
    case "initialize":
      if let client = (params["clientInfo"] as? [String: Any])?["name"] as? String {
        lock.withLock { caller = "mcp-\(Self.safe(client))-" + UUID().uuidString }
      }
      let version = params["protocolVersion"] as? String
      result([
        "protocolVersion": version == "2025-06-18" ? "2025-06-18" : "2025-11-25",
        "capabilities": ["tools": [:]], "serverInfo": Self.serverInfo,
        "instructions": Self.instructions,
      ])
    case "ping": result([:])
    case "tools/list": result(["tools": Self.tools])
    case "tools/call":
      callTool(params, id: id, requestID: requestID) { ["result": Self.toolResult($0)] }
    default:
      send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
    }
  }

  // MARK: 2026-07-28

  private func receiveModern(
    _ method: String, id: Any, requestID: String, params: [String: Any], meta: [String: Any]
  ) {
    func reply(_ body: [String: Any]) { send(body.merging(["jsonrpc": "2.0", "id": id]) { $1 }) }
    func fail(_ code: Int, _ message: String, _ data: [String: Any]? = nil) {
      reply(Self.rpcError(code, message, data))
    }
    guard let version = meta["io.modelcontextprotocol/protocolVersion"] as? String else {
      return fail(-32602, "Missing _meta io.modelcontextprotocol/protocolVersion.")
    }
    guard version == Self.modernVersion else {
      return fail(
        -32022, "Unsupported protocol version",
        ["supported": [Self.modernVersion], "requested": version])
    }
    guard let capabilities = meta["io.modelcontextprotocol/clientCapabilities"] as? [String: Any]
    else { return fail(-32602, "Missing _meta io.modelcontextprotocol/clientCapabilities.") }
    if let client = (meta["io.modelcontextprotocol/clientInfo"] as? [String: Any])?["name"]
      as? String
    {
      lock.withLock { caller = "mcp-\(Self.safe(client))-" + modernID }
    }
    // Unknown extensions are ignored; only a declared tasks extension changes any answer.
    let tasksDeclared = (capabilities["extensions"] as? [String: Any])?[Self.tasksExtension] != nil
    let cached: [String: Any] = ["ttlMs": 3_600_000, "cacheScope": "public"]
    let uri = params["uri"] as? String
    switch method {
    case "server/discover":
      reply(
        Self.complete(
          cached.merging([
            "supportedVersions": [Self.modernVersion],
            "capabilities": [
              "tools": [:], "resources": [:],
              "extensions": [Self.skillsExtension: [:], Self.tasksExtension: [:]],
            ],
            "instructions": Self.instructions
              + " With the tasks extension, update returns a task; tasks/cancel stops an update this client started until installing begins.",
          ]) { $1 }))
    case "tools/list": reply(Self.complete(cached.merging(["tools": Self.modernTools]) { $1 }))
    case "resources/list":
      reply(
        Self.complete(
          cached.merging([
            "resources": [
              [
                "uri": Self.skillURI, "name": "upkeep", "title": "Upkeep skill",
                "mimeType": "text/markdown", "size": Self.skill.count,
              ]
            ]
          ]) { $1 }))
    case "resources/templates/list":
      reply(Self.complete(cached.merging(["resourceTemplates": [Any]()]) { $1 }))
    case "resources/read":
      guard uri == Self.skillURI else {
        return fail(-32602, "Resource not found", ["uri": uri ?? NSNull()])
      }
      reply(
        Self.complete(
          cached.merging([
            "contents": [
              [
                "uri": Self.skillURI, "mimeType": "text/markdown",
                "text": String(decoding: Self.skill, as: UTF8.self),
              ]
            ]
          ]) { $1 }))
    case "skills/list": reply(Self.complete(cached.merging(["skills": [Self.skillEntry]]) { $1 }))
    case "skills/get":
      guard uri == Self.skillURI else { return fail(-32602, "Unknown skill \(uri ?? "")") }
      reply(Self.complete(cached.merging(["skill": Self.skillEntry]) { $1 }))
    case "tools/call":
      let oneApp =
        params["name"] as? String == "update"
        && (params["arguments"] as? [String: Any])?["target"] as? String != "all"
      callTool(params, id: id, requestID: requestID, modern: true) { [self] response in
        // Only one app's live job maps onto a task; Update All, hand-offs and refusals answer at once.
        guard tasksDeclared, oneApp, let job = Self.liveJob(response) else {
          return Self.complete(Self.toolResult(response))
        }
        let created = lock.withLock {
          if taskCreated.count > 200 { taskCreated.removeAll() }
          taskCreated[job.id] = taskCreated[job.id] ?? Date()
          return taskCreated[job.id]!
        }
        return Self.complete(
          Self.task(job.id, status: "working", created: created, message: job.state),
          resultType: "task")
      }
    case "tasks/get", "tasks/cancel", "tasks/update":
      guard tasksDeclared else {
        return fail(
          -32021, "Missing required client capability",
          ["requiredCapabilities": ["extensions": [Self.tasksExtension: [:]]]])
      }
      guard let taskID = params["taskId"] as? String, !taskID.isEmpty else {
        return fail(-32602, "taskId is required.")
      }
      guard method != "tasks/update" else {
        return fail(-32602, "Task \(taskID) never asks for input.")
      }
      let cancel = method == "tasks/cancel"
      let created = lock.withLock { taskCreated[taskID] } ?? Date()
      let control = ControlRequest(
        id: requestID, command: cancel ? "cancel" : "status", args: ["job": taskID],
        caller: lock.withLock { caller })
      send(control, timeout: 55, requestID: requestID, id: id) { response in
        if response.code == "not_found" {
          return Self.rpcError(-32602, "Failed to retrieve task: Task not found")
        }
        guard response.ok else {
          return Self.rpcError(
            cancel && response.code == "forbidden_caller" ? -32602 : -32603,
            response.message ?? "Upkeep did not answer.")
        }
        if cancel { return Self.complete([:]) }
        guard let job = response.data?["job"]?.objectValue else {
          return Self.rpcError(-32603, "Upkeep returned no job.")
        }
        let state = job["state"]?.stringValue ?? ""
        let status =
          Self.workingStates.contains(state)
          ? "working" : state == "cancelled" ? "cancelled" : "completed"
        var task = Self.task(
          taskID, status: status, created: created, message: job["message"]?.stringValue ?? state)
        // The spec's `failed` is for protocol errors; a failed update is a completed tool call.
        if status == "completed" {
          // The embedded result must match the synchronous reply, discriminator included.
          var result = Self.toolResult(response)
          result["resultType"] = "complete"
          task["result"] = result
        }
        return Self.complete(task)
      }
    default: fail(-32601, "Method not found")
    }
  }

  private static func complete(_ result: [String: Any], resultType: String = "complete")
    -> [String: Any]
  {
    var result = result
    result["resultType"] = resultType
    result["_meta"] = ["io.modelcontextprotocol/serverInfo": serverInfo]
    return ["result": result]
  }

  private static func rpcError(_ code: Int, _ message: String, _ data: [String: Any]? = nil)
    -> [String: Any]
  {
    var error: [String: Any] = ["code": code, "message": message]
    if let data { error["data"] = data }
    return ["error": error]
  }

  /// The single job an `update` started or joined, while it is still waiting or running.
  private static func liveJob(_ response: ControlResponse) -> (id: String, state: String)? {
    guard response.ok, let results = response.data?["results"]?.arrayValue, results.count == 1,
      let job = results[0].objectValue, let id = job["jobId"]?.stringValue,
      let state = job["state"]?.stringValue, workingStates.contains(state)
    else { return nil }
    return (id, state)
  }

  private static func task(_ id: String, status: String, created: Date, message: String?)
    -> [String: Any]
  {
    let format = ISO8601DateFormatter()
    var task: [String: Any] = [
      "taskId": id, "status": status, "createdAt": format.string(from: created),
      "lastUpdatedAt": format.string(from: Date()), "ttlMs": 3_600_000, "pollIntervalMs": 2000,
    ]
    if let message, !message.isEmpty { task["statusMessage"] = message }
    return task
  }

  private static func safe(_ client: String) -> String {
    String(client.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(40))
  }

  // MARK: Tool calls

  /// Validates and forwards one tools/call; `body` turns the app's answer into the reply.
  /// Legacy keeps its shipped answers to bad arguments; modern names the problem.
  private func callTool(
    _ params: [String: Any], id: Any, requestID: String, modern: Bool = false,
    body: @escaping @Sendable (ControlResponse) -> [String: Any]
  ) {
    guard let name = params["name"] as? String,
      let tool = Self.tools.first(where: { $0["name"] as? String == name })
    else {
      send(["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Unknown tool"]])
      return
    }
    let schema = tool["inputSchema"] as! [String: Any]
    let arguments = params["arguments"] as? [String: Any] ?? [:]
    let notObject = params["arguments"] != nil && !(params["arguments"] is [String: Any])
    if modern && notObject {
      send(
        [
          "jsonrpc": "2.0", "id": id,
          "error": ["code": -32602, "message": "arguments must be an object"],
        ])
      return
    }
    if let problem = notObject
      ? "arguments must be an object." : Self.problem(arguments, schema: schema)
    {
      let message =
        modern
        ? "Invalid arguments: \(problem) Fix it and call again; tools/list gives each tool's inputSchema."
        : "Arguments do not match the tool's inputSchema."
      send(
        body(.failure("invalid_arguments", message)).merging(["jsonrpc": "2.0", "id": id]) { $1 })
      return
    }
    var args: [String: String] = [:]
    for (key, value) in arguments {
      let wire =
        key == "with_data"
        ? "with-data"
        : key == "jobId"
          ? "job"
          : key == "updatesOnly"
            ? "updates"
            : key == "fields"
              ? "full" : key == "ignored" ? "ignore" : key == "autoUpdate" ? "auto" : key
      if key == "fields" {
        args[wire] = (value as? String == "full") ? "1" : "0"
      } else if key == "ignored" || key == "autoUpdate" {
        args[wire] = (value as? Bool == true) ? "on" : "off"
      } else {
        args[wire] = String(describing: value)
      }
    }
    let control = ControlRequest(
      id: requestID, command: name == "configure" ? "set" : name, args: args,
      caller: lock.withLock { caller })
    send(
      control, timeout: name == "uninstall_confirm" ? 180 : 55, requestID: requestID, id: id,
      body: body)
  }

  /// Asks the app off the reader thread and answers unless the client cancelled the request.
  private func send(
    _ control: ControlRequest, timeout: Double, requestID: String, id: Any,
    body: @escaping @Sendable (ControlResponse) -> [String: Any]
  ) {
    let rpcID = (try! JSONSerialization.data(withJSONObject: [id], options: [.fragmentsAllowed]))
    pending.enter()
    // Register under the lock before the task can complete or cancellation can arrive.
    lock.withLock {
      tasks[requestID] = Task.detached { [self] in
        defer {
          lock.withLock { tasks[requestID] = nil }
          pending.leave()
        }
        let response: ControlResponse
        do {
          response = try ControlClient.send(control, to: ControlPaths.socket, timeout: timeout)
        } catch let error as ControlError {
          if error.code == "app_not_running",
            ProcessInfo.processInfo.environment["UPKEEP_HOME"] == nil
          {
            do {
              response = try launchAndSend(control, timeout: timeout)
            } catch let launchError as ControlError {
              response = .failure(launchError.code, launchError.message)
            } catch { response = .failure("failed", String(describing: error)) }
          } else {
            response = .failure(error.code, error.message)
          }
        } catch { response = .failure("failed", String(describing: error)) }
        guard !Task.isCancelled else { return }
        let id = (try! JSONSerialization.jsonObject(with: rpcID) as! [Any])[0]
        send(body(response).merging(["jsonrpc": "2.0", "id": id]) { $1 })
      }
    }
  }

  private static func requestKey(_ id: Any) -> String? {
    if let string = id as? String { return "string:" + string }
    if let number = id as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
      return "number:" + number.stringValue
    }
    return nil
  }

  /// The first way `arguments` break the schema, or nil when they fit.
  private static func problem(_ arguments: [String: Any], schema: [String: Any]) -> String? {
    let properties = schema["properties"] as! [String: [String: Any]]
    if let missing = (schema["required"] as! [String]).first(where: { arguments[$0] == nil }) {
      return "\(missing) is required."
    }
    for (key, value) in arguments.sorted(by: { $0.key < $1.key }) {
      guard let property = properties[key] else { return "\(key) is not an argument of this tool." }
      switch property["type"] as? String {
      case "boolean":
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
          return "\(key) must be true or false."
        }
      case "integer":
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
          n.doubleValue.isFinite, n.doubleValue.rounded() == n.doubleValue
        else { return "\(key) must be a whole number." }
        if let min = property["minimum"] as? Int, n.doubleValue < Double(min) {
          return "\(key) must be at least \(min)."
        }
        if let max = property["maximum"] as? Int, n.doubleValue > Double(max) {
          return "\(key) must be at most \(max)."
        }
      default:
        guard let s = value as? String, !s.isEmpty else {
          return "\(key) must be a non-empty string."
        }
        if let values = property["enum"] as? [String], !values.contains(s) {
          return "\(key) must be one of \(values.joined(separator: ", "))."
        }
      }
    }
    return nil
  }

  /// Sorted keys make the text the same on every run (1.0.3's order was random per process, so no
  /// host can rely on it); slashes stay escaped as before.
  private static let resultEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }()

  private static func toolResult(_ response: ControlResponse) -> [String: Any] {
    let data = try! resultEncoder.encode(response)
    return [
      "structuredContent": try! JSONSerialization.jsonObject(with: data), "isError": !response.ok,
      "content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]],
    ]
  }
}
