import Foundation

/// Exercise the production lookup without registering an app or starting Rex.
func testRexDiscovery() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let versions = root.appendingPathComponent("Versions")

  func file(_ path: String, mode: Int = 0o755) throws -> URL {
    let url = root.appendingPathComponent(path)
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: url)
    try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    return url
  }

  // A future layout with no known directory, app name or executable name.
  let moved = try file("New Location/Server.app/Contents/MacOS/renamed")
  let app = root.appendingPathComponent("New Location/Server.app")
  let info = ["CFBundleIdentifier": "test.rex.fixture", "CFBundleExecutable": "renamed"]
  try PropertyListEncoder().encode(info).write(to: app.appendingPathComponent("Contents/Info.plist"))
  let bin = try file("bin/rex")
  let path = try file("path/rex")
  let env = ["REX_BIN_DIR": bin.deletingLastPathComponent().path, "PATH": path.deletingLastPathComponent().path]
  let server = "Rex Server.app/Contents/MacOS/rex"
  let current = try file("Versions/Current/\(server)")
  let legacy = try file("Versions/10/\(server)")
  _ = try file("Versions/9/\(server)")
  _ = try file("Versions/11/\(server)", mode: 0o644)

  func find(_ environment: [String: String] = [:], config: Config = Config(),
            registered: URL? = nil, verify: (URL) -> Bool = { _ in true }) -> URL? {
    Forwarder.findRex(config, environment: environment, versions: versions,
                      registeredServer: { registered }, verify: verify)
  }

  precondition(find(env, config: Config(rex: "/custom/rex"), registered: app)?.path == "/custom/rex")
  precondition(find(env, registered: app) == bin)
  try fm.removeItem(at: bin)
  precondition(find(env, registered: app) == path)
  precondition(find(registered: app) == moved)
  precondition(!Forwarder.isRexServer(moved))
  precondition(find(registered: app, verify: { $0 != moved }) == current)
  precondition(find(registered: root.appendingPathComponent("Gone.app")) == current)
  precondition(find(verify: { _ in false }) == nil)
  try fm.removeItem(at: current)
  precondition(find() == legacy)
  try fm.removeItem(at: versions)
  for name in ["download-1.2", ".staging-update"] {
    _ = try file("Versions/\(name)/\(server)")
    let copy = versions.appendingPathComponent("\(name)/Rex Server.app")
    let plist = try PropertyListEncoder().encode(["CFBundleExecutable": "rex"])
    try plist.write(to: copy.appendingPathComponent("Contents/Info.plist"))
    precondition(find(registered: copy) == nil)
  }
  precondition(find() == nil)
  print("Rex discovery tests passed")
}
