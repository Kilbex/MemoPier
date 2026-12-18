import Foundation
import MemoPierWire

public struct ImportReport: Codable {
  public var total = 0
  public var imported = 0
  public var unchanged = 0
  public var reasons: [String: Int] = [:]
}
public final class Importer {
  let store: Store
  public init(_ store: Store) { self.store = store }
  public func run(_ folders: [MemoryFolder], mappings: [String: String] = [:]) throws
    -> ImportReport
  {
    var report = ImportReport()
    var canonicalMappings: [String: String] = [:]
    for (folder, path) in mappings {
      let source = Wire.canonical(folder)
      let target = Wire.canonical(path)
      guard canonicalMappings[source] == nil || canonicalMappings[source] == target else {
        throw MPError.conflict("Conflicting mappings for the same memory folder")
      }
      canonicalMappings[source] = target
    }
    let identity = Identity(store)
    for folder in folders {
      if Wire.isMemoryArtifact(folder.folder) { continue }
      let files = IO.files(URL(fileURLWithPath: folder.folder), suffix: ".md").filter {
        $0.lastPathComponent.lowercased() != "memory.md"
      }
      report.total += files.count
      if folder.classification == "unknown" {
        report.reasons["unmounted volume", default: 0] += files.count
        continue
      }
      let saved = try store.db.run(
        "SELECT workspace_id FROM aliases WHERE kind='claude_folder' AND value=?", [folder.folder]
      ).compactMap { $0["workspace_id"] }
      var workspace: String? = saved.count == 1 ? saved[0] : nil
      if workspace == nil {
        let path =
          canonicalMappings[Wire.canonical(folder.folder)]
          ?? (folder.classification == "live" ? folder.candidates.first?.path : nil)
        if let path, let resolved = try? identity.resolve(path) {
          workspace = resolved.workspace
          try identity.alias(
            resolved.workspace, kind: "claude_folder", value: folder.folder,
            source: "live path or explicit mapping")
        }
      }
      // A moved folder is never attached by name/origin alone. Rescue's
      // preview supplies evidence and explicit mapping; unresolved entries
      // remain accounted for here, without crossing a workspace boundary.
      guard let workspace else {
        report.reasons["unmapped", default: 0] += files.count
        try store.queue(
          ReviewItem(
            kind: "rescue_mapping", text: "Map Claude memory folder " + folder.folder,
            evidence: [
              "folder": folder.folder,
              "candidates": folder.candidates.map(\.path).joined(separator: "\n"),
            ], rank: 90))
        continue
      }
      let index =
        (try? IO.text(URL(fileURLWithPath: folder.folder).appendingPathComponent("MEMORY.md")))
        ?? ""
      for file in files {
        let id = "mem_" + IO.id(workspace + "|" + file.path)
        let old = try store.record(id)
        // Explicit revisions, retirements and consolidations detach the head
        // from automatic file refreshes; importing must not undo those decisions.
        if let old,
          old.authority != "imported" || old.supersededBy != nil || old.status == "retired"
        {
          report.unchanged += 1
          report.reasons["explicit memory decision", default: 0] += 1
          continue
        }
        let raw: Data
        do { raw = try IO.read(file) } catch {
          report.reasons["unreadable", default: 0] += 1
          continue
        }
        let text = String(decoding: raw, as: UTF8.self)
        let sha = IO.hash(raw)
        if old?.provenance["sha256"] == sha && old?.status != "unmapped" {
          report.unchanged += 1
          if old?.status != "active" { report.reasons[old!.status, default: 0] += 1 }
          continue
        }
        let fm = FrontMatter.parse(text)
        let line = index.components(separatedBy: .newlines).first {
          $0.contains("](\(file.lastPathComponent))")
        }
        let summary = fm.string("description") ?? line ?? file.lastPathComponent
        var record = MemoryRecord(
          id: id, workspace: workspace, statement: String(summary.prefix(400)),
          detail: String(fm.body.prefix(2000)))
        record.kind =
          ["feedback": "rule", "project": "fact", "reference": "reference", "user": "fact"][
            fm.string("type") ?? ""] ?? "fact"
        record.provenance = [
          "file": file.path, "folder": folder.folder, "sha256": sha, "index_line": line ?? "",
          "hidden_unicode": TextSafety.hidden(text).joined(separator: ","),
        ]
        if folder.classification == "moved", let oldPath = folder.oldPath {
          record.provenance["earlier_path"] = oldPath
        }
        let modified =
          (try file.resourceValues(forKeys: [.contentModificationDateKey])).contentModificationDate?
          .timeIntervalSince1970 ?? Date().timeIntervalSince1970
        record.provenance["modified"] = String(modified)
        record.updated = modified
        record.created = old?.created ?? modified
        record.version = (old?.version ?? 0) + 1
        let claudeOnly = [
          "Monitor", "ScheduleWakeup", "CronCreate", "SendMessage", "TodoWrite", "CLAUDE.md",
          "~/.claude/",
        ]
        if claudeOnly.contains(where: text.contains) { record.audience = "claude" }
        if Snapshot.series(file.lastPathComponent) != nil {
          record.kind = "checkpoint"
          record.expiresAt = modified + 14 * 86400
          if record.expiresAt! < Date().timeIntervalSince1970 { record.status = "expired" }
        }
        if TextSafety.secret(text) {
          record.status = "withheld_secret"
          try store.queue(
            ReviewItem(
              kind: "secret_notice", text: "Possible secret withheld", workspace: workspace,
              evidence: ["file": file.path], rank: 100))
        }
        try store.save(record, expected: old?.version)
        report.imported += 1
        if record.status != "active" { report.reasons[record.status, default: 0] += 1 }
        if fm.string("type") == "user" {
          // Private workspaces cannot contribute Mac-tier candidates.
          let isPrivate =
            try store.db.run("SELECT private FROM workspaces WHERE id=?", [workspace]).first?[
              "private"] != "0"
          if !isPrivate && record.status == "active" {
            try store.queue(
              ReviewItem(
                kind: "mac_tier", text: TextSafety.clean(record.statement), workspace: workspace,
                evidence: ["file": file.path, "record": id], rank: 30))
          }
        }
      }
      let imported = try store.records(workspace: workspace).filter {
        $0.authority == "imported" && $0.provenance["file"] != nil
          && ["active", "expired", "superseded"].contains($0.status)
      }
      let series = Dictionary(
        grouping: imported.filter {
          Snapshot.series(URL(fileURLWithPath: $0.provenance["file"]!).lastPathComponent)
            != nil
        }
      ) { r in
        (r.provenance["folder"] ?? "") + "|"
          + Snapshot.series(URL(fileURLWithPath: r.provenance["file"]!).lastPathComponent)!
          .stem
      }
      for records in series.values where records.count > 1 {
        let ordered = records.sorted {
          Snapshot.series(URL(fileURLWithPath: $0.provenance["file"]!).lastPathComponent)!.order
            < Snapshot.series(URL(fileURLWithPath: $1.provenance["file"]!).lastPathComponent)!.order
        }
        var newest = ordered.last!
        let older = ordered.dropLast()
        let links = older.map(\.id).sorted()
        if newest.supersededBy == nil && newest.status != "retired" && newest.supersedes != links {
          let v = newest.version
          newest.supersedes = links
          newest.version += 1
          try store.save(newest, expected: v)
        }
        for var r in older where r.status == "active" || r.status == "expired" {
          let v = r.version
          r.status = "superseded"
          r.version += 1
          try store.save(r, expected: v)
        }
      }
    }
    return report
  }
}
