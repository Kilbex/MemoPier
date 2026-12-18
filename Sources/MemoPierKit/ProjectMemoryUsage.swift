import Foundation
import MemoPierWire

extension ProjectManager {
  private func inspectionDatabase(_ id: String) throws -> (ManagedProject, Database) {
    guard let p = try load().projects.first(where: { $0.id == id }) else {
      throw MemoryAPIError("authorization_failed", "Unknown project")
    }
    var check = p
    check.enabled = true
    try validate(check, path: p.root)
    return (p, try Database(URL(fileURLWithPath: p.store + "/memopier.sqlite"), readOnly: true, managementInspection: true))
  }
  /// Paginated owner evidence. Query strings remain local and use diagnostic redaction.
  public func activity(_ id: String, since: Double? = nil, after: Int = 0, limit: Int = 100) throws -> MemoryJSON {
    guard (1...500).contains(limit), after >= 0, since.map({ $0.isFinite && $0 >= 0 }) ?? true else {
      throw MemoryAPIError("invalid_request", "Invalid activity window or limit (1–500)")
    }
    return try locked {
      let (_, db) = try inspectionDatabase(id)
      let rows = try db.run("SELECT sequence,json FROM memory_audit WHERE workspace_id=? AND sequence>? AND json_extract(json,'$.timestamp')>=CAST(? AS REAL) ORDER BY sequence LIMIT ?",
        [id, String(after), String(since ?? 0), String(limit + 1)])
      let items = try rows.prefix(limit).map { row -> MemoryJSON in
        let event = try JSONDecoder().decode(MemoryJSON.self, from: Data(row["json"]!.utf8))
        // Reuse the service's recursive audit redaction, including historical rows.
        let clean = Self.cleanAudit(event)
        return .object(["sequence": .number(Double(row["sequence"]!)!),
          "timestamp": clean["timestamp"] ?? .null, "operation": clean["operation"] ?? .null,
          "actor": clean["actor"] ?? .null, "instance": clean["session"] ?? .null,
          "reference": clean["reference"] ?? .null, "detail": clean["detail"] ?? .object([:])])
      }
      return .object(["items": .array(items), "more": .bool(rows.count > limit),
        "after": items.last?["sequence"] ?? .number(Double(after))])
    }
  }
  static func cleanAudit(_ value: MemoryJSON) -> MemoryJSON {
    if let string = value.string { return .string(TextSafety.clean(TextSafety.redact(string))) }
    if let array = value.array { return .array(array.map(cleanAudit)) }
    if let object = value.object { return .object(object.mapValues(cleanAudit)) }
    return value
  }
  public func usage(_ id: String, since: Double? = nil, days: Int = 14, excludeClients: [String] = []) throws -> MemoryJSON {
    guard (1...90).contains(days) else { throw MemoryAPIError("invalid_request", "days must be 1–90") }
    let start = since ?? Date().addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970
    guard start.isFinite, start >= 0 else { throw MemoryAPIError("invalid_request", "since must be a nonnegative timestamp") }
    // Owner inspection uses a registry snapshot. Validation, Git, SQLite and
    // aggregation can take time and never change policy.
    let (registry, project) = try locked {
      let registry = try load()
      guard let project = registry.projects.first(where: { $0.id == id }) else {
        throw MemoryAPIError("authorization_failed", "Unknown project")
      }
      return (registry, project)
    }
    var check = project
    check.enabled = true
    try validate(check, path: project.root)
    let db = try Database(URL(fileURLWithPath: project.store + "/memopier.sqlite"), readOnly: true, managementInspection: true)
    let raw = try db.run("SELECT sequence,json FROM memory_audit WHERE workspace_id=? AND json_extract(json,'$.timestamp')>=CAST(? AS REAL) ORDER BY sequence", [id, String(start)])
    let events = try raw.map { try JSONDecoder().decode(MemoryJSON.self, from: Data($0["json"]!.utf8)) }
    // A connection can open before the window and make calls inside it.
    let opens = try db.run("SELECT json FROM memory_audit WHERE workspace_id=? AND json_extract(json,'$.operation')='session.open'", [id]).compactMap {
      try? JSONDecoder().decode(MemoryJSON.self, from: Data($0["json"]!.utf8))
    }
    let excluded = Set(opens.filter { excludeClients.contains($0["detail"]?["client"]?.string ?? "") }.compactMap { $0["session"]?.string })
    let rows = events.filter { !excluded.contains($0["session"]?.string ?? "") }
    let recalls = rows.filter { $0["operation"] == .string("read.recall") }
    let expands = rows.filter { $0["operation"] == .string("read.expand") }
    let saves = rows.filter { ["remember.propose", "remember.revise"].contains($0["operation"]?.string ?? "") }
    let measured = recalls.filter { $0["detail"]?["strong_count"]?.number != nil }
    let sessionOpens = rows.filter { $0["operation"] == .string("session.open") }
    func sessions(_ entries: [MemoryJSON]) -> Int { Set(entries.compactMap { $0["session"]?.string }).count }
    func histogram(_ entries: [MemoryJSON], _ key: (MemoryJSON) -> String) -> MemoryJSON {
      .object(Dictionary(grouping: entries, by: key).mapValues { .number(Double($0.count)) })
    }
    var returned: [String: Int] = [:]
    for event in rows where ["read.recall", "read.recall.included"].contains(event["operation"]?.string ?? "") {
      for ref in event["detail"]?["returned"]?.array?.compactMap(\.string) ?? [] { returned[ref, default: 0] += 1 }
    }
    let records = try db.run("SELECT json FROM records WHERE workspace_id=?", [id]).map {
      try JSONDecoder().decode(MemoryRecord.self, from: Data($0["json"]!.utf8))
    }
    let branch = Run.git(project.root, ["symbolic-ref", "--quiet", "--short", "HEAD"])
    let worktrees = [Wire.persistentIdentity(project.root), Wire.fileIdentity(project.root)].compactMap { $0 }
    let safeIDs = Set(try db.run("SELECT id FROM memory_search WHERE workspace=?", [id]).compactMap { $0["id"] })
    let approved = records.filter { safeIDs.contains($0.id) && $0.handoff == nil && $0.status == "active" && $0.reviewedBy == "user" && $0.startupAllowed != false }
    let preview = StartupDigest.select(approved.map { StartupDigest.item($0, branch: branch, worktrees: worktrees) }, name: URL(fileURLWithPath: project.root).lastPathComponent)
    let live = records.filter { safeIDs.contains($0.id) && $0.handoff == nil && $0.status == "active" && StartupDigest.item($0, branch: branch, worktrees: worktrees)["_excluded"] == .null && ($0.expiresAt.map { $0 > Date().timeIntervalSince1970 } ?? true) }
    let returnedIDs = Set(returned.keys.compactMap { try? AgentSurface.parse($0).id })
    let startupTimes = sessionOpens.compactMap { $0["detail"]?["ms"]?.number }.filter { $0.isFinite && $0 >= 0 }.sorted()
    let times = measured.compactMap { $0["detail"]?["ms"]?.number }.sorted()
    func percentile(_ q: Double) -> MemoryJSON { .number(times.isEmpty ? 0 : times[min(times.count - 1, max(0, Int(ceil(Double(times.count) * q)) - 1))]) }
    let followed = recalls.filter { recall in
      let refs = Set(recall["detail"]?["returned"]?.array?.compactMap(\.string) ?? [])
      guard let instance = recall["session"]?.string else { return false }
      return expands.contains { expand in
        expand["session"]?.string == instance && (expand["timestamp"]?.number ?? 0) >= (recall["timestamp"]?.number ?? 0)
          && !refs.isDisjoint(with: expand["detail"]?["refs"]?.array?.compactMap(\.string) ?? [])
      }
    }.count
    let root = try? WorkNoteRoot.resolve(project.root, home: locations.home)
    let notesDB = try notesDatabase()
    let noteEvents = try root.map { root in
      // A folder that became a repository has activity under both of its keys.
      try (notesDB?.run("SELECT json FROM audit WHERE json_extract(json,'$.workspace') IN (\(ProjectManager.placeholders(root.keys))) AND json_extract(json,'$.operation') IN ('worknote.put','read.pickup','worknote.startup') AND json_extract(json,'$.timestamp')>=CAST(? AS REAL) ORDER BY sequence", root.keys + [String(start)]) ?? []).map {
        try JSONDecoder().decode(MemoryJSON.self, from: Data(($0["json"] ?? "").utf8))
      }.filter { !excluded.contains($0["session"]?.string ?? "") }
    } ?? []
    let puts = noteEvents.filter { $0["operation"] == .string("worknote.put") }
    let pickups = noteEvents.filter { $0["operation"] == .string("read.pickup") }
    // Latest activity remains visible even when it predates the requested counting window.
    func lastPut(written: Bool) throws -> MemoryJSON? {
      guard let root, let notesDB else { return nil }
      let accepted = written ? " AND json_extract(json,'$.detail.outcome') IN ('stored','replaced')" : ""
      let row = try notesDB.run("SELECT json FROM audit WHERE json_extract(json,'$.workspace') IN (\(ProjectManager.placeholders(root.keys))) AND json_extract(json,'$.operation')='worknote.put'" + accepted + " ORDER BY sequence DESC LIMIT 1", root.keys).first
      return try row?["json"].map { try JSONDecoder().decode(MemoryJSON.self, from: Data($0.utf8)) }
    }
    let lastWritten = try lastPut(written: true)
    let oldEmpty = recalls.filter { $0["detail"]?["result_count"] == .number(0) }
    let unanswered = measured.filter { $0["detail"]?["strong_count"] == .number(0) }
    let byScript = Dictionary(uniqueKeysWithValues: (MemoryQueryScript.measured + ["unmeasured"]).map { script -> (String, MemoryJSON) in
      let selected = recalls.filter { ($0["detail"]?["query_script"]?.string ?? "unmeasured") == script }
      return (script, .object(["total": .number(Double(selected.count)),
        "strong": .number(Double(selected.filter { ($0["detail"]?["strong_count"]?.number ?? 0) > 0 }.count)),
        "weak_only": .number(Double(selected.filter { $0["detail"]?["strong_count"] == .number(0) && ($0["detail"]?["weak_count"]?.number ?? 0) > 0 }.count)),
        "none": .number(Double(selected.filter { $0["detail"]?["strong_count"] == .number(0) && $0["detail"]?["weak_count"] == .number(0) }.count)),
        "unmeasured": .number(Double(selected.filter { $0["detail"]?["strong_count"]?.number == nil }.count))]))
    })
    let workNotesOn = root.map { notesAllowed($0, in: registry) } ?? false
    let storedNotes: Int
    if workNotesOn, let root, let notesDB {
      storedNotes = (try? rootNotes(root, db: notesDB, policy: registry.workNotesPolicy ?? WorkNotesPolicy(), now: Date().timeIntervalSince1970).count) ?? 0
    } else {
      storedNotes = 0
    }
    return .object([
      "work_notes": .object(["on": .bool(workNotesOn),
        "stored": .number(Double(storedNotes)),
        "puts": .number(Double(puts.count)),
        "last_written": lastWritten?["timestamp"] ?? .null,
        "last_written_agent": lastWritten?["detail"]?["session_agent"] ?? .null,
        "last_put": try lastPut(written: false)?["timestamp"] ?? .null,
        "startup_lines": .number(Double(ProjectManager.countedStartupLines(noteEvents.filter { $0["operation"] == .string("worknote.startup") && $0["detail"]?["outcome"] != .string("busy") }).count)),
        "pickups": .number(Double(pickups.count)),
        "pickups_by_actor": histogram(pickups) { $0["actor"]?.string ?? "unknown" },
        "pickups_stale": .number(Double(pickups.filter { $0["detail"]?["stale"] == .bool(true) }.count)),
        "pickups_empty": .number(Double(pickups.filter { $0["detail"]?["note"] == .null }.count))]),
      "since": .number(start), "recalls": .number(Double(recalls.count)),
      "empty_recalls": .number(Double(oldEmpty.count)), "unmeasured_recalls": .number(Double(recalls.count - measured.count)),
      "saves": .number(Double(saves.count)), "recent_empty_recalls": .array(oldEmpty.suffix(20).reversed().map(Self.cleanAudit)),
      "sessions": .object(["opened": .number(Double(sessionOpens.count)), "with_recall": .number(Double(sessions(recalls))),
        "with_save": .number(Double(sessions(saves))), "by_client": histogram(sessionOpens) { $0["detail"]?["client"]?.string ?? "unknown" }]),
      "recall": .object(["total": .number(Double(recalls.count)),
        "strong": .number(Double(measured.filter { ($0["detail"]?["strong_count"]?.number ?? 0) > 0 }.count)),
        "weak_only": .number(Double(unanswered.filter { ($0["detail"]?["weak_count"]?.number ?? 0) > 0 }.count)),
        "none": .number(Double(unanswered.filter { $0["detail"]?["weak_count"] == .number(0) }.count)),
        "followed_by_expand": .number(Double(followed)), "unmeasured": .number(Double(recalls.count - measured.count)),
        "median_ms": percentile(0.5), "p95_ms": percentile(0.95), "by_script": .object(byScript), "by_ranker": histogram(recalls) { $0["detail"]?["ranker"]?.string ?? "unmeasured" }]),
      "save_activity": .object(["by_actor": histogram(saves) { $0["actor"]?.string ?? "unknown" },
        "revisions": .number(Double(saves.filter { $0["operation"] == .string("remember.revise") }.count)),
        "duplicates": .number(Double(rows.filter { $0["operation"] == .string("remember.duplicate") }.count))]),
      "memories": .object(["recallable": .number(Double(live.count)), "owner_approved": .number(Double(live.filter { $0.reviewedBy == "user" && $0.startupAllowed != false }.count)),
        "returned_distinct": .number(Double(returnedIDs.count)), "never_returned": .number(Double(live.filter { !returnedIDs.contains($0.id) }.count)),
        "top_returned": .array(returned.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(20).map { .object(["ref": .string($0.key), "count": .number(Double($0.value))]) })]),
      "startup": .object(["lines": preview["lines_used"] ?? .number(0), "units": preview["units_used"] ?? .number(0), "limit_units": .number(1200),
        "median_ms": startupTimes.isEmpty ? .null : .number(startupTimes[(startupTimes.count - 1) / 2]),
        "p95_ms": startupTimes.isEmpty ? .null : .number(startupTimes[min(startupTimes.count - 1, Int(ceil(Double(startupTimes.count) * 0.95)) - 1)]),
        "timing_scope": .string("initialize_message_excludes_process_launch")]),
      "recent_unanswered": .array(unanswered.suffix(20).reversed().map { .object([
        "query": Self.cleanAudit($0["detail"]?["query"] ?? .string("")), "timestamp": $0["timestamp"] ?? .null,
        "actor": $0["actor"] ?? .null, "weak_count": $0["detail"]?["weak_count"] ?? .number(0)]) }),
      "claude_notes": .object([
        "followed_folders": .number(Double(project.claudeFollow?.folders.count ?? 0)),
        "synced_new": .number(Double(rows.filter { $0["operation"] == .string("import.claude") && $0["detail"]?["following"] == .bool(true) && $0["detail"]?["outcome"] == .string("new") }.count)),
        "synced_revised": .number(Double(rows.filter { $0["operation"] == .string("import.claude") && $0["detail"]?["following"] == .bool(true) && $0["detail"]?["outcome"] == .string("revised") }.count)),
        "kept_local": .number(Double(rows.filter { $0["operation"] == .string("sync.claude.kept_local") }.count))]),
      "project": .string(project.id),
      "notice": .string("Local API activity, not proof of benefit. Owner labels judge relevance.")
    ])
  }
}
