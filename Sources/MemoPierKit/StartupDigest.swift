import Foundation
import MemoPierWire

/// One selector for MCP instructions, owner preview and usage. Pending review choices
/// are projected into these values; a preview never mutates stored records or audit.
enum StartupDigest {
  static func recorded(_ record: MemoryRecord) -> Double {
    if record.provenance["claude_memory_revision"] == String(record.version),
      let modified = record.provenance["claude_memory_modified"].flatMap(Double.init) { return modified }
    return record.updated
  }
  static func item(_ record: MemoryRecord, branch: String?, worktrees: [String]) -> MemoryJSON {
    let scope = record.applicability ?? MemoryApplicability()
    let reason: String?
    if record.expiresAt.map({ $0 <= Date().timeIntervalSince1970 }) == true { reason = "expired" }
    else if scope.scope == "branch" && (branch == nil || branch != scope.branch) { reason = "other_branch" }
    else if scope.scope == "worktree" && !worktrees.contains(scope.worktree ?? "") { reason = "other_branch" }
    else { reason = nil }
    return .object([
      "ref": .object(["kind": .string("memory"), "id": .string(record.id), "version": .number(Double(record.version))]),
      "assertion": .string(record.statement), "kind": .string(record.kind), "state": .string("approved"),
      "author": .string(record.createdBy ?? record.authority), "reviewer": record.reviewedBy.map(MemoryJSON.string) ?? .null,
      "applicability": (try? .value(scope)) ?? .null, "expires_at": record.expiresAt.map(MemoryJSON.number) ?? .null,
      "_recorded": .number(recorded(record)), "_excluded": reason.map(MemoryJSON.string) ?? .null
    ])
  }
  static func line(_ item: MemoryJSON) -> String {
    "- \(item["kind"]?.string ?? "fact"): \(AgentSurface.singleLine(item["assertion"]?.string ?? "")) [\(AgentSurface.header(item))]"
  }
  static func preview(selected: [MemoryJSON], all: [MemoryJSON], name: String) -> MemoryJSON {
    var preview = select(selected, name: name).object!
    let selectedRefs = Set(selected.map { AgentSurface.format($0["ref"]) })
    var omitted = preview["omitted"]?.array ?? []
    for item in all where !selectedRefs.contains(AgentSurface.format(item["ref"])) {
      omitted.append(.object(["ref": .string(AgentSurface.format(item["ref"])), "reason": item["_excluded"]?.string.map(MemoryJSON.string) ?? .string("capacity")]))
    }
    preview["approved"] = .number(Double(all.count)); preview["omitted"] = .array(omitted)
    return .object(preview)
  }
  static func select(_ items: [MemoryJSON], name: String, limit: Int = 5, maxUnits: Int = 1200,
                     mentionRecall: Bool = true) -> MemoryJSON {
    let candidates = items.sorted {
      let a = $0["kind"] == .string("constraint"), b = $1["kind"] == .string("constraint")
      if a != b { return a }
      let at = $0["_recorded"]?.number ?? 0, bt = $1["_recorded"]?.number ?? 0
      if at != bt { return at > bt }
      let asrt = $0["assertion"]?.string ?? "", bsrt = $1["assertion"]?.string ?? ""
      if asrt != bsrt { return asrt < bsrt }
      return AgentSurface.format($0["ref"]) < AgentSurface.format($1["ref"])
    }
    let heading = mentionRecall ? "Owner-approved highlights (recall finds the rest):" : "Owner-approved highlights to verify."
    var lines = ["Project Memory for \(String(AgentSurface.singleLine(name).prefix(80))). " + heading]
    var refs: [String] = [], omitted: [MemoryJSON] = [], constraints = 0
    for item in candidates {
      let line = line(item)
      let reason = item["_excluded"]?.string
        ?? (refs.count >= limit ? "capacity" : item["kind"] == .string("constraint") && constraints >= 3 ? "constraint_cap" : (lines + [line]).joined(separator: "\n").utf16.count > maxUnits ? "capacity" : nil)
      if let reason {
        omitted.append(.object(["ref": .string(AgentSurface.format(item["ref"])), "reason": .string(reason)]))
      } else {
        lines.append(line); refs.append(AgentSurface.format(item["ref"]))
        if item["kind"] == .string("constraint") { constraints += 1 }
      }
    }
    let text = refs.isEmpty ? "" : lines.joined(separator: "\n")
    return .object(["text": .string(text), "refs": .array(refs.map(MemoryJSON.string)), "omitted": .array(omitted),
      "approved": .number(Double(items.count)), "lines_used": .number(Double(refs.count)),
      "units_used": .number(Double(text.utf16.count)), "limit_lines": .number(Double(limit)), "limit_units": .number(Double(maxUnits))])
  }
}

extension MemoryService {
  func startupCandidates(pending: [String: String] = [:], bounded: Bool = false) throws -> [MemoryJSON] {
    let pendingOrder = Dictionary(uniqueKeysWithValues: pending.keys.sorted().enumerated().map { ($0.element, $0.offset) })
    let previewTime = Date().timeIntervalSince1970
    var base = " FROM records r JOIN memory_search s ON s.id=r.id AND s.workspace=r.workspace_id WHERE r.workspace_id=? AND r.status IN ('active','candidate') AND json_extract(r.json,'$.handoff') IS NULL AND ((json_extract(r.json,'$.reviewedBy')='user' AND coalesce(json_extract(r.json,'$.startupAllowed'),1)=1)"
    var arguments: [String?] = [workspace]
    for ref in pending.keys.sorted() where pending[ref] == "approve_startup" {
      guard let parsed = try? AgentSurface.parse(ref) else { continue }
      base += " OR (r.id=? AND r.version=CAST(? AS INTEGER))"
      arguments += [parsed.id, String(parsed.version)]
    }
    base += ")"
    for ref in pending.keys.sorted() where pending[ref] == "disable" || pending[ref] == "keep_recall_only" {
      guard let parsed = try? AgentSurface.parse(ref) else { continue }
      base += " AND NOT (r.id=? AND r.version=CAST(? AS INTEGER))"
      arguments += [parsed.id, String(parsed.version)]
    }
    var branch: String?, worktrees: [String] = []
    func resolveScopes(_ scopes: Set<String>) {
      if scopes.contains("branch") { branch = path.flatMap { Run.git($0, ["symbolic-ref", "--quiet", "--short", "HEAD"]) } }
      if scopes.contains("worktree") { worktrees = worktreeIdentities() }
    }
    let rows: [[String: String]]
    if bounded {
      base += " AND (json_extract(r.json,'$.expiresAt') IS NULL OR json_extract(r.json,'$.expiresAt')>CAST(? AS REAL))"
      arguments.append(String(previewTime))
      // Branch-independent startup records need no Git process. Use one branch
      // reading for both SQL selection and the explanation of each selected row.
      let scopes = try store.db.run("SELECT DISTINCT json_extract(r.json,'$.applicability.scope') AS scope" + base, arguments)
      resolveScopes(Set(scopes.compactMap { $0["scope"] }))
      let (applicability, values) = Self.applicabilitySQL(branch: branch, identities: worktrees)
      base += applicability
      arguments += values
      let storedDate = "CASE WHEN json_extract(r.json,'$.provenance.claude_memory_revision')=CAST(r.version AS TEXT) THEN CAST(json_extract(r.json,'$.provenance.claude_memory_modified') AS REAL) ELSE json_extract(r.json,'$.updated') END"
      var projected: [String] = [], orderValues: [String?] = []
      for ref in pending.keys.sorted() where pending[ref] == "approve_startup" {
        guard let parsed = try? AgentSurface.parse(ref) else { continue }
        projected.append("WHEN r.id=? AND r.version=CAST(? AS INTEGER) AND (r.status<>'active' OR coalesce(json_extract(r.json,'$.reviewedBy'),'')<>'user' OR json_extract(r.json,'$.startupAllowed')=0) THEN CAST(? AS REAL)")
        orderValues += [parsed.id, String(parsed.version), String(previewTime + Double(pendingOrder[ref] ?? 0) * 0.001)]
      }
      let date = projected.isEmpty ? storedDate : "CASE " + projected.joined(separator: " ") + " ELSE " + storedDate + " END"
      let order = " ORDER BY " + date + " DESC, json_extract(r.json,'$.statement'),r.id LIMIT 50"
      rows = try store.db.run("SELECT r.json" + base + " AND json_extract(r.json,'$.kind')='constraint'" + order, arguments + orderValues)
        + store.db.run("SELECT r.json" + base + " AND json_extract(r.json,'$.kind')<>'constraint'" + order, arguments + orderValues)
    } else { rows = try store.db.run("SELECT r.json" + base, arguments) }
    let records = try rows.map {
      try decode(MemoryRecord.self, $0["json"]!)
    }
    if !bounded { resolveScopes(Set(records.compactMap { $0.applicability?.scope })) }
    return records.compactMap { record in
      let action = pending[AgentSurface.format(reference(record))]
      guard (record.status == "active" || action == "approve_startup"), action != "disable", action != "keep_recall_only",
        (record.reviewedBy == "user" && record.startupAllowed != false) || action == "approve_startup" else { return nil }
      var approved = record
      if action == "approve_startup", record.status != "active" || record.reviewedBy != "user" || record.startupAllowed == false {
        approved.version += 1
        approved.updated = previewTime + Double(pendingOrder[AgentSurface.format(reference(record))] ?? 0) * 0.001
      }
      approved.reviewedBy = "user"
      return StartupDigest.item(approved, branch: branch, worktrees: worktrees)
    }
  }
  func startupPreview(pending: [String: String] = [:]) throws -> MemoryJSON {
    if let startupProjection { return try startupProjection(pending) }
    let selected = try startupCandidates(pending: pending, bounded: true)
    let all = try startupCandidates(pending: pending)
    return StartupDigest.preview(selected: selected, all: all, name: startupName ?? path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? workspace)
  }
}
