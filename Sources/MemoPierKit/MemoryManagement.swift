import Foundation
import MemoPierWire

/// Owner-facing operations behind Herdway's Memories panel (View, Search, Edit, Disable):
/// browse with source/state filters, edit in place with attribution, and re-enable a
/// disabled (retired) memory. Every change is a new immutable revision with an audit
/// event; nothing here deletes history. Agents use `recall`/`remember`/`expand` instead.
extension MemoryService {
  static let defaultListStates = ["approved", "legacy_active", "candidate", "retired"]

  func list(_ p: MemoryParameters) throws -> MemoryJSON {
    let requested = try p.strings("states", maxItems: 8, maxBytes: 32)
    let states = requested.isEmpty ? Self.defaultListStates : requested
    guard states.allSatisfy(Self.states.contains) else {
      throw MemoryAPIError("invalid_request", "Unknown memory state")
    }
    let kinds = try p.strings("kinds", maxItems: 16, maxBytes: 32)
    let authors = try p.strings("authors", maxItems: 16, maxBytes: 160)
    let offset = try p.integer("offset", default: 0, max: 1_000_000)!
    // The index includes every readable lifecycle state and excludes unsafe legacy
    // records. Filter before counting/offsetting so hidden records cannot leak or
    // create empty pages that prevent the owner from reaching safe memories.
    var filter =
      " FROM records r JOIN memory_search s ON s.id=r.id AND s.workspace=r.workspace_id WHERE r.workspace_id=? AND (\(Self.stateSQL)) IN (\(states.map { _ in "?" }.joined(separator: ",")))"
    var values: [String?] = [workspace] + states.map(Optional.some)
    if !kinds.isEmpty {
      filter +=
        " AND json_extract(r.json,'$.kind') IN (\(kinds.map { _ in "?" }.joined(separator: ",")))"
      values += kinds.map(Optional.some)
    }
    if !authors.isEmpty {
      filter +=
        " AND coalesce(json_extract(r.json,'$.createdBy'),json_extract(r.json,'$.authority')) IN (\(authors.map { _ in "?" }.joined(separator: ",")))"
      values += authors.map(Optional.some)
    }
    let total =
      Int(try store.db.run("SELECT count(*) AS n" + filter, values).first?["n"] ?? "0") ?? 0
    // Snapshot the checkout once, not once per candidate (up to 500 Git subprocesses
    // before returning a single owner-facing page). Recompute on the next operation.
    let (applicable, applicabilityValues) = try applicabilitySQL()
    let rows = try store.db.run(
      "SELECT r.json, (1=1\(applicable)) AS applies" + filter
        + " ORDER BY json_extract(r.json,'$.updated') DESC, r.id LIMIT 500 OFFSET \(offset)",
      applicabilityValues + values
    )
    let items = try rows.map { row -> MemoryJSON in
      let r = try decode(MemoryRecord.self, row["json"]!)
      var item = try view(r, full: false).object!
      item["reviewer"] = r.reviewedBy.map(MemoryJSON.string) ?? .null
      item["approval"] = .string(approval(r))
      // Whether agents connected at this path would recall it right now.
      item["recalled"] = .bool(eligible(r, applicable: row["applies"] == "1") && r.handoff == nil)
      return .object(item)
    }
    // Prefix-only selection keeps pages contiguous: an item that does not fit ends the
    // page instead of being skipped, so `next_offset` never skips or repeats items.
    let page = try bounded(
      items, budget: MemoryBudget(p),
      metadata: [
        "total": .number(Double(total)), "offset": .number(Double(offset)),
        "states": try .value(states), "order": .string("updated_desc"),
      ],
      selectionMetadata: { returned in
        ["next_offset": offset + returned < total ? .number(Double(offset + returned)) : .null]
      }, prefixOnly: true)
    let returned = page["items"]?.array?.count ?? 0
    if returned == 0 && offset < total {
      throw MemoryAPIError(
        "budget_too_small", "The next memory does not fit; increase max_bytes or max_tokens")
    }
    return page
  }

  /// Version-checked in-place edit. The editor becomes the approver of the new revision;
  /// evidence references are kept, so the provenance chain stays intact.
  func edit(_ p: MemoryParameters) throws -> MemoryJSON {
    let id = try p.text("id", required: true, max: 100)!
    let old = try current(id)
    try requireVersion(old, p.integer("expected_version", min: 1, max: Int(Int32.max)))
    guard ["active", "candidate"].contains(old.status), old.handoff == nil else {
      throw MemoryAPIError(
        "invalid_transition", "Only active or draft memories can be edited; restore it first")
    }
    var r = old
    if let summary = try p.text("summary", max: 1600) {
      guard summary.count <= 400 else {
        throw MemoryAPIError("invalid_request", "summary exceeds 400 characters")
      }
      r.statement = summary
    }
    if let content = try p.text("content", max: 32_768, empty: true) { r.detail = content }
    if let kind = try p.text("kind", max: 32) {
      guard AgentSurface.kinds.contains(kind) else {
        throw MemoryAPIError("invalid_request", "Unsupported memory kind")
      }
      r.kind = kind
    }
    if p.values["applicability"] != nil { r.applicability = try applicability(p, old: old) }
    if p.values["expires_at"] == .null {
      r.expiresAt = nil
    } else if let value = p.values["expires_at"] {
      guard let timestamp = value.number, timestamp.isFinite,
        timestamp > Date().timeIntervalSince1970, timestamp < 253_402_300_800
      else {
        throw MemoryAPIError("invalid_request", "expires_at must be a future Unix timestamp")
      }
      r.expiresAt = timestamp
    }
    if old.status == "candidate", r.expiresAt.map({ $0 <= Date().timeIntervalSince1970 }) == true {
      throw MemoryAPIError("expired", "Expired drafts cannot be published; clear or extend expires_at")
    }
    try safe(r.statement + "\n" + r.detail)
    let reason = try p.text("reason", max: 2000) ?? "Edited by \(actor)."
    try safe(reason)
    guard
      r.statement != old.statement || r.detail != old.detail || r.kind != old.kind
        || r.applicability != old.applicability || r.expiresAt != old.expiresAt
        || old.status != "active"
        || (actor == Self.userActor && (old.reviewedBy != Self.userActor || old.startupAllowed == false))
    else {
      return try view(old, full: false)
    }
    try validateEvidence(r.evidence ?? [])
    try validateEvidenceApplicability(r)
    try requireTopicAvailable(r.topicKey, excluding: [r.id])
    r.status = "active"
    r.authority = actor == Self.userActor ? "human" : "agent"
    r.startupAllowed = nil
    r.reviewedBy = actor
    r.reviewReason = reason
    // The fingerprint described the replaced wording; exact repeats of that old wording
    // now surface as a changed memory instead of a silent duplicate.
    r.rememberFingerprint = nil
    r.version += 1
    r.updated = Date().timeIntervalSince1970
    try store.save(r, expected: old.version)
    try audit("edit", record: r, detail: .object(["reason": .string(reason)]))
    return try view(r, full: false)
  }

  /// Re-enable a disabled (retired) memory as a new approved revision.
  func restore(_ p: MemoryParameters) throws -> MemoryJSON {
    let id = try p.text("id", required: true, max: 100)!
    var r = try current(id)
    try requireVersion(r, p.integer("expected_version", min: 1, max: Int(Int32.max)))
    guard r.status == "retired", r.handoff == nil else {
      throw MemoryAPIError("invalid_transition", "Only a disabled (retired) memory can be restored")
    }
    guard r.expiresAt.map({ $0 > Date().timeIntervalSince1970 }) ?? true else {
      throw MemoryAPIError("expired", "Expired memories cannot be restored; save a new one")
    }
    // Restore re-enables what was published; it never approves a disabled draft or
    // observation (those need new evidence-backed saves).
    guard
      let row = try store.db.run(
        "SELECT json FROM versions WHERE record_id=? AND version=?", [r.id, String(r.version - 1)]
      ).first, try decode(MemoryRecord.self, row["json"]!).status == "active"
    else {
      throw MemoryAPIError(
        "invalid_transition",
        "Only a memory that was published before it was disabled can be restored")
    }
    let reason = try p.text("reason", max: 2000) ?? "Restored by \(actor)."
    try safe(reason)
    try validateEvidence(r.evidence ?? [])
    try validateEvidenceApplicability(r)
    try requireTopicAvailable(r.topicKey, excluding: [r.id])
    let old = r.version
    r.status = "active"
    if r.authority != "imported" { r.authority = actor == Self.userActor ? "human" : "agent" }
    r.reviewedBy = actor
    r.reviewReason = reason
    r.version += 1
    r.updated = Date().timeIntervalSince1970
    try store.save(r, expected: old)
    try audit("restore", record: r, detail: .object(["reason": .string(reason)]))
    return try view(r, full: false)
  }
}
