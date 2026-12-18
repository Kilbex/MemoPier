import Foundation
import MemoPierWire

extension MemoryService {
  static let ownerOperations: Set<String> = ["review.queue", "review.apply", "startup.preview", "worknote.put"]
  static let reviewActions: Set<String> = ["approve_startup", "keep_recall_only", "disable"]
  func reviewItems(_ p: MemoryParameters, key: String = "items") throws -> [(MemoryReference, String)] {
    guard let values = p.values[key]?.array, values.count <= 100 else { throw MemoryAPIError("invalid_request", "Supply up to 100 review items") }
    var seen = Set<MemoryReference>()
    return try values.map { value in
      guard let object = value.object else { throw MemoryAPIError("invalid_request", "Review item must be an object") }
      let item = try MemoryParameters(object, allowed: ["ref", "action"])
      let ref = try AgentSurface.parse(item.text("ref", required: true, max: 120)!)
      let action = try item.text("action", required: true, max: 32)!
      guard ref.kind == "memory", Self.reviewActions.contains(action) else { throw MemoryAPIError("invalid_request", "Invalid review reference/action") }
      guard seen.insert(ref).inserted else { throw MemoryAPIError("invalid_request", "Duplicate review reference") }
      return (ref, action)
    }
  }
  func pendingReview(_ p: MemoryParameters) throws -> [String: String] {
    guard p.values["pending"] != nil else { return [:] }
    let items = try reviewItems(p, key: "pending")
    var result: [String: String] = [:]
    for (ref, action) in items {
      try requireVersion(current(ref.id), ref.version)
      result[AgentSurface.format(ref)] = action
    }
    return result
  }
  func reviewQueue() throws -> MemoryJSON {
    let now = Date().timeIntervalSince1970, since = now - 14 * 86400
    let records = try store.db.run("SELECT r.json FROM records r JOIN memory_search s ON s.id=r.id AND s.workspace=r.workspace_id WHERE r.workspace_id=? AND r.status IN ('active','candidate') AND json_extract(r.json,'$.handoff') IS NULL", [workspace]).map { try decode(MemoryRecord.self, $0["json"]!) }
    let audit = try store.db.run("SELECT sequence,json FROM memory_audit WHERE workspace_id=? ORDER BY sequence", [workspace]).map { row in
      (Int(row["sequence"]!)!, try decode(MemoryJSON.self, row["json"]!))
    }
    let allReads = audit.filter { ["read.recall", "read.recall.included"].contains($0.1["operation"]?.string ?? "") }
    let reads = allReads.filter { ($0.1["timestamp"]?.number ?? 0) >= since }
    let everReturned = Set(allReads.flatMap { $0.1["detail"]?["returned"]?.array?.compactMap(\.string) ?? [] }
      .compactMap { try? AgentSurface.parse($0).id })
    let measured = reads.filter { $0.1["detail"]?["strong_count"]?.number != nil }.count
    var counts: [String: Int] = [:]
    for (_, event) in reads {
      for ref in event["detail"]?["returned"]?.array?.compactMap(\.string) ?? [] {
        if let id = try? AgentSurface.parse(ref).id { counts[id, default: 0] += 1 }
      }
    }
    var items: [MemoryJSON] = []
    for r in records {
      let ref = AgentSurface.format(reference(r))
      let seen = audit.last { $0.1["operation"] == .string("review.apply") && $0.1["actor"] == .string("user") && $0.1["detail"]?["seen_ref"] == .string(ref) }?.0 ?? 0
      let changed = audit.last { $0.1["operation"] == .string("sync.claude.kept_local") && $0.1["reference"]?["id"] == .string(r.id) && $0.1["reference"]?["version"] == .number(Double(r.version)) }?.0 ?? 0
      let written = audit.last { ["remember.propose", "remember.revise", "remember.publish"].contains($0.1["operation"]?.string ?? "") && $0.1["actor"]?.string != "user"
        && $0.1["reference"]?["id"] == .string(r.id) && $0.1["reference"]?["version"] == .number(Double(r.version)) }
      var reason: String?, previous: String?
      if changed > seen { reason = "claude_note_changed" }
      else if seen == 0, let written {
        let base = r.version - (written.1["operation"] == .string("remember.publish") ? 2 : 1)
        if base > 0, let row = try store.db.run("SELECT json FROM versions WHERE record_id=? AND version=?", [r.id, String(base)]).first {
          let old = try decode(MemoryRecord.self, row["json"]!)
          if old.reviewedBy == "user" { previous = AgentSurface.format(reference(old)) }
        }
        reason = previous == nil ? "agent_saved" : "approval_removed"
      } else if seen == 0, r.reviewedBy != "user", (counts[r.id] ?? 0) >= 3 { reason = "often_returned" }
      else if seen == 0, r.reviewedBy != "user", r.provenance["claude_memory_file"] != nil,
        now - recorded(r) > 45 * 86400, measured >= 30, !everReturned.contains(r.id) { reason = "never_returned" }
      guard let reason else { continue }
      var item = try conclusion(r).object!
      item["ref"] = .string(ref); item["statement"] = .string(r.statement)
      item["recorded"] = .number(recorded(r)); item["returned_count"] = .number(Double(counts[r.id] ?? 0))
      item["digest_units"] = .number(Double(StartupDigest.line(StartupDigest.item(r, branch: nil, worktrees: [])).utf16.count + 1))
      item["reason"] = .string(reason); item["previous_approved_ref"] = previous.map(MemoryJSON.string) ?? .null
      items.append(.object(item))
    }
    let order = ["approval_removed": 0, "agent_saved": 1, "claude_note_changed": 2, "often_returned": 3, "never_returned": 4]
    items.sort {
      let a = order[$0["reason"]?.string ?? ""] ?? 9, b = order[$1["reason"]?.string ?? ""] ?? 9
      if a != b { return a < b }
      if a == 3, $0["returned_count"]?.number != $1["returned_count"]?.number { return ($0["returned_count"]?.number ?? 0) > ($1["returned_count"]?.number ?? 0) }
      if $0["recorded"]?.number != $1["recorded"]?.number { return ($0["recorded"]?.number ?? 0) > ($1["recorded"]?.number ?? 0) }
      return ($0["ref"]?.string ?? "") < ($1["ref"]?.string ?? "")
    }
    return .object(["items": .array(items), "startup": try startupPreview()])
  }
  func applyReview(_ p: MemoryParameters) throws -> MemoryJSON {
    let items = try reviewItems(p).sorted { AgentSurface.format($0.0) < AgentSurface.format($1.0) }
    var results: [MemoryJSON] = []
    for (ref, action) in items {
      do {
        let result: MemoryJSON = try store.db.transaction {
          var r = try current(ref.id, forRemoval: action == "disable")
          try requireVersion(r, ref.version)
          guard ["active", "candidate"].contains(r.status), r.handoff == nil else { throw MemoryAPIError("invalid_transition", "Only active or draft memories can be reviewed") }
          let oldVersion = r.version
          if action == "approve_startup" {
            try safe(r.statement + "\n" + r.detail)
            guard r.expiresAt.map({ $0 > Date().timeIntervalSince1970 }) ?? true else { throw MemoryAPIError("expired", "Edit the expiry before approving this memory") }
            try validateEvidence(r.evidence ?? [], required: true); try validateEvidenceApplicability(r)
            if r.status != "active" || r.reviewedBy != "user" || r.startupAllowed == false {
              r.status = "active"; r.reviewedBy = "user"; r.startupAllowed = true; r.reviewReason = "Approved for session startup by the owner."
              r.authority = "human"; r.version += 1
            }
          } else if action == "disable" { r.status = "retired"; r.version += 1 }
          else if r.status == "candidate" || r.reviewedBy == "user" {
            try safe(r.statement + "\n" + r.detail)
            if r.status == "candidate" {
              guard r.expiresAt.map({ $0 > Date().timeIntervalSince1970 }) ?? true else {
                throw MemoryAPIError("expired", "Edit the expiry before keeping an expired draft")
              }
            }
            try validateEvidence(r.evidence ?? [], required: true); try validateEvidenceApplicability(r)
            // Explicitly keeping a draft for recall publishes it without owner startup approval.
            r.status = "active"; r.reviewedBy = r.createdBy ?? "agent"; r.startupAllowed = false
            r.reviewReason = "Kept for recall only by the owner."; r.version += 1
          }
          if r.version != oldVersion { r.updated = Date().timeIntervalSince1970; r.rememberFingerprint = nil; try store.save(r, expected: oldVersion) }
          try audit("review.apply", record: r, detail: .object(["action": .string(action), "requested_ref": .string(AgentSurface.format(ref)), "seen_ref": .string(AgentSurface.format(reference(r)))]))
          return .object(["ref": .string(AgentSurface.format(ref)), "current_ref": .string(AgentSurface.format(reference(r))), "ok": .bool(true), "action": .string(action)])
        }
        results.append(result)
      } catch {
        let error = MemoryAPIError.wrapping(error)
        results.append(.object(["ref": .string(AgentSurface.format(ref)), "ok": .bool(false), "error": try .value(error)]))
      }
    }
    let preview = try startupPreview()
    let shown = Set(preview["refs"]?.array?.compactMap(\.string) ?? [])
    results = results.map { result in
      guard result["ok"] == .bool(true), result["action"] == .string("approve_startup"), !shown.contains(result["current_ref"]?.string ?? "") else { return result }
      var item = result.object!; item["warning"] = .string("beyond_startup_capacity"); return .object(item)
    }
    return .object(["items": .array(results), "startup": preview])
  }
}

extension ProjectManager {
  private func ownerOperation(_ id: String, operation: String, parameters: [String: MemoryJSON] = [:], requestID: String? = nil, path: String? = nil) throws -> MemoryJSON {
    let p = try locked {
      guard let p = try load().projects.first(where: { $0.id == id }) else { throw MemoryAPIError("authorization_failed", "Unknown project") }; return p
    }
    let response = MemoryConnection(locations: locations, path: path ?? p.root, actor: "user", project: id).execute(MemoryRequest(operation: operation, requestID: requestID, parameters: parameters))
    guard response.ok, let result = response.result else { throw response.error ?? MemoryAPIError("storage_error", "No result") }; return result
  }
  public func reviewQueue(_ id: String, path: String? = nil) throws -> MemoryJSON { try ownerOperation(id, operation: "review.queue", path: path) }
  public func applyReview(_ id: String, items: [MemoryJSON], requestID: String = UUID().uuidString, path: String? = nil) throws -> MemoryJSON { try ownerOperation(id, operation: "review.apply", parameters: ["items": .array(items)], requestID: requestID, path: path) }
  public func startupPreview(_ id: String, pending: [MemoryJSON] = [], path: String? = nil, actor: String? = nil) throws -> MemoryJSON {
    var parameters: [String: MemoryJSON] = ["pending": .array(pending)]
    if let actor { parameters["as"] = .string(actor) }
    return try ownerOperation(id, operation: "startup.preview", parameters: parameters, path: path)
  }
}
