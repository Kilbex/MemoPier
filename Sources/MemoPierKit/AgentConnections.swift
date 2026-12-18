import Foundation
import MemoPierWire

/// Herdway's "Available Agents" row for one project. Configuration is read-only here: the
/// status combines what each agent's own settings launch with device-local evidence that
/// a session of that agent actually reached this project.
///
/// One agent-wide entry per host serves every enabled project (`--project auto`):
/// - Claude Code defers MCP tool schemas behind tool search and loads only names plus the
///   server's `instructions`, which carry MemoPier's session-start digest.
/// - Codex 0.167.0 defers schemas: its namespace entry shows the first 250 characters
///   of `instructions`, and a tool lookup includes the full instructions. The digest
///   still arrives through a SessionStart hook, approved once in Codex's `/hooks`.
/// In folders without enabled Project Memory the server lists no tools, so the standing
/// cost there is the server entry alone.
public enum AgentHost: String, CaseIterable, Codable, Sendable {
  case claudeCode = "claude-code"
  case codex
  case antigravity

  public var displayName: String {
    switch self {
    case .claudeCode: "Claude Code"
    case .codex: "Codex"
    case .antigravity: "Antigravity"
    }
  }
  /// Whether a session.open handshake names a known MCP client for this agent.
  public func recognizes(client: String?) -> Bool {
    guard let client else { return false }
    return AgentConfiguration.knownClients(self).contains(client.lowercased())
  }

  static var identifiers: [String] { allCases.map(\.rawValue) }
}

public struct AgentStatus: Codable, Sendable {
  public var agent: AgentHost
  /// connected | pending_connection | not_configured | conflict | disabled | unavailable
  /// Connected means a handshake in the current authorization, not a live-process probe.
  public var state: String
  /// absent | configured | conflict, with where the entry was found.
  public var configuration: String
  public var configurationSource: String?
  /// Codex only: whether the session-start digest hook is configured.
  public var digestHook: Bool?
  public var lastSeen: Double?
  public var sessions: Int
  public var client: String?
  public var clientVersion: String?
  public var id: String { agent.rawValue + ":" + (client ?? "unseen") }
}

enum AgentConfiguration {
  static func fingerprint(_ agent: AgentHost, locations: Locations, project: ManagedProject?) -> String {
    let paths: [URL]
    switch agent {
    case .claudeCode:
      let config = environment("CLAUDE_CONFIG_DIR", locations).map {
        URL(fileURLWithPath: $0).appendingPathComponent(".claude.json")
      } ?? locations.user(".claude.json")
      paths = [config] + (project.map { [URL(fileURLWithPath: $0.root + "/.mcp.json")] } ?? [])
    case .antigravity:
      paths = [locations.user(".gemini/config/mcp_config.json")]
    case .codex:
      paths = [codexHome(locations).appendingPathComponent("config.toml")]
        + (project.map { [URL(fileURLWithPath: $0.root + "/.codex/config.toml")] } ?? [])
    }
    return IO.hash(paths.map {
      // The same limit `claude` reads with: `~/.claude.json` grows with project history, and
      // past 8 MiB the fingerprint read "unreadable-or-absent" and revoked a working handshake.
      let data = try? IO.read(URL(fileURLWithPath: Wire.canonical($0.path)), limit: 64 << 20)
      var commands: [String] = []
      var settings = data
      if let data {
        if agent == .codex {
          if let command = TOMLParser.parse(String(decoding: data, as: UTF8.self))
            .value(at: ["mcp_servers", "memopier", "command"])?.string { commands.append(command) }
        } else if let root = try? SettingsJSON.object(data) {
          func launcher(_ object: [String: Any]) -> String? {
            ((object["mcpServers"] as? [String: Any])?["memopier"] as? [String: Any])?["command"] as? String
          }
          if let command = launcher(root) { commands.append(command) }
          func relevant(_ object: [String: Any]) -> [String: Any] {
            [
              "server": (object["mcpServers"] as? [String: Any])?["memopier"] ?? NSNull(),
              "disabled": (object["disabledMcpServers"] as? [String] ?? []).contains("memopier"),
            ]
          }
          var selected: [String: Any] = ["root": relevant(root)]
          var locals: [String: Any] = [:]
          for binding in project?.bindings ?? [] {
            if let local = (root["projects"] as? [String: Any])?[binding.path] as? [String: Any] {
              if let command = launcher(local) { commands.append(command) }
              if (local["mcpServers"] as? [String: Any])?["memopier"] != nil
                || (local["disabledMcpServers"] as? [String] ?? []).contains("memopier")
              {
                locals[binding.path] = relevant(local)
              }
            }
          }
          selected["projects"] = locals
          // Claude updates cost/timing and project-history fields after every real
          // session. Those are not connection settings and cannot revoke its handshake.
          settings = try? JSONSerialization.data(withJSONObject: selected, options: [.sortedKeys])
        }
      }
      // Moving/deleting an installed app must invalidate a previous handshake even
      // when the host's configuration bytes have not changed.
      let launchers = commands.filter { $0.hasPrefix("/") }.map {
        let target = Wire.canonical($0)
        return $0 + ":executable=" + String(LauncherPath.isExecutable($0)) + (target == $0 ? "" : ":target=" + target)
      }.joined(separator: "\n")
      return $0.path + ":" + (settings.map(IO.hash) ?? "unreadable-or-absent") + "\n" + launchers
    }.joined(separator: "\n"))
  }

  static func knownClients(_ agent: AgentHost) -> [String] {
    switch agent {
    case .codex: ["codex", "codex-cli", "codex-mcp-client", "codex desktop", "codex-tui", "codex_exec"]
    case .claudeCode: ["claude-code", "claude-ai"]
    case .antigravity: ["antigravity", "antigravity-cli", "agy", "antigravity-client"]
    }
  }
  static func arguments(_ agent: AgentHost) -> [String] {
    [
      "memory", "mcp", "--project", MemoryConnection.automatic, "--actor", agent.rawValue,
      "--profile", "agent",
    ]
  }
  static func shell(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
  static func hookCommand(_ binary: String, home: String?, agent: AgentHost = .codex) -> String {
    (home.map { "MEMOPIER_HOME=" + shell($0) + " " } ?? "") + shell(binary)
      + " memory brief --project auto --actor \(agent.rawValue) --format \(agent.rawValue)-hook"
  }
  /// Exact, reviewable steps; nothing here is executed by MemoPier. `home` is the
  /// MEMOPIER_HOME override to carry along when the control registry is not the default.
  static func plan(_ agent: AgentHost, binary: String, home: String? = nil) -> MemoryJSON {
    switch agent {
    case .claudeCode:
      return .object([
        "agent": .string(agent.rawValue),
        "command": .array(
          (["claude", "mcp", "add", "--scope", "user"]
            + (home.map { ["--env", "MEMOPIER_HOME=" + $0] } ?? []) + ["memopier", "--", binary]
            + arguments(agent)).map(MemoryJSON.string)),
        "notes": .string(
          "User scope serves every project; MemoPier exposes tools only where Project Memory is enabled. The session digest arrives through MCP instructions, so no hook or settings edit is needed."
        ),
      ])
    case .antigravity:
      var server: [String: MemoryJSON] = ["command": .string(binary), "args": .array(arguments(agent).map(MemoryJSON.string))]
      if let home { server["env"] = .object(["MEMOPIER_HOME": .string(home)]) }
      let handler: MemoryJSON = .object(["type": .string("command"), "command": .string(hookCommand(binary, home: home, agent: agent)), "timeout": .number(5)])
      return .object(["agent": .string(agent.rawValue), "server": .object(server),
                      "hook": .object(["SessionStart": .array([handler])]),
                      "notes": .string("Apply the shared MCP connection and startup hook, then start a new Antigravity conversation.")])
    case .codex:
      func quote(_ text: String) -> String {
        "\""
          + text.replacingOccurrences(of: "\\", with: "\\\\")
          .replacingOccurrences(of: "\"", with: "\\\"") + "\""
      }
      var toml = """
        [mcp_servers.memopier]
        command = \(quote(binary))
        args = [\(arguments(agent).map(quote).joined(separator: ", "))]
        required = false
        startup_timeout_sec = 10
        tool_timeout_sec = 30
        """
      if let home { toml += "\n\n[mcp_servers.memopier.env]\nMEMOPIER_HOME = \(quote(home))" }
      let hook = MemoryJSON.object([
        // Resume keeps its earlier context; re-injecting would duplicate it in history.
        "matcher": .string("startup|clear|compact"),
        "hooks": .array([
          .object([
            "type": .string("command"), "command": .string(hookCommand(binary, home: home)),
            "timeout": .number(5),
          ])
        ]),
      ])
      return .object([
        "agent": .string(agent.rawValue), "config_toml": .string(toml),
        "hooks_json_session_start": hook,
        "notes": .string(
          "Add the table to ~/.codex/config.toml and the SessionStart group to ~/.codex/hooks.json, then approve the hook once in Codex /hooks. Keep required = false so optional memory never blocks a session."
        ),
      ])
    }
  }
  /// Classifies an MCP server entry: it must launch MemoPier's agent profile for this
  /// actor and either resolve the project automatically or pin this project.
  static func classify(
    command: String?, args: [String]?, agent: AgentHost, project: String
  ) -> String {
    guard let command, let args else { return "conflict" }
    guard URL(fileURLWithPath: command).lastPathComponent == "memopier",
      !([command] + args).contains(where: { $0.contains("\0") }),
      let parsed = try? Arguments(args), parsed.words == ["memory", "mcp"],
      Set(parsed.values.keys).isSubset(of: ["--project", "--workspace", "--actor", "--profile", "--ranker"]),
      parsed.values.values.allSatisfy({ $0.count == 1 }),
      parsed.flags.isSubset(of: ["--read-only", "--no-digest"]),
      parsed.value("--workspace").map({ $0.hasPrefix("/") }) ?? true,
      parsed.value("--profile") == "agent", parsed.value("--actor") == agent.rawValue,
      parsed.value("--ranker").map({ ["lex1", "lex2"].contains($0) }) ?? true,
      [MemoryConnection.automatic, project].contains(parsed.value("--project") ?? "")
    else { return "conflict" }
    if command.hasPrefix("/"), !LauncherPath.isExecutable(command) { return "unusable" }
    return "configured"
  }
  /// Explicit GUI/fixture locations take precedence. Otherwise process overrides apply
  /// only to the real home, so a fixture never inherits the developer's agent folders.
  static func environment(_ key: String, _ locations: Locations) -> String? {
    let environment = locations.agentEnvironment
      ?? (locations.isCurrentUserHome ? ProcessInfo.processInfo.environment : [:])
    guard let value = environment[key], value.hasPrefix("/")
    else { return nil }
    return value
  }
  static func claude(_ locations: Locations, project: ManagedProject?) -> (String, String?) {
    let environment = environment("CLAUDE_CONFIG_DIR", locations)
    let file =
      environment.map { URL(fileURLWithPath: $0).appendingPathComponent(".claude.json") }
      ?? locations.user(".claude.json")
    var entries: [(String, [String: Any])] = []
    var userEntry: [String: Any]?
    do {
      if let data = try IO.existing(URL(fileURLWithPath: Wire.canonical(file.path)), limit: 64 << 20) {
        let root = try SettingsJSON.object(data)
        if (root["disabledMcpServers"] as? [String] ?? []).contains("memopier") { return ("disabled", file.path) }
        let locals = (project?.bindings ?? []).compactMap { (root["projects"] as? [String: Any])?[$0.path] as? [String: Any] }
        if locals.contains(where: { ($0["disabledMcpServers"] as? [String] ?? []).contains("memopier") }) { return ("disabled", file.path) }
        for b in project?.bindings ?? [] {
          if let local = (root["projects"] as? [String: Any])?[b.path] as? [String: Any],
            let entry = try claudeServer(local)
          {
            entries.append(("local scope " + b.path, entry))
          }
        }
        userEntry = try claudeServer(root)
      }
    } catch { return ("conflict", file.path) }
    if let shared = project.map({ URL(fileURLWithPath: $0.root).appendingPathComponent(".mcp.json") }) {
      do {
        if let data = try IO.existing(URL(fileURLWithPath: Wire.canonical(shared.path))) {
          let root = try SettingsJSON.object(data)
          if let entry = try claudeServer(root) { entries.append(("project scope " + shared.path, entry)) }
        }
      } catch { return ("conflict", shared.path) }
    }
    if let userEntry { entries.append(((project == nil ? "" : "user scope ") + file.path, userEntry)) }
    // Claude's precedence is local > project > user; the first entry is the one in effect.
    guard let (source, entry) = entries.first else { return ("absent", nil) }
    return (
      classify(
        command: entry["command"] as? String, args: entry["args"] as? [String],
        agent: .claudeCode, project: project?.id ?? MemoryConnection.automatic), source
    )
  }

  private static func claudeServer(_ root: [String: Any]) throws -> [String: Any]? {
    guard let value = root["mcpServers"] else { return nil }
    guard let servers = value as? [String: Any] else {
      throw MemoryAPIError("configuration_conflict", "mcpServers must be an object")
    }
    guard let value = servers["memopier"] else { return nil }
    guard let entry = value as? [String: Any] else {
      throw MemoryAPIError("configuration_conflict", "memopier must be a server object")
    }
    return entry
  }
  static func antigravity(_ locations: Locations, project: ManagedProject?) -> (String, String?, Bool) {
    let digest = hookInspection(.antigravity, locations: locations).state == "configured"
    let file = locations.user(".gemini/config/mcp_config.json")
    do {
      guard let data = try IO.existing(URL(fileURLWithPath: Wire.canonical(file.path))),
            let entry = try claudeServer(SettingsJSON.object(data)) else { return ("absent", nil, digest) }
      let state = classify(command: entry["command"] as? String, args: entry["args"] as? [String], agent: .antigravity, project: project?.id ?? MemoryConnection.automatic)
      return (entry["disabled"] as? Bool == true ? "conflict" : state, file.path, digest)
    } catch { return ("conflict", file.path, digest) }
  }

  static func codexHome(_ locations: Locations) -> URL {
    environment("CODEX_HOME", locations).map { URL(fileURLWithPath: $0) }
      ?? locations.user(".codex")
  }
  static func codex(_ locations: Locations, project: ManagedProject?) -> (String, String?, Bool) {
    let found = codexEntry(locations, project: project?.id ?? MemoryConnection.automatic, path: project?.root)
    let digest = hookInspection(.codex, locations: locations).state == "configured"
    return (found.state, found.source, digest)
  }
  /// Only a usable MCP entry for this hook's scope can replace its fresh-start line.
  /// An uncertain override keeps the hook fallback; it never guesses a workspace.
  static func codexSuppliesStartup(_ locations: Locations, project: String?, path: String, launchFolder: String) -> Bool {
    guard path.hasPrefix("/"), launchFolder.hasPrefix("/"),
      Wire.canonical(path) == path, Wire.canonical(launchFolder) == launchFolder,
      path == launchFolder || Wire.under(launchFolder, path) else { return false }
    // Codex can merge project config from ancestor folders. Until that effective
    // scope is unambiguous, retain the hook rather than infer merge precedence.
    let userConfig = Wire.canonical(codexHome(locations).appendingPathComponent("config.toml").path)
    var ancestor = URL(fileURLWithPath: launchFolder)
    // The exact launch folder's entry is inspected below; nested overrides are
    // uncertain because the connection has widened to the registered repo root.
    if launchFolder == path { ancestor.deleteLastPathComponent() }
    while true {
      let config = ancestor.appendingPathComponent(".codex/config.toml")
      if FileManager.default.fileExists(atPath: config.path), Wire.canonical(config.path) != userConfig { return false }
      if ancestor.path == "/" { break }
      ancestor.deleteLastPathComponent()
    }
    let found = codexEntry(locations, project: project ?? MemoryConnection.automatic, path: path)
    guard found.state == "configured", let entry = found.entry,
      entry["command"]?.string?.hasPrefix("/") == true,
      let args = entry["args"]?.stringArray, let parsed = try? Arguments(args)
    else { return false }
    for override in [parsed.value("--workspace"), entry["cwd"]?.string].compactMap({ $0 }) {
      guard override.hasPrefix("/"), Wire.canonical(override) == path else { return false }
    }
    if entry["cwd"] != nil && entry["cwd"]?.string == nil { return false }
    if let required = entry["required"], required.bool == nil { return false }
    if let timeout = entry["startup_timeout_sec"], timeout.double == nil { return false }
    if let timeout = entry["tool_timeout_sec"], timeout.double == nil { return false }
    if let names = entry["env_vars"] {
      guard let names = names.array, names.allSatisfy({ if case .string = $0 { return true }; return false }) else { return false }
    }
    if entry["env"] != nil && entry["env"]?.table == nil { return false }
    if let env = entry["env"]?.table, !env.values.allSatisfy({ if case .string = $0 { return true }; return false }) { return false }
    if let home = entry["env"]?["MEMOPIER_HOME"] {
      guard let home = home.string, home.hasPrefix("/"), Wire.canonical(home) == locations.home.path else { return false }
    } else if !locations.isCurrentUserHome { return false }
    return true
  }
  private static func codexEntry(_ locations: Locations, project: String, path: String?) -> (state: String, source: String?, entry: TOMLValue?) {
    let home = codexHome(locations)
    for file in (path.map { [URL(fileURLWithPath: $0).appendingPathComponent(".codex/config.toml")] } ?? []) + [home.appendingPathComponent("config.toml")] {
      let data: Data?
      do { data = try IO.existing(URL(fileURLWithPath: Wire.canonical(file.path)), limit: 8 << 20) }
      catch { return ("conflict", file.path, nil) }
      guard let data else { continue }
      guard let text = String(data: data, encoding: .utf8) else {
        return ("conflict", file.path, nil)
      }
      let doc = TOMLParser.parse(text)
      guard doc.error == nil, doc.redefinedTables.isEmpty, doc.inlineExtendedTables.isEmpty else {
        return ("conflict", file.path, nil)
      }
      guard let entry = doc.value(at: ["mcp_servers", "memopier"]) else { continue }
      // The tolerant TOML convenience accessor drops non-string array elements.
      // A host rejects those arguments, so do not classify the filtered subset.
      let rawArguments = entry["args"]?.array
      let strings = rawArguments?.compactMap { value -> String? in
        if case .string(let text) = value { return text }
        return nil
      }
      let arguments = strings?.count == rawArguments?.count ? strings : nil
      return (
        (entry["enabled"] != nil && entry["enabled"]?.bool != true)
          ? "conflict"
          : classify(
            command: entry["command"]?.string, args: arguments, agent: .codex,
            project: project), file.path, entry
      )
    }
    return ("absent", nil, nil)
  }
}

extension ProjectManager {
  public func agentStatuses(_ id: String) throws -> [AgentStatus] {
    // Keep generation and handshake evidence in one snapshot. The owner-facing
    // availability check can inspect that snapshot after releasing the policy lock.
    let (project, seen) = try locked {
      guard let p = try load().projects.first(where: { $0.id == id }) else {
        throw MemoryAPIError("authorization_failed", "Project is not registered on this device")
      }
      return (p, try connections(id))
    }
    let available = project.enabled && (try? validate(project, path: project.root)) != nil
    return AgentHost.allCases.flatMap { agent -> [AgentStatus] in
      let configuration: (String, String?, Bool?)
      switch agent {
      case .claudeCode:
        let c = AgentConfiguration.claude(locations, project: project)
        configuration = (c.0, c.1, nil)
      case .antigravity:
        let c = AgentConfiguration.antigravity(locations, project: project)
        configuration = (c.0, c.1, c.2)
      case .codex:
        let c = AgentConfiguration.codex(locations, project: project)
        configuration = (c.0, c.1, c.2)
      }
      let records = seen.filter { $0.actor == agent.rawValue }.map(Optional.some)
      return (records.isEmpty ? [nil] : records).map { record in
      var state =
        switch configuration.0 {
        case "absent": "not_configured"
        case "disabled": "disabled"
        case "conflict": "conflict"
        case "unusable": "unavailable"
        default: record?.generation == project.generation
          && record?.engineSourceHash == BuildInfo.sourceHash
          && record?.configurationFingerprint == AgentConfiguration.fingerprint(agent, locations: locations, project: project)
          && agent.recognizes(client: record?.client) ? "connected" : "pending_connection"
        }
      if !project.enabled {
        if configuration.0 != "absent" { state = "disabled" }
      } else if !available {
        if configuration.0 != "absent" { state = "unavailable" }
      }
      return AgentStatus(
        agent: agent, state: state, configuration: configuration.0,
        configurationSource: configuration.1, digestHook: configuration.2,
        lastSeen: record?.lastSeen, sessions: record?.sessions ?? 0, client: record?.client,
        clientVersion: record?.clientVersion)
      }
    }
  }
  /// JSON for the CLI and Herdway: per-agent status plus the exact connection plan.
  public func agents(_ id: String, binary: String? = nil) throws -> MemoryJSON {
    // Herdway passes its bundled helper; the CLI reports the executable actually running.
    let executable = binary ?? LauncherPath.preferred()
    // Carry a non-default control home so agents' servers find this registry.
    let home = locations.isCurrentUserHome ? nil : locations.home.path
    let registry = try locked { try load() }
    return .object([
      "agents": try .value(agentStatuses(id)),
      "includes": try registry.projects.first(where: { $0.id == id }).map { try includeStatus($0, in: registry) } ?? .array([]),
      "plans": .array(
        AgentHost.allCases.map { agent in
          var plan = AgentConfiguration.plan(agent, binary: executable, home: home).object!
          if agent == .codex {
            let directory = AgentConfiguration.codexHome(locations)
            let config = directory.appendingPathComponent("config.toml").path
            let hooks = directory.appendingPathComponent("hooks.json").path
            plan["config_file"] = .string(config)
            plan["hooks_file"] = .string(hooks)
            plan["notes"] = .string(
              "Add the table to \(config) and the SessionStart group to \(hooks), then approve the hook once in Codex /hooks. Keep required = false so optional memory never blocks a session.")
          }
          return .object(plan)
        }),
    ])
  }
}

/// Read-only Mac-wide connection facts. No Project Memory registration is needed.
public struct GlobalAgentStatus: Codable, Sendable {
  public let agent: AgentHost
  /// not_connected | settings_saved | connection_observed | report_read | needs_attention
  public let state: String
  /// absent | configured | unusable | conflict (foreign or ambiguous settings)
  public let configuration: String
  public let configurationSource: String?
  /// not_required | absent | configured | disabled | invalid | unusable
  public let hookState: String
  public let repairable: Bool
  public let problem: String?
  public let lastSeen: Double?
  public let lastRead: Double?
  public let client: String?
  public let clientVersion: String?
  public let readUnavailableReason: String?
  /// Latest App evidence is independent of Antigravity CLI MCP sessions.
  public var appStatus: String? = nil
  public var lastAppCLIRead: Double? = nil
}

extension AgentConfiguration {
  static func settingsFile(_ agent: AgentHost, locations: Locations) -> URL {
    switch agent {
    case .claudeCode:
      environment("CLAUDE_CONFIG_DIR", locations).map { URL(fileURLWithPath: $0).appendingPathComponent(".claude.json") }
        ?? locations.user(".claude.json")
    case .codex: codexHome(locations).appendingPathComponent("config.toml")
    case .antigravity: locations.user(".gemini/config/mcp_config.json")
    }
  }
  static func hookFile(_ agent: AgentHost, locations: Locations) -> URL? {
    switch agent {
    case .claudeCode: nil
    case .codex: codexHome(locations).appendingPathComponent("hooks.json")
    case .antigravity: locations.user(".gemini/config/hooks.json")
    }
  }
  /// Only the shell spelling emitted by setup qualifies; never execute settings to inspect them.
  static func hookBinary(_ command: String, agent: AgentHost, locations: Locations) -> String? {
    let home = locations.isCurrentUserHome ? nil : locations.home.path
    let prefix = home.map { "MEMOPIER_HOME=" + shell($0) + " " } ?? ""
    let suffix = " memory brief --project auto --actor \(agent.rawValue) --format \(agent.rawValue)-hook"
    guard command.hasPrefix(prefix), command.hasSuffix(suffix) else { return nil }
    let quoted = String(command.dropFirst(prefix.count).dropLast(suffix.count))
    guard quoted.hasPrefix("'"), quoted.hasSuffix("'"), quoted.count >= 2 else { return nil }
    let binary = String(quoted.dropFirst().dropLast()).replacingOccurrences(of: "'\\''", with: "'")
    guard binary.hasPrefix("/"), URL(fileURLWithPath: binary).lastPathComponent == "memopier",
      hookCommand(binary, home: home, agent: agent) == command else { return nil }
    return binary
  }
  static func hookInspection(_ agent: AgentHost, locations: Locations) -> (state: String, fingerprint: String) {
    guard let file = hookFile(agent, locations: locations) else { return ("not_required", "none") }
    do {
      guard let data = try IO.existing(URL(fileURLWithPath: Wire.canonical(file.path))) else { return ("absent", "absent") }
      let root = try SettingsJSON.value(data)
      let group: MemoryJSON
      if agent == .codex {
        guard root["hooks"] == nil || root["hooks"]?.object != nil,
          root["hooks"]?["SessionStart"] == nil || root["hooks"]?["SessionStart"]?.array != nil
        else { return ("invalid", IO.hash(data)) }
        let groups = (root["hooks"]?["SessionStart"]?.array ?? []).filter {
          ($0["hooks"]?.array ?? []).contains {
            let command = $0["command"]?.string ?? ""
            return command.contains("memopier") && command.contains("memory brief") && command.contains("codex-hook")
          }
        }
        guard !groups.isEmpty else { return ("absent", "absent") }
        guard groups.count == 1 else { return ("invalid", IO.hash(data)) }
        group = groups[0]
      } else {
        guard let found = root["memopier-brief"] else { return ("absent", "absent") }
        group = found
      }
      let fingerprint = IO.hash(try Wire.encode(group))
      func validSwitches(_ value: MemoryJSON) -> Bool {
        ["enabled", "disabled", "disableAllHooks"].allSatisfy { value[$0] == nil || value[$0]?.bool != nil }
      }
      guard validSwitches(root), validSwitches(group) else { return ("invalid", fingerprint) }
      func disabled(_ value: MemoryJSON) -> Bool { value["enabled"] == .bool(false) || value["disabled"] == .bool(true) }
      guard !disabled(root), root["disableAllHooks"] != .bool(true), !disabled(group) else { return ("disabled", fingerprint) }
      let handlers = agent == .codex ? group["hooks"]?.array : group["SessionStart"]?.array
      guard let handlers, handlers.count == 1, let handler = handlers.first,
        handler["type"] == .string("command"), validSwitches(handler),
        handler["timeout"].map({ ($0.number ?? 0) > 0 }) ?? true,
        agent != .codex || group["matcher"] == .string("startup|clear|compact"),
        let command = handler["command"]?.string,
        let binary = hookBinary(command, agent: agent, locations: locations)
      else { return ("invalid", fingerprint) }
      guard !disabled(handler) else { return ("disabled", fingerprint) }
      let executable = LauncherPath.isExecutable(binary)
      return (executable ? "configured" : "unusable", fingerprint + ":executable=" + String(executable))
    } catch { return ("invalid", "unreadable-or-invalid") }
  }
  static func globalFingerprint(_ agent: AgentHost, locations: Locations) -> String {
    let hook = hookInspection(agent, locations: locations)
    return IO.hash(fingerprint(agent, locations: locations, project: nil) + "|" + hook.state + "|" + hook.fingerprint)
  }
}

extension ProjectManager {
  /// Recheck is observational even in a completely fresh home: no lock, registry,
  /// journal, database, or settings file is created, upgraded, or rewritten.
  public func globalAgentStatuses(binary: String) throws -> [GlobalAgentStatus] {
    let reader = ProjectManager(locations: locations, inspectionOnly: true)
    reader.lockWait = lockWait
    reader.snapshotNotesForInspection = snapshotNotesForInspection
    return try reader.locked {
      let db = try reader.notesDatabase()
      return try AgentHost.allCases.map { agent in
        let inspected: (String, String?)
        switch agent {
        case .claudeCode: inspected = AgentConfiguration.claude(locations, project: nil)
        case .codex:
          let value = AgentConfiguration.codex(locations, project: nil); inspected = (value.0, value.1)
        case .antigravity:
          let value = AgentConfiguration.antigravity(locations, project: nil); inspected = (value.0, value.1)
        }
        let hook = AgentConfiguration.hookInspection(agent, locations: locations)
        let helperAvailable = LauncherPath.isExecutable(binary)
        let hookUsable = ["configured", "not_required"].contains(hook.state)
          || (agent == .codex && hook.state == "absent")
        let settingsFile = AgentConfiguration.settingsFile(agent, locations: locations)
        let claudeDisabled = agent == .claudeCode && inspected.0 == "disabled"
        let usable = helperAvailable && !claudeDisabled && inspected.0 == "configured" && hookUsable
        var configuration = inspected.0
        var source: String? = inspected.1 ?? settingsFile.path
        var repairable = false
        var problem: String?
        if !helperAvailable {
          source = nil
          // The embedded client can also supply a relocated or missing helper
          // outside its bundle. The app still owns recovery in that case.
          let inHerdway = Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.executableURL?.lastPathComponent == "Herdway"
          let repair = inHerdway || binary.contains(".app/Contents/")
            ? "Reinstall Herdway." : "Reinstall MemoPier or run memopier init to update the binary path."
          problem = "The current MemoPier helper is unavailable. " + repair
        } else if claudeDisabled {
          configuration = "conflict"
          source = settingsFile.path
          problem = "MemoPier is listed in disabledMcpServers in .claude.json. Enable it in Claude Code settings."
        } else if !usable {
          do {
            let plan = try reader.previewConnection(agent: agent, binary: binary, digestHook: agent != .claudeCode)
            if hook.state == "disabled" || (!plan.hasChanges && !hookUsable) {
              repairable = false
              configuration = "conflict"
              problem = "The startup hook is disabled or invalid. Review the agent's settings."
            } else {
              repairable = plan.hasChanges
              if configuration != "absent" { problem = "The connection or startup hook needs repair." }
            }
          } catch {
            configuration = "conflict"
            problem = MemoryAPIError.wrapping(error).message
          }
          if ["absent", "configured"].contains(inspected.0), !hookUsable,
            let hookFile = AgentConfiguration.hookFile(agent, locations: locations) { source = hookFile.path }
        }
        // Evidence belongs to this exact configuration and engine. Joining by the
        // MCP instance prevents a hook-only startup or another client claiming a read.
        let appliedAt = try reader.connectionAppliedAt(agent) ?? 0
        let fingerprint = AgentConfiguration.globalFingerprint(agent, locations: locations)
        let clients = AgentConfiguration.knownClients(agent)
        let connectionFilter = "json_extract(c.json,'$.operation')='worknote.connection' AND json_extract(c.json,'$.actor')=? AND json_extract(c.json,'$.detail.workspace_bound')=1 AND json_extract(c.json,'$.detail.fingerprint')=? AND json_extract(c.json,'$.detail.engine')=? AND CAST(json_extract(c.json,'$.timestamp') AS REAL)>=CAST(? AS REAL) AND LOWER(json_extract(c.json,'$.detail.client')) IN (\(Self.placeholders(clients)))"
        let connectionValues = [agent.rawValue, fingerprint, BuildInfo.sourceHash, String(appliedAt)] + clients
        let columns = "json_extract(c.json,'$.timestamp') AS seen,json_extract(c.json,'$.detail.client') AS client,json_extract(c.json,'$.detail.version') AS version"
        let latest = try db?.run("SELECT " + columns + " FROM audit c WHERE " + connectionFilter + " ORDER BY c.sequence DESC LIMIT 1", connectionValues).first
        // Search successful reads over all matching MCP instances, not a rolling
        // connection sample: quiet Desktop bursts must never erase a real read.
        // Decode each narrow, indexed evidence set once before matching instances;
        // otherwise the join repeatedly parses audit JSON for every candidate.
        let read = try db?.run("WITH connections AS MATERIALIZED (SELECT " + columns + ",c.sequence,json_extract(c.json,'$.session') AS session FROM audit c WHERE " + connectionFilter + "), reads AS MATERIALIZED (SELECT json_extract(r.json,'$.session') AS session,CAST(json_extract(r.json,'$.timestamp') AS REAL) AS read FROM audit r WHERE json_extract(r.json,'$.operation')='read.pickup' AND json_extract(r.json,'$.actor')=? AND json_extract(r.json,'$.detail.outcome') IN ('found','stale') AND CAST(json_extract(r.json,'$.timestamp') AS REAL)>=CAST(? AS REAL)) SELECT c.seen,c.client,c.version,r.read FROM reads r JOIN connections c ON c.session=r.session ORDER BY r.read DESC,c.sequence DESC LIMIT 1", connectionValues + [agent.rawValue, String(appliedAt)]).first
        let lastRead = read?["read"].flatMap(Double.init)
        let strongest = read ?? latest
        let app = agent == .antigravity && helperAvailable && inspected.0 == "configured"
          ? try reader.antigravityAppEvidence(db: db, fingerprint: fingerprint, appliedAt: appliedAt,
                                               hookConfigured: hook.state == "configured") : nil
        // Older Herdway releases display this optional explanation. Keep their
        // strings and MCP read counts independent from the new App tier.
        let appReason: String? = app?.bound == false && app?.bridge == false
          ? (hook.state == "configured"
            ? "Antigravity App: Writes notes; brief orientation via hook (MCP unbound in App)."
            : "Antigravity App: Writes notes; cannot read them yet.")
          : nil
        let state = !usable ? (helperAvailable && configuration == "absent" ? "not_connected" : "needs_attention")
          : lastRead != nil ? "report_read" : latest != nil ? "connection_observed" : "settings_saved"
        return GlobalAgentStatus(agent: agent, state: state, configuration: configuration,
          configurationSource: source, hookState: hook.state, repairable: repairable, problem: problem,
          lastSeen: usable ? latest?["seen"].flatMap(Double.init) : nil, lastRead: usable ? lastRead : nil,
          client: usable ? strongest?["client"] : nil, clientVersion: usable ? strongest?["version"] : nil,
          readUnavailableReason: appReason, appStatus: app?.status, lastAppCLIRead: app?.lastCLIRead)
      }
    }
  }

  struct AppEvidence {
    var bound: Bool?
    var hookConfigured = false
    var bridge = false
    var lastCLIRead: Double?

    var status: String? {
      guard let bound else { return nil }
      if bound { return "Connected (native MCP)" }
      if bridge { return "Bridge active (hook + CLI)" }
      return hookConfigured ? "Limited (hook orientation only)" : "Writes notes only (MCP unbound)"
    }
  }

  /// App binding is independent of CLI sessions and survives an engine upgrade.
  /// Do not infer a working App from a CLI handshake or from a saved hook.
  private func antigravityAppEvidence(db: Database?, fingerprint: String, appliedAt: Double,
                                     hookConfigured: Bool) throws -> AppEvidence {
    let fields = [AgentHost.antigravity.rawValue, fingerprint, String(appliedAt)]
    let handshake = try db?.run("""
      SELECT json_extract(json,'$.detail.workspace_bound') AS bound,json_extract(json,'$.timestamp') AS at FROM audit
      WHERE json_extract(json,'$.operation')='worknote.connection' AND json_extract(json,'$.actor')=?
        AND json_extract(json,'$.detail.surface')='app' AND json_extract(json,'$.detail.fingerprint')=?
        AND CAST(json_extract(json,'$.timestamp') AS REAL)>=CAST(? AS REAL)
      ORDER BY sequence DESC LIMIT 1
      """, fields).first
    var bound = handshake?["bound"].map { $0 == "1" }
    if let latest = try projectOnlyAppBinding(), latest.fingerprint == fingerprint,
       latest.timestamp >= appliedAt, latest.timestamp > (handshake?["at"].flatMap(Double.init) ?? 0) {
      bound = latest.bound
    }
    let read = try db?.run("""
      SELECT json_extract(json,'$.timestamp') AS at FROM audit
      WHERE json_extract(json,'$.operation') IN ('read.pickup','read.app_cli')
        AND json_extract(json,'$.actor')=? AND json_extract(json,'$.detail.surface')='app_cli'
        AND json_extract(json,'$.detail.outcome') IN ('found','stale','ok')
        AND json_extract(json,'$.detail.fingerprint')=?
        AND CAST(json_extract(json,'$.timestamp') AS REAL)>=CAST(? AS REAL)
        AND json_extract(json,'$.detail.engine')=?
      ORDER BY sequence DESC LIMIT 1
      """, fields + [BuildInfo.sourceHash]).first?["at"].flatMap(Double.init)
    let bridge = hookConfigured && (read != nil || AgentConfiguration.appBridgeInstalled(locations))
    return AppEvidence(bound: bound, hookConfigured: hookConfigured, bridge: bridge, lastCLIRead: read)
  }

  /// SessionStart may precede the first handshake. Unknown binding stays unknown
  /// and gets no native MCP instructions. This lookup never creates a store.
  func antigravityAppEvidence() -> AppEvidence {
    let reader = ProjectManager(locations: locations, inspectionOnly: true)
    reader.deadline = deadline
    reader.lockWait = min(lockWait, 0.25)
    return (try? reader.locked {
      let db = try reader.notesDatabase()
      let appliedAt = try reader.connectionAppliedAt(.antigravity) ?? 0
      let fingerprint = AgentConfiguration.globalFingerprint(.antigravity, locations: locations)
      let hook = AgentConfiguration.hookInspection(.antigravity, locations: locations)
      return try reader.antigravityAppEvidence(db: db, fingerprint: fingerprint, appliedAt: appliedAt,
                                               hookConfigured: hook.state == "configured")
    }) ?? AppEvidence()
  }
}
