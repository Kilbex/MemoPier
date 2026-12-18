import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class NextStageTests: FixtureTest {
  func setupProject(_ name: String = "next") throws -> (URL, ProjectManager, ManagedProject, MemoryConnection) {
    let repo = try repository(name)
    let manager = ProjectManager(locations: locations)
    let project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    return (repo, manager, project, MemoryConnection(locations: locations, path: repo.path,
      actor: "codex", project: project.id, profile: .agent))
  }
  func initialize(_ connection: MemoryConnection, client: String = "codex-cli") throws {
    let mcp = MemoryMCP(connection)
    let response = mcp.handle(try Wire.encode(MemoryJSON.object([
      "jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"),
      "params": .object(["protocolVersion": .string("2025-11-25"), "capabilities": .object([:]),
        "clientInfo": .object(["name": .string(client), "version": .string("fixture")])])
    ])))
    XCTAssertNotNil(response?["result"])
  }
  func save(_ connection: MemoryConnection, _ summary: String) throws -> String {
    let response = connection.execute(MemoryRequest(operation: "remember", parameters: [
      "summary": .string(summary), "kind": .string("fact"), "evidence": .string("Fixture verified output.")]))
    XCTAssertTrue(response.ok, "\(response)")
    return try XCTUnwrap(response.result?["text"]?.string?.split(separator: " ").first { $0.hasPrefix("mem_") }).description
  }
  func testMeasuredSessionUsageAndReturnedReferences() throws {
    let (_, manager, project, connection) = try setupProject()
    try initialize(connection)
    let ref = try save(connection, "Release package signing procedure")
    XCTAssertTrue(connection.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("release signing")])).ok)
    XCTAssertTrue(connection.execute(MemoryRequest(operation: "expand", parameters: ["refs": .array([.string(ref)])])).ok)
    XCTAssertTrue(connection.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("nonexistentword")])).ok)
    let usage = try manager.usage(project.id)
    XCTAssertEqual(usage["sessions"]?["opened"], .number(1))
    XCTAssertEqual(usage["sessions"]?["with_recall"], .number(1))
    XCTAssertEqual(usage["sessions"]?["with_save"], .number(1))
    XCTAssertEqual(usage["recall"]?["total"], .number(2))
    XCTAssertEqual(usage["recall"]?["followed_by_expand"], .number(1))
    XCTAssertEqual(usage["recall"]?["none"], .number(1))
    XCTAssertEqual(usage["memories"]?["returned_distinct"], .number(1))
  }
  func testConnectionsKeepClientsSeparately() throws {
    let (repo, manager, project, first) = try setupProject()
    try initialize(first)
    let second = MemoryConnection(locations: locations, path: repo.path, actor: "codex", project: project.id, profile: .agent)
    try initialize(second, client: "Codex Desktop")
    XCTAssertEqual(try manager.connections(project.id).count, 2)
  }
  func testWeakMatchIsExplicitAndDated() throws {
    let (_, _, _, connection) = try setupProject()
    let beforeDate = AgentSurface.date(Date().timeIntervalSince1970)
    _ = try save(connection, "Release signing certificate")
    let afterDate = AgentSurface.date(Date().timeIntervalSince1970)
    let response = connection.execute(MemoryRequest(operation: "recall", parameters: [
      "query": .string("kubernetes ingress certificate rotation helm chart")]))
    let text = try XCTUnwrap(response.result?["text"]?.string)
    XCTAssertTrue(text.hasPrefix("No project memory clearly matches"), text)
    XCTAssertTrue(text.contains("Weak match ("), text)
    XCTAssertTrue(text.contains(beforeDate) || text.contains(afterDate), text)
  }
  func testActivityPaginationInstanceAndOldRows() throws {
    let (_, manager, project, first) = try setupProject()
    try initialize(first)
    let ref = try save(first, "Signing packages")
    _ = first.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("signing")]))
    _ = first.execute(MemoryRequest(operation: "expand", parameters: ["refs": .array([.string(ref)])]))
    let page = try manager.activity(project.id, limit: 2)
    XCTAssertEqual(page["more"], .bool(true))
    let rest = try manager.activity(project.id, after: Int(page["after"]!.number!), limit: 500)
    let events = (page["items"]?.array ?? []) + (rest["items"]?.array ?? [])
    XCTAssertEqual(Set(events.compactMap { $0["instance"]?.string }), [String(first.instanceID)])
    XCTAssertEqual(events.filter { $0["operation"] == .string("session.open") }.count, 1)
    XCTAssertEqual(events.filter { $0["operation"] == .string("read.expand") }.count, 1)
    let second = MemoryConnection(locations: locations, path: project.root, actor: "codex", project: project.id)
    XCTAssertNotEqual(first.instanceID, second.instanceID)
    XCTAssertThrowsError(try manager.activity(project.id, limit: 501))
    XCTAssertThrowsError(try manager.usage(project.id, days: 91))
    XCTAssertEqual(try manager.usage(project.id, excludeClients: ["codex-cli"])["recalls"], .number(0))
    // Old rows remain readable and are explicitly unmeasured.
    try first.withPolicy {
      let store = try Store(Locations(home: locations.home, data: URL(fileURLWithPath: project.store)), access: first.managedAccess)
      let service = try MemoryService(store: store, workspace: project.id, actor: "codex", path: project.root)
      try service.audit("read.recall", detail: .object(["query": .string("old"), "result_count": .number(1)]))
    }
    XCTAssertEqual(try manager.usage(project.id)["recall"]?["unmeasured"], .number(1))
  }
  func testResolveGitCallsDoNotScaleWithRegistrations() throws {
    #if DEBUG
    let (repo, manager, _, _) = try setupProject()
    let outside = try repository("outside")
    _ = try manager.register(root: repository("second").path)
    func count(_ path: String) throws -> Int {
      let before = Run.gitInvocationCount
      _ = try manager.locked { try manager.resolve(path) }
      return Run.gitInvocationCount - before
    }
    let inside = try count(repo.path), unrelated = try count(outside.path)
    for i in 2..<40 { _ = try manager.register(root: repository("registered-\(i)").path) }
    XCTAssertEqual(try count(repo.path), inside)
    XCTAssertEqual(try count(outside.path), unrelated)
    #else
    throw XCTSkip("Requires DEBUG Run.gitInvocationCount instrumentation")
    #endif
  }
  func testTierParserRoundTripsAllShapesAndRejectsLegacy() throws {
    let (_, _, _, connection) = try setupProject()
    let ref = try save(connection, "Release signing certificate")
    for (query, strong, weak) in [("release signing", 1, 0), ("kubernetes ingress certificate rotation helm chart", 0, 1), ("unheardword", 0, 0)] {
      let result = connection.execute(MemoryRequest(operation: "recall", parameters: ["query": .string(query)]))
      let parsed = AgentSurface.parseRecallText(try XCTUnwrap(result.result?["text"]?.string))
      XCTAssertEqual(parsed.strong, strong); XCTAssertEqual(parsed.weak, weak)
      XCTAssertEqual(parsed.refs, strong + weak > 0 ? [ref] : [])
    }
    XCTAssertEqual(AgentSurface.parseRecallText("1 project memory for old:\n- mem_abc@2 · fact · codex\n  Old result").strong, -1)
    XCTAssertEqual(RecallClassifier(query: "the and", total: 1, frequencies: [:]).terms, ["the", "and"])
    XCTAssertTrue(RecallClassifier(query: "签名证书", total: 1, frequencies: [:]).strong(title: "签名证书", body: ""))
  }

  func testMonorepoResolutionAlsoHasConstantGitCost() throws {
    #if DEBUG
    let repo = try repository("mono-scale")
    let manager = ProjectManager(locations: locations)
    let outside = repo.appendingPathComponent("unregistered")
    try IO.mkdir(outside)
    func add(_ i: Int) throws {
      let folder = repo.appendingPathComponent("packages/p\(i)")
      try IO.mkdir(folder); _ = try manager.register(root: folder.path)
    }
    try add(0); try add(1)
    func cost() throws -> Int {
      let before = Run.gitInvocationCount
      XCTAssertNil(try manager.locked { try manager.resolve(outside.path) })
      return Run.gitInvocationCount - before
    }
    let two = try cost()
    for i in 2..<40 { try add(i) }
    XCTAssertEqual(try cost(), two)
    #else
    throw XCTSkip("Requires DEBUG Run.gitInvocationCount instrumentation")
    #endif
  }
  func testBriefBusyAuditIsFailOpenAndPreservesOutput() throws {
    let (repo, _, project, _) = try setupProject()
    let expected = MemoryCommand.briefOutput(format: "codex-hook", actor: "codex", project: project.id, cwd: repo.path,
      readOnly: false, locations: locations, budget: 0.15)
    let lock = try FileLock(URL(fileURLWithPath: project.store + "/store.lock"))
    let start = Date()
    let busy = MemoryCommand.briefOutput(format: "codex-hook", actor: "codex", project: project.id, cwd: repo.path,
      readOnly: false, locations: locations, budget: 0.15)
    XCTAssertEqual(busy, expected)
    XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    withExtendedLifetime(lock) {}
  }

}
