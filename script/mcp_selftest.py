#!/usr/bin/env python3 -I
"""Stdio self-test of `upkeep mcp` against a fake app socket, so no real app is touched.

usage: script/mcp_selftest.py <path to the built upkeep binary> [baseline transcript]

Covers both handshakes (initialize at 2025-06-18 and 2025-11-25, and 2026-07-28 `_meta`),
skills/list, skills/get and resources/read with the digest re-hashed from the served text,
tasks create/get/cancel, and that undeclared or unknown capabilities change nothing.
"""

import hashlib, json, os, shutil, socket, subprocess, sys, tempfile, threading

BINARY = sys.argv[1]
MODERN = {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
          "io.modelcontextprotocol/clientInfo": {"name": "selftest", "version": "1"},
          "io.modelcontextprotocol/clientCapabilities": {"extensions": {"example.com/unknown": {}}}}
TASKS = json.loads(json.dumps(MODERN))
TASKS["io.modelcontextprotocol/clientCapabilities"]["extensions"]["io.modelcontextprotocol/tasks"] = {}

# Fake app: one job that runs until cancelled or polled three times.
jobs, seen = {}, []


def answer(request):
    seen.append(request)
    command, args = request["command"], request.get("args", {})
    if command == "update":
        target = args["target"]
        if target == "all":  # one app waiting: still Update All, so still no task
            return {"ok": True, "data": {"results": [{"jobId": "j1", "status": "started", "state": "running"}]}}
        if target == "handoff":
            return {"ok": True, "data": {"results": [{"status": "handOff", "label": "App Store"}]}}
        jobs[target] = {"polls": 0, "caller": request["caller"], "cancelled": False}
        return {"ok": True, "data": {"results": [{"jobId": target, "status": "started", "state": "running"}]}}
    if command in ("status", "cancel"):
        job = jobs.get(args.get("job"))
        if job is None:
            return {"ok": False, "code": "not_found", "message": "No job."}
        if command == "cancel":
            if job["caller"] != request["caller"]:
                return {"ok": False, "code": "forbidden_caller", "message": "Not yours."}
            job["cancelled"] = True
        job["polls"] += 1
        state = "cancelled" if job["cancelled"] else ("updated" if job["polls"] > 2 else "running")
        return {"ok": True, "data": {"job": {"jobId": args["job"], "state": state}}}
    return {"ok": True, "data": {"command": command}}


def serve(listener):
    while True:
        try:
            client, _ = listener.accept()
        except OSError:
            return
        with client:
            line = client.makefile("rb").readline()
            reply = dict(version=1, **answer(json.loads(line)))
            client.sendall((json.dumps(reply) + "\n").encode())


def session(lines, home):
    """Runs one server process, sending each line only after the previous reply."""
    process = subprocess.Popen([BINARY, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               env={**os.environ, "UPKEEP_HOME": home}, text=True)
    replies = []
    for message in lines:
        process.stdin.write(json.dumps(message) + "\n")
        process.stdin.flush()
        if "id" in message:
            replies.append(json.loads(process.stdout.readline()))
    process.stdin.close()
    process.wait(timeout=30)
    return replies


failures = []


def check(condition, label):
    print(("PASS " if condition else "FAIL ") + label)
    if not condition:
        failures.append(label)


def rpc(id, method, params=None, meta=None):
    message = {"jsonrpc": "2.0", "id": id, "method": method}
    if params is not None or meta is not None:
        message["params"] = dict(params or {}, **({"_meta": meta} if meta else {}))
    return message


def normalised(reply):
    """Tool results carry JSON text whose key order is not fixed; compare it parsed."""
    for item in (reply.get("result") or {}).get("content", []):
        item["text"] = json.loads(item["text"])
    return reply


home = tempfile.mkdtemp(prefix="upk-", dir="/private/tmp")  # socket paths max 103 bytes
listener = socket.socket(socket.AF_UNIX)
listener.bind(os.path.join(home, "control.sock"))
listener.listen()
threading.Thread(target=serve, args=(listener,), daemon=True).start()
try:
    # Legacy: the same transcript as before this change.
    legacy = [
        rpc(1, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "codex", "version": "0.171"}}),
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        rpc(2, "initialize", {"protocolVersion": "2025-11-25", "capabilities": {"extensions": {"io.modelcontextprotocol/skills": {}}}}),
        rpc(3, "tools/list"),
        rpc(4, "tools/call", {"name": "update", "arguments": {"nope": 1}}),
        rpc(5, "nope/nope"), rpc(6, "ping"), rpc(7, "resources/list"),
        rpc(8, "tools/call", {"name": "update", "arguments": {"target": "legacy"}}),
    ]
    old = session(legacy, home)
    check(old[0]["result"]["protocolVersion"] == "2025-06-18", "legacy: initialize keeps 2025-06-18")
    check(old[1]["result"]["protocolVersion"] == "2025-11-25", "legacy: initialize keeps 2025-11-25")
    check(old[1]["result"]["capabilities"] == {"tools": {}}, "legacy: no resources or extensions advertised")
    check(all("resultType" not in (r.get("result") or {}) for r in old), "legacy: no resultType")
    check(old[6].get("error", {}).get("code") == -32601, "legacy: resources/list still unknown")
    check(old[7]["result"]["structuredContent"]["data"]["results"][0]["jobId"] == "legacy",
          "legacy: update answers synchronously, no task")
    if len(sys.argv) > 2:
        baseline = [normalised(json.loads(line)) for line in open(sys.argv[2])]
        # The baseline was recorded with no app running; only reply 8 depends on the socket.
        check([normalised(r) for r in old[:7]] == baseline[:7], "legacy: replies 1-7 identical to the baseline")

    # 2026-07-28, no tasks capability (an unknown extension is declared and ignored).
    modern = session([
        rpc(1, "server/discover", meta=MODERN),
        rpc(2, "tools/list", meta=MODERN),
        rpc(3, "skills/list", meta=MODERN),
        rpc(4, "skills/get", {"uri": "skill://upkeep/SKILL.md"}, MODERN),
        rpc(5, "resources/read", {"uri": "skill://upkeep/SKILL.md"}, MODERN),
        rpc(6, "resources/read", {"uri": "skill://nope/SKILL.md"}, MODERN),
        rpc(7, "tools/call", {"name": "update", "arguments": {"target": "plain"}}, MODERN),
        rpc(8, "tasks/get", {"taskId": "plain"}, MODERN),
        rpc(9, "tools/list", meta=dict(MODERN, **{"io.modelcontextprotocol/protocolVersion": "1900-01-01"})),
        rpc(10, "tools/list", meta={"io.modelcontextprotocol/protocolVersion": "2026-07-28"}),
        rpc(11, "resources/list", meta=MODERN),
        rpc(12, "resources/templates/list", meta=MODERN),
    ], home)
    r = {reply["id"]: reply for reply in modern}
    discover = r[1]["result"]
    check(discover["supportedVersions"] == ["2026-07-28"] and discover["resultType"] == "complete",
          "modern: server/discover")
    check(set(discover["capabilities"]["extensions"]) == {"io.modelcontextprotocol/skills", "io.modelcontextprotocol/tasks"}
          and "resources" in discover["capabilities"], "modern: declares resources, skills and tasks")
    check(all(r[i]["result"].get("ttlMs", -1) >= 0 and r[i]["result"].get("cacheScope") in ("public", "private")
              for i in (1, 2, 3, 4, 5, 11, 12)), "modern: ttlMs and cacheScope on discover, lists and reads")
    check(all(r[i]["result"]["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] == "upkeep"
              for i in (1, 2, 3, 7)), "modern: serverInfo in result _meta")
    text = r[5]["result"]["contents"][0]["text"].encode()
    digest = "sha256:" + hashlib.sha256(text).hexdigest()
    for source, entry in (("skills/list", r[3]["result"]["skills"][0]), ("skills/get", r[4]["result"]["skill"])):
        manifest = entry["resources"][0]
        check(manifest == {"uri": "skill://upkeep/SKILL.md", "digest": digest, "size": len(text)},
              f"skills: {source} digest and size match the served bytes")
    check(text.startswith(b"---\nname: upkeep\ndescription: ") and r[3]["result"]["skills"][0]["frontmatter"]["name"] == "upkeep",
          "skills: SKILL.md frontmatter name is upkeep")
    check(r[6].get("error", {}).get("code") == -32602, "modern: unknown resource is -32602")
    check(r[7]["result"]["resultType"] == "complete" and "taskId" not in r[7]["result"],
          "tasks: undeclared capability keeps update synchronous")
    check(r[8].get("error", {}).get("code") == -32021, "tasks: tasks/get without the capability is -32021")
    check(r[9]["error"]["code"] == -32022 and r[9]["error"]["data"]["requested"] == "1900-01-01",
          "modern: unsupported version is -32022")
    check(r[10].get("error", {}).get("code") == -32602, "modern: missing clientCapabilities is -32602")

    # 2026-07-28 with tasks: create, get, cancel.
    tasked = session([
        rpc(1, "tools/call", {"name": "update", "arguments": {"target": "t1"}}, TASKS),
        rpc(2, "tasks/get", {"taskId": "t1"}, TASKS),
        rpc(3, "tasks/get", {"taskId": "t1"}, TASKS),
        rpc(4, "tasks/get", {"taskId": "t1"}, TASKS),
        rpc(5, "tools/call", {"name": "update", "arguments": {"target": "t2"}}, TASKS),
        rpc(6, "tasks/cancel", {"taskId": "t2"}, TASKS),
        rpc(7, "tasks/get", {"taskId": "t2"}, TASKS),
        rpc(8, "tasks/get", {"taskId": "missing"}, TASKS),
        rpc(9, "tools/call", {"name": "update", "arguments": {"target": "all"}}, TASKS),
        rpc(10, "tools/call", {"name": "update", "arguments": {"target": "handoff"}}, TASKS),
        rpc(11, "tasks/update", {"taskId": "t1", "inputResponses": {}}, TASKS),
        rpc(12, "tools/call", {"name": "list", "arguments": {}}, TASKS),
    ], home)
    t = {reply["id"]: reply for reply in tasked}
    created = t[1]["result"]
    check(created["resultType"] == "task" and created["taskId"] == "t1" and created["status"] == "working"
          and all(k in created for k in ("createdAt", "lastUpdatedAt", "ttlMs")), "tasks: update returns CreateTaskResult")
    check(t[2]["result"]["status"] == "working" and t[2]["result"]["resultType"] == "complete", "tasks: tasks/get working")
    final = t[4]["result"]
    check(final["status"] == "completed" and final["result"]["structuredContent"]["data"]["job"]["state"] == "updated"
          and final["result"].get("resultType") == "complete"
          and final["createdAt"] == created["createdAt"], "tasks: tasks/get completed with the tool result inline")
    check(t[6]["result"] == {"resultType": "complete", "_meta": t[6]["result"]["_meta"]}, "tasks: tasks/cancel acks")
    check(any(s["command"] == "cancel" and s["args"] == {"job": "t2"} and s["caller"].startswith("mcp-selftest-")
              for s in seen), "tasks: tasks/cancel reaches the app's cancel with the caller")
    check(t[7]["result"]["status"] == "cancelled", "tasks: cancelled task reports cancelled")
    check(t[8].get("error", {}).get("code") == -32602, "tasks: unknown task is -32602")
    check("taskId" not in t[9]["result"] and "taskId" not in t[10]["result"], "tasks: update all and hand-offs stay synchronous")
    check(t[11].get("error", {}).get("code") == -32602, "tasks: tasks/update is refused")
    check("taskId" not in t[12]["result"], "tasks: other tools never become tasks")
    callers = {s["caller"] for s in seen if s["command"] in ("update", "cancel") and s["args"].get("target", s["args"].get("job", "")).startswith("t")}
    check(len(callers) == 1, "modern: one stable caller across stateless requests")
finally:
    listener.close()
    shutil.rmtree(home, ignore_errors=True)

print(f"{len(failures)} failed" if failures else "all passed")
sys.exit(1 if failures else 0)
