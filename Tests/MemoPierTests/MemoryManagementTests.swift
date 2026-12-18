import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

/// Herdway's Memories panel: View (list), Search, Edit, Disable/restore and Source.
final class MemoryManagementTests: FixtureTest {
  var project: ManagedProject!
  override func setUpWithError() throws {
    try super.setUpWithError()
    let manager = ProjectManager(locations: locations)
    let repo = try repository("managed")
    project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
  }
  func connection(_ actor: String, _ profile: MemoryProfile = .full) -> MemoryConnection {
    MemoryConnection(
      locations: locations, path: project.root, actor: actor, project: project.id,
      profile: profile)
  }
  func ok(
    _ c: MemoryConnection, _ op: String, _ args: [String: MemoryJSON] = [:],
    file: StaticString = #filePath, line: UInt = #line
  ) throws -> MemoryJSON {
    let r = c.execute(MemoryRequest(operation: op, requestID: UUID().uuidString, parameters: args))
    XCTAssertTrue(r.ok, "\(op): \(r.error?.message ?? "")", file: file, line: line)
    return try XCTUnwrap(r.result, file: file, line: line)
  }
  func recallText(_ query: String) -> String {
    connection("codex", .agent).execute(
      MemoryRequest(operation: "recall", parameters: ["query": .string(query)])
    ).result?["text"]?.string ?? ""
  }

  func testListFiltersBySourceAndStateNewestFirst() throws {
    _ = connection("claude-code", .agent).execute(
      MemoryRequest(operation: "remember", parameters: agentInput("Claude learned the cache rule")))
    _ = connection("codex", .agent).execute(
      MemoryRequest(operation: "remember", parameters: agentInput("Codex learned the deploy rule")))
    var draft = agentInput("Codex draft idea")
    draft["draft"] = .bool(true)
    _ = connection("codex", .agent).execute(MemoryRequest(operation: "remember", parameters: draft))
    let user = connection(MemoryService.userActor)
    _ = try ok(user, "remember", rememberInput("User states the release owner is Alex"))
    let all = try ok(user, "list")
    XCTAssertEqual(all["total"], .number(4))
    let items = try XCTUnwrap(all["items"]?.array)
    XCTAssertEqual(items.first?["summary"], .string("User states the release owner is Alex"))
    XCTAssertEqual(items.first?["approval"], .string("user_approved"))
    XCTAssertEqual(items.first?["state"], .string("approved"))
    let codex = try ok(user, "list", ["authors": .array([.string("codex")])])
    XCTAssertEqual(codex["total"], .number(2))
    let drafts = try ok(user, "list", ["states": .array([.string("candidate")])])
    XCTAssertEqual(drafts["items"]?.array?.first?["recalled"], .bool(false))
    let found = try ok(
      user, "search", ["query": .string("rule"), "authors": .array([.string("claude-code")])])
    XCTAssertEqual(found["items"]?.array?.count, 1)
  }

  func testUserEditApprovesWithAttributionAndAgentsSeeTheChange() throws {
    let saved = connection("claude-code", .agent).execute(
      MemoryRequest(operation: "remember", parameters: agentInput("Deploys run on Fridays")))
    let ref = try XCTUnwrap(agentRefs(saved).first)
    let parsed = try AgentSurface.parse(ref)
    let user = connection(MemoryService.userActor)
    let edited = try ok(
      user, "edit",
      [
        "id": .string(parsed.id), "expected_version": .number(Double(parsed.version)),
        "summary": .string("Deploys run on Thursdays"),
      ])
    XCTAssertEqual(edited["authority"], .string("human"))
    XCTAssertEqual(edited["author"], .string("claude-code"))
    let text = recallText("deploys")
    XCTAssertTrue(text.contains("Deploys run on Thursdays"), text)
    XCTAssertTrue(text.contains("claude-code · approved by user"), text)
    // An agent repeating the replaced wording learns the memory changed and where it is now.
    let stale = connection("claude-code", .agent).execute(
      MemoryRequest(operation: "remember", parameters: agentInput("Deploys run on Fridays")))
    XCTAssertFalse(stale.ok)
    XCTAssertTrue(
      (stale.error?.message ?? "").contains("@\(parsed.version + 1)"), stale.error?.message ?? "")
    // A stale edit is a conflict, never a silent overwrite.
    let conflict = user.execute(
      MemoryRequest(
        operation: "edit", requestID: "stale",
        parameters: [
          "id": .string(parsed.id), "expected_version": .number(Double(parsed.version)),
          "summary": .string("Lost update"),
        ]))
    XCTAssertEqual(conflict.error?.code, "version_conflict")
  }

  func testDisableHidesFromAgentsAndRestoreBringsItBack() throws {
    let user = connection(MemoryService.userActor)
    let saved = try ok(user, "remember", rememberInput("Staging uses port 8443"))
    let ref = try XCTUnwrap(saved["ref"])
    XCTAssertTrue(recallText("staging").contains("Staging uses port 8443"))
    let retired = try ok(
      user, "retire",
      ["id": ref["id"]!, "expected_version": ref["version"]!, "reason": .string("Disabled")])
    XCTAssertEqual(recallText("staging"), "No project memory matches \"staging\".\nIf you establish the answer, remember it for the next agent.")
    let listed = try ok(user, "list", ["states": .array([.string("retired")])])
    XCTAssertEqual(listed["items"]?.array?.first?["recalled"], .bool(false))
    let restored = try ok(
      user, "restore", ["id": ref["id"]!, "expected_version": retired["ref"]!["version"]!])
    XCTAssertEqual(restored["state"], .string("approved"))
    XCTAssertTrue(recallText("staging").contains("Staging uses port 8443"))
    // Every step stayed in immutable history.
    let history = try ok(user, "timeline", ["id": ref["id"]!])
    XCTAssertEqual(
      history["items"]?.array?.compactMap { $0["event"]?["operation"]?.string },
      ["remember.propose", "remember.publish", "retire", "restore"])
  }
}
