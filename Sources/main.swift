// rex-to-nvim: receives "open file" events from Finder and LaunchServices,
// forwards them to Rex as a new session running Neovim, then exits.
//
// The app never shows a Dock icon (LSUIElement) or a dialog, and quits as
// soon as the files have been handed off. Failures go to the log.

import AppKit
import CryptoKit
import UniformTypeIdentifiers

let rexBundleID = "com.superlogical.rex"
let home = FileManager.default.homeDirectoryForCurrentUser

/// Append to ~/Library/Logs/rex-to-nvim.log. Past 1 MB it's moved to
/// rex-to-nvim.1.log (replacing the previous one), so it never grows unbounded.
func log(_ message: String) {
  let fm = FileManager.default
  let url = home.appendingPathComponent("Library/Logs/rex-to-nvim.log")
  if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
    let previous = url.deletingLastPathComponent().appendingPathComponent("rex-to-nvim.1.log")
    try? fm.removeItem(at: previous)
    try? fm.moveItem(at: url, to: previous)
  }
  let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
  if let handle = try? FileHandle(forWritingTo: url) {
    handle.seekToEndOfFile()
    handle.write(line.data(using: .utf8)!)
    try? handle.close()
  } else {
    try? line.write(to: url, atomically: true, encoding: .utf8)
  }
}

struct ForwardError: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

// MARK: - Config

/// Optional overrides, read from ~/.config/rex-to-nvim/config.json.
struct Config: Decodable {
  /// Optional local control socket for a custom Rex server.
  var rexSocket: String?
  /// Rex app to switch to the new session: "auto" (this Mac), "none", or a client label or ID.
  var client: String?
  /// Command to run in the session. "{files}" expands to every opened path, "{file}" to the first.
  var command: [String]?
  /// Run the command from a shell, so quitting it leaves a shell instead of ending
  /// the session. Default true.
  var keepShell: Bool?
  /// Working directory: "gitRoot" (the file's git repository, else its folder) or "parent".
  var cwd: String?
  /// Open files from a git repository in a Neovim already running in that repository,
  /// instead of starting a new session. Default true.
  var reuseNvim: Bool?
  /// Ex command a reused Neovim opens each file with. Default "tab drop".
  var openCommand: String?

  static func load() -> Config {
    let url = home.appendingPathComponent(".config/rex-to-nvim/config.json")
    guard let data = try? Data(contentsOf: url) else { return Config() }
    do {
      return try JSONDecoder().decode(Config.self, from: data)
    } catch {
      log("ignoring invalid config \(url.path): \(error)")
      return Config()
    }
  }
}

// MARK: - Processes

struct ProcessResult {
  let status: Int32
  let stdout: Data
  let stderr: String
}

/// Run a command to completion. With a timeout, a command still running after it
/// is terminated (and reports a nonzero status).
@discardableResult
func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval? = nil) throws -> ProcessResult {
  let process = Process()
  process.executableURL = executable
  process.arguments = arguments
  let stdout = Pipe(), stderr = Pipe()
  process.standardOutput = stdout
  process.standardError = stderr
  try process.run()
  if let timeout {
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
      if process.isRunning { process.terminate() }
    }
  }
  // Drain stderr concurrently so a chatty command can't fill the pipe and stall.
  var errData = Data()
  let errDone = DispatchSemaphore(value: 0)
  DispatchQueue.global().async {
    errData = stderr.fileHandleForReading.readDataToEndOfFile()
    errDone.signal()
  }
  let outData = stdout.fileHandleForReading.readDataToEndOfFile()
  errDone.wait()
  process.waitUntilExit()
  return ProcessResult(status: process.terminationStatus, stdout: outData,
                       stderr: String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

let loginShell = URL(fileURLWithPath: String(cString: getpwuid(getuid()).pointee.pw_shell)).lastPathComponent

/// Quote a word so the login shell reads it back unchanged.
func shellQuote(_ word: String) -> String {
  let plain = !word.isEmpty && word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_./+:,@".contains($0)) }
  if plain { return word }
  if loginShell == "fish" {
    return "'" + word.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
  }
  return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func parentPID(of pid: pid_t) -> pid_t? {
  var info = kinfo_proc()
  var size = MemoryLayout<kinfo_proc>.stride
  var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
  guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
  return info.kp_eproc.e_ppid
}

// MARK: - Git

/// The nearest folder containing .git, which is a folder in a normal clone and a
/// file in a worktree or submodule.
func gitRoot(of start: URL) -> URL? {
  var dir = start.resolvingSymlinksInPath()
  // Stop below the home folder, so a dotfiles repo at ~ doesn't swallow everything.
  let homePath = home.resolvingSymlinksInPath().path
  while dir.path != "/" && dir.path != homePath {
    if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
      return dir
    }
    dir = dir.deletingLastPathComponent()
  }
  return nil
}

// MARK: - Neovim

/// A Neovim running in the foreground of a Rex pane.
struct NvimInstance {
  let session: String
  let window: String?
  let block: String
  let binary: URL
  let server: String
  let cwd: URL
}

/// A Neovim editor process with an RPC socket. Neovim 0.10+ runs the editor in a
/// child of the UI process that Rex sees in the foreground.
struct NvimProcess {
  let pid: pid_t
  let binary: String
  let socket: String
  let environment: [String: String]
}

/// Every running Neovim that has an RPC socket.
func nvimProcesses() -> [NvimProcess] {
  allProcessIDs().compactMap { pid in
    guard let binary = processPath(pid), (binary as NSString).lastPathComponent == "nvim",
          let (arguments, environment) = processArgumentsAndEnvironment(pid),
          let socket = nvimSocket(pid: pid, arguments: arguments, environment: environment) else { return nil }
    return NvimProcess(pid: pid, binary: binary, socket: socket, environment: environment)
  }
}

/// Neovim listens on `--listen <path>` if given, otherwise on nvim.<pid>.0 in its
/// run directory: $XDG_RUNTIME_DIR if set, else $TMPDIR/nvim.$USER/<random>/.
/// The UI process has no socket of its own.
func nvimSocket(pid: pid_t, arguments: [String], environment: [String: String]) -> String? {
  let fm = FileManager.default
  if let index = arguments.firstIndex(of: "--listen"), index + 1 < arguments.count {
    let address = arguments[index + 1]
    return address.hasPrefix("/") && fm.fileExists(atPath: address) ? address : nil
  }
  let name = "nvim.\(pid).0"
  var bases: [String] = []
  for base in [environment["XDG_RUNTIME_DIR"], environment["TMPDIR"], NSTemporaryDirectory()].compactMap({ $0 })
  where !bases.contains(base) {
    bases.append(base)
  }
  for base in bases.map(URL.init(fileURLWithPath:)) {
    let direct = base.appendingPathComponent(name)
    if fm.fileExists(atPath: direct.path) { return direct.path }
    let userDir = base.appendingPathComponent("nvim.\(NSUserName())")
    for random in (try? fm.contentsOfDirectory(atPath: userDir.path)) ?? [] {
      let candidate = userDir.appendingPathComponent(random).appendingPathComponent(name)
      if fm.fileExists(atPath: candidate.path) { return candidate.path }
    }
  }
  return nil
}

func allProcessIDs() -> [pid_t] {
  let count = proc_listallpids(nil, 0)
  guard count > 0 else { return [] }
  // Leave room for processes started since counting.
  var pids = [pid_t](repeating: 0, count: Int(count) + 64)
  let found = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
  return Array(pids.prefix(Int(max(found, 0))))
}

/// A process's current working directory, or nil if it isn't running.
func processCwd(_ pid: pid_t) -> URL? {
  var info = proc_vnodepathinfo()
  let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
  guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
  let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
  return path.isEmpty ? nil : URL(fileURLWithPath: path)
}

func processPath(_ pid: pid_t) -> String? {
  var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
  guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
  return String(cString: buffer)
}

/// A process's arguments (without argv[0]) and environment, from KERN_PROCARGS2:
/// argc, the executable path and its NUL padding, then argv and environ as
/// NUL-terminated strings. Only the user's own processes are readable.
func processArgumentsAndEnvironment(_ pid: pid_t) -> (arguments: [String], environment: [String: String])? {
  var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
  var size = 0
  guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
  var buffer = [UInt8](repeating: 0, count: size)
  guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
  let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })

  var index = MemoryLayout<Int32>.size
  func nextString() -> String? {
    guard index < size else { return nil }
    let start = index
    while index < size && buffer[index] != 0 { index += 1 }
    defer { index += 1 }
    return String(decoding: buffer[start..<index], as: UTF8.self)
  }
  _ = nextString()  // executable path
  while index < size && buffer[index] == 0 { index += 1 }
  var argv: [String] = []
  for _ in 0..<argc {
    guard let argument = nextString() else { break }
    argv.append(argument)
  }
  var environment: [String: String] = [:]
  while let entry = nextString(), !entry.isEmpty {
    guard let equals = entry.firstIndex(of: "=") else { continue }
    environment[String(entry[..<equals])] = String(entry[entry.index(after: equals)...])
  }
  return (Array(argv.dropFirst()), environment)
}

/// Quote a string as a Vim single-quoted string literal.
func vimQuote(_ string: String) -> String {
  "'" + string.replacingOccurrences(of: "'", with: "''") + "'"
}

// MARK: - Rex control API

typealias Object = [String: Any]

/// Message boundaries for Rex's request/response protocol.
protocol RexMessages {
  func sendJSON(_ message: Object) throws
  func receiveJSON() throws -> Object
}

/// A local WebSocket for one forward. URLSession's WebSocket API cannot connect
/// to a Unix socket. Rex uses text frames, without compression or extensions.
final class RexSocket: RexMessages {
  private let fd: Int32
  private var buffer = Data()
  private var deadline = DispatchTime.now() + 5
  private var upgraded = false
  private let limit = 1 << 20

  init(path: String) throws {
    var address = sockaddr_un()
    let bytes = Array(path.utf8) + [0]
    guard path.hasPrefix("/"), !path.utf8.contains(0),
          bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
      throw ForwardError("Invalid Rex socket path: \(path)")
    }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

    fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw ForwardError("Cannot create Rex socket") }
    var one: Int32 = 1
    guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
          fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
          fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw ForwardError("Cannot configure Rex socket") }
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    if result != 0 {
      var error = errno
      if error == EINPROGRESS {
        try wait(Int16(POLLOUT))
        var length = socklen_t(MemoryLayout.size(ofValue: error))
        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) != 0 { error = errno }
      }
      guard error == 0 else { throw ForwardError("Cannot connect to Rex at \(path): \(String(cString: strerror(error)))") }
    }
    var uid: uid_t = 0, gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else {
      throw ForwardError("Rex socket belongs to another user")
    }
    try upgrade()
    upgraded = true
  }

  deinit {
    if upgraded {
      deadline = .now() + .milliseconds(50)
      try? sendFrame(8, Data([3, 232]))  // Normal closure, code 1000.
    }
    close(fd)
  }

  private func wait(_ events: Int16) throws {
    var p = pollfd(fd: fd, events: events, revents: 0)
    while true {
      let now = DispatchTime.now().uptimeNanoseconds
      guard now < deadline.uptimeNanoseconds else { throw ForwardError("Rex connection timed out") }
      let ms = Int32((deadline.uptimeNanoseconds - now) / 1_000_000) + 1
      let result = poll(&p, 1, ms)
      if result > 0 { return }
      if result == 0 { throw ForwardError("Rex connection timed out") }
      if errno != EINTR { throw ForwardError("Rex socket poll failed") }
    }
  }

  private func writeAll(_ data: Data) throws {
    try data.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        try wait(Int16(POLLOUT))
        let count = send(fd, bytes.baseAddress! + offset, bytes.count - offset, 0)
        if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
        guard count > 0 else { throw ForwardError("Rex socket write failed") }
        offset += count
      }
    }
  }

  private func fill() throws {
    var chunk = [UInt8](repeating: 0, count: 16384)
    while true {
      try wait(Int16(POLLIN))
      let count = recv(fd, &chunk, chunk.count, 0)
      if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
      guard count > 0 else { throw ForwardError("Rex disconnected") }
      buffer.append(contentsOf: chunk.prefix(count))
      return
    }
  }

  private func read(_ length: Int) throws -> Data {
    while buffer.count < length { try fill() }
    defer { buffer.removeFirst(length) }
    return buffer.prefix(length)
  }

  private func upgrade() throws {
    let key = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
    let request = ["GET /api/control HTTP/1.1", "Host: rex", "Connection: Upgrade", "Upgrade: websocket",
                   "Sec-WebSocket-Key: \(key)", "Sec-WebSocket-Version: 13",
                   "Sec-WebSocket-Protocol: rex.control.v1", "", ""].joined(separator: "\r\n")
    try writeAll(Data(request.utf8))
    let separator = Data("\r\n\r\n".utf8)
    while buffer.count < 16384 && buffer.range(of: separator) == nil { try fill() }
    guard let end = buffer.range(of: separator)?.upperBound, end <= 16384 else {
      throw ForwardError("Oversized Rex response header")
    }
    let header = try read(end)
    let lines = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n")
    var fields = [String: String]()
    for line in lines.dropFirst() {
      let parts = line.split(separator: ":", maxSplits: 1)
      if parts.count == 2 { fields[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces) }
    }
    // RFC 6455 requires SHA-1 here for the WebSocket upgrade.
    let challenge = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
    let accept = Data(Insecure.SHA1.hash(data: challenge)).base64EncodedString()
    guard lines[0].hasPrefix("HTTP/1.1 101 "), fields["upgrade"]?.lowercased() == "websocket",
          fields["connection"]?.lowercased() == "upgrade",
          fields["sec-websocket-accept"] == accept, fields["sec-websocket-protocol"] == "rex.control.v1" else {
      throw ForwardError("Rex refused the control WebSocket upgrade")
    }
  }

  private func sendFrame(_ opcode: UInt8, _ data: Data) throws {
    guard data.count <= limit else { throw ForwardError("Rex request too large") }
    var frame = Data([0x80 | opcode])
    if data.count < 126 {
      frame.append(0x80 | UInt8(data.count))
    } else {
      let short = data.count <= 65535
      frame.append(short ? 0xfe : 0xff)
      withUnsafeBytes(of: UInt64(data.count).bigEndian) { frame.append(contentsOf: $0.suffix(short ? 2 : 8)) }
    }
    let mask = (0..<4).map { _ in UInt8.random(in: .min ... .max) }
    frame.append(contentsOf: mask)
    for (i, byte) in data.enumerated() { frame.append(byte ^ mask[i % 4]) }
    try writeAll(frame)
  }

  /// One deadline covers a whole exchange, including interleaved events and pings.
  func sendJSON(_ message: Object) throws {
    deadline = .now() + 5
    try sendFrame(1, JSONSerialization.data(withJSONObject: message))
  }

  func receiveJSON() throws -> Object {
    var message = Data()
    var continuation = false
    while true {
      let header = try read(2)
      let first = header.first!, second = header.last!
      let opcode = first & 15, final = first & 128 != 0
      let invalid = ForwardError("Invalid Rex WebSocket frame")
      guard first & 0x70 == 0, second < 128, opcode < 8 || (final && second <= 125) else { throw invalid }
      let length = second < 126 ? UInt64(second) :
        try read(second == 126 ? 2 : 8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
      guard length <= limit else { throw invalid }
      let payload = try read(Int(length))
      switch opcode {
      case 8:
        upgraded = false
        try? sendFrame(8, payload)
        throw ForwardError("Rex closed the connection: \(String(decoding: payload.dropFirst(2), as: UTF8.self))")
      case 9: try sendFrame(10, payload)
      case 10: continue
      case 0, 1:
        guard continuation == (opcode == 0), message.count + payload.count <= limit else { throw invalid }
        message.append(payload)
        continuation = true
        if final {
          guard let json = try JSONSerialization.jsonObject(with: message) as? Object else { throw invalid }
          return json
        }
      default: throw invalid
      }
    }
  }
}

/// One request at a time. Attached sessions can send events between replies.
final class RexAPI {
  static let revisions = 31...75
  private let socket: RexMessages
  private var nextID = 0
  private var ready = true
  private var attached = Set<String>()
  let revision: Int

  init(socket: RexMessages) throws {
    self.socket = socket
    try socket.sendJSON(["type": "hello", "client": ["kind": "cli", "name": "rex-to-nvim", "platform": "macos"],
                         "api_min_revision": Self.revisions.lowerBound, "api_revision": Self.revisions.upperBound])
    let welcome = try socket.receiveJSON()
    // api_server_revision is the server's maximum, not the agreed revision.
    guard welcome["type"] as? String == "welcome", let value = welcome["api_revision"] as? Int,
          Self.revisions.contains(value) else {
      throw ForwardError("Rex did not negotiate a supported API revision (\(Self.revisions))")
    }
    revision = value
  }

  @discardableResult
  func call(_ method: String, _ payload: Object = [:]) throws -> Object {
    // A timed-out or malformed reply leaves the stream out of sync. Even if a
    // caller ignores a failed probe, never send another command on that stream.
    guard ready else { throw ForwardError("Rex control connection lost") }
    ready = false
    nextID += 1
    let id = String(nextID)
    try socket.sendJSON(["type": "request", "id": id, "method": method, "payload": payload])
    while true {
      let reply = try socket.receiveJSON()
      if reply["type"] as? String == "event" { continue }
      guard reply["type"] as? String == "response", reply["id"] as? String == id else {
        throw ForwardError("Unexpected Rex response to \(method)")
      }
      ready = true
      if let error = reply["error"] as? Object {
        throw ForwardError("Rex API \(revision) \(method): \(error["message"] as? String ?? "request failed")")
      }
      return reply["payload"] as? Object ?? [:]
    }
  }

  func resolve(_ query: String, kind: String) throws -> Object? {
    let reply = try call("target.resolve", ["kinds": [kind], "queries": [query]])
    guard let row = (reply["results"] as? [Object])?.first, row["status"] as? String == "resolved" else { return nil }
    return row["target"] as? Object
  }

  /// Queue input on the shell during creation so it survives when Neovim exits.
  func createSession(cwd: URL, command: [String], keepShell: Bool) throws -> Object {
    var options: Object = ["cwd": cwd.path]
    if keepShell {
      options["initial_input"] = command.map(shellQuote).joined(separator: " ") + "\r"
    } else {
      options["command"] = command
    }
    let terminal: Object = ["flavor": "com.superlogical.terminal.shell", "options": options]
    return try call("session.create", ["initial_windows": [["layout": ["block": terminal]]]])
  }

  func select(session: String, window: String?, client: String) throws {
    var args = ["session_id": session]
    args["window_id"] = window
    try call("client.perform", ["client_id": client, "action": "session.select",
                                "args": args, "origin": "cli", "timeout_ms": 3000])
  }

  /// Only attach when we need a session-scoped method. Creating a session
  /// doesn't attach us, and attaching a second time would resend its full view.
  func inPane(_ method: String, session: String, block: String) throws -> Object {
    if !attached.contains(session) {
      try call("session.attach", ["session_id": session])
      attached.insert(session)
    }
    return try call(method, ["session_id": session, "block_id": block])
  }
}

// MARK: - Forwarding

struct Forwarder {
  let config: Config
  let rex: RexAPI

  init(config: Config) throws {
    self.config = config
    let path = config.rexSocket.map { ($0 as NSString).expandingTildeInPath }
      ?? home.appendingPathComponent("Library/Application Support/rex/server.sock").path
    rex = try RexAPI(socket: RexSocket(path: path))
  }

  func forward(_ urls: [URL], isLatestRequest: () -> Bool) throws {
    // One session per working directory, with every file from it open in tabs.
    var groups: [(cwd: URL, repo: URL?, files: [URL])] = []
    if urls.isEmpty {
      groups.append((home, nil, []))
    }
    for url in urls {
      let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
      let folder = isDirectory ? url : url.deletingLastPathComponent()
      let repo = gitRoot(of: folder)
      let cwd = config.cwd == "parent" ? folder : repo ?? folder
      if let index = groups.firstIndex(where: { $0.cwd == cwd }) {
        groups[index].files.append(url)
      } else {
        groups.append((cwd, repo, [url]))
      }
    }

    var lastShown: (session: String, window: String?, block: String, isNew: Bool)?
    for group in groups {
      if config.reuseNvim ?? true, let repo = group.repo {
        if let nvim = runningNvims(in: repo).first(where: { open(group.files, in: $0) }) {
          log("opened \(group.files.map(\.path)) in running nvim in \(nvim.block) of \(nvim.session) (cwd \(nvim.cwd.path))")
          lastShown = (nvim.session, nvim.window, nvim.block, false)
          continue
        }
      }

      // Paths inside the working directory are passed relative to it, which reads
      // better in shell history.
      let root = group.cwd.resolvingSymlinksInPath().path + "/"
      let paths = group.files.map { file in
        let path = file.resolvingSymlinksInPath().path
        return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : file.path
      }
      let template = config.command ?? ["nvim", "-p", "{files}"]
      let command = template.flatMap { part -> [String] in
        if part == "{files}" { return paths }
        guard part.contains("{file}") else { return [part] }
        guard let first = paths.first else { return [] }
        return [part.replacingOccurrences(of: "{file}", with: first)]
      }
      let result = try rex.createSession(cwd: group.cwd, command: command, keepShell: config.keepShell ?? true)
      guard let session = result["session_id"] as? String,
            let window = (result["initial_windows"] as? [Object])?.first,
            let block = (window["block_ids"] as? [String])?.first else {
        throw ForwardError("Missing session or terminal in Rex session.create response")
      }
      log("opened \(group.files.map(\.path)) in \(session) (cwd \(group.cwd.path))")
      lastShown = (session, window["window_id"] as? String, block, true)
    }

    if let lastShown {
      try show(session: lastShown.session, window: lastShown.window, block: lastShown.block,
               isNew: lastShown.isNew, isLatestRequest: isLatestRequest)
    }
  }

  /// Neovims in the foreground of a Rex pane whose working directory is inside
  /// `repo`, those at its root first.
  ///
  /// The process's cwd and inherited REX_BLOCK narrow the search to panes in
  /// the repository before we ask Rex about them.
  private func runningNvims(in repo: URL) -> [NvimInstance] {
    var found: [NvimInstance] = []
    for nvim in nvimProcesses() {
      guard let cwd = processCwd(nvim.pid)?.resolvingSymlinksInPath(), gitRoot(of: cwd) == repo,
            let block = nvim.environment["REX_BLOCK"] else { continue }
      // Resolve the pane's current placement even if its tab moved after launch.
      guard let target = try? rex.resolve(block, kind: "block"),
            let session = target["session_id"] as? String else { continue }
      let window = target["window_id"] as? String
      // A suspended or nested editor is not the pane's foreground program.
      guard let process = try? rex.inPane("com.superlogical.terminal.process", session: session, block: block),
            let foreground = process["foreground"] as? Object,
            let uiPID = (foreground["pid"] as? Int).map(pid_t.init),
            uiPID == nvim.pid || parentPID(of: nvim.pid) == uiPID else { continue }
      found.append(NvimInstance(session: session, window: window, block: block, binary: URL(fileURLWithPath: nvim.binary),
                                server: nvim.socket, cwd: cwd))
    }
    return found.filter { $0.cwd == repo } + found.filter { $0.cwd != repo }
  }

  /// Ask a running Neovim to open the files, giving up if it doesn't answer promptly
  /// (for example, while it's waiting at a prompt). The files are opened on Neovim's
  /// next tick, so this doesn't wait for filetype plugins and language servers.
  private func open(_ files: [URL], in nvim: NvimInstance) -> Bool {
    let command = config.openCommand ?? "tab drop"
    let paths = "[" + files.map { vimQuote($0.path) }.joined(separator: ", ") + "]"
    let lua = "vim.schedule(function() for _, f in ipairs(_A[2]) do vim.cmd(_A[1] .. ' ' .. vim.fn.fnameescape(f)) end end)"
    let expression = "luaeval(\(vimQuote(lua)), [\(vimQuote(command)), \(paths)])"
    guard let result = try? run(nvim.binary, ["--server", nvim.server, "--remote-expr", expression], timeout: 3),
          result.status == 0 else {
      log("running nvim in \(nvim.block) didn't open the files; starting a new session")
      return false
    }
    return true
  }

  /// Switch this Mac's Rex app to the session, launching Rex if needed. Focusing a
  /// pane also selects its tab.
  private func show(session: String, window: String?, block: String, isNew: Bool, isLatestRequest: () -> Bool) throws {
    if !isNew {
      _ = try? rex.inPane("session.focus_block", session: session, block: block)
    }
    let choice = config.client ?? "auto"
    guard choice != "none" else { return }

    let client: String
    if choice == "auto" {
      var local = try localAppClient()
      if local == nil {
        openRex()
        for _ in 0..<50 where local == nil {
          Thread.sleep(forTimeInterval: 0.1)
          local = try localAppClient()
        }
      }
      guard let local else {
        log("no Rex app connected; left \(session) in the background")
        return
      }
      client = local
    } else {
      guard let id = try rex.resolve(choice, kind: "client")?["client_id"] as? String else {
        throw ForwardError("Cannot resolve Rex client \(choice)")
      }
      client = id
    }
    // Existing panes retain old size reports. Compare the client's timestamp
    // across this selection so a previous visit can't mask a missed switch.
    func sizeReport() -> Object? {
      try? rex.inPane("com.superlogical.terminal.size", session: session, block: block)
    }
    let previousSize = isNew ? nil : sizeReport()
    select(session: session, window: window, client: client)
    openRex()

    Thread.sleep(forTimeInterval: 0.25)
    guard let size = sizeReport(),
          let desired = size["desired"] as? [[String: Any]],
          NSWorkspace.shared.frontmostApplication?.bundleIdentifier == rexBundleID,
          isLatestRequest() else { return }
    let report = desired.first { $0["client_id"] as? String == client }
    if isNew {
      if report != nil || size["owner"] as? String == client { return }
    } else if let report {
      guard let before = previousSize?["desired"] as? [[String: Any]],
            let updated = report["updated_at"] as? String else { return }
      let old = before.first { $0["client_id"] as? String == client }
      if old?["updated_at"] as? String != updated { return }
    }
    log("retrying session.select for \(session): no fresh display size from \(client) for \(block)")
    select(session: session, window: window, client: client)
  }

  private func select(session: String, window: String?, client: String) {
    do {
      try rex.select(session: session, window: window, client: client)
    } catch {
      log("session.select failed: \(error) (session \(session), client \(client))")
    }
  }

  /// The Rex app connected over the local socket, preferring the running Rex.app's process.
  private func localAppClient() throws -> String? {
    let result = try rex.call("client.list", ["kinds": ["app"]])
    guard let clients = result["clients"] as? [Object] else { return nil }

    let apps = clients.filter { client in
      let info = client["info"] as? [String: Any]
      let principal = client["principal"] as? [String: Any]
      return info?["kind"] as? String == "app"
        && principal?["transport"] as? String == "unix"
        && client["connection_state"] as? String == "connected"
    }
    let rexPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: rexBundleID).map(\.processIdentifier))
    let preferred = apps.first { client in
      guard let pid = (client["principal"] as? [String: Any])?["pid"] as? Int else { return false }
      return rexPIDs.contains(pid_t(pid))
    }
    return (preferred ?? apps.first)?["client_id"] as? String
  }

  /// Launch or bring Rex.app to the front, waiting until LaunchServices has done so.
  private func openRex() {
    guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rexBundleID) else { return }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    let done = DispatchSemaphore(value: 0)
    NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, error in
      if let error { log("couldn't open Rex: \(error)") }
      done.signal()
    }
    _ = done.wait(timeout: .now() + 5)
  }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
  private var pending = 0
  private var latestRequest = 0

  func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
    forward([])
    return true
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    // Web links (if this app ever becomes the default browser) and binary files
    // (if it's the default for files macOS can't type) aren't for Neovim; pass them on.
    let elsewhere = urls.filter { !$0.isFileURL || isBinary($0) }
    if !elsewhere.isEmpty { handOff(elsewhere) }
    let files = urls.filter { $0.isFileURL && !elsewhere.contains($0) }
    guard !files.isEmpty else {
      if pending == 0 { NSApp.terminate(nil) }
      return
    }
    forward(files)
  }

  private func forward(_ files: [URL]) {
    pending += 1
    latestRequest += 1
    let request = latestRequest
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        try Forwarder(config: .load()).forward(files) {
          DispatchQueue.main.sync { self.latestRequest == request }
        }
      } catch {
        log("error opening \(files.map(\.path)): \(error)")
      }
      DispatchQueue.main.async {
        self.pending -= 1
        if self.pending == 0 { NSApp.terminate(nil) }
      }
    }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    // A background launch can arrive without an open request.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
      if self.pending == 0 { NSApp.terminate(nil) }
    }
  }

  /// Files macOS can only call generic data (no extension, or one it doesn't
  /// know) may be binary. Like git, treat a NUL byte in the first 8000 bytes as binary.
  private func isBinary(_ url: URL) -> Bool {
    guard let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType,
          type == .data || type.isDynamic,
          let handle = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? handle.close() }
    return ((try? handle.read(upToCount: 8000)) ?? Data()).contains(0)
  }

  /// Open URLs in another app that handles them, or reveal files nothing else
  /// opens in Finder.
  private func handOff(_ urls: [URL]) {
    let me = Bundle.main.bundleURL.standardizedFileURL
    for url in urls {
      guard let other = NSWorkspace.shared.urlsForApplications(toOpen: url).first(where: { $0.standardizedFileURL != me }) else {
        log("no other app can open \(url)")
        if url.isFileURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        continue
      }
      log("handing \(url) to \(other.lastPathComponent)")
      NSWorkspace.shared.open([url], withApplicationAt: other, configuration: NSWorkspace.OpenConfiguration())
    }
  }
}

#if TESTING
try testRexAPI()
#else
let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
#endif
