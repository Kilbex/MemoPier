import Foundation
import MemoPierWire

/// Look for installations and existing settings without starting any agent. A fixture
/// home sees its own configuration and binaries, never the Mac's installed apps.
public struct AgentDetector {
  /// MEMOPIER_HOME isolates CLI fixtures. Honor their explicit vendor overrides only
  /// inside that home, so inherited shell settings cannot point back to the owner.
  public static func cliLocations() -> Locations {
    let locations = Locations()
    guard !locations.isCurrentUserHome else { return locations }
    let environment = ProcessInfo.processInfo.environment
    func inside(_ path: String) -> Bool {
      path.hasPrefix("/") && Wire.under(Wire.canonical(path), locations.home.path)
    }
    var agentEnvironment: [String: String] = [:]
    for key in ["CLAUDE_CONFIG_DIR", "CODEX_HOME"] {
      if let value = environment[key], inside(value) { agentEnvironment[key] = value }
    }
    agentEnvironment["PATH"] = (environment["PATH"] ?? "").split(separator: ":")
      .map(String.init).filter(inside).joined(separator: ":")
    return Locations(home: locations.home, data: locations.data, agentEnvironment: agentEnvironment)
  }

  let antigravityApp: Bool
  let antigravityCLI: Bool
  private let agents: [AgentHost]

  init(locations: Locations = AgentDetector.cliLocations(), path: String? = nil) {
    let local = locations.isCurrentUserHome
    let fm = FileManager.default
    let search = path ?? locations.agentEnvironment?["PATH"]
      ?? (local ? ProcessInfo.processInfo.environment["PATH"] : nil) ?? ""
    let paths = ([search, locations.bin.path] + (local ? ["/opt/homebrew/bin", "/usr/local/bin"] : []))
      .joined(separator: ":")
    func executable(_ name: String) -> Bool {
      LauncherPath.executable(named: name, path: paths) != nil
    }
    func directory(_ url: URL) -> Bool {
      var folder: ObjCBool = false
      return fm.fileExists(atPath: url.path, isDirectory: &folder) && folder.boolValue
    }
    let gemini = locations.user(".gemini")
    let profiles = (try? fm.contentsOfDirectory(atPath: gemini.path))?.filter {
      $0.hasPrefix("antigravity") && directory(gemini.appendingPathComponent($0))
    } ?? []
    antigravityApp = (local && directory(URL(fileURLWithPath: "/Applications/Antigravity.app")))
      || directory(locations.user("Applications/Antigravity.app")) || profiles.contains("antigravity")
    antigravityCLI = executable("agy") || executable("antigravity") || profiles.contains("antigravity-cli")
    var found: [AgentHost] = []
    if executable("claude") || directory(ClaudeMemory.projectsDirectory(locations).deletingLastPathComponent())
      || fm.fileExists(atPath: AgentConfiguration.settingsFile(.claudeCode, locations: locations).path) {
      found.append(.claudeCode)
    }
    if executable("codex") || directory(AgentConfiguration.codexHome(locations)) {
      found.append(.codex)
    }
    if antigravityApp || antigravityCLI || !profiles.isEmpty
      || fm.fileExists(atPath: AgentConfiguration.settingsFile(.antigravity, locations: locations).path) {
      found.append(.antigravity)
    }
    agents = found
  }

  func detected() -> [AgentHost] { agents }
}
