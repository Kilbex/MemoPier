import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

class AgentMemoryFixture: FixtureTest {
  var store: Store!
  var service: MemoryService!
  var workspace: String!

  override func setUpWithError() throws {
    try super.setUpWithError()
    store = try Store(locations)
    workspace = try Identity(store).resolve(repository("agent-project").path).workspace
    service = try MemoryService(store: store, workspace: workspace, actor: "author-agent")
  }
  override func tearDownWithError() throws {
    service = nil
    store = nil
    try super.tearDownWithError()
  }
  func result(
    _ operation: String, _ parameters: [String: MemoryJSON] = [:],
    requestID: String = UUID().uuidString, using other: MemoryService? = nil,
    file: StaticString = #filePath, line: UInt = #line
  ) throws -> MemoryJSON {
    let response = (other ?? service).execute(
      MemoryRequest(
        operation: operation, requestID: requestID, parameters: parameters))
    XCTAssertTrue(
      response.ok, "\(response.error?.code ?? "") \(response.error?.message ?? "")", file: file,
      line: line)
    return try XCTUnwrap(response.result, file: file, line: line)
  }
  func failure(
    _ operation: String, _ parameters: [String: MemoryJSON], code: String,
    requestID: String = UUID().uuidString, using other: MemoryService? = nil,
    file: StaticString = #filePath, line: UInt = #line
  ) {
    let response = (other ?? service).execute(
      MemoryRequest(
        operation: operation, requestID: requestID, parameters: parameters))
    XCTAssertFalse(response.ok, file: file, line: line)
    XCTAssertEqual(response.error?.code, code, file: file, line: line)
  }
  func ref(_ value: MemoryJSON) throws -> MemoryReference {
    try MemoryParameters.reference(XCTUnwrap(value["ref"]))
  }
  func refs(_ refs: MemoryReference...) throws -> MemoryJSON { try .value(refs) }
  func source(_ content: String = "Fixture observed the build running successfully.") throws
    -> MemoryReference
  {
    try ref(
      result("source.put", ["content": .string(content), "session_id": .string("session-a")]))
  }
  func candidate(
    _ summary: String, content: String = "", evidence: MemoryReference? = nil,
    extra: [String: MemoryJSON] = [:]
  ) throws -> MemoryReference {
    var parameters: [String: MemoryJSON] = [
      "summary": .string(summary), "content": .string(content),
      "evidence": try refs(evidence ?? source()), "session_id": .string("session-a"),
    ]
    parameters.merge(extra) { _, new in new }
    return try ref(result("propose", parameters))
  }
  func approved(_ summary: String, content: String = "", extra: [String: MemoryJSON] = [:]) throws
    -> MemoryReference
  {
    let pending = try candidate(summary, content: content, extra: extra)
    return try ref(
      result(
        "review",
        [
          "id": .string(pending.id), "expected_version": .number(Double(pending.version)),
          "decision": .string("approve"), "reason": .string("Checked the captured evidence."),
        ]))
  }
  func items(_ value: MemoryJSON) throws -> [MemoryJSON] { try XCTUnwrap(value["items"]?.array) }
  func count(_ table: String) throws -> Int {
    Int(try store.db.run("SELECT count(*) AS n FROM \(table)").first!["n"]!)!
  }
  func assertBounded(_ value: MemoryJSON, file: StaticString = #filePath, line: UInt = #line) throws
  {
    let data = try Wire.encode(value)
    let budget = try XCTUnwrap(value["budget"], file: file, line: line)
    let tokens = try TokenCounter().count(String(decoding: data, as: UTF8.self))
    XCTAssertLessThanOrEqual(data.count, Int(budget["max_bytes"]!.number!), file: file, line: line)
    XCTAssertLessThanOrEqual(tokens, Int(budget["max_tokens"]!.number!), file: file, line: line)
    XCTAssertEqual(data.count, Int(budget["result_bytes"]!.number!), file: file, line: line)
    if let reported = budget["result_tokens"]?.number {
      XCTAssertEqual(tokens, Int(reported), file: file, line: line)
    }
    let counts = try XCTUnwrap(value["counts"], file: file, line: line)
    let total = ["returned", "omitted_item_limit", "omitted_byte_budget", "omitted_token_budget"]
      .reduce(0) { $0 + Int(counts[$1]!.number!) }
    XCTAssertEqual(total, Int(counts["candidates"]!.number!), file: file, line: line)
  }
}

final class AgentMemoryLifecycleTests: AgentMemoryFixture {
  func testObservationCandidateSelfApprovalAndProgressiveReads() throws {
    let observation = try ref(result("observe", ["summary": .string("Compiler observation")]))
    let pending = try candidate("Compiler candidate", evidence: observation)
    XCTAssertEqual(try items(result("search", ["query": .string("Compiler")])).count, 0)
    XCTAssertEqual(
      try items(
        result(
          "search",
          [
            "query": .string("Compiler"),
            "states": .array([.string("candidate"), .string("observation")]),
          ])
      ).count, 2)
    let approved = try ref(
      result(
        "review",
        [
          "id": .string(pending.id), "expected_version": .number(1),
          "decision": .string("approve"),
          "reason": .string("Self-reviewed against the observation."),
        ]))
    let search = try items(result("search", ["query": .string("Compiler")]))
    XCTAssertEqual(search.count, 1)
    XCTAssertEqual(try ref(search[0]), approved)
    XCTAssertNil(search[0]["content"])
    let full = try items(result("get", ["refs": refs(approved)]))[0]
    XCTAssertEqual(full["review"]?["actor"]?.string, "author-agent")
    XCTAssertEqual(full["state"]?.string, "approved")
    XCTAssertEqual(full["evidence"], try refs(observation))
    XCTAssertEqual(
      try result("workspace")["approval_policy"]?.string,
      "explicit_agent_approval_self_review_allowed")
    let history = try items(result("timeline", ["id": .string(pending.id)]))
    XCTAssertEqual(history.compactMap { $0["event"]?["operation"]?.string }, ["propose", "review"])
  }

  func testRevisionResetsApprovalAndKeepsExactHistory() throws {
    let old = try approved(
      "Original build instructions", content: "Use the recorded build command.")
    let revision = try ref(
      result(
        "revise",
        [
          "id": .string(old.id), "expected_version": .number(2),
          "summary": .string("Revised build instructions"), "evidence": refs(old),
        ]))
    XCTAssertEqual(revision.version, 3)
    XCTAssertEqual(try items(result("search", ["query": .string("build")])).count, 0)
    let history = try items(result("get", ["refs": refs(old, revision)]))
    XCTAssertEqual(history[0]["summary"]?.string, "Original build instructions")
    XCTAssertEqual(history[0]["current"]?["state"]?.string, "candidate")
    XCTAssertEqual(history[0]["current"]?["is_requested_revision"]?.bool, false)
    XCTAssertEqual(history[1]["review"]?["actor"], .null)
    failure(
      "review",
      [
        "id": .string(old.id), "expected_version": .number(2),
        "decision": .string("approve"), "reason": .string("Stale read"),
      ], code: "version_conflict")
    let rejected = try result(
      "review",
      [
        "id": .string(old.id), "expected_version": .number(3),
        "decision": .string("reject"), "reason": .string("Evidence was insufficient."),
      ])
    XCTAssertEqual(rejected["state"]?.string, "rejected")
    failure(
      "revise",
      [
        "id": .string(old.id), "expected_version": .number(4),
        "summary": .string("Try again"), "evidence": try refs(old),
      ], code: "invalid_transition")
  }

  func testRetryLedgerAtomicityAndActorScope() throws {
    let args: [String: MemoryJSON] = ["summary": .string("Stable retry")]
    let first = try result("observe", args, requestID: "retry-1")
    XCTAssertEqual(try result("observe", args, requestID: "retry-1"), first)
    XCTAssertEqual(try count("records"), 1)
    XCTAssertEqual(try count("memory_audit"), 1)
    failure(
      "observe", ["summary": .string("Changed retry")], code: "idempotency_conflict",
      requestID: "retry-1")
    XCTAssertEqual(try count("records"), 1)
    let other = try MemoryService(store: store, workspace: workspace, actor: "another-agent")
    let second = try result("observe", args, requestID: "retry-1", using: other)
    XCTAssertNotEqual(try ref(first), try ref(second))
    let readOnly = try MemoryService(
      store: store, workspace: workspace, actor: "author-agent", readOnly: true)
    failure("observe", args, code: "read_only", requestID: "retry-1", using: readOnly)
    XCTAssertFalse(service.execute(MemoryRequest(operation: "observe", parameters: args)).ok)
  }

  func testEvidenceRequiredTopicConflictAndCrossWorkspaceIsolation() throws {
    failure(
      "propose", ["summary": .string("Unsupported assertion"), "evidence": .array([])],
      code: "evidence_required")
    let evidence = try source()
    _ = try candidate(
      "First topic", evidence: evidence, extra: ["topic_key": .string("build-command")])
    failure(
      "observe", ["summary": .string("Duplicate topic"), "topic_key": .string("build-command")],
      code: "topic_conflict")
    let memory = try approved("Isolated retrieval sentinel")
    let otherWorkspace = try Identity(store).resolve(repository("other-project").path).workspace
    let other = try MemoryService(store: store, workspace: otherWorkspace, actor: "author-agent")
    XCTAssertEqual(
      try items(result("search", ["query": .string("sentinel")], using: other)).count, 0)
    failure("get", ["refs": try refs(memory)], code: "not_found", using: other)
    failure("source.get", ["refs": try refs(evidence)], code: "not_found", using: other)
    failure(
      "propose", ["summary": .string("Cross-scope assertion"), "evidence": try refs(evidence)],
      code: "not_found", using: other)
    failure("timeline", ["id": .string(memory.id)], code: "not_found", using: other)
    XCTAssertEqual(try items(result("timeline", using: other)).count, 0)
    failure(
      "search", ["query": .string("sentinel"), "workspace": .string(workspace)],
      code: "invalid_request", using: other)
  }

  func testRetirementExpiryAndExplanationAreExplicit() throws {
    let active = try approved("Runtime contract")
    let explanation = try items(result("explain", ["id": .string(active.id)]))[0]
    XCTAssertTrue(explanation["reasons"]!.array!.contains(.string("eligible_state")))
    let retired = try result(
      "retire",
      [
        "id": .string(active.id), "expected_version": .number(2),
        "reason": .string("Replaced upstream"),
      ])
    XCTAssertEqual(retired["state"]?.string, "retired")
    XCTAssertEqual(try items(result("search", ["query": .string("Runtime")])).count, 0)
    XCTAssertEqual(
      try items(
        result("search", ["query": .string("Runtime"), "states": .array([.string("retired")])])
      ).count, 1)
    // Legacy data may already contain expired knowledge. Migration must preserve it,
    // while the new search must exclude it unless explicitly requested.
    var legacy = MemoryRecord(workspace: workspace, statement: "Expired runtime contract")
    legacy.expiresAt = 1
    try store.save(legacy, expected: nil)
    XCTAssertEqual(try items(result("search", ["query": .string("Expired")])).count, 0)
    XCTAssertEqual(
      try items(result("search", ["query": .string("Expired"), "include_expired": .bool(true)]))
        .count, 1)
    XCTAssertEqual(
      try items(result("get", ["refs": refs(service.reference(legacy))]))[0]["expired"]?.bool, true)
    failure(
      "observe", ["summary": .string("Already expired"), "expires_at": .number(1)],
      code: "invalid_request")
    let revised = try ref(
      result(
        "revise",
        [
          "id": .string(legacy.id), "expected_version": .number(1),
          "summary": .string("Permanent runtime contract"), "expires_at": .null,
          "evidence": refs(active),
        ]))
    XCTAssertEqual(try items(result("get", ["refs": refs(revised)]))[0]["expires_at"], .null)
  }

  func testHistoryIsAppendOnlyAndInvalidRequestsLeaveNoWrites() throws {
    _ = try approved("Immutable memory")
    for table in ["versions", "memory_sources", "memory_audit", "memory_requests"] {
      XCTAssertThrowsError(try store.db.run("UPDATE \(table) SET json='{}'"), table)
      XCTAssertThrowsError(try store.db.run("DELETE FROM \(table)"), table)
    }
    let before = try count("memory_requests")
    failure("source.put", ["content": .string("password=super-secret")], code: "unsafe_content")
    failure("observe", ["summary": .string("Hidden\u{202e}text")], code: "invalid_request")
    failure(
      "observe", ["summary": .string("Valid"), "actor": .string("spoof")], code: "invalid_request")
    failure(
      "observe", ["summary": .string(String(repeating: "a", count: 401))], code: "invalid_request")
    failure("get", ["refs": .array([])], code: "invalid_request")
    failure("get", [:], code: "invalid_request")
    XCTAssertEqual(try count("memory_requests"), before)
  }

  func testLegacyProvenanceDoesNotExposeCredentialsInEmbeddedJSON() throws {
    var record = MemoryRecord(workspace: workspace, statement: "Legacy build instructions")
    record.provenance = ["details": "{\"api_key\":\"fixture-secret-value\"}"]
    try store.save(record, expected: nil)
    let item = try items(result("get", ["refs": refs(MemoryReference(id: record.id, version: 1))]))[
      0]
    XCTAssertEqual(item["legacy_provenance"], .null)
    XCTAssertEqual(try store.search("Legacy", workspace: workspace).first?.provenance, [:])
  }

  func testMutationsRejectSecretsInMetadata() throws {
    let credential = "{\"api_key\":\"fixture-secret-value\"}"
    let before = try ["records", "memory_sources", "memory_audit", "memory_requests"].map(count)
    for field in ["session_id", "topic_key"] {
      failure(
        "observe", ["summary": .string("Safe build note"), field: .string(credential)],
        code: "unsafe_content")
    }
    failure(
      "source.put", ["content": .string("Safe source"), "session_id": .string(credential)],
      code: "unsafe_content")
    failure(
      "handoff.put", ["goal": .string("Safe goal"), "session_id": .string(credential)],
      code: "unsafe_content")
    let response = service.execute(
      MemoryRequest(
        operation: "observe", requestID: credential,
        parameters: ["summary": .string("Safe build note")]))
    XCTAssertEqual(response.error?.code, "unsafe_content")
    XCTAssertNil(response.requestID)
    XCTAssertThrowsError(try MemoryService(store: store, workspace: workspace, actor: credential))
    XCTAssertEqual(
      try ["records", "memory_sources", "memory_audit", "memory_requests"].map(count), before)
  }

  func testLegacyMetadataCannotLeakThroughSearchSourcesOrTimeline() throws {
    let credential = "{\"api_key\":\"fixture-secret-value\"}"
    var record = MemoryRecord(workspace: workspace, statement: "Metadata marker")
    record.status = "observation"
    record.topicKey = credential
    try store.save(record, expected: nil)
    XCTAssertTrue(
      try items(
        result(
          "search",
          [
            "query": .string("Metadata"), "states": .array([.string("observation")]),
          ])
      ).isEmpty)
    failure(
      "get", ["refs": try refs(MemoryReference(id: record.id, version: 1))],
      code: "unsafe_content")

    let sourceRef = MemoryReference(kind: "source", id: "src_" + UUID().uuidString, version: 1)
    let source = MemorySource(
      reference: sourceRef, workspace: workspace, content: "Safe source", sha256: "fixture",
      origin: nil, actor: "author-agent", session: credential, created: 1)
    try store.db.run(
      "INSERT INTO memory_sources VALUES(?,?,?)",
      [
        sourceRef.id, workspace, String(decoding: try Wire.encode(source), as: UTF8.self),
      ])
    failure("source.get", ["refs": try refs(sourceRef)], code: "unsafe_content")

    let event = MemoryAudit(
      operation: "source.put", actor: credential, session: credential, reference: nil,
      evidence: [sourceRef], detail: .object(["summary": .string(credential)]))
    try store.db.run(
      "INSERT INTO memory_audit(workspace_id,record_id,session_id,json) VALUES(?,?,?,?)",
      [workspace, nil, credential, String(decoding: try Wire.encode(event), as: UTF8.self)])
    let timeline = try items(result("timeline"))
    XCTAssertEqual(timeline.count, 1)
    XCTAssertEqual(timeline[0]["event"]?["redacted"], .bool(true))
    XCTAssertFalse(
      String(decoding: try Wire.encode(timeline[0]), as: UTF8.self).contains("fixture-secret-value")
    )
  }
}

final class AgentMemoryRetrievalTests: AgentMemoryFixture {
  func testLexicalRankingAndTwoCharacterChineseSearch() throws {
    let strong = try approved("构建缓存 cache policy", content: "Compilation uses local storage.")
    _ = try approved("Compilation notes", content: "The cache is optional.")
    let chinese = try items(result("search", ["query": .string("缓存")]))
    XCTAssertEqual(chinese.count, 1)
    XCTAssertEqual(try ref(chinese[0]), strong)
    let english = try items(result("search", ["query": .string("cache")]))
    XCTAssertEqual(try ref(english[0]), strong)
    XCTAssertLessThan(
      english[0]["retrieval"]!["score"]!.number!, english[1]["retrieval"]!["score"]!.number!)
    XCTAssertNoThrow(try result("search", ["query": .string("cache\" OR * : ( )")]))
    failure("search", ["query": .string("* \" ()")], code: "invalid_query")
  }

  func testLargeMemoryPersistsWholeAndBudgetsExplainOmissions() throws {
    let content = String(repeating: "Compilation evidence remains exact. ", count: 250)
    let memory = try approved("Large build record", content: content)
    let small = try result("get", ["refs": refs(memory), "max_bytes": .number(2000)])
    XCTAssertEqual(try items(small).count, 0)
    XCTAssertEqual(small["counts"]?["omitted_byte_budget"]?.number, 1)
    try assertBounded(small)
    let large = try result(
      "get", ["refs": refs(memory), "max_bytes": .number(32000), "max_tokens": .number(12000)])
    XCTAssertEqual(try items(large)[0]["content"]?.string, content)
    try assertBounded(large)
    let tokenSmall = try result(
      "get", ["refs": refs(memory), "max_bytes": .number(32000), "max_tokens": .number(350)])
    XCTAssertEqual(tokenSmall["counts"]?["omitted_token_budget"]?.number, 1)
    try assertBounded(tokenSmall)
    failure(
      "get", ["refs": try refs(memory), "max_bytes": .number(256), "max_tokens": .number(64)],
      code: "budget_too_small")
    let source = try source(content)
    let sourceResult = try result(
      "source.get",
      ["refs": refs(source), "max_bytes": .number(32000), "max_tokens": .number(12000)])
    XCTAssertEqual(try items(sourceResult)[0]["content"]?.string, content)
    XCTAssertEqual(try items(sourceResult)[0]["sha256"]?.string, IO.hash(content))
    try assertBounded(sourceResult)
  }

  func testReceiptBoundsAtManyThresholdsAndNoPartialRecords() throws {
    let first = try approved("Budget one", content: String(repeating: "alpha beta ", count: 50))
    let second = try approved("Budget two", content: "Small record")
    for bytes in [500, 999, 1500, 2100, 3999, 8000] {
      let value = try result(
        "get",
        [
          "refs": refs(first, second), "max_bytes": .number(Double(bytes)),
          "max_tokens": .number(2000),
        ])
      try assertBounded(value)
      for item in try items(value) {
        let expected =
          try ref(item) == first ? String(repeating: "alpha beta ", count: 50) : "Small record"
        XCTAssertEqual(item["content"]?.string, expected)
      }
    }
    let limited = try result("search", ["query": .string("Budget"), "limit": .number(1)])
    XCTAssertEqual(limited["counts"]?["omitted_item_limit"]?.number, 1)
    try assertBounded(limited)
  }

  func testTimelinePaginationUsesStableWindowAndNeverSkipsOversizedEvent() throws {
    for i in 0..<5 {
      _ = try result(
        "observe",
        ["summary": .string("Timeline item \(i)"), "session_id": .string("timeline-session")])
    }
    let first = try result(
      "timeline", ["session_id": .string("timeline-session"), "limit": .number(2)])
    let through = try XCTUnwrap(first["through"])
    let firstItems = try items(first)
    let after = try XCTUnwrap(firstItems.last?["sequence"])
    _ = try result(
      "observe", ["summary": .string("Later insertion"), "session_id": .string("timeline-session")])
    let next = try result(
      "timeline", ["session_id": .string("timeline-session"), "through": through, "after": after])
    XCTAssertEqual(try items(next).count, 3)
    let sequences = try (firstItems + items(next)).map { $0["sequence"]!.number! }
    XCTAssertEqual(sequences, sequences.sorted())
    XCTAssertEqual(Set(sequences).count, 5)
    try assertBounded(first)
    try assertBounded(next)
    // A long first event cannot be skipped to return a smaller event later.
    let pending = try candidate("Long review event")
    let start = try result("timeline")["through"]!
    _ = try result(
      "review",
      [
        "id": .string(pending.id), "expected_version": .number(1),
        "decision": .string("approve"), "reason": .string(String(repeating: "r", count: 1900)),
      ])
    _ = try result("observe", ["summary": .string("Short later event")])
    let page = try result("timeline", ["after": start, "max_bytes": .number(1200)])
    XCTAssertTrue(try items(page).isEmpty)
    XCTAssertEqual(page["counts"]?["omitted_byte_budget"]?.number, 2)
    try assertBounded(page)
  }
}

final class AgentMemoryConsolidationTests: AgentMemoryFixture {
  func plan(_ first: MemoryReference, _ second: MemoryReference) throws -> [String: MemoryJSON] {
    [
      "refs": try refs(first, second), "summary": .string("Combined build guidance"),
      "content": .string("The caller authored this replacement from both source revisions."),
      "reason": .string("These records describe the same procedure."),
    ]
  }
  func testConsolidationFingerprintAndAtomicSupersession() throws {
    let first = try approved("First build procedure")
    let second = try approved("Second build procedure")
    var args = try plan(first, second)
    let preview = try result("consolidate.preview", args)
    XCTAssertEqual(try result("consolidate.preview", args), preview)
    XCTAssertEqual(preview["replacement"]?["persisted"], .bool(false))
    XCTAssertEqual(preview["replacement"]?["state_after_commit"], .string("approved"))
    XCTAssertNil(preview["replacement"]?["sha256"])
    XCTAssertNil(preview["replacement"]?["created_at"])
    var reversed = args
    reversed["refs"] = try refs(second, first)
    XCTAssertEqual(
      try result("consolidate.preview", reversed)["fingerprint"], preview["fingerprint"])
    args["fingerprint"] = preview["fingerprint"]
    let committed = try result("consolidate.commit", args, requestID: "merge-1")
    XCTAssertEqual(try result("consolidate.commit", args, requestID: "merge-1"), committed)
    let replacement = try ref(XCTUnwrap(committed["memory"]))
    XCTAssertEqual(try store.record(first.id)?.status, "superseded")
    XCTAssertEqual(try store.record(second.id)?.supersededBy, replacement)
    XCTAssertEqual(
      try store.record(replacement.id)?.evidence, [first, second].sorted { $0.id < $1.id })
    let history = try items(result("get", ["refs": refs(first, second)]))
    XCTAssertEqual(history[0]["state"]?.string, "approved")
    XCTAssertEqual(history[0]["current"]?["state"]?.string, "superseded")
    let search = try items(result("search", ["query": .string("build")]))
    XCTAssertEqual(search.count, 1)
    XCTAssertEqual(try ref(search[0]), replacement)
  }

  func testFingerprintDetectsContentDriftWithoutRevisionChange() throws {
    let first = try approved("First source")
    let second = try approved("Second source")
    var args = try plan(first, second)
    args["fingerprint"] = try result("consolidate.preview", args)["fingerprint"]
    var drifted = try XCTUnwrap(store.record(first.id))
    drifted.provenance["repair"] = "Changed by a legacy repair path"
    try store.db.run(
      "UPDATE records SET json=? WHERE id=?",
      [String(decoding: Wire.encode(drifted), as: UTF8.self), first.id])
    let response = service.execute(
      MemoryRequest(operation: "consolidate.commit", requestID: "drift", parameters: args))
    XCTAssertEqual(response.error?.code, "fingerprint_conflict")
    XCTAssertNotEqual(response.error?.details?["preview"]?["fingerprint"], args["fingerprint"])
    XCTAssertEqual(try count("records"), 2)
    XCTAssertEqual(try store.record(second.id)?.status, "active")
    args["fingerprint"] = response.error?.details?["preview"]?["fingerprint"]
    failure("consolidate.commit", args, code: "history_conflict")
  }

  func testInjectedWriteFailureRollsBackEveryPartOfConsolidation() throws {
    let first = try approved("First source")
    let second = try approved("Second source")
    var args = try plan(first, second)
    args["fingerprint"] = try result("consolidate.preview", args)["fingerprint"]
    let before = try [
      count("records"), count("versions"), count("memory_audit"), count("memory_requests"),
    ]
    try store.db.run(
      "CREATE TRIGGER fail_merge BEFORE UPDATE ON records WHEN NEW.status='superseded' BEGIN SELECT RAISE(ABORT,'fixture failure'); END"
    )
    XCTAssertFalse(
      service.execute(
        MemoryRequest(operation: "consolidate.commit", requestID: "atomic-merge", parameters: args)
      ).ok)
    XCTAssertEqual(
      try [count("records"), count("versions"), count("memory_audit"), count("memory_requests")],
      before)
    XCTAssertEqual(try store.record(first.id)?.status, "active")
    try store.db.run("DROP TRIGGER fail_merge")
    XCTAssertNoThrow(try result("consolidate.commit", args, requestID: "atomic-merge"))
  }
}

final class AgentMemoryHandoffTests: AgentMemoryFixture {
  func testHandoffRejectsSecretsInEveryFieldWithoutWriting() throws {
    let credential = "{\"api_key\":\"fixture-secret-value\"}"
    let before = try ["records", "versions", "memory_audit", "memory_requests"].map(count)
    for field in ["goal", "constraints", "completed", "next", "questions"] {
      var args: [String: MemoryJSON] = [
        "goal": .string("Finish the migration"), "session_id": .string("sender-session"),
      ]
      args[field] = field == "goal" ? .string(credential) : .array([.string(credential)])
      failure("handoff.put", args, code: "unsafe_content")
    }
    XCTAssertEqual(
      try ["records", "versions", "memory_audit", "memory_requests"].map(count), before)
    XCTAssertNoThrow(
      try result(
        "handoff.put",
        [
          "goal": .string("Finish the migration"), "session_id": .string("sender-session"),
          "next": .array([.string("Inspect {\"status\":\"ready\"}")]),
        ]))
  }

  func testUnsafeHistoricalHandoffIsNotExposedAfterSafeRevision() throws {
    var record = MemoryRecord(workspace: workspace, statement: "Resolve migration")
    record.authority = "agent"
    record.handoff = MemoryHandoff(
      goal: record.statement, constraints: ["{\"api_key\":\"fixture-secret-value\"}"],
      completed: [], next: [], questions: [])
    try store.save(record, expected: nil)
    let old = MemoryReference(id: record.id, version: 1)
    record.handoff?.constraints = ["No credentials in the handoff"]
    record.version = 2
    try store.save(record, expected: 1)
    failure("get", ["refs": try refs(old)], code: "unsafe_content")
    let current = MemoryReference(id: record.id, version: 2)
    XCTAssertEqual(try items(result("get", ["refs": refs(current)])).count, 1)
  }

  func testRevisionAcknowledgementAndAttributedTerminalOutcome() throws {
    let args: [String: MemoryJSON] = [
      "goal": .string("Finish compiler migration"),
      "constraints": .array([.string("Preserve public interfaces")]),
      "completed": .array([.string("Initial build")]),
      "next": .array([.string("Run regression suite")]), "questions": .array([]),
      "session_id": .string("sender-session"),
    ]
    let first = try ref(result("handoff.put", args))
    XCTAssertEqual(try items(result("search", ["query": .string("compiler")])).count, 0)
    XCTAssertEqual(
      try items(
        result("search", ["query": .string("regression"), "states": .array([.string("handoff")])])
      ).count, 1)
    let receiver = try MemoryService(store: store, workspace: workspace, actor: "receiver-agent")
    let ackArgs: [String: MemoryJSON] = [
      "ref": try .value(first), "session_id": .string("receiver-session"),
    ]
    let ack = try result("handoff.ack", ackArgs, using: receiver)
    var update = args
    update["id"] = .string(first.id)
    update["expected_version"] = .number(1)
    update["next"] = .array([.string("Inspect new failures")])
    let second = try ref(result("handoff.put", update))
    XCTAssertEqual(second.version, 2)
    failure("handoff.ack", ackArgs, code: "version_conflict", using: receiver)
    var outcome = ackArgs
    outcome["ack_id"] = ack["event_id"]
    outcome["status"] = .string("completed")
    outcome["summary"] = .string("Completed the originally acknowledged work")
    outcome["checks"] = .array([.string("Regression suite passed")])
    failure("handoff.outcome", outcome, code: "invalid_acknowledgement")
    _ = try result("handoff.outcome", outcome, requestID: "outcome-1", using: receiver)
    _ = try result("handoff.outcome", outcome, requestID: "outcome-1", using: receiver)
    failure("handoff.outcome", outcome, code: "outcome_exists", using: receiver)
    XCTAssertEqual(try count("records"), 1)
    XCTAssertEqual(try store.record(first.id)?.version, 2)
    let historical = try items(result("get", ["refs": refs(first)]))[0]
    XCTAssertEqual(historical["handoff"]?["next"], args["next"])
    let events = try items(result("timeline", ["id": .string(first.id)]))
    XCTAssertEqual(events.last?["event"]?["reference"], try .value(first))
    XCTAssertEqual(events.last?["event"]?["actor"]?.string, "receiver-agent")
  }
}
