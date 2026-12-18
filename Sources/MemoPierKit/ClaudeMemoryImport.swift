import Foundation
import MemoPierWire

/// One-way bridge from Claude Code's native auto-memory into a managed project, so Codex
/// and other agents can recall what Claude learned. Claude keeps writing its own files;
/// MemoPier never edits them. Re-running is idempotent: one memory per topic file
/// (`topic_key` `claude-memory:<file>`), refreshed only while nobody has changed it since.
enum ClaudeMemory {
  static let topicPrefix = "claude-memory:"
  static let reason = "Imported from Claude Code auto-memory."
  static func projectsDirectory(_ locations: Locations) -> URL {
    let home = AgentConfiguration.environment("CLAUDE_CONFIG_DIR", locations)
      .map { URL(fileURLWithPath: $0) } ?? locations.user(".claude")
    return home.appendingPathComponent("projects")
  }

  /// Claude Code 2.1 keys auto-memory by the main worktree's Git root (linked worktrees
  /// share it), or by the project root outside Git: every non-alphanumeric character
  /// becomes `-`. Keys over 200 characters are hashed by Claude and are not guessed here.
  static func folders(for root: String, locations: Locations) -> [URL] {
    var keys = [root]
    if let common = Run.git(root, ["rev-parse", "--path-format=absolute", "--git-common-dir"]) {
      let url = URL(fileURLWithPath: common)
      if url.lastPathComponent == ".git" {
        keys.insert(Wire.canonical(url.deletingLastPathComponent().path), at: 0)
      }
    }
    var folders: [URL] = []
    for key in keys where Discovery.encoded(key).count <= 200 {
      let folder = Discovery(locations).effectiveMemory(key)
      if !folders.contains(folder) { folders.append(folder) }
    }
    return folders
  }
  /// The notes Claude Code keeps for one folder: how many, when the newest changed, and the
  /// index (`MEMORY.md`) or the folder itself when it has none.
  struct FolderNotes {
    let count: Int
    let newest: Double
    let path: String
  }
  /// Finds the folder as `folders(for:)` does, from Git's pointer files instead of a `git`
  /// process, so it may run on a `pickup` path: the main worktree (shared by linked worktrees),
  /// then the repository's top, or the folder itself outside Git. The first candidate holding a
  /// note is used. Only the listing and modification times are read; no note is opened.
  static func notes(for path: String, locations: Locations) -> FolderNotes? {
    let folder = Wire.canonical(path)
    var walk = RepositoryWalk(), keys: [String] = []
    if let repository = walk.repository(folder) {
      if repository.common.lastPathComponent == ".git" { keys.append(Wire.canonical(repository.common.deletingLastPathComponent().path)) }
      keys.append(repository.top)
    } else { keys.append(folder) }
    var seen = Set<String>()
    for key in keys where seen.insert(key).inserted && Discovery.encoded(key).count <= 200 {
      let memory = Discovery(locations).effectiveMemory(key)
      // The index in any spelling: on a case-insensitive volume `memory.md` is that file.
      let times = IO.files(memory, suffix: ".md").filter { $0.lastPathComponent.lowercased() != "memory.md" }.compactMap { file -> Double? in
        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
        guard values?.isRegularFile == true else { return nil }
        return values?.contentModificationDate?.timeIntervalSince1970 ?? 0
      }
      guard let newest = times.max() else { continue }
      let index = memory.appendingPathComponent("MEMORY.md")
      return FolderNotes(count: times.count, newest: newest, path: FileManager.default.fileExists(atPath: index.path) ? index.path : memory.path)
    }
    return nil
  }
  static func kind(_ type: String?) -> String {
    ["feedback": "lesson", "user": "fact", "project": "fact", "reference": "fact"][type ?? ""]
      ?? "fact"
  }
  /// A summary must be one assertion of at most 400 characters; prefer a sentence boundary.
  static func summary(_ text: String) -> String {
    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard clean.count > 400 else { return clean }
    let head = String(clean.prefix(399))
    if let end = head.range(of: ". ", options: .backwards),
      head.distance(from: head.startIndex, to: end.lowerBound) > 120
    {
      return String(head[..<end.lowerBound]) + "."
    }
    return head + "…"
  }
}

extension MemoryService {
  /// Imports topic files (never `MEMORY.md`, which only indexes them) in one transaction.
  func importClaudeMemory(_ folders: [URL], mode: ClaudeImportMode, following: Bool = false) throws -> MemoryJSON {
    let publish = mode != .draft
    var counts: [String: Int] = [:]
    var items: [MemoryJSON] = []
    func note(_ file: URL, _ outcome: String, _ ref: MemoryReference? = nil) {
      counts[outcome, default: 0] += 1
      var item: [String: MemoryJSON] = [
        "file": .string(file.path), "outcome": .string(outcome),
      ]
      if let ref { item["ref"] = .string(AgentSurface.format(ref)) }
      items.append(.object(item))
    }
    let files = folders.flatMap { folder in
      IO.files(folder, suffix: ".md").filter { $0.lastPathComponent.lowercased() != "memory.md" }
    }
    // Newest copy first, so an older copy of the same topic (a pre-move folder) never
    // replaces a newer import.
    var dated: [(URL, Double)] = files.map { file in
      let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
        .contentModificationDate?.timeIntervalSince1970 ?? 0
      return (file, modified)
    }
    dated.sort { a, b in a.1 == b.1 ? a.0.path < b.0.path : a.1 > b.1 }
    #if DEBUG
    try claudeFilesEnumerated?()
    #endif
    for (file, modified) in dated {
      guard let raw = try? IO.read(file, limit: 65_536) else {
        note(file, "skipped_unreadable_or_too_large")
        continue
      }
      let text = String(decoding: raw, as: UTF8.self)
      guard !TextSafety.secret(text), TextSafety.hidden(text).isEmpty else {
        note(file, "skipped_secret_or_hidden_characters")
        continue
      }
      let fm = FrontMatter.parse(text)
      let body = fm.body.trimmingCharacters(in: .whitespacesAndNewlines)
      let described =
        fm.string("description") ?? fm.string("name")
        ?? file.deletingPathExtension().lastPathComponent
      guard !described.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        note(file, "skipped_empty")
        continue
      }
      guard body.utf8.count <= 32_768 else {
        note(file, "skipped_too_large")
        continue
      }
      let type = fm["metadata"]?.mapValue?["type"]?.stringValue ?? fm.string("type")
      let topic = ClaudeMemory.topicPrefix + file.lastPathComponent
      let sha = IO.hash(raw)
      let statement = ClaudeMemory.summary(described)
      let origin = "Claude Code auto-memory: " + file.path
      // Decoded YAML and file names can carry what the raw text check could not see; skip
      // the file instead of failing the whole import.
      guard
        [statement, body, origin, topic].allSatisfy({
          !TextSafety.secret($0) && TextSafety.hidden($0).isEmpty
        })
      else {
        note(file, "skipped_secret_or_hidden_characters")
        continue
      }
      // A live (active or draft) record owns the topic; retired copies are history.
      let existing = try store.db.run(
        "SELECT json FROM records WHERE workspace_id=? AND json_extract(json,'$.topicKey')=? ORDER BY CASE WHEN status IN ('active','candidate') THEN 0 ELSE 1 END, json_extract(json,'$.updated') DESC",
        [workspace, topic]
      ).map { try decode(MemoryRecord.self, $0["json"]!) }
      if let old = existing.first {
        if old.provenance["claude_memory_sha256"] == sha {
          note(file, "unchanged", reference(old))
          continue
        }
        // An older copy of the note in another followed folder (the project's folder before a
        // move) is not a change to it, whatever the owner has decided about the note since.
        // Checked after that decision, every sync reported such a copy as a changed note.
        guard file.path == old.provenance["claude_memory_file"] || modified > Double(old.provenance["claude_memory_modified"] ?? "0") ?? 0 else {
          note(file, "skipped_older_copy", reference(old))
          continue
        }
        // Any revision after the import (an edit, retirement, consolidation) is an
        // explicit decision that a refreshed file must not undo.
        guard old.provenance["claude_memory_revision"] == String(old.version),
          ["active", "candidate"].contains(old.status), !(following && old.reviewedBy == "user")
        else {
          note(file, following ? "kept_local" : "skipped_changed_since_import", reference(old))
          if following {
            let prior = try store.db.run("SELECT 1 FROM memory_audit WHERE workspace_id=? AND record_id=? AND json_extract(json,'$.operation')='sync.claude.kept_local' AND json_extract(json,'$.detail.sha256')=? LIMIT 1", [workspace, old.id, sha])
            if prior.isEmpty { try audit("sync.claude.kept_local", record: old, detail: .object(["file": .string(file.path), "sha256": .string(sha)])) }
          }
          continue
        }
      }
      let old = existing.first
      let source = MemorySource(
        reference: MemoryReference(kind: "source", id: RecordID.random("src_"), version: 1),
        workspace: workspace, content: text, sha256: sha,
        origin: origin, actor: "claude-code", session: nil,
        created: Date().timeIntervalSince1970)
      try store.db.run(
        "INSERT INTO memory_sources VALUES(?,?,?)",
        [
          source.reference.id, workspace,
          String(decoding: try Wire.encode(source), as: UTF8.self),
        ])
      var r = old ?? MemoryRecord(workspace: workspace, statement: "")
      r.statement = statement
      r.detail = body
      r.kind = ClaudeMemory.kind(type)
      r.authority = "agent"
      r.scopeLevel = "workspace"
      r.audience = "any"
      r.confidentiality = "private"
      r.createdBy = "claude-code"
      r.topicKey = topic
      r.applicability = MemoryApplicability()
      r.evidence = [source.reference]
      r.status = following ? (old?.status ?? "active") : publish ? "active" : "candidate"
      r.reviewedBy = following && old != nil ? old?.reviewedBy : publish ? (mode == .recallOnly ? "claude-code" : actor) : nil
      r.reviewReason = publish ? ClaudeMemory.reason : nil
      r.rememberFingerprint = nil
      r.version = (old?.version ?? 0) + 1
      r.updated = Date().timeIntervalSince1970
      r.provenance = [
        "claude_memory_file": file.path, "claude_memory_sha256": sha,
        "claude_memory_modified": String(modified), "claude_memory_revision": String(r.version),
      ]
      try store.save(r, expected: old?.version)
      try audit(
        "import.claude", record: r, refs: [source.reference],
        detail: .object(["file": .string(file.path), "sha256": .string(sha), "mode": .string(mode.rawValue),
                         "following": .bool(following), "outcome": .string(old == nil ? "new" : "revised")]))
      note(file, old == nil ? "created" : "updated", reference(r))
    }
    return .object([
      "folders": .array(folders.map { .string($0.path) }),
      "counts": try .value(counts), "items": .array(items),
    ])
  }
}

extension MemoryConnection {
  /// Management-only import (never exposed as an agent tool): reads files outside the
  /// project on this Mac and writes attributed memories through the managed policy gate.
  func importClaudeMemory(folders: [URL]?, mode: ClaudeImportMode) throws -> MemoryJSON {
    try withPolicy {
      guard let project, let p = try manager.load().projects.first(where: { $0.id == project })
      else { throw MemoryAPIError("authorization_failed", "Unknown device-local project") }
      let store = try Store(
        Locations(home: locations.home, data: URL(fileURLWithPath: p.store)),
        access: managedAccess, lockWait: manager.remainingWait)
      let service = try MemoryService(store: store, workspace: project, actor: actor, path: path)
      var report = try store.db.transaction {
        try service.importClaudeMemory(
          folders ?? ClaudeMemory.folders(for: p.root, locations: locations), mode: mode)
      }.object!
      if Run.git(p.root, ["rev-parse", "--show-toplevel"]).map(Wire.canonical) != p.root
        && folders == nil && Run.git(p.root, ["rev-parse", "--git-dir"]) != nil
      {
        // Claude's folder covers the whole repository, not only this selected subproject.
        report["repository_wide"] = .bool(true)
      }
      return .object(report)
    }
  }
}

extension ProjectManager {
  /// Enumerate native memory folders only when the owner opens Import. Unmatched
  /// folders include moved/orphaned projects and are never selected automatically.
  public func claudeImportFolders(_ id: String) throws -> [ClaudeImportFolder] {
    try locked {
      guard let p = try load().projects.first(where: { $0.id == id }) else {
        throw MemoryAPIError("authorization_failed", "Unknown project")
      }
      var folders = try claudeImportFolders(root: p.root)
      let currentSet = Set(ClaudeMemory.folders(for: p.root, locations: locations).map { Wire.canonical($0.path) })
      for path in p.claudeFollow?.folders ?? [] where !folders.contains(where: { $0.path == path }) {
        let available = FileManager.default.fileExists(atPath: path + "/MEMORY.md")
        let entries = IO.files(URL(fileURLWithPath: path), suffix: ".md").filter { $0.lastPathComponent.lowercased() != "memory.md" }.count
        folders.append(ClaudeImportFolder(path: path, entries: entries, current: currentSet.contains(path), available: available))
      }
      return folders
    }
  }
  public func claudeImportFolders(root: String) throws -> [ClaudeImportFolder] {
      let root = try Self.canonicalInput(root)
      let current = Set(ClaudeMemory.folders(for: root, locations: locations).map { Wire.canonical($0.path) })
      let native = IO.files(ClaudeMemory.projectsDirectory(locations)).map { $0.appendingPathComponent("memory") }
      let folders = Set(native.map { Wire.canonical($0.path) }).union(current)
      return folders.compactMap { path in
        guard FileManager.default.fileExists(atPath: path + "/MEMORY.md") else { return nil }
        let entries = IO.files(URL(fileURLWithPath: path), suffix: ".md").filter { $0.lastPathComponent.lowercased() != "memory.md" }.count
        guard entries > 0 else { return nil }
        return ClaudeImportFolder(path: path, entries: entries, current: current.contains(path))
      }.sorted { $0.current == $1.current ? $0.path < $1.path : $0.current }
  }
  /// Herdway's "Import from Claude Code": imports this project's Claude auto-memory, or the
  /// explicitly chosen folders (for example a pre-move folder found by rescue).
  public func importClaudeMemory(
    _ id: String, folders: [String]? = nil, actor: String = MemoryService.userActor,
    publish: Bool = true
  ) throws -> MemoryJSON {
    try importClaudeMemory(id, folders: folders, actor: actor, mode: publish ? .approveStartup : .draft)
  }
  public func importClaudeMemory(
    _ id: String, folders: [String]? = nil, actor: String = MemoryService.userActor,
    mode: ClaudeImportMode
  ) throws -> MemoryJSON {
    let p = try locked {
      guard let p = try load().projects.first(where: { $0.id == id }) else {
        throw MemoryAPIError("authorization_failed", "Project is not registered on this device")
      }
      return p
    }
    let explicit = try folders.map { list in
      try list.map { path -> URL in
        let canonical = try Self.canonicalInput(path)
        // Only Claude Code memory folders (they always keep a MEMORY.md index), never an
        // arbitrary folder of Markdown files.
        guard
          (try? URL(fileURLWithPath: canonical).resourceValues(forKeys: [.isDirectoryKey]))?
            .isDirectory == true,
          FileManager.default.fileExists(atPath: canonical + "/MEMORY.md")
        else {
          throw MemoryAPIError(
            "invalid_request", "Not a Claude Code memory folder (no MEMORY.md): \(path)")
        }
        return URL(fileURLWithPath: canonical)
      }
    }
    return try MemoryConnection(
      locations: locations, path: p.root, actor: actor, project: id
    ).importClaudeMemory(folders: explicit, mode: mode)
  }
}

public struct ClaudeImportFolder: Codable, Sendable, Identifiable {
  public let path: String
  public let entries: Int
  public let current: Bool
  public let available: Bool?
  public var id: String { path }
  public init(path: String, entries: Int, current: Bool, available: Bool? = nil) {
    self.path = path; self.entries = entries; self.current = current; self.available = available
  }
}
