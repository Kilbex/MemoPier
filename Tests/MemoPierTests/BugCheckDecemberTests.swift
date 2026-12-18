import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

/// Bug check of 5 December 2026 (installed Herdway 2.3.0 build 213, MemoPier 45ba789): defects
/// reported by an unfinished Antigravity audit of 3 December and confirmed here before repair.
extension WorkNoteTests {
  /// A folder registered outside Git that becomes a repository before it is enabled keeps its
  /// in-folder store. Enabling created the database inside the new `.git` instead, marked the
  /// project initialized, and every later session was refused with `storage_unavailable`.
  func testFolderThatBecomesARepositoryBeforeItIsEnabledUsesItsRegisteredStore() throws {
    let folder = root.appendingPathComponent("plain-then-git")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    let registered = try manager.register(root: folder.path)
    XCTAssertEqual(registered.store, folder.path + "/.memopier")
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    let project = try manager.setEnabled(registered.id, enabled: true)
    XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path + "/.memopier/memopier.sqlite"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path + "/.git/memopier"))
    XCTAssertEqual(try manager.inspect(project.id)["projects"]?.array?.first?["binding_status"], .string("valid"))
    let connection = MemoryConnection(locations: locations, path: folder.path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
    let saved = connection.execute(MemoryRequest(operation: "remember", requestID: "after-git-init", parameters: agentInput()))
    XCTAssertTrue(saved.ok, "\(String(describing: saved.error))")
  }

  /// Export Memory for the same kind of project locked `<root>/.git/memopier/root/store.lock`,
  /// creating that directory, while the store it read stayed unlocked.
  func testExportOfAnInFolderStoreKeptAfterGitInitLocksThatStore() throws {
    let folder = root.appendingPathComponent("plain-export")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    let project = try manager.setEnabled(manager.register(root: folder.path).id, enabled: true)
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    let backup = root.appendingPathComponent("plain-export-backup.memopier")
    // Verify exportMemory actually acquires folder/.memopier/store.lock (fail when held).
    do {
      let storeLock = try FileLock(folder.appendingPathComponent(".memopier/store.lock"))
      manager.lockWait = 0.05
      XCTAssertThrowsError(try manager.exportMemory(project.id, to: backup.path))
      withExtendedLifetime(storeLock) {}
    }
    manager.lockWait = 5
    _ = try manager.exportMemory(project.id, to: backup.path)
    XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path + "/.git/memopier"))
  }

  /// `~/.claude.json` keeps per-project history and grows past 8 MiB on busy Macs. The
  /// connection fingerprint read it with the 8 MiB default, so past that size every
  /// configuration looked alike ("unreadable-or-absent") and a changed launcher no longer
  /// revoked an earlier handshake.
  func testClaudeConfigurationFingerprintReadsALargeSettingsFile() throws {
    let file = locations.user(".claude.json")
    let padding = String(repeating: "x", count: 9 << 20)
    func fingerprint(command: String) throws -> String {
      let settings: [String: Any] = ["mcpServers": ["memopier": ["command": command, "args": ["memory", "mcp"]]],
                                     "history": padding]
      try JSONSerialization.data(withJSONObject: settings).write(to: file)
      return AgentConfiguration.fingerprint(.claudeCode, locations: locations, project: nil)
    }
    defer { try? FileManager.default.removeItem(at: file) }
    XCTAssertNotEqual(try fingerprint(command: "/Applications/Herdway.app/Contents/MacOS/memopier"),
                      try fingerprint(command: "/Applications/Other.app/Contents/MacOS/memopier"))
  }

  /// The same project after its folder moves (an existing plain-folder project registered
  /// before becoming a repository). Rebind and Recover Memory… looked for the store inside
  /// the new `.git` and refused the move.
  func testMovedFolderKeepsItsInFolderStoreAfterGitInit() throws {
    let folder = root.appendingPathComponent("plain-moves")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    let project = try manager.setEnabled(manager.register(root: folder.path).id, enabled: true)
    func session(_ path: URL) -> MemoryConnection {
      MemoryConnection(locations: locations, path: path.path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
    }
    XCTAssertTrue(session(folder).execute(MemoryRequest(operation: "remember", requestID: "before-move", parameters: agentInput())).ok)
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    let moved = root.appendingPathComponent("plain-moved")
    try FileManager.default.moveItem(at: folder, to: moved)
    let plan = try manager.previewRecovery(project.id, root: moved.path)
    XCTAssertEqual(plan.info.records, 1)
    let rebound = try manager.applyRecovery(plan)
    XCTAssertEqual(rebound.store, moved.path + "/.memopier")
    _ = try manager.setEnabled(project.id, enabled: true)
    XCTAssertEqual(try manager.inspect(project.id)["projects"]?.array?.first?["binding_status"], .string("valid"))
    let recall = session(moved).execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))
    XCTAssertTrue(recall.ok, "\(String(describing: recall.error))")
    XCTAssertEqual(agentRefs(recall).count, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: moved.path + "/.git/memopier"))
    XCTAssertEqual(Run.git(moved.path, ["status", "--porcelain"]), "")
  }

  /// A store whose manifest is missing or damaged is a changed store. It was reported as a
  /// malformed request (`invalid_request`), so Herdway showed "Request does not match the JSON
  /// contract" instead of directing the owner to Recover Memory….
  func testMissingManifestIsReportedAsAChangedStore() throws {
    let (_, manager, project) = try setup("missing-manifest", on: false)
    try FileManager.default.removeItem(atPath: project.store + "/project.json")
    XCTAssertEqual(try manager.inspect(project.id)["projects"]?.array?.first?["binding_status"], .string("identity_conflict"))
    try Data("{".utf8).write(to: URL(fileURLWithPath: project.store + "/project.json"))
    XCTAssertEqual(try manager.inspect(project.id)["projects"]?.array?.first?["binding_status"], .string("identity_conflict"))
  }

  /// A backup restored into a folder outside Git: registration makes the in-folder store ignore
  /// itself; restoring did not, so a later `git init && git add .` staged private memory.
  func testBackupRestoredOutsideGitIgnoresItself() throws {
    let (_, manager, project) = try setup("restore-source", on: false)
    let backup = root.appendingPathComponent("restore-source.sqlite")
    _ = try manager.exportMemory(project.id, to: backup.path)
    let destination = root.appendingPathComponent("restore-plain")
    try IO.mkdir(destination)
    _ = try manager.applyRecovery(try manager.previewRecovery(project.id, root: destination.path, backup: backup.path))
    XCTAssertEqual(try String(contentsOfFile: destination.path + "/.memopier/.gitignore", encoding: .utf8), "*\n")
    XCTAssertNotNil(Run.git(destination.path, ["init", "-q"]))
    XCTAssertNotNil(Run.git(destination.path, ["add", "."]))
    XCTAssertEqual(Run.git(destination.path, ["status", "--porcelain"]), "")
  }

  /// A project that includes others (a parent with two member repositories) dropped a
  /// member's "further matches" signal: recall's audit and its reply said the window was complete.
  func testRecallThroughIncludesKeepsAMembersOverflow() throws {
    let manager = ProjectManager(locations: locations)
    let parent = try repository("overflow"), child = try repository("overflow/member")
    let own = try manager.setEnabled(manager.register(root: parent.path).id, enabled: true)
    let member = try manager.setEnabled(manager.register(root: child.path).id, enabled: true)
    _ = try manager.include(own.id, member: member.id)
    let writer = MemoryConnection(locations: locations, path: child.path, actor: "codex", project: member.id, profile: .agent)
    for i in 0..<51 {
      XCTAssertTrue(writer.execute(MemoryRequest(operation: "remember", parameters: agentInput("Build cache shard \(i) uses blue storage"))).ok)
    }
    let reader = MemoryConnection(locations: locations, path: parent.path, actor: "claude-code", project: own.id, profile: .agent)
    XCTAssertTrue(reader.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("build cache")])).ok)
    let db = try Database(URL(fileURLWithPath: own.store + "/memopier.sqlite"), readOnly: true, managementInspection: true)
    let audit = try db.run("SELECT json_extract(json,'$.detail.more_candidates') AS more FROM memory_audit WHERE json_extract(json,'$.operation')='read.recall' ORDER BY rowid DESC LIMIT 1")
    XCTAssertEqual(audit.first?["more"], "1")
  }
}
