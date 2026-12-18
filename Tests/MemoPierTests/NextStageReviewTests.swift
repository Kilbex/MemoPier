import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class NextStageReviewTests: FixtureTest {
  func fixture(_ name: String = "review-next") throws -> (ProjectManager, ManagedProject) {
    let repo = try repository(name)
    let manager = ProjectManager(locations: locations)
    return (manager, try manager.setEnabled(manager.register(root: repo.path).id, enabled: true))
  }
  func connection(_ p: ManagedProject, actor: String, profile: MemoryProfile = .agent) -> MemoryConnection {
    MemoryConnection(locations: locations, path: p.root, actor: actor, project: p.id, profile: profile)
  }
  func save(_ p: ManagedProject, _ summary: String, actor: String = "codex", replaces: String? = nil) throws -> String {
    var input: [String: MemoryJSON] = ["summary": .string(summary), "kind": .string("fact"), "evidence": .string("Verified fixture output")]
    if let replaces { input["replaces"] = .string(replaces) }
    let response = connection(p, actor: actor).execute(MemoryRequest(operation: "remember", parameters: input))
    XCTAssertTrue(response.ok, "\(response)")
    return try XCTUnwrap(response.result?["text"]?.string.flatMap { AgentSurface.references(in: $0).first })
  }
  func choice(_ ref: String, _ action: String) -> MemoryJSON { .object(["ref": .string(ref), "action": .string(action)]) }
  func testKeepSeenVersionReappearsAfterAgentRevisionAndApprovalRemovedReason() throws {
    let (manager, p) = try fixture()
    let first = try save(p, "Atlas artifact manifests")
    XCTAssertEqual(try manager.reviewQueue(p.id)["items"]?.array?.first?["reason"], .string("agent_saved"))
    _ = try manager.applyReview(p.id, items: [choice(first, "keep_recall_only")])
    XCTAssertEqual(try manager.reviewQueue(p.id)["items"]?.array?.count, 0)
    let second = try save(p, "Atlas updated manifests", replaces: first)
    XCTAssertEqual(try manager.reviewQueue(p.id)["items"]?.array?.first?["ref"], .string(second))
    let approved = try manager.applyReview(p.id, items: [choice(second, "approve_startup")])
    let third = try XCTUnwrap(approved["items"]?.array?.first?["current_ref"]?.string)
    _ = try save(p, "Atlas changed after approval", replaces: third)
    let queue = try manager.reviewQueue(p.id)
    XCTAssertEqual(queue["items"]?.array?.first?["reason"], .string("approval_removed"))
    XCTAssertEqual(queue["items"]?.array?.first?["previous_approved_ref"], .string(third))
  }
  func testBatchStaleItemFailsAloneAndPendingPreviewMatchesFreshDigest() throws {
    let (manager, p) = try fixture()
    var refs: [String] = []
    for i in 0..<5 { refs.append(try save(p, "Short durable rule \(i)")) }
    let before = try manager.startupPreview(p.id, pending: refs.map { choice($0, "approve_startup") })
    XCTAssertEqual(before["lines_used"], .number(5))
    let applied = try manager.applyReview(p.id, items: refs.map { choice($0, "approve_startup") })
    XCTAssertTrue(applied["items"]?.array?.allSatisfy { $0["ok"] == .bool(true) } == true)
    let preview = try manager.startupPreview(p.id)
    XCTAssertEqual(preview["text"], before["text"])
    XCTAssertEqual(preview["refs"], before["refs"])
    XCTAssertEqual(connection(p, actor: "codex").digest(), preview["text"]?.string)
    XCTAssertEqual(try manager.usage(p.id)["startup"]?["lines"], .number(5))
    let fresh = try save(p, "New unreviewed knowledge")
    let staleBatch = try manager.applyReview(p.id, items: [choice(refs[0], "disable"), choice(fresh, "keep_recall_only")])
    XCTAssertEqual(staleBatch["items"]?.array?.filter { $0["ok"] == .bool(false) }.count, 1)
    XCTAssertEqual(staleBatch["items"]?.array?.filter { $0["ok"] == .bool(true) }.count, 1)
  }
  func testOwnerOnlyOperationsAreNotAgentToolsOrCallableByAgents() throws {
    let (_, p) = try fixture()
    let agent = connection(p, actor: "codex", profile: .full)
    for operation in ["review.queue", "startup.preview", "review.apply"] {
      let result = agent.execute(MemoryRequest(operation: operation, requestID: "owner-test", parameters: operation == "review.apply" ? ["items": .array([])] : [:]))
      XCTAssertEqual(result.error?.code, "authorization_failed")
    }
    let names = MemoryContracts.tools(readOnly: false).array?.compactMap { $0["name"]?.string } ?? []
    XCTAssertFalse(names.contains("memopier_review_queue")); XCTAssertFalse(names.contains("memopier_startup_preview"))
  }
  func testImportsStayOutOfAgentSavedAndChangedNotesEnterReview() throws {
    let (manager, p) = try fixture()
    let folder = memory(URL(fileURLWithPath: p.root))
    try write(folder.appendingPathComponent("MEMORY.md"), "Index")
    try write(folder.appendingPathComponent("a.md"), "---\ndescription: Atlas artifact manifests\n---\nEvidence")
    let imported = try manager.importClaudeMemory(p.id, folders: [folder.path], mode: .recallOnly)
    let ref = try XCTUnwrap(imported["items"]?.array?.first?["ref"]?.string)
    XCTAssertEqual(try manager.reviewQueue(p.id)["items"]?.array?.count, 0)
    _ = try manager.applyReview(p.id, items: [choice(ref, "approve_startup")])
    _ = try manager.followClaude(p.id, folders: [folder.path])
    try write(folder.appendingPathComponent("a.md"), "---\ndescription: Atlas source changed\n---\nOther evidence")
    _ = try manager.syncClaude(p.id)
    let queue = try manager.reviewQueue(p.id)
    XCTAssertEqual(queue["items"]?.array?.first?["reason"], .string("claude_note_changed"))
    let current = try XCTUnwrap(queue["items"]?.array?.first?["ref"]?.string)
    _ = try manager.applyReview(p.id, items: [choice(current, "keep_recall_only")])
    XCTAssertEqual(try manager.reviewQueue(p.id)["items"]?.array?.count, 0)
    XCTAssertNil(connection(p, actor: "codex").digest())
  }
  func testReturnBasedQueueReasonsAndCapacityWarning() throws {
    let (manager, p) = try fixture()
    let folder = memory(URL(fileURLWithPath: p.root))
    try write(folder.appendingPathComponent("MEMORY.md"), "Index")
    try write(folder.appendingPathComponent("a.md"), "---\ndescription: Atlas artifact manifests\n---\nEvidence")
    try write(folder.appendingPathComponent("b.md"), "---\ndescription: Birch encrypted snapshots\n---\nEvidence")
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-50 * 86400)], ofItemAtPath: folder.appendingPathComponent("b.md").path)
    _ = try manager.importClaudeMemory(p.id, folders: [folder.path], mode: .recallOnly)
    let agent = connection(p, actor: "codex")
    for i in 0..<30 {
      let response = agent.execute(MemoryRequest(operation: "recall", parameters: ["query": .string(i < 3 ? "Atlas manifests" : "unknownword")]))
      XCTAssertTrue(response.ok)
    }
    let queue = try manager.reviewQueue(p.id)["items"]?.array ?? []
    XCTAssertTrue(queue.contains { $0["reason"] == .string("often_returned") })
    XCTAssertTrue(queue.contains { $0["reason"] == .string("never_returned") })
    var refs: [String] = []
    for i in 0..<7 { refs.append(try save(p, "Owner startup rule \(i)")) }
    let applied = try manager.applyReview(p.id, items: refs.map { choice($0, "approve_startup") })
    XCTAssertEqual(applied["items"]?.array?.filter { $0["warning"] == .string("beyond_startup_capacity") }.count, 2)
    XCTAssertEqual(applied["startup"]?["lines_used"], .number(5))
  }
  func testPendingOldApprovalIsRankedBeforeTheBoundedWindow() throws {
    let (manager, p) = try fixture()
    let old = try save(p, "Older pending knowledge")
    for i in 0..<50 { _ = try save(p, "Newer owner highlight \(i)", actor: "user") }
    let preview = try manager.startupPreview(p.id, pending: [choice(old, "approve_startup")])
    XCTAssertTrue(preview["text"]?.string?.contains("Older pending knowledge") == true)
    let applied = try manager.applyReview(p.id, items: [choice(old, "approve_startup")])
    XCTAssertEqual(preview["text"], applied["startup"]?["text"])
  }
  func testNeverReturnedQueueRetainsKnowledgeWithOlderRecallEvidence() throws {
    let (manager, p) = try fixture()
    let folder = memory(URL(fileURLWithPath: p.root))
    try write(folder.appendingPathComponent("MEMORY.md"), "Index")
    let file = folder.appendingPathComponent("old.md")
    try write(file, "---\ndescription: Atlas artifact manifests\n---\nEvidence")
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60 * 86400)], ofItemAtPath: file.path)
    let imported = try manager.importClaudeMemory(p.id, folders: [folder.path], mode: .recallOnly)
    let ref = try XCTUnwrap(imported["items"]?.array?.first?["ref"]?.string)
    let owner = connection(p, actor: "user", profile: .full)
    try owner.withPolicy {
      let store = try Store(Locations(home: locations.home, data: URL(fileURLWithPath: p.store)), access: owner.managedAccess)
      let old = MemoryJSON.object(["operation": .string("read.recall.included"), "actor": .string("codex"),
        "timestamp": .number(Date().addingTimeInterval(-20 * 86400).timeIntervalSince1970),
        "detail": .object(["returned": .array([.string(ref)])])])
      try store.db.run("INSERT INTO memory_audit(workspace_id,json) VALUES(?,?)",
        [p.id, String(decoding: try Wire.encode(old), as: UTF8.self)])
    }
    let agent = connection(p, actor: "codex")
    for _ in 0..<30 {
      XCTAssertTrue(agent.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("unheardword")])).ok)
    }
    let queue = try manager.reviewQueue(p.id)["items"]?.array ?? []
    XCTAssertFalse(queue.contains { $0["ref"] == .string(ref) }, "Previously returned knowledge must not be offered as never returned")
  }
  func testIncludedBatchReceiptStaysStableAfterOtherChanges() throws {
    let (manager, p) = try fixture()
    let childRoot = try repository("receipt-member")
    let child = try manager.setEnabled(manager.register(root: childRoot.path).id, enabled: true)
    _ = try save(child, "Member approved highlight", actor: "user")
    let own = try save(p, "Own pending highlight")
    _ = try manager.include(p.id, member: child.id)
    let items = [choice(own, "approve_startup")]
    let first = try manager.applyReview(p.id, items: items, requestID: "stable-owner-batch")
    XCTAssertTrue(first["startup"]?["text"]?.string?.contains("Member approved highlight") == true)
    _ = try save(child, "Later member highlight", actor: "user")
    let replay = try manager.applyReview(p.id, items: items, requestID: "stable-owner-batch")
    XCTAssertEqual(first, replay)
    XCTAssertTrue(try manager.startupPreview(p.id)["text"]?.string?.contains("Later member highlight") == true)
  }
  func testPendingRemovalRefillsTheBoundedWindow() throws {
    for action in ["disable", "keep_recall_only"] {
      let (manager, p) = try fixture("review-next-" + action)
      var refs: [String] = []
      for i in 0..<55 { refs.append(try save(p, "Approved highlight \(i)", actor: "user")) }
      let items = refs.suffix(50).map { choice($0, action) }
      let preview = try manager.startupPreview(p.id, pending: items)
      XCTAssertEqual(preview["lines_used"], .number(5))
      let applied = try manager.applyReview(p.id, items: items)
      XCTAssertEqual(preview["text"], applied["startup"]?["text"])
      XCTAssertEqual(connection(p, actor: "codex").digest(), preview["text"]?.string)
    }
  }
  func testOwnerPreviewPreservesTheWorktreeBranchAndProjectName() throws {
    let (manager, p) = try fixture()
    let tree = root.appendingPathComponent("review-linked")
    XCTAssertNotNil(Run.git(p.root, ["worktree", "add", "-b", "other-review", tree.path]))
    let owner = MemoryConnection(locations: locations, path: tree.path, actor: "user", project: p.id, profile: .agent)
    XCTAssertTrue(owner.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("Only other-review branch"), "kind": .string("constraint"), "evidence": .string("Verified fixture"), "scope": .string("branch")])).ok)
    let preview = try manager.startupPreview(p.id, path: tree.path)
    XCTAssertEqual(preview["lines_used"], .number(1))
    XCTAssertEqual(preview["text"]?.string, owner.digest())
    XCTAssertEqual(try manager.startupPreview(p.id)["lines_used"], .number(0))
  }

}
