import Foundation
import MemoPierWire

public enum ClaudeImportMode: String, Codable, CaseIterable, Sendable {
  case draft, recallOnly = "recall-only", approveStartup = "approve-startup"
}
public struct ClaudeFollowState: Codable, Sendable {
  public var folders: [String]
  public var lastSync: Double?
  public var lastReport: MemoryJSON?
  public init(folders: [String], lastSync: Double? = nil, lastReport: MemoryJSON? = nil) {
    self.folders = folders; self.lastSync = lastSync; self.lastReport = lastReport
  }
}
private struct DrySync: Error { let report: MemoryJSON }

extension ProjectManager {
  public func expectedStorage(root: String) throws -> String { Self.storage(try Self.canonicalInput(root)).path }
  /// Configures an explicit owner grant. MCP and hook paths never read these folders.
  public func followClaude(_ id: String, folders: [String] = [], current: Bool = false, off: Bool = false) throws -> ManagedProject {
    try locked {
      guard let i = try load().projects.firstIndex(where: { $0.id == id }) else { throw MemoryAPIError("authorization_failed", "Unknown project") }
      var registry = try load()
      guard !off || (folders.isEmpty && !current) else { throw MemoryAPIError("invalid_request", "--off cannot name folders") }
      if off { registry.projects[i].claudeFollow = nil }
      else {
        let currentFolders =
          current
          ? ClaudeMemory.folders(for: registry.projects[i].root, locations: locations)
            .map { Wire.canonical($0.path) }
            .filter { FileManager.default.fileExists(atPath: $0 + "/MEMORY.md") }
          : []
        let selected = folders + currentFolders
        guard selected.count <= 32, !selected.isEmpty else { throw MemoryAPIError("invalid_request", "Explicitly choose up to 32 Claude folders, --current or --off") }
        let existing = Set(registry.projects[i].claudeFollow?.folders ?? [])
        let paths = try Array(Set(selected.map { path -> String in
          let canonical = try Self.canonicalInput(path)
          guard existing.contains(canonical) || FileManager.default.fileExists(atPath: canonical + "/MEMORY.md") else { throw MemoryAPIError("invalid_request", "Not a Claude memory folder: " + canonical) }
          return canonical
        })).sorted()
        if registry.projects[i].claudeFollow?.folders != paths { registry.projects[i].claudeFollow = ClaudeFollowState(folders: paths) }
      }
      try save(registry)
      return registry.projects[i]
    }
  }
  public func syncClaude(_ id: String, dryRun: Bool = false) throws -> MemoryJSON {
    let project = try locked {
      guard let p = try load().projects.first(where: { $0.id == id }) else { throw MemoryAPIError("authorization_failed", "Unknown project") }
      return p
    }
    return try MemoryConnection(locations: locations, path: project.root, actor: "user", project: id).syncClaude(dryRun: dryRun)
  }
}

extension MemoryConnection {
  func syncClaude(dryRun: Bool) throws -> MemoryJSON {
    try withPolicy {
      var registry = try manager.load()
      guard let id = projectID, let i = registry.projects.firstIndex(where: { $0.id == id }) else { throw MemoryAPIError("authorization_failed", "Unknown project") }
      let project = registry.projects[i]
      let folders = project.claudeFollow?.folders ?? []
      let startedAt = Date().timeIntervalSince1970
      guard !folders.isEmpty else { return .object(["items": .array([]), "counts": .object([:]), "following": .bool(false), "dry_run": .bool(dryRun)]) }
      let store = try Store(Locations(home: locations.home, data: URL(fileURLWithPath: project.store)), access: managedAccess, lockWait: manager.remainingWait)
      let service = try MemoryService(store: store, workspace: id, actor: "user", path: path)
      #if DEBUG
      service.claudeFilesEnumerated = claudeFilesEnumerated
      #endif
      let report: MemoryJSON
      do {
        report = try store.db.transaction {
          let imported = try service.importClaudeMemory(folders.map { URL(fileURLWithPath: $0) }, mode: .recallOnly, following: true)
          var items = imported["items"]?.array ?? []
          let existing = try store.db.run("SELECT json FROM records WHERE workspace_id=? AND status IN ('active','candidate') AND json_extract(json,'$.provenance.claude_memory_file') IS NOT NULL", [id])
          for row in existing {
            let record = try service.decode(MemoryRecord.self, row["json"]!)
            guard let file = record.provenance["claude_memory_file"], folders.contains(URL(fileURLWithPath: file).deletingLastPathComponent().path),
              !FileManager.default.fileExists(atPath: file) else { continue }
            items.append(.object(["file": .string(file), "outcome": .string("source_missing"), "ref": .string(AgentSurface.format(service.reference(record)))]))
          }
          let mapped = items.map { item -> MemoryJSON in
            var object = item.object!
            let old = item["outcome"]?.string ?? "unknown"
            let outcome = old == "created" ? "new" : old == "updated" ? "revised" : old.hasPrefix("skipped_secret") || old.hasPrefix("skipped_unreadable") || old == "skipped_too_large" || old == "skipped_empty" ? "rejected" : old
            object["outcome"] = .string(outcome)
            if outcome == "rejected" { object["reason"] = .string(old) }
            return .object(object)
          }
          var counts: [String: MemoryJSON] = [:]
          for (outcome, files) in Dictionary(grouping: mapped, by: { $0["outcome"]?.string ?? "unknown" }) { counts[outcome] = .number(Double(files.count)) }
          let value = MemoryJSON.object(["items": .array(mapped), "counts": .object(counts), "following": .bool(true), "dry_run": .bool(dryRun), "since": project.claudeFollow?.lastSync.map(MemoryJSON.number) ?? .null])
          if dryRun { throw DrySync(report: value) }
          return value
        }
      } catch let preview as DrySync { return preview.report }
      registry.projects[i].claudeFollow?.lastSync = startedAt
      registry.projects[i].claudeFollow?.lastReport = report
      try manager.save(registry)
      return report
    }
  }
}
