import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class InitCommandTests: FixtureTest {
  // WorkNoteRoot deliberately refuses the operating system's temporary tree.
  override var fixtureDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
  }
  private var repo: URL!
  private var binary: String!
  private var manager: ProjectManager { ProjectManager(locations: locations) }

  override func setUpWithError() throws {
    try super.setUpWithError()
    repo = try repository("project with spaces")
    binary = try executable()
  }

  private func command(_ flags: [String], at path: String? = nil, tty: Bool = false,
                       input: @escaping () -> String? = { nil }) throws -> (Int32, String) {
    var code: Int32 = 0, lines: [String] = []
    do {
      try InitCommand.run(["init", path ?? repo.path, "--binary", binary] + flags,
                          locations: locations, tty: tty, input: input, output: { lines.append($0) })
    } catch let exit as MemoryCommandExit { code = exit.code }
    return (code, lines.joined(separator: "\n"))
  }

  private func json(_ flags: [String], at path: String? = nil, exit: Int32 = 0,
                    file: StaticString = #filePath, line: UInt = #line) throws -> MemoryJSON {
    let (code, output) = try command(flags, at: path)
    XCTAssertEqual(code, exit, output, file: file, line: line)
    let report = try JSONDecoder().decode(MemoryJSON.self, from: Data(output.utf8))
    XCTAssertEqual(report["exit_code"], .number(Double(exit)), file: file, line: line)
    return report
  }

  private func topics() throws {
    try write(memory(repo).appendingPathComponent("MEMORY.md"), "- [Cache](cache.md)\n")
    try write(memory(repo).appendingPathComponent("cache.md"),
              "---\ndescription: Build cache uses indigo artifacts\n---\nUse indigo file storage.")
    try write(memory(repo).appendingPathComponent("key.md"), "API_KEY=sk-live-abcdefghijklmnopqrstuvwxyz0123456789")
  }

  /// Includes content identity, inode, mtime and ctime. Directories also catch
  /// transient WALs and journals that are removed before the next check.
  private func snapshot() throws -> [String: String] {
    var files = [String: String]()
    let fm = FileManager.default
    for name in try fm.subpathsOfDirectory(atPath: root.path) {
      let path = root.appendingPathComponent(name).path
      files[name] = Wire.fileIdentity(path, trackRegularFileChanges: true)
    }
    return files
  }

  func testCLIUsesCurrentDirectoryAndIsolatedAgentEnvironment() throws {
    let bin = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let helper = bin.appendingPathComponent("memopier")
    let claude = locations.user("test-claude")
    let codex = locations.user("test-codex")
    try IO.mkdir(claude)
    try IO.mkdir(codex)
    let environment = [
      "HOME": locations.home.path, "MEMOPIER_HOME": locations.home.path, "MEMOPIER_DATA": locations.data.path,
      "CLAUDE_CONFIG_DIR": claude.path, "CODEX_HOME": codex.path, "PATH": "/usr/bin:/bin",
    ]
    func run(_ flags: [String]) throws -> Run.Result {
      try Run.command(helper.path, ["init"] + flags, timeout: 15, outputLimit: 64 << 10,
                      environment: environment, directory: repo)
    }
    XCTAssertEqual(try run([]).status, 2)
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.directory.path))
    let applied = try run(["--yes"])
    XCTAssertEqual(applied.status, 0, applied.output)
    let result = try JSONDecoder().decode(MemoryJSON.self, from: Data(applied.output.utf8))
    XCTAssertEqual(result["root"]?.string, repo.path)
    XCTAssertEqual(result["agents"]?.array?.count, 2)
    XCTAssertTrue(try IO.text(claude.appendingPathComponent(".claude.json")).contains(helper.path))
    XCTAssertTrue(try IO.text(codex.appendingPathComponent("config.toml")).contains(helper.path))
    let before = try snapshot()
    XCTAssertTrue(try run(["--yes"]).output.contains("Already initialized"))
    XCTAssertEqual(try snapshot(), before)
  }

  func testReadOnlyPreviewNonTTYAndCancelledInteractiveSetup() throws {
    locations = Locations(home: root.appendingPathComponent("never-created"))
    let before = try snapshot()
    let flags = ["--agents", "claude-code,codex,antigravity"]
    let preview = try json(flags + ["--dry-run"], exit: 2)
    XCTAssertEqual(preview["status"], .string("preview"))
    XCTAssertEqual(preview["agents"]?.array?.flatMap { $0["files"]?.array ?? [] }.count, 5)
    XCTAssertTrue(preview["agents"]?.array?.allSatisfy { $0["preview"]?.string?.contains("memopier") == true } == true)
    XCTAssertEqual(try json(flags + ["--dry-run", "--yes"], exit: 2), preview)
    XCTAssertEqual(try json(flags + ["--json"], exit: 2), preview)
    let (code, text) = try command(flags)
    XCTAssertEqual(code, 2)
    XCTAssertTrue(text.contains("Preview only") && text.contains("[mcp_servers.memopier]"), text)
    var answers = ["y", "diff", "n"].makeIterator()
    let (declined, review) = try command(flags, tty: true) { answers.next() }
    XCTAssertEqual(declined, 2)
    XCTAssertTrue(review.contains("Cancelled") && review.contains("[mcp_servers.memopier]"), review)
    XCTAssertEqual(try command(flags, tty: true).0, 2)
    XCTAssertEqual(try snapshot(), before)
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.directory.path))
  }

  func testThreeAgentsAutoImportNoWritesOnRepeatAndExactUndo() throws {
    try topics()
    try IO.mkdir(locations.user(".gemini/antigravity-cli"))
    try IO.mkdir(locations.user(".gemini/antigravity"))
    let originals = [
      ".claude.json": "{\n  \"theme\": \"system\"\n}\n",
      ".codex/config.toml": "# owner preference\r\nmodel = \"fixture\"\r\n",
      ".codex/hooks.json": "{ \"hooks\": {} }\n",
      ".gemini/config/mcp_config.json": "{\"mcpServers\":{}}\n",
      ".gemini/config/hooks.json": "\t{}\n",
    ]
    for (path, contents) in originals { try write(locations.user(path), contents) }
    let result = try json(["--yes"])
    XCTAssertEqual(result["status"], .string("initialized"))
    XCTAssertEqual(result["claude_imported"], .number(1))
    XCTAssertFalse(String(decoding: try Wire.encode(result), as: UTF8.self).contains("sk-live-"))
    let project = try XCTUnwrap(try manager.project(at: repo.path))
    XCTAssertTrue(project.enabled && project.initialized)
    XCTAssertTrue(try manager.workNotesEnabled())
    XCTAssertNil(manager.standaloneWriterMode())
    XCTAssertFalse(FileManager.default.fileExists(atPath: AgentConfiguration.appBridgeFile(locations).path))
    XCTAssertEqual(try manager.globalAgentStatuses(binary: binary).map(\.state), Array(repeating: "settings_saved", count: 3))
    let receipts = try XCTUnwrap(result["agents"]?.array?.compactMap { $0["receipt"]?.string })
    XCTAssertEqual(receipts.count, 3)
    XCTAssertEqual(result["agents"]?.array?.compactMap { $0["undo"]?.string },
                   receipts.map { "memopier project undo-connection --undo " + $0 })
    XCTAssertEqual(IO.files(manager.connectionJournal.file("journal"), suffix: ".json").count, 3)
    let before = try snapshot()
    let again = try json(["--yes"])
    XCTAssertEqual(again["status"], .string("already_initialized"))
    XCTAssertEqual(again["agents"]?.array?.compactMap { $0["receipt"]?.string }, receipts)
    XCTAssertEqual(try snapshot(), before)
    let connection = MemoryConnection(locations: locations, path: repo.path, actor: "codex",
                                      project: project.id, profile: .agent)
    XCTAssertFalse(connection.digest()?.contains("indigo") ?? false)
    let reply = connection.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("indigo")]))
    XCTAssertTrue(reply.result?["text"]?.string?.contains("indigo") == true)
    for receipt in receipts { try manager.undoConnection(receipt) }
    for (path, expected) in originals { XCTAssertEqual(try IO.text(locations.user(path)), expected) }
  }

  func testForeignClaudeEntryIsIsolatedFromOtherAgents() throws {
    let owner = "{\"mcpServers\":{\"memopier\":{\"command\":\"mine\"}}}\n"
    let file = locations.user(".claude.json")
    try write(file, owner)
    try IO.mkdir(locations.user(".codex"))
    try IO.mkdir(locations.user(".gemini/antigravity-ide"))
    let result = try json(["--yes"], exit: 2)
    XCTAssertEqual(result["status"], .string("partial"))
    let agents = try XCTUnwrap(result["agents"]?.array)
    XCTAssertEqual(agents.map { $0["state"]?.string }, ["configuration_conflict", "settings_saved", "settings_saved"])
    XCTAssertTrue(agents[0]["problem"]?.string?.contains(file.path) == true)
    XCTAssertEqual(try IO.text(file), owner)
    XCTAssertTrue(try manager.hasAgentConnection(.codex))
    XCTAssertTrue(try manager.hasAgentConnection(.antigravity))
    XCTAssertEqual(IO.files(manager.connectionJournal.file("journal"), suffix: ".json").count, 2)
  }

  func testForeignHookReportsTheRightFileAndSkipsAllHostEdits() throws {
    let hook = locations.user(".gemini/config/hooks.json")
    let owner = #"{ "memopier-brief": { "SessionStart": [] } }"#
    try write(hook, owner)
    let result = try json(["--yes", "--agents", "antigravity", "--app-bridge", "--writer"], exit: 2)
    XCTAssertEqual(result["agents"]?.array?.first?["files"], .array([.string(hook.path)]))
    XCTAssertEqual(try IO.text(hook), owner)
    XCTAssertFalse(try manager.hasAgentConnection(.antigravity))
    XCTAssertNil(manager.standaloneWriterMode())
    XCTAssertFalse(FileManager.default.fileExists(atPath: AgentConfiguration.appBridgeFile(locations).path))
  }

  func testFirstSetupHonorsProjectDisabledClaudeAndLocalCodexOverride() throws {
    let claude = locations.user(".claude.json")
    let codex = repo.appendingPathComponent(".codex/config.toml")
    try IO.json(["projects": [repo.path: ["disabledMcpServers": ["memopier"]]]], to: claude)
    try write(codex, "[mcp_servers.memopier]\ncommand = \"other\"\nenabled = false\n")
    let original = try snapshot()
    let flags = ["--agents", "claude-code,codex,antigravity"]
    let preview = try json(flags + ["--dry-run"], exit: 2)
    let rows = try XCTUnwrap(preview["agents"]?.array)
    XCTAssertEqual(rows[0]["files"], .array([.string(claude.path)]))
    XCTAssertTrue(rows[0]["problem"]?.string?.contains("projects[\(repo.path)].disabledMcpServers") == true)
    XCTAssertEqual(rows[1]["files"], .array([.string(codex.path)]))
    XCTAssertEqual(try snapshot(), original)
    let applied = try json(flags + ["--yes"], exit: 2)
    XCTAssertEqual(applied["agents"]?.array?.map { $0["state"]?.string },
                   ["configuration_conflict", "configuration_conflict", "settings_saved"])
    XCTAssertFalse(try manager.hasAgentConnection(.claudeCode))
    XCTAssertFalse(try manager.hasAgentConnection(.codex))
    XCTAssertTrue(try manager.hasAgentConnection(.antigravity))
    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.user(".codex/hooks.json").path))
    let after = try snapshot()
    XCTAssertEqual(original["home/.claude.json"], after["home/.claude.json"])
    XCTAssertEqual(original["project with spaces/.codex/config.toml"], after["project with spaces/.codex/config.toml"])
  }

  func testClaudeOverridesRespectSelectedFolderAndLocalPrecedence() throws {
    let folder = repo.appendingPathComponent("package")
    let shared = folder.appendingPathComponent(".mcp.json")
    try write(shared, #"{"mcpServers":{"memopier":{"command":"mine"}}}"#)
    let flags = ["--scope", "folder", "--agents", "claude-code", "--yes"]
    let first = try json(flags, at: folder.path, exit: 2)
    XCTAssertEqual(first["agents"]?.array?.first?["files"], .array([.string(shared.path)]))
    let user = locations.user(".claude.json")
    try IO.json(["projects": [folder.path: ["mcpServers": ["memopier": ["command": "foreign"]]]]], to: user)
    let again = try json(flags, at: folder.path, exit: 2)
    XCTAssertEqual(again["agents"]?.array?.first?["files"], .array([.string(user.path)]))
    XCTAssertTrue(again["agents"]?.array?.first?["problem"]?.string?.contains("projects[\(folder.path)].mcpServers.memopier") == true)
    XCTAssertFalse(try manager.hasAgentConnection(.claudeCode))
    XCTAssertEqual(try json(["--scope", "repo", "--agents", "claude-code", "--dry-run"], exit: 2)["agents"]?
      .array?.first?["state"], .string("would_connect"))
  }

  func testClaudeKeyCollisionRequiresExplicitImportButLinkedWorktreesCanShare() throws {
    let first = try repository("api-v2")
    let second = try repository("api_v2")
    XCTAssertEqual(memory(first), memory(second))
    _ = try manager.register(root: first.path)
    try write(memory(first).appendingPathComponent("MEMORY.md"), "# Index\n")
    try write(memory(first).appendingPathComponent("api.md"), "Check the original service.")
    let preview = try json(["--dry-run"], at: second.path, exit: 2)
    XCTAssertEqual(preview["claude_notes"], .number(0))
    XCTAssertTrue(preview["next_steps"]?.array?.first?.string?.contains("multiple projects") == true)
    XCTAssertEqual(try json(["--yes"], at: second.path)["claude_imported"], .number(0))
    XCTAssertEqual(try json(["--yes", "--import-claude"], at: second.path)["claude_imported"], .number(1))

    let main = try repository("linked-main")
    let linked = root.appendingPathComponent("linked-worktree")
    XCTAssertNotNil(Run.git(main.path, ["worktree", "add", "--detach", linked.path]))
    let project = try manager.register(root: main.path)
    try write(memory(main).appendingPathComponent("MEMORY.md"), "# Index\n")
    try write(memory(main).appendingPathComponent("shared.md"), "Available in both worktrees.")
    let selected = try json(["--yes"], at: linked.path)
    XCTAssertEqual(selected["project"]?.string, project.id)
    XCTAssertEqual(selected["claude_imported"], .number(1))
  }

  func testScopedSubprojectAndInteractiveDefaults() throws {
    try topics()
    let sub = repo.appendingPathComponent("packages/editor")
    try IO.mkdir(sub)
    var replies = ["n", "y", "diff", "y", "n", "n"].makeIterator()
    let (exit, text) = try command(["--agents", "codex"], at: sub.path, tty: true) { replies.next() }
    XCTAssertEqual(exit, 0, text)
    XCTAssertTrue(text.contains("repository-wide") && text.contains("/hooks") && text.contains("undo-connection"))
    let project = try XCTUnwrap(try manager.project(at: sub.path))
    XCTAssertEqual(project.store, repo.path + "/.git/memopier/" + IO.hash("/packages/editor"))
    XCTAssertFalse(try manager.workNotesEnabled())
    XCTAssertNil(try manager.project(at: repo.path))
    let repeatResult = try json(["--yes", "--agents", "codex"], at: sub.path)
    XCTAssertEqual(repeatResult["root"], .string(sub.path))
    XCTAssertEqual(repeatResult["worknotes"], .bool(false))
    let repoPreview = try json(["--dry-run", "--scope", "repo"], at: sub.path, exit: 2)
    XCTAssertEqual(repoPreview["root"], .string(repo.path))
    XCTAssertEqual(repoPreview["claude_notes"], .number(2))

    let linked = root.appendingPathComponent("linked")
    XCTAssertNotNil(Run.git(repo.path, ["worktree", "add", "--detach", linked.path]))
    let package = linked.appendingPathComponent("packages/editor")
    try IO.mkdir(package)
    let shared = try json(["--yes", "--agents", "codex"], at: package.path)
    XCTAssertEqual(shared["project"]?.string, project.id)
    XCTAssertEqual(shared["store"]?.string, project.store)
    XCTAssertEqual(try manager.registeredProjects().count, 1)
  }

  func testPlainFolderInteractiveOptInsAndInstructionFiles() throws {
    let folder = root.appendingPathComponent("plain folder")
    let instructions = ["AGENTS.md", "CLAUDE.md", "GEMINI.md"].map(folder.appendingPathComponent)
    for file in instructions { try write(file, "owner instructions\n") }
    try IO.mkdir(locations.user(".gemini/antigravity"))
    var answers = ["y", "n", "y", "y", "n"].makeIterator()
    let (code, output) = try command([], at: folder.path, tty: true) { answers.next() }
    XCTAssertEqual(code, 0, output)
    XCTAssertTrue(output.contains("global Antigravity skill") && output.contains("turn-end hooks"), output)
    let project = try XCTUnwrap(try manager.project(at: folder.path))
    XCTAssertEqual(project.store, folder.path + "/.memopier")
    XCTAssertTrue(try manager.workNotesEnabled())
    XCTAssertNil(manager.standaloneWriterMode())
    XCTAssertFalse(AgentConfiguration.appBridgeInstalled(locations))
    for file in instructions { XCTAssertEqual(try IO.text(file), "owner instructions\n") }
  }

  func testDetectorUsesOnlyFixtureBinariesAndConfigOverrides() throws {
    let marker = root.appendingPathComponent("agent-executed")
    let bin = locations.user("opt/bin")
    let executable = bin.appendingPathComponent("agy")
    try IO.atomic(Data("#!/bin/sh\ntouch '\(marker.path)'\n".utf8), to: executable, mode: 0o755)
    locations = Locations(home: locations.home, agentEnvironment: [
      "CLAUDE_CONFIG_DIR": locations.user("custom-claude").path,
      "CODEX_HOME": locations.user("custom-codex").path, "PATH": bin.path,
    ])
    try IO.mkdir(locations.user("custom-claude"))
    try IO.mkdir(locations.user("custom-codex"))
    let detector = AgentDetector(locations: locations)
    XCTAssertTrue(detector.antigravityCLI)
    XCTAssertFalse(detector.antigravityApp)
    XCTAssertEqual(detector.detected(), AgentHost.allCases)
    _ = try json(["--yes", "--agents", "claude-code,codex", "--no-worknotes"])
    let fm = FileManager.default
    XCTAssertTrue(fm.fileExists(atPath: locations.user("custom-claude/.claude.json").path))
    XCTAssertTrue(fm.fileExists(atPath: locations.user("custom-codex/hooks.json").path))
    for file in [marker, locations.user(".claude.json"), locations.user(".codex"), locations.user(".gemini")] {
      XCTAssertFalse(fm.fileExists(atPath: file.path))
    }
  }

  func testBridgeAndWriterRequireOptInAndUndoInReverseOrder() throws {
    let host = ["--agents", "antigravity"]
    let helper = URL(fileURLWithPath: binary).deletingLastPathComponent().appendingPathComponent("memopier-writer")
    try IO.atomic(Data("#!/bin/sh\nexit 0\n".utf8), to: helper, mode: 0o755)
    let flags = host + ["--writer", "--app-bridge"]
    let preview = try json(flags + ["--dry-run"], exit: 2)
    XCTAssertTrue(preview["writer_preview"]?.string?.contains("capture --agent antigravity") == true)
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.directory.path))
    let report = try json(flags + ["--yes"])
    XCTAssertEqual(manager.standaloneWriterMode(), "hooks")
    XCTAssertTrue(AgentConfiguration.appBridgeInstalled(locations))
    let hooks = locations.user(".gemini/config/hooks.json")
    let data = try IO.text(hooks)
    XCTAssertTrue(data.contains("memopier-brief") && data.contains("memopier-writer"))
    let before = try snapshot()
    XCTAssertEqual(try json(flags + ["--yes"])["status"], .string("already_initialized"))
    XCTAssertEqual(try snapshot(), before)
    try manager.undoWriter(XCTUnwrap(report["writer_receipt"]?.string))
    XCTAssertFalse(try IO.text(hooks).contains("memopier-writer"))
    try manager.undoConnection(XCTUnwrap(report["agents"]?.array?.first?["receipt"]?.string))
    XCTAssertFalse(FileManager.default.fileExists(atPath: hooks.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: AgentConfiguration.appBridgeFile(locations).path))
  }

  func testWriterFlagPreservesAnExistingDaemon() throws {
    let helper = URL(fileURLWithPath: binary).deletingLastPathComponent().appendingPathComponent("memopier-writer")
    try IO.atomic(Data("#!/bin/sh\nexit 0\n".utf8), to: helper, mode: 0o755)
    let plan = try manager.previewWriter(mode: "daemon", agents: [.codex], binary: binary)
    _ = try manager.applyWriter(plan)
    let plist = locations.user("Library/LaunchAgents/io.memopier.writer.plist")
    let original = try IO.read(plist)
    let result = try json(["--agents", "codex", "--yes", "--writer"])
    XCTAssertEqual(result["writer_mode"], .string("daemon"))
    XCTAssertNil(result["writer_receipt"])
    XCTAssertEqual(try IO.read(plist), original)
  }

  func testExplicitFlagsAndLocalPinCannotGrantUnrelatedImport() throws {
    try topics()
    let elsewhere = locations.user(".claude/projects/unrelated/memory")
    try write(elsewhere.appendingPathComponent("MEMORY.md"), "# Other folder\n")
    try write(elsewhere.appendingPathComponent("private.md"), "This belongs to another project")
    let config = repo.appendingPathComponent(".claude/settings.local.json")
    try IO.json(["autoMemoryDirectory": elsewhere.path], to: config)
    let first = try json(["--yes", "--no-worknotes"])
    XCTAssertEqual(first["claude_imported"], .number(0))
    try FileManager.default.removeItem(at: config)
    XCTAssertEqual(try json(["--yes", "--no-import-claude"])["worknotes"], .bool(false))
    let explicit = try json(["--yes", "--import-claude", "--worknotes"])
    XCTAssertEqual(explicit["claude_imported"], .number(1))
    XCTAssertTrue(try manager.workNotesEnabled())
    let before = try snapshot()
    let repeated = try json(["--yes", "--import-claude", "--worknotes"])
    XCTAssertEqual(repeated["status"], .string("already_initialized"))
    XCTAssertEqual(try snapshot(), before)
    try write(memory(repo).appendingPathComponent("cache.md"), "Use revised indigo storage.")
    XCTAssertEqual(try json(["--yes", "--import-claude"])["claude_imported"], .number(1))
  }

  func testStaleReviewReturnsConcurrentConflictWithoutOverwritingOwner() throws {
    let file = locations.user(".claude.json")
    let owner = "{\"theme\":\"changed during review\"}\n"
    var count = 0
    let (exit, message) = try command(["--agents", "claude-code", "--no-worknotes"], tty: true) {
      count += 1
      if count == 2 { try? self.write(file, owner) }
      return "y"
    }
    XCTAssertEqual(exit, 3, message)
    XCTAssertEqual(try IO.text(file), owner)
    XCTAssertNil(try manager.lastConnectionReceipt(.claudeCode))
    XCTAssertNil(try manager.project(at: repo.path))
  }

  func testRefusesUnsafeDirectoriesAndMalformedOptionsBeforeWrites() throws {
    for path in ["/", locations.home.path, "/Volumes", FileManager.default.temporaryDirectory.path] {
      XCTAssertEqual(try command(["--yes"], at: path).0, 1)
    }
    for flags in [["--agents", "codex,unknown"], ["--agents", "codex,codex"],
                  ["--scope", "invalid"], ["--no-worknotes", "--worknotes"],
                  ["--import-claude", "--no-import-claude"], ["--no-worknotes", "--writer"],
                  ["--agents", "codex", "--app-bridge"], ["--binary", "relative"], ["--agents"]] {
      XCTAssertEqual(try command(flags + ["--yes"]).0, 1, "\(flags)")
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.directory.path))
  }
}
