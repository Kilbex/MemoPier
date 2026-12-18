import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class MemoryListingRegressionTests: AgentMemoryFixture {
  func testListingExcludesUnsafeLegacyMemoriesBeforeCountingAndPaging() throws {
    let first = MemoryRecord(workspace: workspace, statement: "First safe memory")
    var second = MemoryRecord(workspace: workspace, statement: "Second safe memory")
    second.updated = first.updated - 1
    var unsafeText = MemoryRecord(workspace: workspace, statement: "password=fixture-secret")
    unsafeText.updated = first.updated + 2
    var unsafeMetadata = MemoryRecord(workspace: workspace, statement: "Unsafe author")
    unsafeMetadata.createdBy = "password=fixture-author-secret"
    unsafeMetadata.updated = first.updated + 1
    for record in [first, second, unsafeText, unsafeMetadata] {
      try store.save(record, expected: nil)
    }

    let page = try result("list", ["limit": .number(1)])
    XCTAssertEqual(page["total"], .number(2))
    XCTAssertEqual(try items(page).map(ref), [service.reference(first)])
    XCTAssertEqual(page["next_offset"], .number(1))
    let next = try result("list", ["offset": .number(1), "limit": .number(1)])
    XCTAssertEqual(try items(next).map(ref), [service.reference(second)])
    XCTAssertEqual(next["next_offset"], .null)
    XCTAssertFalse(
      String(decoding: try Wire.encode(page), as: UTF8.self).contains("fixture-secret"))
    // Unsafe history remains stored, but does not become readable through listing.
    XCTAssertEqual(try count("records"), 4)
  }

  func testListBudgetIncludesPaginationForEmptyPartialAndFinalPages() throws {
    try assertBounded(result("list"))
    _ = try approved("First listed memory")
    _ = try approved("Second listed memory")
    let first = try result("list", ["limit": .number(1)])
    try assertBounded(first)
    XCTAssertEqual(first["next_offset"], .number(1))
    let last = try result("list", ["limit": .number(1), "offset": .number(1)])
    try assertBounded(last)
    XCTAssertEqual(last["next_offset"], .null)

    let tightBytes = try XCTUnwrap(first["budget"]?["result_bytes"]?.number)
    let response = service.execute(
      MemoryRequest(
        operation: "list", parameters: ["limit": .number(1), "max_bytes": .number(tightBytes)]))
    if response.ok {
      try assertBounded(XCTUnwrap(response.result))
    } else {
      XCTAssertEqual(response.error?.code, "budget_too_small")
    }
  }
}

final class WorktreeScopeRegressionTests: FixtureTest {
  func testLegacySubdirectoryWorktreeIdentitiesRemainReadableAtTheirLaunchFolder() throws {
    let repo = try repository("legacy-scope")
    let nested = repo.appendingPathComponent("Sources")
    try IO.mkdir(nested)
    do {
      let store = try Store(locations)
      let workspace = try Identity(store).resolve(repo.path, persistent: true).workspace
      let identities = try [
        XCTUnwrap(Wire.persistentIdentity(nested.path)), XCTUnwrap(Wire.fileIdentity(nested.path)),
      ]
      for (index, identity) in identities.enumerated() {
        var record = MemoryRecord(workspace: workspace, statement: "Legacy cache rule \(index)")
        record.applicability = MemoryApplicability(scope: "worktree", worktree: identity)
        try store.save(record, expected: nil)
      }
    }
    let reader = MemoryConnection(locations: locations, path: nested.path, actor: "codex")
    let recalled = reader.execute(
      MemoryRequest(operation: "search", parameters: ["query": .string("cache")]))
    XCTAssertTrue(recalled.ok, recalled.error?.message ?? "")
    XCTAssertEqual(recalled.result?["items"]?.array?.count, 2)
  }

  func testManagedWorktreeScopeKeepsTheSelectedSubprojectIdentity() throws {
    let repo = try repository("managed-scope")
    let selected = repo.appendingPathComponent("packages/app")
    let nested = selected.appendingPathComponent("Sources")
    try IO.mkdir(nested)
    let manager = ProjectManager(locations: locations)
    let project = try manager.setEnabled(manager.register(root: selected.path).id, enabled: true)
    let writer = MemoryConnection(
      locations: locations, path: nested.path, actor: "claude-code",
      project: MemoryConnection.automatic,
      profile: .agent)
    var input = agentInput("The managed cache is worktree-local")
    input["scope"] = .string("worktree")
    let saved = writer.execute(MemoryRequest(operation: "remember", parameters: input))
    XCTAssertTrue(saved.ok, saved.error?.message ?? "")
    let reference = try AgentSurface.parse(XCTUnwrap(agentRefs(saved).first))
    let reader = MemoryConnection(
      locations: locations, path: selected.path, actor: "codex", project: project.id)
    let expanded = reader.execute(
      MemoryRequest(operation: "expand", parameters: ["refs": try .value([reference])]))
    XCTAssertTrue(expanded.ok, expanded.error?.message ?? "")
    XCTAssertEqual(
      expanded.result?["items"]?.array?.first?["applicability"]?["worktree"],
      .string(try XCTUnwrap(Wire.persistentIdentity(selected.path))))
    XCTAssertEqual(expanded.result?["items"]?.array?.first?["current_eligible"], .bool(true))
  }

  func testStandaloneWorktreeScopeIsSharedBySubdirectoriesButNotOtherWorktrees() throws {
    let repo = try repository("scope")
    let nested = repo.appendingPathComponent("Sources/Feature")
    try IO.mkdir(nested)
    let writer = MemoryConnection(
      locations: locations, path: nested.path, actor: "claude-code", profile: .agent)
    var input = agentInput("The local cache lives in the blue directory")
    input["scope"] = .string("worktree")
    let saved = writer.execute(MemoryRequest(operation: "remember", parameters: input))
    XCTAssertTrue(saved.ok, saved.error?.message ?? "")
    let refs = agentRefs(saved)
    XCTAssertEqual(refs.count, 1)

    for path in [repo.path, repo.appendingPathComponent("Sources").path, nested.path] {
      let reader = MemoryConnection(
        locations: locations, path: path, actor: "codex", profile: .agent)
      let recalled = reader.execute(
        MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))
      XCTAssertTrue(recalled.ok, recalled.error?.message ?? "")
      XCTAssertEqual(agentRefs(recalled), refs, path)
    }
    let linked = root.appendingPathComponent("linked")
    XCTAssertNotNil(Run.git(repo.path, ["worktree", "add", "--detach", linked.path]))
    let elsewhere = MemoryConnection(
      locations: locations, path: linked.path, actor: "codex", profile: .agent)
    let recalled = elsewhere.execute(
      MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))
    XCTAssertTrue(recalled.ok, recalled.error?.message ?? "")
    XCTAssertTrue(agentRefs(recalled).isEmpty)
  }
}
