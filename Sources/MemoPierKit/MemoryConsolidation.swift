import Foundation
import MemoPierWire

extension MemoryService {
  func consolidate(_ operation: String, _ p: MemoryParameters) throws -> MemoryJSON {
    let refs = try p.references("refs", required: true, max: 16)
    guard refs.count >= 2, refs.allSatisfy({ $0.kind == "memory" }),
      Set(refs.map(\.id)).count == refs.count
    else {
      throw MemoryAPIError("invalid_request", "Consolidation needs 2–16 distinct memory IDs")
    }
    let reason = try p.text("reason", required: true, max: 2000)!
    try safe(reason)
    let sources = try refs.map { try current($0.id) }.sorted { $0.id < $1.id }
    guard
      sources.allSatisfy({
        ["approved", "legacy_active"].contains(state($0))
          && ($0.expiresAt.map { $0 > Date().timeIntervalSince1970 } ?? true)
      })
    else {
      throw MemoryAPIError(
        "invalid_transition", "Only active, unexpired knowledge can be consolidated")
    }
    var replacement = try draft(p)
    guard
      sources.allSatisfy({
        ($0.applicability ?? MemoryApplicability()) == replacement.applicability
      })
    else {
      throw MemoryAPIError(
        "applicability_conflict", "Consolidation must preserve source applicability")
    }
    replacement.evidence = sources.map(reference)
    // Consolidation depends on every source. It must stop being recalled when the
    // first source expires instead of turning temporary knowledge into a permanent fact.
    replacement.expiresAt = sources.compactMap(\.expiresAt).min()
    try requireTopicAvailable(replacement.topicKey, excluding: Set(sources.map(\.id)))
    // Bind the *entire* source snapshots, including provenance and ownership.
    // Comparing revision counters alone misses drift from old repair/import paths.
    let material = MemoryJSON.object([
      "schema": .number(1), "workspace": .string(workspace), "actor": .string(actor),
      "applicability": try .value(replacement.applicability), "sources": try .value(sources),
      "summary": .string(replacement.statement),
      "content": .string(replacement.detail), "kind": .string(replacement.kind),
      "topic_key": replacement.topicKey.map(MemoryJSON.string) ?? .null,
      "session_id": replacement.sessionID.map(MemoryJSON.string) ?? .null,
      "reason": .string(reason),
    ])
    let fingerprint = IO.hash(try Wire.encode(material))
    replacement.id = "mem_" + IO.id("consolidation/" + fingerprint)
    replacement.status = "active"
    replacement.reviewedBy = actor
    replacement.reviewReason = reason
    replacement.supersedes = sources.map(\.id)
    let stale = Set(refs) != Set(sources.map(reference))
    var proposed = try view(replacement).object!
    // A preview must not claim that its reference already exists or publish a
    // content hash containing timestamps that will change at commit time.
    for field in ["created_at", "updated_at", "sha256", "state"] {
      proposed.removeValue(forKey: field)
    }
    proposed["persisted"] = .bool(false)
    proposed["state_after_commit"] = .string("approved")
    let plan = MemoryJSON.object([
      "fingerprint": .string(fingerprint),
      "sources": .array(try sources.map { try view($0, full: false) }),
      "refs": try .value(sources.map(reference)), "replacement": .object(proposed),
      "sources_changed": .bool(stale), "reason": .string(reason),
    ])
    if operation == "consolidate.preview" { return plan }
    guard !stale, try p.text("fingerprint", required: true, max: 64) == fingerprint else {
      throw MemoryAPIError(
        "fingerprint_conflict",
        "Consolidation sources or replacement changed; inspect the fresh preview",
        details: .object(["preview": plan]))
    }
    // A legacy repair may have altered a head without writing a version. Even a
    // newly accepted preview must not cite evidence different from that revision.
    for source in sources {
      try requireVersion(source, source.version)
      guard try exact(reference(source)) == source else {
        throw MemoryAPIError(
          "history_conflict",
          "A source head differs from its immutable revision; repair the inconsistent head before consolidation"
        )
      }
    }
    try store.save(replacement, expected: nil)
    for var source in sources {
      let version = source.version
      source.status = "superseded"
      source.supersededBy = reference(replacement)
      source.version += 1
      source.updated = Date().timeIntervalSince1970
      try store.save(source, expected: version)
      try audit("superseded", record: source, refs: [reference(replacement)])
    }
    try audit(
      "consolidate.commit", record: replacement, refs: replacement.evidence ?? [],
      detail: .object([
        "fingerprint": .string(fingerprint), "reason": .string(reason),
      ]))
    return .object([
      "memory": try view(replacement, full: false),
      "sources": try .value(replacement.evidence ?? []),
      "fingerprint": .string(fingerprint),
    ])
  }

  func putHandoff(_ p: MemoryParameters) throws -> MemoryJSON {
    let id = try p.text("id", max: 100)
    let old = try id.map { try current($0) }
    if let old {
      try requireVersion(old, p.integer("expected_version", min: 1, max: Int(Int32.max)))
      guard old.handoff != nil, old.status == "active" else {
        throw MemoryAPIError("invalid_transition", "Expected an active handoff")
      }
    } else if p.values["expected_version"] != nil {
      throw MemoryAPIError("invalid_request", "expected_version requires id")
    }
    let goal = try p.text("goal", required: true, max: 1600)!
    guard goal.count <= 400 else {
      throw MemoryAPIError("invalid_request", "goal exceeds 400 characters")
    }
    let handoff = try MemoryHandoff(
      goal: goal, constraints: p.strings("constraints"),
      completed: p.strings("completed"), next: p.strings("next"), questions: p.strings("questions"))
    let data = try Wire.encode(handoff)
    guard data.count <= 32_768 else {
      throw MemoryAPIError("invalid_request", "Handoff exceeds 32768 bytes")
    }
    try safe(handoff.safetyText)
    let refs = try p.references("evidence")
    try validateEvidence(refs)
    var r = old ?? MemoryRecord(workspace: workspace, statement: goal)
    r.statement = goal
    r.kind = "handoff"
    r.handoff = handoff
    r.status = "active"
    r.authority = "agent"
    r.createdBy = old?.createdBy ?? actor
    r.sessionID = try p.text("session_id", required: true, max: 160)
    r.evidence = refs
    r.version = (old?.version ?? 0) + 1
    r.updated = Date().timeIntervalSince1970
    try store.save(r, expected: old?.version)
    try audit("handoff.put", record: r, refs: refs)
    return try view(r, full: false)
  }

  func recordHandoffEvent(_ operation: String, _ p: MemoryParameters) throws -> MemoryJSON {
    guard let value = p.values["ref"] else {
      throw MemoryAPIError("invalid_request", "Missing ref")
    }
    let ref = try MemoryParameters.reference(value)
    let handoff = try exact(ref)
    guard handoff.handoff != nil else {
      throw MemoryAPIError("invalid_reference", "Expected a handoff revision")
    }
    let session = try p.text("session_id", required: true, max: 160)!
    var detail: [String: MemoryJSON] = [:]
    let refs = try p.references("evidence")
    try validateEvidence(refs)
    if operation == "handoff.ack" {
      let head = try current(ref.id)
      try requireVersion(head, ref.version)
      guard head.status == "active" else {
        throw MemoryAPIError("invalid_transition", "Handoff is no longer active")
      }
    } else {
      let ack = try p.text("ack_id", required: true, max: 100)!
      guard
        let row = try store.db.run(
          "SELECT json FROM memory_audit WHERE workspace_id=? AND json_extract(json,'$.id')=?",
          [workspace, ack]
        ).first
      else { throw MemoryAPIError("not_found", "Acknowledgement not found") }
      let event = try decode(MemoryAudit.self, row["json"]!)
      guard event.operation == "handoff.ack", event.reference == ref, event.actor == actor else {
        throw MemoryAPIError(
          "invalid_acknowledgement",
          "Outcome must reference this actor's acknowledgement of the exact handoff revision")
      }
      guard
        try store.db.run(
          "SELECT 1 FROM memory_audit WHERE workspace_id=? AND json_extract(json,'$.operation')='handoff.outcome' AND json_extract(json,'$.detail.ack_id')=?",
          [workspace, ack]
        ).isEmpty
      else {
        throw MemoryAPIError(
          "outcome_exists", "This acknowledgement already has a terminal outcome")
      }
      let status = try p.text("status", required: true, max: 20)!
      guard ["completed", "blocked", "abandoned"].contains(status) else {
        throw MemoryAPIError("invalid_request", "Invalid outcome status")
      }
      let summary = try p.text("summary", required: true, max: 2000)!
      let checks = try p.strings("checks")
      try safe(([summary] + checks).joined(separator: "\n"))
      detail = [
        "ack_id": .string(ack), "status": .string(status), "summary": .string(summary),
        "checks": try .value(checks),
      ]
    }
    let event = try audit(
      operation, record: handoff, session: session, refs: refs, detail: .object(detail))
    return .object([
      "event_id": .string(event.id), "ref": try .value(ref), "operation": .string(operation),
    ])
  }
}
