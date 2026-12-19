import Darwin
import Foundation
import MemoPierWire

enum InitCommand {
  static var help: String { MemoPierLocalization.string("init.help") }

  static func run(
    _ raw: [String], locations: Locations = AgentDetector.cliLocations(),
    tty: Bool = isatty(STDIN_FILENO) == 1,
    input: @escaping () -> String? = { readLine() },
    output: @escaping (String) -> Void = { print($0) }
  ) throws {
    let extracted = try Command.extractLanguage(Array(raw.dropFirst()))
    let forward = [raw.first ?? "init"] + extracted.remaining
    if let lang = extracted.language {
      try MemoPierLocalization.withLanguage(lang) {
        try runLocalized(forward, locations: locations, tty: tty, input: input, output: output)
      }
    } else {
      try runLocalized(forward, locations: locations, tty: tty, input: input, output: output)
    }
  }

  private static func runLocalized(
    _ raw: [String], locations: Locations,
    tty: Bool,
    input: @escaping () -> String?,
    output: @escaping (String) -> Void
  ) throws {
    if raw.contains("--help") || raw.contains("-h") { output(help); return }
    let json = raw.contains("--json") || (!tty && (raw.contains("--yes") || raw.contains("--dry-run")))
    var report = InitReport()
    do {
      try Resources.requireSecretRules()
      let options = try InitOptions(raw)
      let planner = InitPlanner(options: options, reader: ProjectManager(locations: locations, inspectionOnly: true))
      let runner = InitRunner(planner: planner, interactive: tty && !json && !options.dryRun && !options.yes,
                              input: input, output: output)
      try runner.run(&report)
    } catch is InitRunner.Declined {
      report.summary = MemoPierLocalization.string("Cancelled. No changes made.")
    } catch {
      let error = MemoryAPIError.wrapping(error)
      let concurrent = ["conflict", "configuration_conflict", "authorization_changed"].contains(error.code)
      report.exitCode = concurrent ? 3 : 1
      report.status = concurrent ? "concurrent_change" : "error"
      report.summary = TextSafety.redact(error.message)
    }
    if json {
      let encoder = JSONEncoder()
      encoder.keyEncodingStrategy = .convertToSnakeCase
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      output(String(decoding: try encoder.encode(report), as: UTF8.self))
    } else {
      output(report.text)
    }
    if report.exitCode != 0 { throw MemoryCommandExit(code: report.exitCode) }
  }
}

private struct InitOptions {
  var path = FileManager.default.currentDirectoryPath
  var binary = LauncherPath.preferred()
  var agents: [AgentHost]?
  var scope: String?
  var worknotes: Bool?
  var importClaude: Bool?
  var appBridge = false
  var writer = false
  var yes = false
  var dryRun = false

  init(_ raw: [String]) throws {
    var arguments = raw.dropFirst().makeIterator()
    var seen = Set<String>()
    while let arg = arguments.next() {
      let key = arg.hasPrefix("-") ? arg : "PATH"
      guard seen.insert(key).inserted else { throw MPError.invalid("Repeated \(key) in init") }
      func value() throws -> String {
        guard let value = arguments.next(), !value.isEmpty, !value.hasPrefix("-") else {
          throw MPError.invalid("Missing value for \(arg)")
        }
        return value
      }
      switch key {
      case "PATH":
        guard !arg.isEmpty else { throw MPError.invalid("Choose a project directory") }
        path = URL(fileURLWithPath: arg).path
      case "--agents":
        let names = try value().components(separatedBy: ",")
        let hosts = names.compactMap(AgentHost.init(rawValue:))
        guard hosts.count == names.count, Set(hosts).count == hosts.count else {
          throw MPError.invalid("Choose a comma-separated list of claude-code, codex and antigravity")
        }
        agents = hosts
      case "--binary": binary = try value()
      case "--scope":
        let selected = try value()
        guard ["repo", "folder"].contains(selected) else { throw MPError.invalid("Choose --scope repo or folder") }
        scope = selected
      case "--worknotes", "--no-worknotes":
        guard worknotes == nil else { throw MPError.invalid("Choose one Work Notes preference") }
        worknotes = arg == "--worknotes"
      case "--import-claude", "--no-import-claude":
        guard importClaude == nil else { throw MPError.invalid("Choose one Claude import preference") }
        importClaude = arg == "--import-claude"
      case "--app-bridge": appBridge = true
      case "--writer": writer = true
      case "--yes": yes = true
      case "--dry-run": dryRun = true
      case "--json": break
      default: throw MPError.invalid("Unknown init option. See memopier init --help.")
      }
    }
    guard !appBridge || agents?.contains(.antigravity) != false else {
      throw MPError.invalid("--app-bridge requires Antigravity in --agents")
    }
    guard !writer || worknotes != false else { throw MPError.invalid("--writer requires Work Notes") }
    guard binary.hasPrefix("/"), !binary.contains(where: \.isNewline),
          TextSafety.hidden(binary).isEmpty,
          URL(fileURLWithPath: binary).lastPathComponent == "memopier",
          LauncherPath.isExecutable(binary) else {
      throw MPError.invalid("Choose an absolute, executable memopier path with --binary")
    }
  }
}

private struct InitReport: Encodable {
  let format = 1
  struct Agent: Encodable {
    let agent: AgentHost
    var state: String
    var files: [String]
    var preview: String?
    var problem: String?
    var receipt: String?
    var undo: String?

    mutating func record(_ receipt: String?) {
      self.receipt = receipt
      undo = receipt.map { "memopier project undo-connection --undo " + $0 }
    }
  }
  var status = "preview"
  var exitCode: Int32 = 2
  var summary = MemoPierLocalization.string("Preview only. No changes made.")
  var root: String?
  var branch: String?
  var store: String?
  var project: String?
  var projectAction: String?
  var agents: [Agent] = []
  var worknotes: Bool?
  var worknotesChanged = false
  var claudeNotes = 0
  var claudeImported = 0
  var writerPreview: String?
  var writerMode: String?
  var writerReceipt: String?
  var writerProblem: String?
  var nextSteps: [String] = []

  var text: String {
    var lines = [summary]
    if let root {
      if let branch {
        lines.append(MemoPierLocalization.format("Project %@ (Git branch %@)", root, branch))
      } else {
        lines.append(MemoPierLocalization.format("Project %@", root))
      }
    }
    if let project { lines.append(MemoPierLocalization.format("Project ID %@", project)) }
    if status == "preview", let action = projectAction {
      lines.append(action == "register" ? MemoPierLocalization.string("Would register and enable Project Memory.")
        : action == "enable" ? MemoPierLocalization.string("Would enable Project Memory.") : MemoPierLocalization.string("Project Memory is already enabled."))
    }
    if let store { lines.append(MemoPierLocalization.format("Store %@", store)) }
    for agent in agents {
      lines.append("\(agent.agent.displayName) — \(agent.problem ?? agent.state.replacingOccurrences(of: "_", with: " "))")
      if let undo = agent.undo { lines.append("  " + undo) }
      if status == "preview", let preview = agent.preview { lines.append(preview) }
    }
    if let worknotes {
      let proposed = status == "preview" && worknotesChanged
      if proposed {
        lines.append(MemoPierLocalization.string(worknotes ? "Would turn Mac-wide Work Notes on" : "Would turn Mac-wide Work Notes off"))
      } else {
        lines.append(MemoPierLocalization.string(worknotes ? "Mac-wide Work Notes on" : "Mac-wide Work Notes off"))
      }
    }
    if claudeNotes > 0 {
      lines.append(status == "preview"
        ? MemoPierLocalization.format("Would import up to %lld Claude notes for recall only.", claudeNotes)
        : MemoPierLocalization.format("Imported %lld Claude notes for recall only.", claudeImported))
    }
    if let writerPreview, status == "preview" { lines.append(writerPreview) }
    if let writerMode { lines.append(MemoPierLocalization.format("Automatic capture mode — %@", writerMode)) }
    if let writerProblem { lines.append(writerProblem) }
    return TextSafety.clean((lines + nextSteps).joined(separator: "\n"))
  }
}

/// A preview never needs registration, a database open, or an agent process.
private struct InitPlanner {
  let options: InitOptions
  let reader: ProjectManager
  var locations: Locations { reader.locations }

  private func validateRoot(_ path: String) throws {
    // An alternate control home cannot authorize registering the actual login home.
    let homes = [locations.home.path, NSHomeDirectory(), ProcessInfo.processInfo.environment["HOME"]]
      .compactMap { $0 }.filter { $0.hasPrefix("/") }.map(Wire.canonical)
    guard !homes.contains(where: { Wire.under($0, path) }), !Wire.isMemoryArtifact(path),
          !["/Applications", "/Library", "/System"].contains(path) else {
      throw MPError.invalid("Choose a project directory below the home or volume root")
    }
    _ = try WorkNoteRoot.resolve(path, home: locations.home)
  }

  func projectRoot(chooseRepo: (String, String) throws -> Bool) throws -> (root: String, top: String?) {
    let path = Wire.canonical(options.path)
    try validateRoot(path)
    let top = Run.git(path, ["rev-parse", "--show-toplevel"]).map(Wire.canonical)
    guard let top, Wire.under(path, top) else {
      guard options.scope != "repo" else { throw MPError.invalid("--scope repo needs a Git worktree") }
      return (path, nil)
    }
    if path == top || options.scope == "folder" { return (path, top) }
    if options.scope == nil {
      if let (_, bound) = try reader.locked({ try reader.resolve(path) }), bound != top {
        return (bound, top)
      }
      if try !chooseRepo(top, path) { return (path, top) }
    }
    try validateRoot(top)
    return (top, top)
  }

  /// Only a native folder for this project may be selected by init. A checkout's
  /// settings.local.json pin must not authorize reading an arbitrary local folder.
  func claudeFolders(root: String) -> [ClaudeImportFolder] {
    let projects = URL(fileURLWithPath: Wire.canonical(ClaudeMemory.projectsDirectory(locations).path))
    var roots = [root]
    if let git = Run.git(root, ["rev-parse", "--path-format=absolute", "--git-common-dir"]),
       URL(fileURLWithPath: git).lastPathComponent == ".git" {
      roots.append(Wire.canonical(URL(fileURLWithPath: git).deletingLastPathComponent().path))
    }
    let native = Set(roots.map { projects.appendingPathComponent(Discovery.encoded($0) + "/memory").path })
    return ClaudeMemory.folders(for: root, locations: locations).compactMap { folder in
      let path = Wire.canonical(folder.path)
      guard native.contains(path),
            FileManager.default.fileExists(atPath: path + "/MEMORY.md") else { return nil }
      let count = IO.files(URL(fileURLWithPath: path), suffix: ".md").filter { $0.lastPathComponent.lowercased() != "memory.md" }.count
      return count > 0 ? ClaudeImportFolder(path: path, entries: count, current: true) : nil
    }
  }

  /// Explicit --import-claude can be repeated. Even opening a writable Store for
  /// an unchanged topic would touch its SQLite shared-memory file. Check hashes
  /// on an inspection snapshot first, only when applying to an existing project.
  func needsImport(_ folders: [String], prior: ManagedProject?) throws -> Bool {
    guard let project = prior, project.enabled, project.initialized else { return true }
    let previous = try reader.locked {
      guard try reader.load().projects.contains(where: { $0.id == project.id && $0.generation == project.generation })
      else { throw MPError.conflict("Project authorization changed. Review a fresh preview.") }
      try reader.validate(project, path: project.root)
      let file = URL(fileURLWithPath: project.store + "/memopier.sqlite")
      let db = try Database(file, readOnly: true, managementInspection: true)
      let rows = try db.run("""
        SELECT json_extract(json,'$.provenance.claude_memory_file') AS file,
               json_extract(json,'$.provenance.claude_memory_sha256') AS sha
        FROM records WHERE workspace_id=? AND status IN ('active','candidate')
        """, [project.id])
      return Set(rows.compactMap { row -> String? in
        guard let path = row["file"], let sha = row["sha"] else { return nil }
        return sha + path
      })
    }
    for folder in folders {
      for file in IO.files(URL(fileURLWithPath: folder), suffix: ".md") where file.lastPathComponent.lowercased() != "memory.md" {
        guard let bytes = try? IO.read(file, limit: 65_536), !previous.contains(IO.hash(bytes) + file.path) else { continue }
        let text = String(decoding: bytes, as: UTF8.self)
        if !TextSafety.secret(text), TextSafety.hidden(text).isEmpty { return true }
      }
    }
    return false
  }

  /// Global setup cannot repair a higher-priority local or repository override.
  /// Classify only the worktree being initialized, including before registration.
  func projectConflict(_ agent: AgentHost, project: ManagedProject) -> (file: String, issue: String)? {
    let root = project.root
    switch agent {
    case .claudeCode:
      let file = AgentConfiguration.settingsFile(agent, locations: locations).path
      let (state, source) = AgentConfiguration.claude(locations, project: project)
      if state == "disabled" {
        let key = AgentConfiguration.claude(locations, project: nil).0 == "disabled"
          ? "disabledMcpServers" : "projects[\(root)].disabledMcpServers"
        return (file, "MemoPier is disabled in \(key).")
      }
      guard ["conflict", "unusable"].contains(state) else { return nil }
      let shared = root + "/.mcp.json"
      if source == shared || source == "project scope " + shared {
        return (shared, "Review the project override for mcpServers.memopier.")
      }
      if source == "local scope " + root ||
          (source == file && AgentConfiguration.claude(locations, project: nil).0 != "conflict") {
        return (file, "Review the local override at projects[\(root)].mcpServers.memopier.")
      }
    case .codex:
      let (state, source, _) = AgentConfiguration.codex(locations, project: project)
      if ["conflict", "unusable"].contains(state), let source, source == root + "/.codex/config.toml" {
        return (source, "Review the project override for [mcp_servers.memopier].")
      }
    case .antigravity: break
    }
    return nil
  }

  func connection(_ agent: AgentHost, project: ManagedProject, bridge: Bool,
                  report: inout InitReport) throws -> MemoryConnectionPlan? {
    if let conflict = projectConflict(agent, project: project) {
      report.agents.append(.init(agent: agent, state: "configuration_conflict", files: [conflict.file],
        problem: "Skipped \(conflict.file). \(conflict.issue) Rerun memopier init after review."))
      return nil
    }
    let file = AgentConfiguration.settingsFile(agent, locations: locations)
    let disabledHook = AgentConfiguration.hookInspection(agent, locations: locations).state == "disabled"
    do {
      let plan = try reader.previewConnection(agent: agent, binary: options.binary,
        digestHook: agent != .claudeCode, appBridge: bridge)
      if disabledHook {
        throw MemoryAPIError("configuration_conflict", "Enable the startup hook in the agent's settings.")
      }
      let files = plan.changes.filter(\.hasChanges).map(\.path)
      var row = InitReport.Agent(agent: agent, state: plan.hasChanges ? "would_connect" : "settings_saved",
        files: files, preview: plan.hasChanges ? plan.preview : nil)
      if !plan.hasChanges { row.record(try reader.lastConnectionReceipt(agent)) }
      report.agents.append(row)
      return plan
    } catch let error as MemoryAPIError where error.code == "configuration_conflict" {
      // Isolate the failing stage without parsing host settings a second way.
      var source = file
      if let hook = AgentConfiguration.hookFile(agent, locations: locations),
         (try? reader.previewConnection(agent: agent, binary: options.binary)) != nil {
        source = hook
        if bridge, !disabledHook, (try? reader.previewConnection(agent: agent, binary: options.binary, digestHook: true)) != nil {
          source = AgentConfiguration.appBridgeFile(locations)
        }
      }
      report.agents.append(.init(agent: agent, state: "configuration_conflict", files: [source.path],
        problem: "Skipped \(source.path). \(TextSafety.redact(error.message)) Review it and rerun memopier init."))
      return nil
    }
  }
}

private struct InitRunner {
  struct Declined: Error {}
  let planner: InitPlanner
  let interactive: Bool
  let input: () -> String?
  let output: (String) -> Void
  var options: InitOptions { planner.options }
  var reader: ProjectManager { planner.reader }

  private func ask(_ question: String, defaultYes: Bool = true, diff: String? = nil) throws -> Bool {
    guard interactive else { return defaultYes }
    while true {
      let choices = diff == nil ? (defaultYes ? "[Y/n]" : "[y/N]") : "[Y/n/diff]"
      output(TextSafety.clean(question) + " " + choices)
      guard let line = input() else { throw Declined() }
      switch line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
      case "": return defaultYes
      case "y", "yes", "a", "apply": return true
      case "n", "no": return false
      case "q", "quit": throw Declined()
      case "d", "diff": if let diff { output(TextSafety.clean(diff)) }
      default: continue
      }
    }
  }

  func run(_ report: inout InitReport) throws {
    let locations = reader.locations
    let preview = !interactive && (!options.yes || options.dryRun)
    if interactive { output(MemoPierLocalization.format("Welcome to MemoPier (v%@)", BuildInfo.version)) }
    let (root, top) = try planner.projectRoot { top, folder in
      try ask("Use Git root \(top)? Choose no to register only \(folder).")
    }
    let binding = try ProjectManager.binding(root)
    let (prior, preference) = try reader.locked {
      (try reader.project(at: root), try reader.load().workNotesPolicy?.enabled)
    }
    let store = prior?.store ?? ProjectManager.storage(root).path
    if var check = prior, check.storeIdentity != "pending" {
      check.enabled = true
      try reader.validate(check, path: root, creating: !check.initialized)
    } else if prior == nil {
      guard Wire.canonical(store) == store, !FileManager.default.fileExists(atPath: store) else {
        throw MPError.invalid("Existing or redirected memory store. Review ownership before registering \(root).")
      }
      try ProjectManager.checkTracked(root, requireGit: top != nil)
    }
    let enable = prior?.enabled != true || prior?.initialized != true
    report.root = root
    report.project = prior?.id
    report.projectAction = prior == nil ? "register" : enable ? "enable" : "unchanged"
    report.store = store
    report.branch = top == nil ? nil : Run.git(root, ["symbolic-ref", "--short", "HEAD"])
    let detector = AgentDetector(locations: locations)
    var selected = options.agents ?? detector.detected()
    if options.appBridge && !selected.contains(.antigravity) { selected.append(.antigravity) }
    if interactive {
      output(TextSafety.clean("Project \(root)" + (report.branch.map { " (Git branch \($0))" } ?? "")))
      output(selected.isEmpty ? "No coding agents detected." : "Coding agents")
      for agent in selected {
        let present = (try? reader.hasAgentConnection(agent)) == true
        var details = [present ? "settings present" : "not connected"]
        if agent == .antigravity {
          if detector.antigravityCLI { details.append("CLI detected") }
          if detector.antigravityApp { details.append("App detected") }
        }
        output("  \(agent.displayName) (\(details.joined(separator: ", ")))")
      }
      if enable, try !ask("Enable shared Project Memory in \(store)?") { throw Declined() }
    }

    var bridge = options.appBridge
    if !bridge, enable, detector.antigravityApp, selected.contains(.antigravity),
       !AgentConfiguration.appBridgeInstalled(locations) {
      bridge = try ask("Install the global Antigravity skill for workspace commands when MCP is unavailable?",
                       defaultYes: false)
    }
    // A scope for read-only settings inspection, never saved to the registry.
    let scope = ManagedProject(id: prior?.id ?? MemoryConnection.automatic, root: root,
      enabled: false, initialized: false, bindings: [binding], storeIdentity: "pending", generation: 0)
    let plans = try selected.compactMap { agent in
      try planner.connection(agent, project: scope, bridge: bridge && agent == .antigravity, report: &report)
    }
    let changes = plans.filter(\.hasChanges)
    if interactive && !changes.isEmpty {
      for agent in report.agents {
        if let problem = agent.problem { output(TextSafety.clean(problem)) }
        else { for file in agent.files { output(TextSafety.clean("  \(agent.agent.displayName) — \(file)")) } }
      }
      guard try ask("Connect these agents across enabled projects?", diff: changes.map(\.preview).joined(separator: "\n"))
      else { throw Declined() }
    }
    let notes: Bool
    if let choice = options.worknotes ?? preference { notes = choice }
    else { notes = try ask("Enable Mac-wide Work Notes for cross-agent session handoffs?") }
    report.worknotes = notes
    report.worknotesChanged = preference != notes
    let folders = try importFolders(root: prior?.root ?? root, binding: binding, scoped: top != nil && root != top,
                                    firstSetup: prior?.initialized != true, report: &report)
    let writerSettings = try? reader.writerSettings()
    let mode = writerSettings?.mode
    report.writerMode = mode
    var capture = options.writer && mode != "daemon" && !plans.isEmpty
    if options.writer && !notes { throw MPError.invalid("Work Notes are off. Use --worknotes with --writer.") }
    if options.writer && selected.isEmpty && mode == nil {
      throw MPError.invalid("No coding agents detected. Choose the hosts for --writer with --agents.")
    }
    if !capture, notes, mode == nil, !plans.isEmpty, enable || !changes.isEmpty || preference != notes {
      capture = try ask("Let turn-end hooks read local session records and save automatic Work Notes?", defaultYes: false)
    }
    // Writer hooks may share a JSON file with the digest hook. Show their additive
    // changes now, then review a fresh plan against the applied digest hook below.
    var writerAgents = plans.map(\.agent)
    if capture {
      let existing = writerSettings?.agents ?? []
      writerAgents = AgentHost.allCases.filter { writerAgents.contains($0) || existing.contains($0) }
      do {
        let plan = try reader.previewWriter(mode: "hooks", agents: writerAgents, binary: options.binary)
        capture = plan.hasChanges
        if capture { report.writerPreview = plan.preview }
      } catch {
        let issue = MemoryAPIError.wrapping(error)
        let missingInteractiveWriter = interactive && !options.writer && issue.code == "invalid_request"
        guard issue.code == "configuration_conflict" || issue.code == "conflict" || missingInteractiveWriter else { throw error }
        report.writerProblem = "Skipped capture hooks. " + TextSafety.redact(issue.message)
        capture = false
      }
    }
    if preview {
      report.nextSteps.append(MemoPierLocalization.string("Run memopier init interactively or add --yes to apply the reviewed changes."))
      return
    }

    let manager = ProjectManager(locations: locations)
    let configure = enable || preference != notes || !changes.isEmpty
    var changed = configure
    if configure {
      try manager.locked {
        // Never apply an answer about a different directory, authorization or
        // Mac-wide preference. Connection plans carry their own byte/mode CAS.
        let current = try manager.project(at: root)
        let now = try ProjectManager.binding(root)
        guard current?.id == prior?.id, current?.generation == prior?.generation,
              now.identity == binding.identity, now.gitIdentity == binding.gitIdentity,
              now.gitRelativePath == binding.gitRelativePath,
              try manager.load().workNotesPolicy?.enabled == preference else {
          throw MPError.conflict("Project or Work Notes choice changed. Review a fresh preview.")
        }
        for plan in plans {
          if let conflict = planner.projectConflict(plan.agent, project: scope) {
            throw MPError.conflict("Project settings changed in \(conflict.file). Review a fresh preview.")
          }
        }
        if interactive {
          for plan in changes {
            let fresh = try manager.previewConnection(agent: plan.agent, binary: options.binary,
              digestHook: plan.digestHook, appBridge: plan.appBridge)
            guard fresh.reviewToken == plan.reviewToken else {
              throw MPError.conflict("Agent settings changed. Review a fresh preview.")
            }
          }
        }
        if enable {
          let registered = try prior.flatMap { $0.storeIdentity == "pending" ? nil : $0 } ?? manager.register(root: root)
          report.project = try manager.setEnabled(registered.id, enabled: true).id
        }
        if preference != notes { try manager.setGlobalWorkNotes(notes) }
        for plan in changes {
          guard let index = report.agents.firstIndex(where: { $0.agent == plan.agent }) else { continue }
          report.agents[index].record(try manager.applyConnection(plan))
          report.agents[index].state = "settings_saved"
          report.agents[index].preview = nil
        }
      }
    }
    if !folders.isEmpty, let project = report.project, try planner.needsImport(folders, prior: prior) {
      let imported = try manager.importClaudeMemory(project, folders: folders, mode: .recallOnly)
      let counts = imported["counts"]
      report.claudeImported = Int((counts?["created"]?.number ?? 0) + (counts?["updated"]?.number ?? 0))
      changed = changed || report.claudeImported > 0
    }
    if capture {
      let plan = try reader.locked {
        guard try reader.writerSettings() == writerSettings else {
          throw MPError.conflict("Automatic capture settings changed. Review a fresh preview.")
        }
        return try reader.previewWriter(mode: "hooks", agents: writerAgents, binary: options.binary)
      }
      if interactive { output(TextSafety.clean(plan.preview)) }
      if (try? ask("Apply these capture hooks?")) == true {
        report.writerReceipt = try manager.applyWriter(plan)
        report.writerMode = "hooks"
        changed = changed || report.writerReceipt != nil
      } else {
        report.nextSteps.append("Capture hooks were left unchanged. Run memopier writer enable when ready.")
      }
    }
    report.writerPreview = nil
    let conflict = report.agents.contains { $0.problem != nil } || report.writerProblem != nil
    report.exitCode = conflict ? 2 : 0
    report.status = conflict ? "partial" : changed ? "initialized" : "already_initialized"
    report.summary = conflict ? MemoPierLocalization.string("Project Memory enabled. Some settings need review.")
      : changed ? MemoPierLocalization.string("Project Memory enabled.") : MemoPierLocalization.string("Already initialized.")
    if let receipt = report.writerReceipt {
      report.nextSteps.append("To undo setup, run memopier writer undo --undo \(receipt) before undoing agent connections.")
    }
    if changed {
      if selected.isEmpty {
        report.nextSteps.append("No coding agents detected. Use memopier init --agents with the hosts you want to connect.")
      }
      if plans.contains(where: { $0.agent == .codex }) {
        let hooks = report.writerReceipt == nil ? "startup hook" : "startup and Stop hooks"
        report.nextSteps.append("Review and approve MemoPier's \(hooks) in Codex /hooks.")
      }
      if !plans.isEmpty { report.nextSteps.append(MemoPierLocalization.string("Start a new agent session in this folder.")) }
      if notes && mode == nil && report.writerReceipt == nil {
        report.nextSteps.append(MemoPierLocalization.string("For automatic handoffs, run memopier writer enable or open Herdway."))
      }
      report.nextSteps.append(MemoPierLocalization.string("Check connections with memopier doctor."))
    }
  }

  private func importFolders(root: String, binding: ProjectBinding, scoped: Bool, firstSetup: Bool,
                             report: inout InitReport) throws -> [String] {
    guard options.importClaude ?? firstSetup else { return [] }
    let folders = planner.claudeFolders(root: root)
    let count = folders.reduce(0) { $0 + $1.entries }
    guard count > 0 else { return [] }
    if options.importClaude == nil {
      // Claude encodes separators and punctuation identically. Never assume
      // which unrelated project owns a shared key. Linked worktrees do share it.
      let keys = Set(folders.map { URL(fileURLWithPath: $0.path).deletingLastPathComponent().lastPathComponent })
      let collision = try reader.registeredProjects().contains { project in
        project.bindings.contains { other in
          guard other.path != root,
                binding.gitIdentity == nil || other.gitIdentity != binding.gitIdentity else { return false }
          if keys.contains(Discovery.encoded(other.path)) { return true }
          guard let relative = other.gitRelativePath, other.path.hasSuffix(relative) else { return false }
          return keys.contains(Discovery.encoded(String(other.path.dropLast(relative.count))))
        }
      }
      if collision {
        report.nextSteps.append("Skipped Claude import because multiple projects match this memory folder. Review the notes before using --import-claude.")
        return []
      }
      // Claude's native folder may cover every package in the repository.
      let scope = scoped ? "repository-wide " : ""
      guard try ask("Import \(count) \(scope)Claude notes for recall only?", defaultYes: !scoped && folders.count == 1)
      else { return [] }
    }
    report.claudeNotes = count
    return folders.map(\.path)
  }
}
