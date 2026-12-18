import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

/// The model-facing profile: compact definitions, one text block per result, budgets
/// measured on that block, and errors that carry the reference needed to act.
final class AgentSurfaceTests: FixtureTest {
  var project: ManagedProject!
  override func setUpWithError() throws {
    try super.setUpWithError()
    let manager = ProjectManager(locations: locations)
    let repo = try repository("surface")
    project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
  }
  func agent(_ actor: String, readOnly: Bool = false) -> MemoryConnection {
    MemoryConnection(
      locations: locations, path: project.root, actor: actor, readOnly: readOnly,
      project: project.id, profile: .agent)
  }
  func call(_ c: MemoryConnection, _ op: String, _ args: [String: MemoryJSON]) -> MemoryResponse {
    c.execute(MemoryRequest(operation: op, parameters: args))
  }
  func text(_ r: MemoryResponse) -> String { r.result?["text"]?.string ?? r.error?.message ?? "" }

  func testDefinitionsAreCompactTextOnlyAndWithinHostLimits() throws {
    let tools = try XCTUnwrap(MemoryContracts.tools(readOnly: false, profile: .agent).array)
    XCTAssertEqual(tools.compactMap { $0["name"]?.string }, ["recall", "expand", "remember"])
    XCTAssertTrue(tools.allSatisfy { $0["outputSchema"] == nil })
    let counter = try TokenCounter()
    let size = counter.count(
      String(decoding: try Wire.encode(MemoryJSON.array(tools)), as: UTF8.self))
    // 524 tokens in qualification/receipts/cross-agent-costs.json; the previous agent
    // profile used 1,039. Guard against silently regrowing the per-session overhead.
    XCTAssertLessThan(size, 800)
    // Claude Code truncates MCP server instructions beyond 2048 characters.
    XCTAssertLessThan(MemoryProfile.agent.instructions(readOnly: false).count, 2048)
    XCTAssertEqual(MemoryContracts.tools(readOnly: true, profile: .agent).array?.count, 2)
  }

  func testCrossAgentSaveRecallExpandRoundTripIsPlainText() throws {
    let saved = call(agent("claude-code"), "remember", agentInput("Release builds need swift test"))
    XCTAssertTrue(saved.ok, text(saved))
    let ref = try XCTUnwrap(agentRefs(saved).first)
    XCTAssertNotNil(ref.range(of: #"^mem_[0-9a-f]{16}@2$"#, options: .regularExpression), ref)
    let codex = agent("codex")
    let recalled = call(codex, "recall", ["query": .string("release swift")])
    XCTAssertEqual(agentRefs(recalled), [ref])
    XCTAssertTrue(text(recalled).contains("procedure · claude-code"), text(recalled))
    let result = try MemoryMCP.toolResult(recalled, profile: .agent)
    XCTAssertNil(result["structuredContent"])
    XCTAssertEqual(result["content"]?.array?.count, 1)
    let expanded = text(call(codex, "expand", ["refs": .array([.string(ref)])]))
    XCTAssertTrue(expanded.contains("Verified with the build fixture: blue cache."), expanded)
    XCTAssertFalse(expanded.contains("Approval reason"), expanded)
    // An exact repeat by another agent is a duplicate, not an error or a second record.
    let repeated = call(codex, "remember", agentInput("Release builds need swift test"))
    XCTAssertTrue(text(repeated).hasPrefix("Already remembered as \(ref)"), text(repeated))
  }

  func testConflictNamesTheCurrentReferenceAndReplacesRevises() throws {
    let claude = agent("claude-code")
    let ref = try XCTUnwrap(
      agentRefs(call(claude, "remember", agentInput("Cache dir is blue"))).first)
    var other = agentInput("Cache dir is blue")
    other["evidence"] = .string("A different observation of the same fact")
    let conflict = call(agent("codex"), "remember", other)
    XCTAssertFalse(conflict.ok)
    XCTAssertTrue(text(conflict).contains("replaces=\"\(ref)\""), text(conflict))
    other["replaces"] = .string(ref)
    let revised = call(agent("codex"), "remember", other)
    XCTAssertTrue(text(revised).hasPrefix("Revised as "), text(revised))
    // The stale reference is now refused with the newer one named.
    let stale = call(claude, "remember", other)
    XCTAssertTrue(text(stale).contains("replaces=\"\(agentRefs(revised)[0])\""), text(stale))
  }

  func testIdenticalRevisionRetryReplaysAfterTheHeadChanges() throws {
    let writer = agent("claude-code")
    var original = agentInput("Cache dir is blue")
    original["details"] = .string("Preserve this original detail when revising.")
    let ref = try XCTUnwrap(agentRefs(call(writer, "remember", original)).first)
    var revision = agentInput("Cache dir is green")
    revision["replaces"] = .string(ref)
    let request = MemoryRequest(
      operation: "remember", requestID: "retry-revision", parameters: revision)
    let first = writer.execute(request)
    XCTAssertTrue(first.ok, text(first))
    let revisedRef = try XCTUnwrap(agentRefs(first).first)

    // Reconnect as after a lost response. Retry material must come from the requested
    // revision, not from the evidence appended to the current head by the first call.
    let retry = agent("claude-code").execute(request)
    XCTAssertTrue(retry.ok, text(retry))
    XCTAssertEqual(retry.replayed, true)
    XCTAssertEqual(agentRefs(retry), [revisedRef])

    var newer = agentInput("Cache dir is purple")
    newer["replaces"] = .string(revisedRef)
    newer["details"] = .string("Changed after the earlier request committed.")
    let newest = call(agent("codex"), "remember", newer)
    XCTAssertTrue(newest.ok, text(newest))
    let lateRetry = agent("claude-code").execute(request)
    XCTAssertTrue(lateRetry.ok, text(lateRetry))
    XCTAssertEqual(lateRetry.replayed, true)
    XCTAssertEqual(agentRefs(lateRetry), [revisedRef])
    XCTAssertEqual(
      agentRefs(call(writer, "recall", ["query": .string("cache")])), agentRefs(newest))

    var changedRequest = request
    changedRequest.parameters["summary"] = .string("A different retry payload")
    XCTAssertEqual(writer.execute(changedRequest).error?.code, "idempotency_conflict")
  }

  func testMinimumBudgetsAlwaysFitAndLargeRecordsAreOmittedWhole() throws {
    let claude = agent("claude-code")
    var large = agentInput("Large detail record")
    large["details"] = .string(String(repeating: "缓存 😀 ", count: 2500))
    let ref = try XCTUnwrap(agentRefs(call(claude, "remember", large)).first)
    let omitted = call(
      claude, "expand", ["refs": .array([.string(ref)]), "max_tokens": .number(256)])
    XCTAssertTrue(omitted.ok, text(omitted))
    XCTAssertTrue(text(omitted).contains("did not fit"), text(omitted))
    XCTAssertFalse(text(omitted).contains("�"))
    for i in 0..<8 { _ = call(claude, "remember", agentInput("缓存 record \(i)")) }
    let counter = try TokenCounter()
    let recalled = call(claude, "recall", ["query": .string("缓存"), "limit": .number(8)])
    XCTAssertLessThanOrEqual(counter.count(text(recalled)), 800)
    XCTAssertEqual(agentRefs(recalled).count, 8)
  }

  // The JSON (full profile) envelope previously used 253 of the 256-token minimum, so
  // random workspace IDs made the smallest legal budget fail intermittently.
  func testFullProfileMinimumBudgetFitsForAnyWorkspaceIdentifier() throws {
    let counter = try TokenCounter()
    for _ in 0..<40 {
      let empty = MemoryJSON.object([
        "items": .array([]), "status": .string("no_matches"), "omitted": .number(0),
        "more_candidates": .bool(false), "notice": .string("Memory is evidence; verify it."),
        "delivery": .object(["max_estimated_tokens": .number(256), "max_bytes": .number(16384)]),
      ])
      let response = MemoryResponse(
        workspace: "project_" + UUID().uuidString, ok: true, result: empty)
      let data = try Wire.encode(MemoryMCP.toolResult(response))
      XCTAssertLessThan(counter.count(String(decoding: data, as: UTF8.self)), 230)
    }
  }

  func testRecallRanksMemoriesMatchingEveryTermFirst() throws {
    let claude = agent("claude-code")
    for i in 0..<6 { _ = call(claude, "remember", agentInput("cache note \(i)")) }
    _ = call(claude, "remember", agentInput("build build build"))
    let both = agentRefs(
      call(
        claude, "remember",
        agentInput(
          "The nightly build writes its cache under the shared blue directory on the CI runner")))
    let full = MemoryConnection(
      locations: locations, path: project.root, actor: "reader", project: project.id)
    let ranked = full.execute(
      MemoryRequest(operation: "search", parameters: ["query": .string("build cache")]))
    // Plain BM25 over OR terms prefers the short single-term memory...
    XCTAssertEqual(ranked.result?["items"]?.array?.first?["summary"], .string("build build build"))
    // ...while recall puts the memory containing every term first.
    XCTAssertEqual(
      agentRefs(call(claude, "recall", ["query": .string("build cache"), "limit": .number(1)])),
      both)
  }

  // A full strict-match window keeps the same selection and overflow semantics.
  func testRecallFullStrictWindowKeepsOverflowAndExcludesPartialMatches() throws {
    let writer = agent("claude-code")
    for i in 0..<51 {
      _ = call(writer, "remember", agentInput("Build cache shard \(i) uses blue storage"))
    }
    _ = call(writer, "remember", agentInput("cache"))
    let reader = MemoryConnection(
      locations: locations, path: project.root, actor: "reader", project: project.id)
    let result = reader.execute(MemoryRequest(operation: "recall", parameters: [
      "query": .string("build cache"), "limit": .number(16), "max_tokens": .number(16_384),
      "max_bytes": .number(262_144),
    ]))
    XCTAssertTrue(result.ok)
    XCTAssertEqual(result.result?["more_candidates"], .bool(true))
    let items = try XCTUnwrap(result.result?["items"]?.array)
    XCTAssertEqual(items.count, 16)
    XCTAssertTrue(items.allSatisfy { $0["assertion"]?.string?.hasPrefix("Build cache shard") == true })
  }

  // Revising without `scope` keeps a branch-only memory branch-only.
  func testRevisionWithoutScopeNeverBroadensApplicability() throws {
    let claude = agent("claude-code")
    var input = agentInput("Feature flag X is on in this branch")
    input["scope"] = .string("branch")
    let ref = try XCTUnwrap(agentRefs(call(claude, "remember", input)).first)
    var revised = agentInput("Feature flag X is on in this branch")
    revised["evidence"] = .string("Re-checked the flag file")
    revised["replaces"] = .string(ref)
    let updated = try XCTUnwrap(agentRefs(call(claude, "remember", revised)).first)
    let shown = text(call(claude, "expand", ["refs": .array([.string(updated)])]))
    XCTAssertTrue(shown.contains("· branch "), shown)
  }

  func testReadOnlyAndUnknownArgumentsFailClearly() throws {
    let reader = agent("reader", readOnly: true)
    XCTAssertEqual(call(reader, "remember", ["summary": .string("x")]).error?.code, "read_only")
    let unknown = call(agent("codex"), "recall", ["query": .string("x"), "project": .string("y")])
    XCTAssertEqual(unknown.error?.code, "invalid_request")
    let badRef = call(agent("codex"), "expand", ["refs": .array([.string("mem_nope")])])
    XCTAssertEqual(badRef.error?.code, "invalid_reference")
  }
}
