import Foundation

/// Script replies without connecting to the user's Rex server or launching an editor.
private final class TestSocket: RexMessages {
  var sent: [Object] = []
  var replies: [Object]

  init(_ welcome: Object) { replies = [welcome] }

  func sendJSON(_ message: Object) { sent.append(message) }

  func receiveJSON() -> Object {
    precondition(!replies.isEmpty, "Unexpected request: \(sent.last ?? [:])")
    return replies.removeFirst()
  }

  func respond(_ id: Int, _ payload: Object = [:]) {
    replies.append(["type": "response", "id": String(id), "payload": payload])
  }

  func payload(_ index: Int, _ method: String) -> Object {
    precondition(sent[index]["method"] as? String == method)
    return sent[index]["payload"] as! Object
  }
}

func testRexAPI() throws {
  for revision in [31, 69, 73, 75] {
    let socket = TestSocket(["type": "welcome", "api_revision": revision, "api_server_revision": 80])
    let api = try RexAPI(socket: socket)
    precondition(api.revision == revision)
    let hello = socket.sent[0]
    precondition(hello["type"] as? String == "hello")
    precondition(hello["api_min_revision"] as? Int == 31 && hello["api_revision"] as? Int == 75)
  }

  // A missing, out-of-range or malformed welcome must never lead to a session.
  for welcome: Object in [
    ["type": "welcome", "api_revision": 30], ["type": "welcome", "api_revision": 76],
    ["type": "welcome", "api_server_revision": 75], ["type": "error", "api_revision": 31]
  ] {
    let socket = TestSocket(welcome)
    precondition((try? RexAPI(socket: socket)) == nil)
    precondition(socket.sent.count == 1 && socket.sent[0]["type"] as? String == "hello")
  }

  let socket = TestSocket(["type": "welcome", "api_revision": 31])
  let api = try RexAPI(socket: socket)
  let cmd = ["nvim", "-p", "first file.md", "second.md"]
  for (index, keepShell) in [(1, true), (2, false)] {
    socket.respond(index)
    _ = try api.createSession(cwd: URL(fileURLWithPath: "/tmp"), command: cmd, keepShell: keepShell)
    let windows = socket.payload(index, "session.create")["initial_windows"] as! [Object]
    let layout = windows[0]["layout"] as! Object
    let terminal = layout["block"] as! Object
    let options = terminal["options"] as! Object
    precondition(terminal["flavor"] as? String == "com.superlogical.terminal.shell")
    precondition(options["cwd"] as? String == "/tmp")
    if keepShell {
      precondition(options["initial_input"] as? String == "nvim -p 'first file.md' second.md\r")
      precondition(options["command"] == nil)
    } else {
      precondition(options["command"] as? [String] == cmd && options["initial_input"] == nil)
    }
  }

  let target = ["session_id": "moved", "window_id": "tab", "block_id": "pane"]
  socket.respond(3, ["results": [["status": "resolved", "target": target]]])
  let resolved = try api.resolve("pane", kind: "block")
  precondition(resolved as? [String: String] == target)
  socket.respond(4)
  socket.replies.append(["type": "event", "seq": 1])
  socket.respond(5, ["foreground": ["pid": 123]])
  let process = try api.inPane("com.superlogical.terminal.process", session: "moved", block: "pane")
  precondition((process["foreground"] as? Object)?["pid"] as? Int == 123)
  socket.respond(6)
  _ = try api.inPane("session.focus_block", session: "moved", block: "pane")
  precondition(socket.payload(4, "session.attach")["session_id"] as? String == "moved")
  precondition(socket.payload(6, "session.focus_block")["block_id"] as? String == "pane")
  socket.respond(7)
  try api.select(session: "moved", window: "tab", client: "local")
  let action = socket.payload(7, "client.perform")
  precondition(action["client_id"] as? String == "local" && action["action"] as? String == "session.select")
  precondition(action["args"] as? [String: String] == ["session_id": "moved", "window_id": "tab"])

  socket.replies.append(["type": "response", "id": "8", "error": ["message": "refused"]])
  precondition((try? api.call("client.list")) == nil)
  socket.respond(100)
  precondition((try? api.call("client.list")) == nil)
  let sent = socket.sent.count
  precondition((try? api.call("session.create")) == nil && socket.sent.count == sent)
  print("Rex control API tests passed")
}
