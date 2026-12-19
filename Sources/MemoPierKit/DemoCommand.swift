import Darwin
import Foundation
import MemoPierWire

/// Real stdio requests with synthetic agents. Only the demo's own fixture is ever a note source.
enum DemoCommand {
  static func run(_ raw: [String]) throws {
    let extracted = try Command.extractLanguage(Array(raw.dropFirst()))
    if let lang = extracted.language {
      try MemoPierLocalization.withLanguage(lang) { try runLocalized(extracted.remaining) }
    } else {
      try runLocalized(extracted.remaining)
    }
  }

  private static func runLocalized(_ rest: [String]) throws {
    let options = Set(rest)
    if options.contains("--help") || options.contains("-h") {
      print("memopier demo [--fast] [--json] [--keep-temp] [--lang CODE]")
      return
    }
    try Resources.requireSecretRules()
    guard options.isSubset(of: ["--fast", "--json", "--keep-temp"]) else {
      throw MPError.invalid("Use memopier demo [--fast] [--json] [--keep-temp] [--lang CODE]")
    }
    guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
      throw MPError.invalid("Cannot locate memopier")
    }
    let json = options.contains("--json"), keep = options.contains("--keep-temp")
    let cache: URL
    if let custom = ProcessInfo.processInfo.environment["MEMOPIER_DEMO_CACHE"], custom.hasPrefix("/") {
      cache = URL(fileURLWithPath: custom, isDirectory: true)
    } else {
      cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/MemoPierDemo")
    }
    let base = cache.appendingPathComponent(UUID().uuidString)
    let interrupted = DispatchSemaphore(value: 0)
    let sources = [SIGINT, SIGTERM].map { number in
      let previous = signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler { interrupted.signal() }
      source.resume()
      return (number, previous, source)
    }
    defer {
      if !keep { try? FileManager.default.removeItem(at: base) }
      _ = rmdir(cache.path) // Never remove a sibling demo or unrelated cache contents.
      for (number, previous, source) in sources {
        source.cancel()
        signal(number, previous)
      }
    }
    try IO.mkdir(cache)
    guard mkdir(base.path, 0o700) == 0 else { throw MPError.invalid("Cannot create private demo folder") }
    let home = base.appendingPathComponent("home")
    let project = base.appendingPathComponent("Ledger")
    let other = base.appendingPathComponent("Unrelated")
    for folder in [home, project, other] { try IO.mkdir(folder) }
    let environment = [
      "HOME": home.path, "MEMOPIER_HOME": home.path, "MEMOPIER_DATA": home.path + "/data",
      "TMPDIR": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
      "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
    ]
    func checkSignal() throws {
      if interrupted.wait(timeout: .now()) == .success { throw MemoryCommandExit(code: 130) }
    }
    func child(_ args: [String], input: Data? = nil, folder: URL? = nil) throws -> String {
      try checkSignal()
      let result = try Run.command(executable.path, args, timeout: 8, input: input,
                                   outputLimit: 1 << 20, environment: environment, directory: folder ?? project)
      try checkSignal()
      guard result.status == 0 else { throw MPError.invalid("Demo failed during " + args.prefix(2).joined(separator: " ")) }
      return result.output
    }
    @discardableResult func owner(_ args: String...) throws -> MemoryJSON {
      let response = try JSONDecoder().decode(MemoryJSON.self, from: Data(child(args).utf8))
      guard response["ok"] == .bool(true), let value = response["result"] else {
        throw MPError.invalid("Demo setup failed")
      }
      return value
    }
    func mcp(_ agent: AgentHost, _ tool: String?, _ arguments: [String: Any] = [:],
             expectSecret: Bool = false) throws -> String {
      let client = agent == .antigravity ? "antigravity-client" : agent.rawValue
      var frames: [[String: Any]] = [
        ["id": 1, "method": "initialize", "params": ["protocolVersion": "2025-11-25",
          "capabilities": [:], "clientInfo": ["name": client, "version": "offline-demo"]]],
        ["method": "notifications/initialized"], ["id": 2, "method": "tools/list", "params": [:]],
      ]
      if let tool {
        frames.append(["id": 3, "method": "tools/call", "params": ["name": tool, "arguments": arguments]])
      }
      var input = Data()
      for var frame in frames {
        frame["jsonrpc"] = "2.0"
        input.append(try JSONSerialization.data(withJSONObject: frame))
        input.append(10)
      }
      let text = try child(["memory", "mcp", "--project", "auto", "--profile", "agent", "--actor", agent.rawValue],
                           input: input, folder: tool == nil ? other : project)
      var replies: [Double: MemoryJSON] = [:]
      for line in text.split(separator: "\n") {
        let frame = try JSONDecoder().decode(MemoryJSON.self, from: Data(line.utf8))
        guard let id = frame["id"]?.number, let result = frame["result"] else {
          throw MPError.invalid("Unexpected MCP response from \(client)")
        }
        replies[id] = result
      }
      guard replies[1]?["serverInfo"] != nil, let tools = replies[2]?["tools"]?.array else {
        throw MPError.invalid("Could not initialize MCP")
      }
      guard let tool else {
        guard tools.isEmpty else { throw MPError.invalid("Unexpected tools outside Ledger") }
        return "[]"
      }
      guard tools.contains(where: { $0["name"]?.string == tool }),
        let response = replies[3], let result = response["content"]?.array?.first?["text"]?.string,
        (response["isError"]?.bool == true) == expectSecret,
        !expectSecret || result.contains("unsafe_content") else {
        throw MPError.invalid("Unexpected \(tool) result from \(client)")
      }
      return result
    }

    var steps: [[String: Any]] = []
    func step(_ title: String, _ message: String, _ checks: [String]) throws {
      try checkSignal()
      steps.append(["act": steps.count + 1, "title": title, "detail": message, "assertions": checks, "ok": true])
      if !json {
        print("\n\(steps.count)   \(title)\n    \(message)")
        if isatty(STDOUT_FILENO) != 0 && !options.contains("--fast") { usleep(300_000) }
      }
    }
    if !json { print(MemoPierLocalization.string("MemoPier  /  Ledger release check\nReal local MCP server, simulated agents, temporary data.")) }
    // A home directory can itself be a dotfiles repository. Never write its Git metadata.
    var walk = RepositoryWalk()
    guard walk.repository(project.path) == nil else {
      throw MPError.refused("Demo cache is inside a Git repository. No project was registered.")
    }
    let rule = "Run make test-db before release because make test skips migration checks."
    let guide = project.appendingPathComponent("BUILD.md")
    try IO.atomic(Data((rule + "\n").utf8), to: guide)
    guard let id = try owner("project", "register", "--path", project.path)["id"]?.string else {
      throw MPError.invalid("Could not register Ledger")
    }
    try owner("project", "enable", "--project", id)
    let saved = try mcp(.claudeCode, "remember", ["kind": "procedure", "summary": rule, "evidence": "BUILD.md:1 " + rule])
    guard let range = saved.range(of: #"mem_[A-Za-z0-9-]+@[0-9]+\b"#, options: .regularExpression) else {
      throw MPError.invalid("Expected the first memory revision")
    }
    let ref = String(saved[range])
    try step(MemoPierLocalization.string("Claude Code saves a project rule"), "\(ref)  \(rule)", ["remember", "saved_reference"])

    let found = try mcp(.antigravity, "recall", ["query": "migration checks"])
    let evidence = try mcp(.antigravity, "expand", ["refs": [ref]])
    guard found.contains(ref), found.contains(rule), found.contains("claude-code"), evidence.contains("BUILD.md:1") else {
      throw MPError.invalid("Expected the saved rule and its source")
    }
    try step(MemoPierLocalization.string("Antigravity CLI checks Claude Code’s evidence"), "BUILD.md:1  " + rule, ["recall", "author", "expand"])

    _ = try mcp(.codex, "remember", ["kind": "fact", "summary": "Demo API key sk-demo" + String(repeating: "x", count: 24),
                                    "evidence": "Synthetic input"], expectSecret: true)
    let updated = "Run make test-db and make rollback before release for migration checks."
    try IO.atomic(Data((updated + "\n").utf8), to: guide)
    let revision = try mcp(.codex, "remember", ["kind": "procedure", "summary": updated,
      "evidence": "BUILD.md:1 " + updated, "replaces": ref])
    // Publishing a draft may itself advance the CAS version. Use the engine's actual references.
    guard let updatedRange = revision.range(of: #"mem_[A-Za-z0-9-]+@[0-9]+\b"#, options: .regularExpression) else {
      throw MPError.invalid("Missing revision reference")
    }
    let next = String(revision[updatedRange])
    let latest = try mcp(.claudeCode, "recall", ["query": "migration checks"])
    guard next != ref, ref.split(separator: "@").first == next.split(separator: "@").first, latest.contains(next), latest.contains(updated), !latest.contains(ref) else {
      throw MPError.invalid("Expected a single current revision")
    }
    try step(MemoPierLocalization.string("MemoPier rejects a fake key. Codex revises the rule."), "\(next)  \(updated)",
             ["unsafe_content", "replaces", "no_stale_duplicate"])

    try owner("worknotes", "--on")
    let now = Date().timeIntervalSince1970
    let quote = "Migration checks passed. The rollback test is still pending."
    let note: [String: Any] = [
      "session": ["agent": "antigravity", "id": "demo", "surface": "terminal"],
      "started": now - 600, "last_record": now - 60, "observed": now,
      "folder": project.path, "filed_as": "started_here", "state": "ended", "ending": ["kind": "finished"],
      "first_prompt": ["text": "Check the database release."], "last_reply": ["text": quote],
      "files": [["path": "BUILD.md"]], "files_total": 1,
    ]
    let file = base.appendingPathComponent("note.json")
    try IO.atomic(JSONSerialization.data(withJSONObject: note), to: file)
    try owner("worknote", "put", "--root", project.path, "--file", file.path, "--writer", "Offline demo")
    let report = try mcp(.codex, "pickup", ["agent": "antigravity"])
    guard report.contains(quote), report.contains(AgentSurface.workNoteTrustHeader), report.contains("BUILD.md") else {
      throw MPError.invalid("Expected a quoted report with changed files and a trust warning")
    }
    try step(MemoPierLocalization.string("Codex picks up a sample Antigravity note"),
             MemoPierLocalization.format("“%@”\n    Verify BUILD.md. No agent transcripts were read.", quote),
             ["pickup", "changed_files", "untrusted_quote"])
    try owner("worknotes", "--off")
    _ = try mcp(.antigravity, nil)
    try step(MemoPierLocalization.string("An unrelated folder exposes zero tools"),
             MemoPierLocalization.string("Project Memory is off there, and Work Notes are off."),
             ["empty_tools"])
    if !keep { try FileManager.default.removeItem(at: base) }
    if json {
      try Command.printJSON(["ok": true, "steps": steps, "removed": !keep,
                             "directory": keep ? base.path as Any : NSNull()])
    } else {
      let cleanup = keep
        ? MemoPierLocalization.format("Demo data kept at %@.", base.path)
        : MemoPierLocalization.string("Demo data removed.")
      print(MemoPierLocalization.format("\nDone. %@ Your agent settings were left untouched.\nNext, run cd <your-repo> && memopier init", cleanup))
    }
  }
}
