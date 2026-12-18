import Darwin
import Foundation
import MemoPierWire

struct WriterPlan {
  fileprivate let mode: String?
  fileprivate let agents: [AgentHost]
  fileprivate let binary: String
  fileprivate let environment: [String: String]?
  fileprivate let changes: [FileChange]
  let reviewToken: String
  var hasChanges: Bool { changes.contains(where: \.hasChanges) }
  var preview: String { hasChanges ? Journal.preview(changes) : "Writer settings already match." }
}

extension ProjectManager {
  private static let writerReason = "MemoPier automatic Work Notes"
  private static let writerLabel = "io.memopier.writer"
  private var writerPlist: URL { locations.user("Library/LaunchAgents/\(Self.writerLabel).plist") }

  static func writerExecutable(_ binary: String) throws -> String {
    guard binary.hasPrefix("/"), !binary.contains(where: \.isNewline), TextSafety.hidden(binary).isEmpty
    else { throw MPError.invalid("Choose an absolute MemoPier binary path.") }
    let path = URL(fileURLWithPath: binary).deletingLastPathComponent().appendingPathComponent("memopier-writer")
    guard LauncherPath.isExecutable(path.path) else {
      throw MPError.invalid("Missing memopier-writer beside memopier. Reinstall the standalone package.")
    }
    return path.path
  }

  private func writerEnvironment(_ agents: [AgentHost]) -> [String: String] {
    var env = [String: String]()
    if !locations.isCurrentUserHome { env["MEMOPIER_HOME"] = locations.home.path }
    if agents.contains(.claudeCode) { env["CLAUDE_CONFIG_DIR"] = AgentConfiguration.environment("CLAUDE_CONFIG_DIR", locations) }
    if agents.contains(.codex) { env["CODEX_HOME"] = AgentConfiguration.environment("CODEX_HOME", locations) }
    return env
  }

  private func launchAgent(_ settings: WriterSettings?) throws -> Data? {
    guard let settings, settings.mode == "daemon" else { return nil }
    let plist: [String: Any] = [
      "Label": Self.writerLabel, "ProgramArguments": [settings.binary, "watch"],
      "RunAtLoad": true, "KeepAlive": true, "ThrottleInterval": 30, "ProcessType": "Background",
      "EnvironmentVariables": settings.environment ?? [:],
    ]
    return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
  }

  private func hookFile(_ host: AgentHost, settings: WriterSettings) -> URL {
    let environment = settings.environment ?? [:]
    switch host {
    case .claudeCode:
      let home = environment["CLAUDE_CONFIG_DIR"].map(URL.init(fileURLWithPath:)) ?? locations.user(".claude")
      return home.appendingPathComponent("settings.json")
    case .codex:
      let home = environment["CODEX_HOME"].map(URL.init(fileURLWithPath:)) ?? locations.user(".codex")
      return home.appendingPathComponent("hooks.json")
    case .antigravity: return locations.user(".gemini/config/hooks.json")
    }
  }

  private static func writerHook(_ host: AgentHost, settings: WriterSettings?) -> MemoryJSON? {
    guard let settings, settings.agents.contains(host) else { return nil }
    let env = settings.environment ?? [:]
    let prefix = env.keys.sorted().filter {
      $0 == "MEMOPIER_HOME" || ($0 == "CLAUDE_CONFIG_DIR" && host == .claudeCode) || ($0 == "CODEX_HOME" && host == .codex)
    }.map { $0 + "=" + AgentConfiguration.shell(env[$0]!) + " " }.joined()
    let command = prefix + AgentConfiguration.shell(settings.binary) + " capture --agent " + host.rawValue
    let handler = MemoryJSON.object(["type": .string("command"), "command": .string(command), "timeout": .number(5)])
    if host == .antigravity { return .object(["Stop": .array([handler])]) }
    return .object(["hooks": .array([handler])])
  }

  /// Only replace an exact entry we installed. Other events, unrelated groups,
  /// settings and comments outside the edited array are never reserialized.
  private func hookChange(_ host: AgentHost, previous: WriterSettings?, next: WriterSettings?) throws -> FileChange {
    let old = Self.writerHook(host, settings: previous)
    let new = Self.writerHook(host, settings: next)
    guard let settings = old == nil ? next : previous else { throw MPError.invalid("Missing writer settings") }
    let file = hookFile(host, settings: settings)
    if old != nil, new != nil, let next, file != hookFile(host, settings: next) {
      throw MPError.conflict("Agent configuration folder changed. Disable the writer before changing folders.")
    }
    let target = URL(fileURLWithPath: Wire.canonical(file.path))
    let before = try IO.existing(target)
    var after = before
    let root = try SettingsJSON.value(before ?? Data())
    let conflict = MPError.conflict("Review the existing writer hook in \(file.path). No settings changed.")
    func edit(_ path: [String], _ value: MemoryJSON?) throws {
      let action: JSONSplice.Edit
      if let value {
        action = .set(path: path, value: try JSONSerialization.jsonObject(with: Wire.encode(value)))
      } else { action = .remove(path: path) }
      after = try JSONEdit.change(after, [action])
      let checked = try SettingsJSON.value(after ?? Data())
      guard path.reduce(Optional(checked), { $0?[$1] }) == value else { throw conflict }
    }
    if host == .antigravity {
      let key = "memopier-writer"
      let existing = root[key]
      guard existing == nil || existing == old else { throw conflict }
      if existing != new { try edit([key], new) }
    } else {
      guard root["hooks"] == nil || root["hooks"]?.object != nil else { throw conflict }
      for event in host == .claudeCode ? ["Stop", "SessionEnd"] : ["Stop"] {
        let value = root["hooks"]?[event]
        guard value == nil || value?.array != nil else { throw conflict }
        let groups = value?.array ?? []
        let indices = groups.indices.filter { index in
          (groups[index]["hooks"]?.array ?? []).contains {
            $0["command"]?.string?.contains("memopier-writer") == true
          }
        }
        guard indices.count <= 1, indices.allSatisfy({ groups[$0] == old }) else { throw conflict }
        var desired = groups
        if let index = indices.first {
          if let new { desired[index] = new } else { desired.remove(at: index) }
        } else if let new { desired.append(new) }
        if desired != groups { try edit(["hooks", event], .array(desired)) }
      }
    }
    return try FileChange(target, after: after, expectedBefore: .some(before))
  }

  func previewWriter(mode: String?, agents: [AgentHost], binary: String, environment: [String: String]? = nil) throws -> WriterPlan {
    try locked {
      if mode != nil { try Resources.requireSecretRules() }
      let previous = try writerSettings()
      let next: WriterSettings?
      if let mode {
        guard ["hooks", "daemon"].contains(mode), !agents.isEmpty, Set(agents).count == agents.count else {
          throw MPError.invalid("Choose --mode hooks or daemon and at least one detected agent, or specify --agents.")
        }
        next = WriterSettings(mode: mode, agents: AgentHost.allCases.filter(agents.contains),
                              binary: try Self.writerExecutable(binary),
                              environment: environment ?? writerEnvironment(agents))
      } else { next = nil }
      var changes = try AgentHost.allCases.compactMap { host -> FileChange? in
        guard previous?.agents.contains(host) == true || next?.agents.contains(host) == true else { return nil }
        return try hookChange(host, previous: previous, next: next)
      }
      if previous?.mode == "daemon" || next?.mode == "daemon" {
        let canonicalPlist = URL(fileURLWithPath: Wire.canonical(writerPlist.path))
        let prior = try IO.existing(canonicalPlist)
        guard try prior == nil || prior == launchAgent(previous) else {
          throw MPError.conflict("Review the existing LaunchAgent at \(writerPlist.path).")
        }
        changes.append(try FileChange(canonicalPlist, after: launchAgent(next), expectedBefore: .some(prior)))
      }
      // Publish consent last, after all hook files. Disable and reconfiguration
      // are serialized with the worker's last policy check and SQLite commit.
      let state = try FileChange(writerSettingsFile, after: next.map(Wire.encode))
      guard try state.before.map({ try JSONDecoder().decode(WriterSettings.self, from: $0) }) == previous else {
        throw MPError.conflict("Writer consent changed. Review a fresh preview.")
      }
      changes.append(state)
      let token = IO.hash(try Wire.encode(changes))
      return WriterPlan(mode: mode, agents: agents, binary: binary, environment: environment, changes: changes, reviewToken: token)
    }
  }

  func applyWriter(_ plan: WriterPlan) throws -> String? {
    try locked {
      let current = try previewWriter(mode: plan.mode, agents: plan.agents, binary: plan.binary, environment: plan.environment)
      guard current.reviewToken == plan.reviewToken else {
        throw MPError.conflict("Writer settings changed. Review a fresh preview.")
      }
      guard plan.hasChanges else { return nil }
      let receipt = try applySetup(plan.changes, reason: Self.writerReason,
        command: ["writer", plan.mode == nil ? "disable" : "enable"], undo: "writer undo")
      if plan.mode == nil { clearDisabledHookWriterRecord() }
      try synchronizeDaemon(changes: plan.changes, receipt: receipt, isUndo: false)
      return receipt
    }
  }

  func undoWriter(_ receipt: String) throws {
    guard UUID(uuidString: receipt) != nil else { throw MPError.invalid("Invalid writer receipt") }
    try locked {
      let entry = try Journal.load(connectionJournal.file("journal/\(receipt).json"))
      guard entry.id == receipt, entry.reason == Self.writerReason else { throw MPError.invalid("Not a writer receipt") }
      let alreadyUndone = ["undone", "undone_preserving_conflicts"].contains(entry.state)
      try Journal(connectionJournal).undo(receipt)
      if (try? writerSettings()) == nil { clearDisabledHookWriterRecord() }
      if alreadyUndone {
        let canonicalPlist = URL(fileURLWithPath: Wire.canonical(writerPlist.path))
        if let plist = entry.effectiveChanges.first(where: {
          ($0.path == writerPlist.path || $0.path == canonicalPlist.path) && $0.hasChanges
        }), (try? IO.existing(canonicalPlist)) != plist.before {
          // A newer writer configuration owns the plist; do not stop it on an idempotent retry.
          return
        }
      }
      try synchronizeDaemon(changes: entry.effectiveChanges, receipt: receipt, isUndo: true)
    }
  }

  private func synchronizeDaemon(changes: [FileChange], receipt: String?, isUndo: Bool) throws {
    // A sandbox or alternate home must never manage the logged-in user's jobs.
    let canonicalPlist = URL(fileURLWithPath: Wire.canonical(writerPlist.path))
    guard let login = getpwuid(getuid())?.pointee.pw_dir,
          locations.home.path == Wire.canonical(String(cString: login)),
          let plist = changes.first(where: { ($0.path == writerPlist.path || $0.path == canonicalPlist.path) && $0.hasChanges }) else { return }
    let expected = isUndo ? plist.before : plist.after
    let domain = "gui/\(getuid())", service = domain + "/" + Self.writerLabel
    func launch(_ args: [String]) throws -> Bool { try Run.command("/bin/launchctl", args, timeout: 5).status == 0 }
    do {
      // Verify the on-disk plist matches this operation's target state before unloading
      // any live daemon so a stale retry or external edit never stops an active job.
      let onDisk = try IO.existing(canonicalPlist)
      guard onDisk == expected else {
        throw MPError.conflict("The writer LaunchAgent changed outside this operation.")
      }
      let job = try Run.command("/bin/launchctl", ["print", service], timeout: 5)
      if job.status == 0 {
        // Another job can own this label even if our plist did not previously
        // exist. Never unload it solely on the strength of a label match.
        guard job.output.split(separator: "\n").contains(where: {
          let line = $0.trimmingCharacters(in: .whitespaces)
          return line == "path = " + writerPlist.path || line == "path = " + canonicalPlist.path
        }) else { throw MPError.conflict("The loaded writer job belongs to another installation.") }
        guard try launch(["bootout", service]) else { throw MPError.invalid("Cannot unload writer") }
      }
      if onDisk != nil {
        guard try launch(["bootstrap", domain, canonicalPlist.path]) else { throw MPError.invalid("Cannot start writer") }
      }
    } catch MPError.conflict(let message) {
      throw MPError.conflict("Writer settings saved (receipt \(receipt ?? "unknown")). " + message)
    } catch {
      throw MPError.invalid("Writer settings saved (receipt \(receipt ?? "unknown")), but launchctl failed. Check your login session or log out and back in.")
    }
  }
}
