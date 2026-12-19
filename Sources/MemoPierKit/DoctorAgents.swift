import Foundation
import MemoPierWire

extension DoctorCommand {
  func agents() {
    let detector = AgentDetector(locations: locations)
    var global: [GlobalAgentStatus] = []
    var local: [AgentStatus] = []
    do { global = try manager.globalAgentStatuses(binary: binary) }
    catch {
      issue("agent_history", "Mac-wide connection evidence is unavailable.",
            "Check the setup journal and worknotes.sqlite, then retry memopier doctor.", error: true)
      // A damaged audit store must not hide an independent settings error.
      global = AgentHost.allCases.map { host in
        GlobalAgentStatus(agent: host, state: "unavailable", configuration: "unknown", configurationSource: nil,
          hookState: AgentConfiguration.hookInspection(host, locations: locations).state,
          repairable: false, problem: nil, lastSeen: nil, lastRead: nil, client: nil, clientVersion: nil,
          readUnavailableReason: nil)
      }
    }
    if let project {
      do { local = try manager.agentStatuses(project.id) }
      catch {
        issue("connections", "Project connection evidence is unreadable.",
              "Check MemoPierControl/connections.json.", error: true)
      }
    }
    lines.append("\n" + MemoPierLocalization.string("Coding Agents"))
    report["agents"] = .array(global.map { status in
      let host = status.agent
      let records = local.filter { $0.agent == host }.sorted { ($0.lastSeen ?? 0) > ($1.lastSeen ?? 0) }
      let recognizedRecords = records.filter { host.recognizes(client: $0.client) }
      let effective = records.first { $0.state == "connected" } ?? recognizedRecords.first ?? records.first
      let detected = detector.detected().contains(host)
      let source = display(status.configurationSource ?? AgentConfiguration.settingsFile(host, locations: locations).path)
      // Mac-wide status also groups failures to preview a repair (e.g. broken
      // executables in hand-edited settings) under "conflict". Distinguish the
      // actual configuration fault without quoting arbitrary exception text.
      var configuration = status.configuration
      if configuration == "conflict" || configuration == "unknown" {
        switch host {
        case .claudeCode: configuration = AgentConfiguration.claude(locations, project: nil).0
        case .codex: configuration = AgentConfiguration.codex(locations, project: nil).0
        case .antigravity: configuration = AgentConfiguration.antigravity(locations, project: nil).0
        }
      }
      let setup = MemoPierLocalization.format("Run memopier init --agents %@ and review the changes.", host.rawValue)
      let current = effective?.configuration ?? configuration
      let state = effective?.state ?? status.state
      var item: [String: MemoryJSON] = [
        "agent": .string(host.rawValue), "detected": .bool(detected), "state": .string(status.state),
        "configuration": .string(configuration), "configurationSource": .string(source),
        "hookState": .string(status.hookState),
      ]

      func check(_ value: String, at path: String) {
        switch value {
        case "disabled":
          issue("disabledMcpServers", "Claude Code lists memopier in disabledMcpServers (\(path)).",
                "Run /mcp enable memopier in Claude Code.", error: true)
        case "unusable":
          issue("helper", "\(host.displayName) points to an unavailable MemoPier executable (\(path)).", setup, error: true)
        case "conflict":
          let format = host == .codex ? "TOML" : "JSON"
          issue("configuration_conflict", "\(host.displayName) has invalid or conflicting settings (\(path)).",
                "Check the \(format) syntax and the memopier server entry, then preview memopier init --dry-run.", error: true)
        default: break
        }
      }
      check(configuration, at: source)
      if let effective {
        let path = display(effective.configurationSource ?? source)
        if current != configuration { check(current, at: path) }
        item["project"] = .object(["state": .string(effective.state), "configuration": .string(current),
                                   "configurationSource": .string(path)])
      }
      if current == "absent", detected {
        issue("not_configured", MemoPierLocalization.format("%@ is installed but has no MemoPier connection.", host.displayName), setup)
      }
      let app = status.appStatus
      let appOnly = host == .antigravity && !detector.antigravityCLI && (app != nil || detector.antigravityApp)
      if current == "configured", ["settings_saved", "pending_connection"].contains(state), !appOnly {
        let differentBinary = configuredBinaryDiffers(host)
        let advice = differentBinary
          ? "Configured settings launch a different MemoPier executable than this CLI. Run memopier init --agents \(host.rawValue) to switch launchers, or check doctor with that binary."
          : "Open a fresh \(host.displayName) session in this folder."
        issue("handshake", "No current \(host.displayName) handshake has been observed here.", advice)
      }
      if ["invalid", "unusable", "disabled"].contains(status.hookState)
        || (host == .antigravity && current == "configured" && status.hookState == "absent") {
        let file = AgentConfiguration.hookFile(host, locations: locations).map { display($0.path) } ?? source
        issue("hook", "\(host.displayName) startup hook is \(status.hookState) (\(file)).", setup,
              error: ["invalid", "unusable"].contains(status.hookState))
      }
      if host == .codex, status.hookState == "configured", project?.enabled == true, let codexBriefObserved {
        item["brief_observed"] = .bool(codexBriefObserved)
        if !codexBriefObserved {
          issue("codex_hook_trust", "Codex has a startup hook but no brief delivery has been observed here.",
                "Open /hooks in Codex, review MemoPier's SessionStart hook and start a fresh session.")
        }
      }
      for file in cellarSettings(host) {
        issue("cellar", "\(host.displayName) points into a versioned Homebrew Cellar path (\(display(file.path))).",
              "Launch memopier init --agents \(host.rawValue) from the stable Homebrew bin symlink.")
      }
      let client = effective != nil ? effective?.client : status.client
      let version = effective != nil ? effective?.clientVersion : status.clientVersion
      let seenCandidate = effective != nil ? effective?.lastSeen : status.lastSeen
      var details: [String] = []
      // MCP peers can choose arbitrary clientInfo strings. Only known names and
      // dotted numeric versions are useful or appropriate in a shareable report.
      let recognizedClient = client.map { host.recognizes(client: $0) } ?? false
      if let client, recognizedClient {
        item["client"] = .string(client)
        var name = client
        if let version, version.range(of: #"^[0-9]{1,6}(\.[0-9]{1,6}){0,3}$"#, options: .regularExpression) != nil {
          item["clientVersion"] = .string(version)
          name += " " + version
        }
        details.append(name)
      }
      if recognizedClient, let seen = seenCandidate, seen.isFinite {
        item["lastSeen"] = .number(seen)
        details.append("last seen " + WorkNoteText.age(Date().timeIntervalSince1970 - seen))
      }
      if detected, status.hookState != "not_required" { details.append("startup hook " + status.hookState) }
      let title = host == .antigravity ? "Antigravity CLI" : host.displayName
      let label = (!detected && current == "absent") || appOnly
        ? MemoPierLocalization.string("Not detected") : state.replacingOccurrences(of: "_", with: " ").capitalized
      if appOnly { details = [] }
      row(title, label + (details.isEmpty ? "" : " (" + details.joined(separator: ", ") + ")"))
      if verbose { row("  Settings", display(effective?.configurationSource ?? source)) }
      if host == .antigravity {
        item["appDetected"] = .bool(detector.antigravityApp)
        item["cliDetected"] = .bool(detector.antigravityCLI)
        item["appStatus"] = app.map(MemoryJSON.string) ?? .null
        item["lastAppCLIRead"] = status.lastAppCLIRead.map(MemoryJSON.number) ?? .null
        row("Antigravity App", app ?? (detector.antigravityApp ? MemoPierLocalization.string("No handshake observed") : MemoPierLocalization.string("Not detected")))
        if let app, status.readUnavailableReason != nil {
          issue("app_unbound", "Antigravity App has unbound MCP. \(app)",
                "Review memopier init --agents antigravity --app-bridge for workspace access.")
        }
      }
      return .object(item)
    })
  }

  private func configuredBinaryDiffers(_ host: AgentHost) -> Bool {
    let settings = AgentConfiguration.settingsFile(host, locations: locations)
    guard let data = try? IO.read(URL(fileURLWithPath: Wire.canonical(settings.path)), limit: 64 << 20) else { return false }
    let configured: String?
    if settings.pathExtension == "toml" {
      configured = TOMLParser.parse(String(decoding: data, as: UTF8.self))
        .value(at: ["mcp_servers", "memopier", "command"])?.string
    } else {
      configured = (try? SettingsJSON.value(data))?["mcpServers"]?["memopier"]?["command"]?.string
    }
    guard let configured, configured.hasPrefix("/") else { return false }
    return Wire.canonical(configured) != Wire.canonical(binary)
  }

  /// Detect the actual configured launcher, never its resolved target. A stable
  /// symlink into the Cellar is correct. Ignore unrelated servers and history.
  private func cellarSettings(_ host: AgentHost) -> [URL] {
    let settings = AgentConfiguration.settingsFile(host, locations: locations)
    let hook = AgentConfiguration.hookFile(host, locations: locations)
    var files = [settings]
    if let hook { files.append(hook) }
    if let project, host != .antigravity {
      files.append(URL(fileURLWithPath: project.root).appendingPathComponent(
        host == .codex ? ".codex/config.toml" : ".mcp.json"))
    }
    func versioned(_ path: String?) -> Bool {
      path?.range(of: #"/Cellar/memopier/[^/]+/"#, options: .regularExpression) != nil
    }
    return files.filter { file in
      guard let data = try? IO.read(URL(fileURLWithPath: Wire.canonical(file.path)), limit: 64 << 20),
            data.range(of: Data("Cellar".utf8)) != nil else { return false }
      if file.pathExtension == "toml" {
        let document = TOMLParser.parse(String(decoding: data, as: UTF8.self))
        return versioned(document.value(at: ["mcp_servers", "memopier", "command"])?.string)
      }
      guard let root = try? SettingsJSON.value(data) else { return false }
      if file == hook {
        let handlers = host == .codex
          ? (root["hooks"]?["SessionStart"]?.array ?? []).flatMap { $0["hooks"]?.array ?? [] }
          : root["memopier-brief"]?["SessionStart"]?.array ?? []
        return handlers.contains {
          versioned(AgentConfiguration.hookBinary($0["command"]?.string ?? "", agent: host, locations: locations))
        }
      }
      if versioned(root["mcpServers"]?["memopier"]?["command"]?.string) { return true }
      return host == .claudeCode && (project?.bindings ?? []).contains {
        versioned(root["projects"]?[$0.path]?["mcpServers"]?["memopier"]?["command"]?.string)
      }
    }
  }

  func probe() {
    lines.append("\n" + MemoPierLocalization.string("Live MCP"))
    do {
      // A fixed, pipe-sized input avoids staging any file in the working directory.
      // Never execute a path read from agent configuration or a repository.
      let frames = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"doctor","version":"1"}}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":2,"method":"tools/list"}

        """
      let start = DispatchTime.now().uptimeNanoseconds
      guard let helper = Bundle.main.executableURL?.resolvingSymlinksInPath() else { throw MPError.invalid("No helper") }
      let response = try Run.command(helper.path,
        ["memory", "mcp", "--project", "auto", "--actor", "doctor", "--profile", "agent"],
        timeout: 3, input: Data(frames.utf8), outputLimit: 64 << 10, environment: nil,
        directory: URL(fileURLWithPath: folder))
      let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
      let replies = try response.output.split(separator: "\n").map {
        try JSONDecoder().decode(MemoryJSON.self, from: Data($0.utf8))
      }
      guard response.status == 0, replies.count == 2, replies[0]["id"] == .number(1),
        replies[0]["result"]?["serverInfo"]?["name"] == .string("memopier"),
        replies[1]["id"] == .number(2), let tools = replies[1]["result"]?["tools"]?.array
      else { throw MPError.invalid("Invalid handshake") }
      let names = tools.compactMap { $0["name"]?.string }
      let projectTools: Set<String> = project?.enabled == true ? ["recall", "expand", "remember"] : []
      guard names.count == tools.count, names.count == Set(names).count,
            Set(names).subtracting(["pickup"]) == projectTools else {
        throw MPError.invalid("Invalid tool list")
      }
      row(MemoPierLocalization.string("Tools"), (names.isEmpty ? MemoPierLocalization.string("None") : names.joined(separator: ", ")) + " (\(Int(ms.rounded())) ms cold)")
      report["mcp"] = .object(["ok": .bool(true), "tools": .array(names.map(MemoryJSON.string)), "cold_ms": .number(ms)])
    } catch {
      report["mcp"] = .object(["ok": .bool(false)])
      row(MemoPierLocalization.string("Handshake"), MemoPierLocalization.string("Failed"))
      issue("mcp", "The live MCP probe failed.", "Check the project binding and run memopier verify-resources.", error: true)
    }
  }
}
