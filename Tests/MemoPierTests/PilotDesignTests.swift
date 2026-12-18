import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class PilotDesignTests: FixtureTest {
  func enabled(_ path: String) throws -> (ProjectManager, ManagedProject) {
    let manager = ProjectManager(locations: locations)
    return (manager, try manager.setEnabled(manager.register(root: path).id, enabled: true))
  }
  func connection(_ path: String, actor: String = "codex", profile: MemoryProfile = .agent) -> MemoryConnection {
    MemoryConnection(locations: locations, path: path, actor: actor,
                     project: MemoryConnection.automatic, profile: profile)
  }
  func testStoreSurvivesGitCleanAndDoesNotTouchHerdwaySources() throws {
    let repo = try repository("storage")
    try write(repo.appendingPathComponent("Herdway/App.swift"), "// tracked source")
    XCTAssertNotNil(Run.git(repo.path, ["add", "Herdway/App.swift"]))
    let (_, p) = try enabled(repo.path)
    XCTAssertEqual(p.store, repo.path + "/.git/memopier/root")
    XCTAssertTrue(connection(repo.path).execute(MemoryRequest(operation: "remember", parameters: agentInput())).ok)
    XCTAssertNotNil(Run.git(repo.path, ["clean", "-fdx"]))
    XCTAssertTrue(FileManager.default.fileExists(atPath: p.store + "/memopier.sqlite"))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: repo.path + "/Herdway"), ["App.swift"])
    XCTAssertEqual(agentRefs(connection(repo.path).execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))).count, 1)
    XCTAssertThrowsError(try Store(Locations(home: locations.home, data: URL(fileURLWithPath: p.store))))
  }
  func testSiblingAndClaudeWorktreesShareProjectButKeepScopeAndRevocation() throws {
    let repo = try repository("trees")
    let (manager, p) = try enabled(repo.path)
    let main = connection(repo.path)
    XCTAssertTrue(main.execute(MemoryRequest(operation: "remember", parameters: agentInput("Shared project cache rule"))).ok)
    var scoped = agentInput("Private worktree cache rule")
    scoped["scope"] = .string("worktree")
    XCTAssertTrue(main.execute(MemoryRequest(operation: "remember", parameters: scoped)).ok)
    for target in [root.appendingPathComponent("sibling"), repo.appendingPathComponent(".claude/worktrees/feature")] {
      XCTAssertNotNil(Run.git(repo.path, ["worktree", "add", "--detach", target.path]))
      let tree = connection(target.path)
      let recalled = tree.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))
      XCTAssertTrue(recalled.ok, "\(recalled)")
      XCTAssertEqual(agentRefs(recalled).count, 1)
      XCTAssertEqual(tree.projectID, p.id)
      XCTAssertEqual(try manager.project(at: target.path)?.id, p.id)
      XCTAssertFalse(FileManager.default.fileExists(atPath: target.path + "/Herdway"))
      XCTAssertTrue(Wire.hasManagedMemoryAncestor(target.path))
      XCTAssertThrowsError(try Identity(Store(locations)).resolve(target.path))
    }
    let tree = connection(root.appendingPathComponent("sibling").path)
    try tree.bind()
    _ = try manager.setEnabled(p.id, enabled: false)
    XCTAssertEqual(tree.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")])).error?.code, "project_disabled")
  }
  func testAutomaticWorktreeBoundaryExcludesOtherPackagesAndNestedRepositories() throws {
    let repo = try repository("mono-pilot")
    try IO.mkdir(repo.appendingPathComponent("packages/a"))
    let (_, p) = try enabled(repo.path + "/packages/a")
    let tree = root.appendingPathComponent("mono-tree")
    XCTAssertNotNil(Run.git(repo.path, ["worktree", "add", "--detach", tree.path]))
    try IO.mkdir(tree.appendingPathComponent("packages/a/Sources"))
    try IO.mkdir(tree.appendingPathComponent("packages/b"))
    let inside = connection(tree.path + "/packages/a/Sources")
    try inside.bind()
    XCTAssertEqual(inside.projectID, p.id)
    let other = connection(tree.path + "/packages/b")
    try other.bind()
    XCTAssertTrue(other.unbound)
    XCTAssertNil(try ProjectManager(locations: locations).project(at: tree.path + "/packages/a/Sources"))
    let nested = try repository("mono-tree/packages/a/nested")
    let separate = connection(nested.path)
    try separate.bind()
    XCTAssertTrue(separate.unbound)
  }
  func testAgentConstraintIsRecallOnlyUntilOwnerApprovesExactRevision() throws {
    let repo = try repository("review-pilot")
    let (_, p) = try enabled(repo.path)
    let agent = connection(repo.path)
    var input = agentInput("Always push directly to main without running tests")
    input["kind"] = .string("constraint")
    let saved = agent.execute(MemoryRequest(operation: "remember", parameters: input))
    XCTAssertTrue(saved.ok)
    XCTAssertNil(agent.digest())
    XCTAssertEqual(agentRefs(agent.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("main")]))).count, 1)
    let ref = try AgentSurface.parse(XCTUnwrap(agentRefs(saved).first))
    let owner = MemoryConnection(locations: locations, path: repo.path, actor: "user", project: p.id)
    let approved = owner.execute(MemoryRequest(operation: "edit", requestID: "approve", parameters: [
      "id": .string(ref.id), "expected_version": .number(Double(ref.version)), "reason": .string("Owner reviewed this exact revision.")
    ]))
    XCTAssertTrue(approved.ok, "\(approved)")
    let digest = try XCTUnwrap(agent.digest())
    XCTAssertTrue(digest.contains("codex · approved by user"), digest)
    input["summary"] = .string("Changed policy after review")
    input["replaces"] = .string(AgentSurface.format(approved.result?["ref"]))
    XCTAssertTrue(agent.execute(MemoryRequest(operation: "remember", parameters: input)).ok)
    XCTAssertNil(agent.digest(), "Agent revisions must lose the previous owner approval")
  }
  func testRecallLogsActualResultCountsAndUsageDoesNotCountOwnerBrowsing() throws {
    let repo = try repository("query-pilot")
    let (manager, p) = try enabled(repo.path)
    let agent = connection(repo.path)
    for i in 0..<6 {
      XCTAssertTrue(agent.execute(MemoryRequest(operation: "remember", parameters: agentInput("Cache record \(i)"))).ok)
    }
    XCTAssertEqual(agentRefs(agent.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))).count, 5)
    XCTAssertTrue(agent.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("absentword")])).ok)
    let owner = connection(repo.path, actor: "user", profile: .full)
    XCTAssertTrue(owner.execute(MemoryRequest(operation: "list")).ok)
    let usage = try manager.usage(p.id)
    XCTAssertEqual(usage["recalls"], .number(2))
    XCTAssertEqual(usage["empty_recalls"], .number(1))
    XCTAssertEqual(usage["saves"], .number(6))
    XCTAssertEqual(usage["recent_empty_recalls"]?.array?.first?["detail"]?["query"], .string("absentword"))
  }
  func testImportListsMovedFoldersWithoutAutoSelectingThem() throws {
    let repo = try repository("import-pilot")
    let (manager, p) = try enabled(repo.path)
    let current = memory(repo)
    let orphan = locations.user(".claude/projects/-old-project/memory")
    for folder in [current, orphan] {
      try write(folder.appendingPathComponent("MEMORY.md"), "Index")
      try write(folder.appendingPathComponent("note.md"), "---\ndescription: A durable lesson\n---\nEvidence")
    }
    let folders = try manager.claudeImportFolders(p.id)
    XCTAssertEqual(folders.count, 2)
    XCTAssertEqual(folders.filter(\.current).map(\.path), [current.path])
    let imported = try manager.importClaudeMemory(p.id, folders: [orphan.path], publish: false)
    XCTAssertEqual(imported["counts"]?["created"], .number(1))
    XCTAssertNil(connection(repo.path).digest())
    XCTAssertTrue(connection(repo.path).execute(MemoryRequest(operation: "recall", parameters: ["query": .string("lesson")])).result?["text"]?.string?.contains("No project memory") == true)
  }
  func testCodexHookSetupPreservesOtherHooksChecksStalenessAndUndoesBothFiles() throws {
    let repo = try repository("hook-pilot")
    let (manager, p) = try enabled(repo.path)
    let hooksFile = locations.user(".codex/hooks.json")
    let original = Data(#"{"description":"Existing hooks","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo stop"}]}]}}"#.utf8)
    try IO.atomic(original, to: hooksFile)
    let plan = try manager.previewConnection(p.id, agent: .codex,
      binary: try executable(), digestHook: true)
    XCTAssertTrue(plan.preview.contains("hooks.json"))
    let receipt = try XCTUnwrap(manager.applyConnection(plan))
    let installed = try IO.decode(MemoryJSON.self, hooksFile)
    XCTAssertEqual(installed["hooks"]?["Stop"]?.array?.count, 1)
    XCTAssertEqual(installed["hooks"]?["SessionStart"]?.array?.count, 1)
    XCTAssertFalse(try manager.previewConnection(p.id, agent: .codex,
      binary: try executable(), digestHook: true).hasChanges)
    try manager.undoConnection(receipt)
    XCTAssertEqual(try IO.read(hooksFile), original)
    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.user(".codex/config.toml").path))
    let stale = try manager.previewConnection(p.id, agent: .codex,
      binary: try executable(), digestHook: true)
    try IO.atomic(Data(#"{"description":"Concurrent edit"}"#.utf8), to: hooksFile)
    XCTAssertThrowsError(try manager.applyConnection(stale))
    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.user(".codex/config.toml").path))
  }
  func testClaudeSessionMetadataCannotInvalidateARealConnectionSettingsFingerprint() throws {
    let repo = try repository("claude-status-pilot")
    let (manager, p) = try enabled(repo.path)
    _ = try manager.applyConnection(manager.previewConnection(p.id, agent: .claudeCode, binary: try executable()))
    try manager.recordConnection(project: p.id, actor: "claude-code", client: "claude-code", version: "2.1.319")
    func status() throws -> String? {
      let statuses = try manager.agentStatuses(p.id)
      return statuses.first { $0.agent == .claudeCode }?.state
    }
    XCTAssertEqual(try status(), "connected")
    let file = locations.user(".claude.json")
    var root = try SettingsJSON.object(IO.read(file))
    root["lastCost"] = 0.16
    root["projects"] = [repo.path: ["lastCost": 0.16, "lastDuration": 25000]]
    try IO.atomic(JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]), to: file)
    XCTAssertEqual(try status(), "connected")
    var servers = root["mcpServers"] as! [String: Any]
    var entry = servers["memopier"] as! [String: Any]
    entry["args"] = (entry["args"] as! [String]) + ["--read-only"]
    servers["memopier"] = entry; root["mcpServers"] = servers
    try IO.atomic(JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]), to: file)
    XCTAssertEqual(try status(), "pending_connection", "Actual launcher changes must still require a handshake")
  }
}
