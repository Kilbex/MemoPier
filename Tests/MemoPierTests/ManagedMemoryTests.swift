import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

func rememberInput(
  _ text: String = "Build cache uses the blue directory 缓存 😀", publish: Bool = true
) -> [String: MemoryJSON] {
  [
    "summary": .string(text), "kind": .string("procedure"),
    "applicability": .object(["scope": .string("project")]),
    "sources": .array([
      .object([
        "content": .string("Verified with the build fixture: blue cache."),
        "origin": .string("fixture run"),
      ])
    ]),
    "publish": .bool(publish), "reason": .string("Verified the fixture result."),
  ]
}
/// Compact `agent` profile arguments: one evidence string, default project scope, published.
func agentInput(_ text: String = "Build cache uses the blue directory 缓存 😀") -> [String: MemoryJSON]
{
  [
    "summary": .string(text), "kind": .string("procedure"),
    "evidence": .string("Verified with the build fixture: blue cache."),
  ]
}
/// Agent results are text; references are the `mem_…@N` tokens it contains.
func agentRefs(_ response: MemoryResponse) -> [String] {
  let text = response.result?["text"]?.string ?? ""
  return text.split(whereSeparator: { " \n(),".contains($0) }).map(String.init).filter {
    $0.hasPrefix("mem_") && $0.contains("@")
  }
}
final class ManagedProjectTests: FixtureTest {
  func setupProject(_ path: String) throws -> (ProjectManager, ManagedProject, MemoryConnection) {
    let manager = ProjectManager(locations: locations)
    let registered = try manager.register(root: path)
    XCTAssertFalse(registered.enabled)
    XCTAssertFalse(ProjectDiscovery.allowed(path + "/Herdway/Memory"))
    let p = try manager.setEnabled(registered.id, enabled: true)
    return (
      manager, p,
      MemoryConnection(
        locations: locations, path: path, actor: "claude-code", project: p.id, profile: .agent)
    )
  }
  func testSelectedMonorepoBoundariesSameNamesAndExplicitWorktree() throws {
    let repo = try repository("mono")
    let a = repo.appendingPathComponent("packages/a")
    let b = repo.appendingPathComponent("packages/b")
    try IO.mkdir(a)
    try IO.mkdir(b)
    let (manager, p, writer) = try setupProject(a.path)
    let (_, second, other) = try setupProject(b.path)
    XCTAssertNotEqual(p.id, second.id)
    XCTAssertTrue(
      writer.execute(
        MemoryRequest(operation: "remember", requestID: "write", parameters: agentInput())
      ).ok)
    XCTAssertEqual(
      other.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))
        .result?["text"], .string("No project memory matches \"cache\".\nIf you establish the answer, remember it for the next agent."))
    let elsewhere = try repository("other/a")
    let (_, sameName, _) = try setupProject(elsewhere.path)
    XCTAssertNotEqual(p.id, sameName.id)
    let tree = root.appendingPathComponent("tree")
    XCTAssertNotNil(Run.git(repo.path, ["worktree", "add", "--detach", tree.path]))
    let attached = tree.appendingPathComponent("packages/a")
    try IO.mkdir(attached)
    _ = try manager.attach(p.id, path: attached.path)
    let reader = MemoryConnection(
      locations: locations, path: attached.path, actor: "codex", project: p.id, profile: .agent)
    XCTAssertEqual(
      agentRefs(
        reader.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))
      )
      .count, 1)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: attached.appendingPathComponent("Herdway/Memory").path))
    XCTAssertNotNil(
      Run.git(repo.path, ["check-ignore", "packages/a/Herdway/Memory/project.json"]),
      (try? IO.text(repo.appendingPathComponent(".git/info/exclude"))) ?? "missing exclude")
    XCTAssertThrowsError(try Identity(Store(locations)).resolve(attached.path))
    XCTAssertThrowsError(try manager.attach(p.id, path: tree.path))
  }
  func testMoveCopyAndReplacementRequireExplicitDisabledRebind() throws {
    let repo = try repository("original")
    let (manager, p, connection) = try setupProject(repo.path)
    XCTAssertTrue(
      connection.execute(
        MemoryRequest(operation: "remember", requestID: "save", parameters: agentInput())
      ).ok)
    let copy = root.appendingPathComponent("copy")
    try FileManager.default.copyItem(at: repo, to: copy)
    let copied = MemoryConnection(
      locations: locations, path: copy.path, actor: "copy", project: p.id)
    XCTAssertEqual(
      copied.execute(MemoryRequest(operation: "workspace")).error?.code, "identity_conflict")
    XCTAssertThrowsError(try manager.register(root: copy.path))
    XCTAssertThrowsError(try manager.rebind(p.id, root: copy.path))
    let moved = root.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: repo, to: moved)
    XCTAssertFalse(
      connection.execute(
        MemoryRequest(operation: "recall", parameters: ["query": .string("cache")])
      ).ok)
    let rebound = try manager.rebind(p.id, root: moved.path)
    XCTAssertFalse(rebound.enabled)
    _ = try manager.setEnabled(p.id, enabled: true)
    XCTAssertTrue(
      MemoryConnection(locations: locations, path: moved.path, actor: "reader", project: p.id)
        .execute(MemoryRequest(operation: "workspace")).ok)
    let adopted = try manager.rebind(p.id, root: copy.path, adoptCopy: true)
    XCTAssertFalse(adopted.enabled)
    XCTAssertEqual(adopted.bindings.count, 1)
  }
  func testExistingConnectionRevocationDirectReferencesReceiptsAndFullAPI() throws {
    let repo = try repository("revoke")
    let (manager, p, connection) = try setupProject(repo.path)
    let request = MemoryRequest(
      operation: "remember", requestID: "lost-response", parameters: agentInput())
    let saved = connection.execute(request)
    XCTAssertTrue(saved.ok)
    let savedRef = try XCTUnwrap(agentRefs(saved).first)
    let full = MemoryConnection(locations: locations, path: repo.path, actor: "full", project: p.id)
    XCTAssertTrue(full.execute(MemoryRequest(operation: "workspace")).ok)
    _ = try ProjectManager(locations: locations).setEnabled(p.id, enabled: false)
    for request in [
      request, MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]),
      MemoryRequest(operation: "expand", parameters: ["refs": .array([.string(savedRef)])]),
    ] {
      XCTAssertEqual(connection.execute(request).error?.code, "project_disabled")
    }
    XCTAssertEqual(
      full.execute(MemoryRequest(operation: "workspace")).error?.code, "project_disabled")
    XCTAssertThrowsError(
      try Store(Locations(home: locations.home, data: URL(fileURLWithPath: p.store))))
    XCTAssertThrowsError(try Database(URL(fileURLWithPath: p.store + "/memopier.sqlite")))
    XCTAssertFalse(
      MemoryConnection(locations: locations, path: repo.path, actor: "legacy").execute(
        MemoryRequest(operation: "workspace")
      ).ok)
    _ = try manager.setEnabled(p.id, enabled: true)
    XCTAssertEqual(connection.execute(request).error?.code, "authorization_changed")
    let replay = MemoryConnection(
      locations: locations, path: repo.path, actor: "claude-code", project: p.id, profile: .agent
    ).execute(request)
    XCTAssertEqual(replay.replayed, true)
    XCTAssertEqual(agentRefs(replay), [savedRef])
  }
  func testRetainedServiceAndDatabaseLoseAccessAndInFlightDisableIsRetryable() throws {
    let repo = try repository("retained")
    let (manager, p, _) = try setupProject(repo.path)
    let access = ManagedAccess(
      manager: manager, project: p.id, path: repo.path, generation: p.generation)
    let store = try Store(
      Locations(home: locations.home, data: URL(fileURLWithPath: p.store)), access: access)
    let service = try MemoryService(store: store, workspace: p.id, actor: "retained")
    try store.db.transaction {
      // The same thread holds the policy lock, so a bounded wait must end in retryable contention.
      let contender = ProjectManager(locations: locations)
      contender.lockWait = 0.1
      XCTAssertThrowsError(
        try contender.setEnabled(p.id, enabled: false)
      ) { error in
        XCTAssertTrue(MemoryAPIError.wrapping(error).retryable)
      }
      XCTAssertTrue(
        service.execute(
          MemoryRequest(operation: "remember", requestID: "admitted", parameters: rememberInput())
        ).ok)
    }
    _ = try manager.setEnabled(p.id, enabled: false)
    XCTAssertThrowsError(try store.db.run("SELECT * FROM records"))
    XCTAssertEqual(
      service.execute(MemoryRequest(operation: "workspace")).error?.code, "project_disabled")
  }
  func testMissingCorruptUnknownTrackedAndConflictingStoresFailClosed() throws {
    let repo = try repository("missing")
    let (manager, p, connection) = try setupProject(repo.path)
    try FileManager.default.removeItem(atPath: p.store + "/memopier.sqlite")
    XCTAssertEqual(
      connection.execute(
        MemoryRequest(operation: "recall", parameters: ["query": .string("cache")])
      ).error?.code, "storage_unavailable")
    XCTAssertFalse(FileManager.default.fileExists(atPath: p.store + "/memopier.sqlite"))
    _ = try manager.setEnabled(p.id, enabled: false)
    XCTAssertThrowsError(try manager.setEnabled(p.id, enabled: true))
    let tracked = try repository("tracked")
    try IO.atomic(
      Data("foreign".utf8), to: tracked.appendingPathComponent("Herdway/Memory/existing.txt"))
    XCTAssertNotNil(Run.git(tracked.path, ["add", "."]))
    XCTAssertThrowsError(try manager.register(root: tracked.path))
    XCTAssertEqual(
      try IO.text(tracked.appendingPathComponent("Herdway/Memory/existing.txt")), "foreign")
    try IO.atomic(
      Data("{broken".utf8), to: manager.directory.appendingPathComponent("projects.json"))
    XCTAssertEqual(
      connection.execute(
        MemoryRequest(operation: "recall", parameters: ["query": .string("cache")])
      ).error?.code, "authorization_failed")
  }
  func testInterruptedRegistrationResumesOnlyItsOwnedIntent() throws {
    let repo = try repository("interrupted")
    let manager = ProjectManager(locations: locations)
    let binding = try ProjectManager.binding(repo.path)
    let pending = ManagedProject(
      id: "project_" + UUID().uuidString, root: repo.path, enabled: false,
      initialized: false, bindings: [binding], storeIdentity: "pending", generation: 1)
    try manager.locked { try manager.save(ProjectRegistry(projects: [pending])) }
    let registered = try manager.register(root: repo.path)
    XCTAssertEqual(registered.id, pending.id)
    XCTAssertFalse(registered.enabled)
    XCTAssertNotEqual(registered.storeIdentity, "pending")
    XCTAssertTrue(try manager.setEnabled(registered.id, enabled: true).initialized)
    // Tracked artifacts are refused even after an initially clean registration.
    try IO.atomic(Data("foreign".utf8), to: repo.appendingPathComponent(".memopier/foreign.txt"))
    XCTAssertNotNil(Run.git(repo.path, ["add", "-f", ".memopier/foreign.txt"]))
    let c = MemoryConnection(
      locations: locations, path: repo.path, actor: "reader", project: pending.id)
    XCTAssertEqual(
      c.execute(MemoryRequest(operation: "workspace")).error?.code, "tracked_artifacts")
  }
  func testBranchAndWorktreeApplicabilitySurvivesFullAPIAndExpansion() throws {
    let repo = try repository("applicability")
    let (_, p, _) = try setupProject(repo.path)
    let full = MemoryConnection(
      locations: locations, path: repo.path, actor: "author", project: p.id)
    let branch = try XCTUnwrap(Run.git(repo.path, ["symbolic-ref", "--short", "HEAD"]))
    var input = rememberInput("Scoped branch conclusion")
    input["applicability"] = .object(["scope": .string("branch"), "branch": .string(branch)])
    let saved = full.execute(
      MemoryRequest(operation: "remember", requestID: "branch", parameters: input))
    XCTAssertTrue(saved.ok)
    XCTAssertEqual(
      full.execute(MemoryRequest(operation: "search", parameters: ["query": .string("Scoped")]))
        .result?["items"]?.array?.count, 1)
    XCTAssertNotNil(Run.git(repo.path, ["checkout", "-qb", "different"]))
    XCTAssertEqual(
      full.execute(MemoryRequest(operation: "search", parameters: ["query": .string("Scoped")]))
        .result?["items"]?.array?.count, 0)
    let expanded = full.execute(
      MemoryRequest(operation: "expand", parameters: ["refs": .array([saved.result!["ref"]!])]))
    XCTAssertEqual(
      expanded.result?["items"]?.array?.first?["applicability"]?["branch"], .string(branch))
    var broadened = rememberInput("Broader unsupported claim")
    broadened["sources"] = .array([])
    broadened["evidence"] = .array([saved.result!["ref"]!])
    XCTAssertEqual(
      full.execute(
        MemoryRequest(operation: "remember", requestID: "broaden", parameters: broadened)
      ).error?.code, "applicability_conflict")
    input = rememberInput("Worktree local conclusion")
    input["applicability"] = .object([
      "scope": .string("worktree"), "worktree": .string(Wire.persistentIdentity(repo.path)!),
    ])
    XCTAssertTrue(
      full.execute(MemoryRequest(operation: "remember", requestID: "tree", parameters: input)).ok)
    XCTAssertEqual(
      full.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("local")]))
        .result?["items"]?.array?.count, 1)
  }
  func testProfileDiscoveryCallsAndReadOnly() throws {
    let repo = try repository("profiles")
    let (_, p, connection) = try setupProject(repo.path)
    XCTAssertEqual(
      MemoryContracts.tools(readOnly: false, profile: .agent).array?.compactMap {
        $0["name"]?.string
      }.sorted(), ["expand", "recall", "remember"])
    XCTAssertEqual(
      connection.execute(
        MemoryRequest(
          operation: "source.put", requestID: "hidden", parameters: ["content": .string("hidden")])
      ).error?.code, "unavailable_tool")
    let readOnly = MemoryConnection(
      locations: locations, path: repo.path, actor: "reader", readOnly: true, project: p.id,
      profile: .agent)
    XCTAssertEqual(
      readOnly.execute(
        MemoryRequest(operation: "remember", requestID: "no-write", parameters: agentInput())
      ).error?.code, "read_only")
    XCTAssertEqual(
      readOnly.execute(
        MemoryRequest(
          operation: "recall",
          parameters: ["query": .string("cache"), "project": .string("redirect")])
      ).error?.code, "invalid_request")
    XCTAssertEqual(MemoryContracts.tools(readOnly: true, profile: .agent).array?.count, 2)
  }
}

final class RememberAndDeliveryTests: AgentMemoryFixture {
  func testAtomicPublicationDuplicateAuthorshipAndExactRetry() throws {
    let input = rememberInput()
    let saved = try result("remember", input, requestID: "one-call")
    XCTAssertEqual(saved["state"], .string("approved"))
    XCTAssertEqual(saved["retrieval_eligible"], .bool(true))
    XCTAssertEqual(try result("remember", input, requestID: "one-call"), saved)
    let other = try MemoryService(store: store, workspace: workspace, actor: "other-agent")
    let duplicate = try result("remember", input, using: other)
    XCTAssertEqual(duplicate["ref"], saved["ref"])
    XCTAssertEqual(duplicate["outcome"], .string("duplicate"))
    XCTAssertEqual(try store.db.run("SELECT * FROM records").count, 1)
    XCTAssertEqual(try store.db.run("SELECT * FROM memory_sources").count, 2)
    XCTAssertEqual(try store.db.run("SELECT * FROM versions").count, 2)
    XCTAssertTrue(
      try store.db.run("SELECT json FROM memory_audit").contains {
        $0["json"]!.contains("other-agent")
      })
    let recalled = try result("recall", ["query": .string("缓存")])
    XCTAssertEqual(recalled["items"]?.array?.first?["assertion"], input["summary"])
    XCTAssertEqual(recalled["items"]?.array?.first?["approval"], .string("agent_approved"))
  }
  func testChangedEvidenceCaseWhitespaceCASAndNoTerminalReactivation() throws {
    let first = try result("remember", rememberInput())
    var changed = rememberInput()
    changed["sources"] = .array([.object(["content": .string("Changed evidence")])])
    failure("remember", changed, code: "version_conflict")
    let r = try ref(first)
    changed["id"] = .string(r.id)
    changed["expected_version"] = .number(Double(r.version))
    let updated = try result("remember", changed)
    failure("remember", changed, code: "version_conflict")
    failure("remember", rememberInput(), code: "version_conflict")
    let caseUpper = try result("remember", rememberInput("case FOO"))
    let caseLower = try result("remember", rememberInput("case foo"))
    let caseSpaced = try result("remember", rememberInput("case  foo"))
    XCTAssertEqual(caseUpper["outcome"], .string("created"))
    XCTAssertEqual(caseLower["outcome"], .string("created"))
    XCTAssertEqual(caseSpaced["outcome"], .string("created"))
    XCTAssertEqual(Set(try [caseUpper, caseLower, caseSpaced].map { try ref($0).id }).count, 3)
    let next = try ref(updated)
    _ = try result(
      "retire",
      [
        "id": .string(next.id), "expected_version": .number(Double(next.version)),
        "reason": .string("Obsolete"),
      ])
    changed.removeValue(forKey: "id")
    changed.removeValue(forKey: "expected_version")
    let duplicate = try result("remember", changed)
    XCTAssertEqual(duplicate["state"], .string("retired"))
    XCTAssertEqual(duplicate["retrieval_eligible"], .bool(false))
  }
  func testRollbackAtReceiptAndSourceFailureLeavesNothing() throws {
    for table in ["memory_requests", "versions", "memory_audit", "memory_sources"] {
      try store.db.run(
        "CREATE TRIGGER injected BEFORE INSERT ON \(table) BEGIN SELECT RAISE(ABORT,'injected failure'); END"
      )
      XCTAssertFalse(
        service.execute(
          MemoryRequest(operation: "remember", requestID: "retryable", parameters: rememberInput())
        ).ok)
      for t in [
        "records", "versions", "memory_audit", "memory_sources", "memory_requests", "memory_search",
      ] {
        XCTAssertTrue(try store.db.run("SELECT * FROM \(t)").isEmpty, t)
      }
      try store.db.run("DROP TRIGGER injected")
    }
    XCTAssertTrue(
      service.execute(
        MemoryRequest(operation: "remember", requestID: "retryable", parameters: rememberInput())
      ).ok)
  }
  func testCandidateApplicabilityExpiryAndUnicodeBudgets() throws {
    _ = try result("remember", rememberInput("unpublished cache", publish: false))
    XCTAssertEqual(
      try result("recall", ["query": .string("unpublished")])["status"], .string("no_matches"))
    var local = rememberInput("branch cache")
    local["applicability"] = .object(["scope": .string("branch"), "branch": .string("special")])
    _ = try result("remember", local)
    XCTAssertEqual(
      try result("recall", ["query": .string("branch")])["status"], .string("no_matches"))
    for i in 0..<5 { _ = try result("remember", rememberInput("缓存 😀 record \(i)")) }
    for tokens in [256, 400, 800, 1600] {
      let output = try result(
        "recall", ["query": .string("缓存"), "max_tokens": .number(Double(tokens))])
      let response = MemoryResponse(workspace: workspace, ok: true, result: output)
      let data = try Wire.encode(MemoryMCP.toolResult(response))
      XCTAssertLessThanOrEqual(
        try TokenCounter().count(String(decoding: data, as: UTF8.self)), tokens)
      XCTAssertLessThanOrEqual(output["items"]!.array!.count, 5)
      XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("�"))
    }
    var large = rememberInput("Large detail")
    large["content"] = .string(String(repeating: "😀", count: 8000))
    let saved = try result("remember", large)
    let expanded = try result(
      "expand", ["refs": .array([saved["ref"]!]), "max_tokens": .number(256)])
    XCTAssertEqual(expanded["status"], .string("omitted"))
    XCTAssertEqual(try store.record(try ref(saved).id)?.detail.utf8.count, 32000)
  }
  func testMigrationFailureRollsBackAndReopensWithoutLosingHistory() throws {
    let saved = try result("remember", rememberInput())
    try store.db.run("PRAGMA user_version=2")
    // Fail decoding after the index delete inside the migration transaction.
    let original = try store.db.run("SELECT json FROM records").first!["json"]!
    try store.db.run("UPDATE records SET json='not-json'")
    service = nil
    store = nil
    XCTAssertThrowsError(try Store(locations))
    let db = try Database(locations.file("memopier.sqlite"))
    XCTAssertEqual(try db.run("PRAGMA user_version").first?["user_version"], "2")
    XCTAssertEqual(try db.run("SELECT * FROM versions").count, 2)
    XCTAssertEqual(try db.run("SELECT * FROM memory_search").count, 1)
    try db.run("UPDATE records SET json=?", [original])
    store = try Store(locations)
    XCTAssertEqual(try store.db.run("PRAGMA user_version").first?["user_version"], "3")
    XCTAssertEqual(try store.db.run("SELECT * FROM memory_requests").count, 1)
    XCTAssertEqual(try store.record(try ref(saved).id)?.version, 2)
  }
}
