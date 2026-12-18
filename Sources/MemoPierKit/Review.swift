import Foundation
import MemoPierWire

public struct ReviewDecision: Codable {
  var time: Double?
  var id: String
  var itemBefore: ReviewItem
  var itemAfter: ReviewItem
  var recordBefore: MemoryRecord?
  var recordAfter: MemoryRecord?
  var journal: String?
  var seconds: Double
  var state: String
  var aliasAdded: [String: String]?
  var identityLink: IdentityLink?
}
public final class ReviewQueue {
  let store: Store
  public init(_ store: Store) { self.store = store }
  private var week: String {
    let c = Calendar(identifier: .iso8601)
    let now = Date()
    return "\(c.component(.yearForWeekOfYear,from:now))-\(c.component(.weekOfYear,from:now))"
  }
  public func items(markSeen: Bool = false) throws -> [ReviewItem] {
    let all = try store.reviewItems()
    let seen = all.filter { $0.seenWeek == week }.count
    var room = max(0, 20 - seen)
    var output: [ReviewItem] = []
    var repeats = 0
    let expiry = Date().timeIntervalSince1970 - 7 * 86400
    for var item in all.sorted(by: { left, right in
      if left.rank != right.rank { return left.rank > right.rank }
      // Keep equally ranked owner decisions together, then order repeat candidates by frequency.
      if (left.kind == "repeat") != (right.kind == "repeat") { return left.kind != "repeat" }
      if left.kind == "repeat" {
        for key in ["recent_sessions", "sessions"] {
          let a = Int(left.evidence[key] ?? "") ?? 0
          let b = Int(right.evidence[key] ?? "") ?? 0
          if a != b { return a > b }
        }
      }
      return left.created == right.created ? left.id < right.id : left.created > right.created
    }) where item.status == "pending" {
      if item.kind != "rescue_mapping" && item.kind != "identity" && item.created < expiry {
        item.status = "expired"
        try store.updateReview(item)
        continue
      }
      if item.kind == "repeat" {
        guard repeats < 10, try Repeats.label(item.text) != .request else { continue }
      }
      if item.seenWeek != week {
        guard room > 0 else { continue }
        room -= 1
        if markSeen {
          item.seenWeek = week
          try store.updateReview(item)
        }
      }
      if item.kind == "repeat" { repeats += 1 }
      output.append(item)
    }
    return output
  }
  public func decide(
    _ id: String, action: String, edited: String? = nil, target: String? = nil, seconds: Double = 0,
    apply: Bool = false
  ) throws -> String {
    guard let before = try store.reviewItems().first(where: { $0.id == id }),
      before.status == "pending"
    else { throw MPError.refused("Review item is no longer pending") }
    guard ["accept", "reject", "skip"].contains(action) else {
      throw MPError.invalid("Invalid review action")
    }
    if action == "skip" { return "skipped" }
    var after = before
    after.status = action == "accept" ? "accepted" : "rejected"
    var record: MemoryRecord?
    var external: [FileChange] = []
    var aliasAdded: [String: String]?
    var identityLink: IdentityLink?
    let text = edited ?? before.text
    if action == "accept" { after.text = text }
    if action == "accept" {
      guard !TextSafety.secret(text), TextSafety.hidden(text).isEmpty else {
        throw MPError.refused("Review text contains a secret or hidden Unicode")
      }
      if before.kind.hasPrefix("sample_") {
        // A relevance judgement changes only its review item and decision log.
      } else if before.kind == "mac_tier" || (before.kind == "repeat" && target == "mactier") {
        if before.kind == "repeat" {
          guard try Repeats.label(text) != .request else {
            throw MPError.refused("A request cannot become a memory")
          }
          after.kind = "mac_tier"
        }
        guard let workspace = before.workspace,
          try store.db.run("SELECT private FROM workspaces WHERE id=?", [workspace]).first?[
            "private"] == "0"
        else { throw MPError.refused("Private workspace evidence cannot be promoted to Mac tier") }
        if before.kind == "repeat" {
          for path in (before.evidence["paths"] ?? "").components(separatedBy: "\n")
          where !path.isEmpty {
            let rows = try store.db.run(
              "SELECT w.private FROM workspaces w JOIN checkouts c ON c.workspace_id=w.id WHERE c.path=?",
              [Wire.canonical(path)])
            guard !rows.isEmpty, rows.allSatisfy({ $0["private"] == "0" }) else {
              throw MPError.refused(
                "Every source workspace must be explicitly public before promotion to Mac tier")
            }
          }
        }
        let tier = MacTier(store.locations, counter: try TokenCounter())
        let agentsFile = URL(
          fileURLWithPath: Wire.canonical(store.locations.user(".codex/AGENTS.md").path))
        let current = try IO.existing(agentsFile).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let body = try tier.block(current)?.body ?? ""
        external = try tier.plan(body + "- " + text + "\n")
        print(Journal.preview(external))
        guard apply else {
          throw MPError.refused("Review the concrete Mac-tier diff, then use --apply")
        }
      } else if before.kind == "repeat" {
        guard try Repeats.label(text) != .request else {
          throw MPError.refused("A recurring request cannot become a memory")
        }
        var workspace = before.workspace
        if let target {
          guard before.evidence["paths"]?.components(separatedBy: "\n").contains(target) == true
          else {
            throw MPError.refused("Choose a workspace in the repeat evidence")
          }
          workspace = try Identity(store).resolve(target).workspace
        }
        guard let workspace else {
          throw MPError.refused("Repeat candidate has no workspace")
        }
        var r = MemoryRecord(
          workspace: workspace, statement: String(text.prefix(400)),
          detail: String(text.prefix(2000)))
        r.authority = "human"
        r.kind = "rule"
        r.provenance = before.evidence
        r.provenance["review"] = id
        record = r
      } else if before.kind == "pin" {
        guard let path = before.evidence["path"], let memory = before.evidence["memory"] else {
          throw MPError.refused("Pin proposal has no recorded path")
        }
        let plan = try Rescue(store.locations).plan(workspace: path, sources: [], pinTo: memory)
        external = plan.changes
        print(Journal.preview(external))
        guard apply else { throw MPError.refused("Review the pin preview, then use --apply") }
      } else if before.kind == "rescue_mapping" {
        guard let target,
          before.evidence["candidates"]?.components(separatedBy: "\n").contains(target) == true,
          let folder = before.evidence["folder"]
        else { throw MPError.refused("Mapping acceptance needs --to <one of the evidenced paths>") }
        let identity = try Identity(store).resolve(target)
        let previous = try store.db.run(
          "SELECT workspace_id FROM aliases WHERE kind='claude_folder' AND value=?", [folder])
        guard previous.isEmpty || previous.allSatisfy({ $0["workspace_id"] == identity.workspace })
        else { throw MPError.refused("Folder already has another mapping") }
        if previous.isEmpty { aliasAdded = ["workspace": identity.workspace, "folder": folder] }
      } else if before.kind == "identity" {
        guard let target,
          before.evidence["candidates"]?.components(separatedBy: ",").contains(target) == true,
          let path = before.evidence["path"]
        else {
          throw MPError.refused(
            "Identity acceptance needs --to <one of the evidenced workspace ids>")
        }
        identityLink = try Identity(store).prepareLink(path, to: target)
      } else {
        throw MPError.refused(
          "This is an informational notice; reject to acknowledge. It cannot activate memory.")
      }
    }
    let decisionID = UUID().uuidString
    var decision = ReviewDecision(
      time: Date().timeIntervalSince1970,
      id: decisionID, itemBefore: before, itemAfter: after, recordBefore: nil, recordAfter: record,
      journal: nil, seconds: seconds, state: "prepared", aliasAdded: aliasAdded,
      identityLink: identityLink)
    let file = store.locations.file("review-decisions/\(decisionID).json")
    try IO.json(decision, to: file)
    if !external.isEmpty {
      decision.journal = try Journal(store.locations).apply(
        external,
        reason: before.kind == "pin"
          ? "Restore and pin \(before.evidence["path"] ?? "")" : "Accepted Mac-tier review \(id)")
      try IO.json(decision, to: file)
    }
    if let aliasAdded {
      try Identity(store).alias(
        aliasAdded["workspace"]!, kind: "claude_folder", value: aliasAdded["folder"]!,
        source: "human review \(id)")
    }
    if let identityLink { _ = try Identity(store).applyLink(identityLink) }
    if let record { try store.save(record, expected: nil) }
    try store.updateReview(after)
    decision.state = "applied"
    try IO.json(decision, to: file)
    return decisionID
  }
  public func undo(_ id: String) throws {
    guard UUID(uuidString: id) != nil else { throw MPError.invalid("Invalid review decision id") }
    let file = store.locations.file("review-decisions/\(id).json")
    var d = try IO.decode(ReviewDecision.self, file)
    if d.state == "undone" { return }
    if let record = d.recordAfter, let current = try store.record(record.id) {
      guard current.version == record.version else {
        throw MPError.conflict("Reviewed record changed after the decision")
      }
    }
    if let link = d.identityLink { try Identity(store).undoLink(link.id) }
    if let alias = d.aliasAdded {
      let rows = try store.db.run(
        "SELECT workspace_id FROM aliases WHERE kind='claude_folder' AND value=?", [alias["folder"]]
      )
      guard rows.allSatisfy({ $0["workspace_id"] == alias["workspace"] }) else {
        throw MPError.conflict("Mapping changed after review")
      }
      try store.db.run(
        "DELETE FROM aliases WHERE workspace_id=? AND kind='claude_folder' AND value=?",
        [alias["workspace"], alias["folder"]])
      for var record in try store.records(workspace: alias["workspace"])
      where record.provenance["folder"] == alias["folder"] && record.status != "retired" {
        let version = record.version
        record.version += 1
        record.status = "unmapped"
        try store.save(record, expected: version)
      }
    }
    if let journal = d.journal { try Journal(store.locations).undo(journal) }
    if let record = d.recordAfter, var current = try store.record(record.id) {
      let v = current.version
      current.status = "retired"
      current.version += 1
      try store.save(current, expected: v)
    }
    try store.updateReview(d.itemBefore)
    d.state = "undone"
    try IO.json(d, to: file)
  }
}
