import Darwin
import Foundation
import MemoPierWire

struct WorkNotesPolicy: Codable {
  var enabled: Bool? = nil
  var changedAt: Double? = nil
  var excluded: [String: String] = [:]
  var cleared: [String: Double] = [:]
  var clearedAt: Double? = nil
  /// Count-only fallback when the optional note database cannot accept an audit write.
  var pickupCounters: [String: Int]? = nil
  /// An exclusion recorded under any of the root's keys applies to all of them.
  func excludes(_ root: WorkNoteRoot) -> Bool { root.keys.contains { excluded[$0] != nil } }
  /// Notes recorded at or before this time were cleared, Mac-wide or under any of the root's keys.
  func clearedTime(_ root: WorkNoteRoot) -> Double { root.keys.reduce(clearedAt ?? 0) { max($0, cleared[$1] ?? 0) } }
}

/// A pass-local cache of Git directory and worktree pointer lookups. A missing
/// launch directory has no repository, even when an ancestor still exists.
struct RepositoryWalk {
  struct Repository {
    var top: String
    var common: URL
    var identity: String
  }
  private var visited: [String: Repository?] = [:]

  mutating func repository(_ path: String, canRead: (String) -> Bool = { _ in true }) -> Repository? {
    guard canRead(path) else { return nil }
    if let cached = visited[path] { return cached }
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else { return nil }
    var folder = URL(fileURLWithPath: path)
    var parents: [String] = []
    var found: Repository?
    while folder.path != "/" {
      guard canRead(folder.path) else { return nil }
      if let cached = visited[folder.path] { found = cached; break }
      parents.append(folder.path)
      var blocked = false
      let common = Wire.gitCommonDirectory(folder) { candidate in
        let allowed = canRead(candidate)
        if !allowed { blocked = true }
        return allowed
      }
      guard !blocked else { return nil }
      if let common, canRead(common.path), let identity = Wire.persistentIdentity(common.path) {
        found = Repository(top: folder.path, common: common, identity: identity)
        break
      }
      folder.deleteLastPathComponent()
    }
    for parent in parents { visited.updateValue(found, forKey: parent) }
    return found
  }
}

public struct WorkNoteRoot: Sendable {
  public let key: String
  public let path: String
  /// For a repository, the plain-folder key its main worktree folder had before `git init`.
  /// Notes and the owner's exclusions and clears filed under it still belong to this root:
  /// they are read under both keys and never moved. Linked worktrees share it with the
  /// repository key, except where the Git directory is kept outside the main folder: Git keeps
  /// no record of that folder, so each worktree reads its own top's key. A subfolder's earlier
  /// key is not read.
  public let folderKey: String?
  /// Every key this root's notes and decisions may be filed under, the current one first.
  public var keys: [String] { folderKey.map { [key, $0] } ?? [key] }
  init(key: String, path: String, folderKey: String? = nil) {
    self.key = key; self.path = path; self.folderKey = folderKey
  }
  /// Whether two roots share a key: the same repository, or a folder and the repository it became.
  func overlaps(_ other: WorkNoteRoot) -> Bool { !Set(keys).isDisjoint(with: other.keys) }
  /// The OS temporary folders, canonical. System paths, so they are resolved once per process.
  private static let temporaryFolders = ["/private/var", "/var/folders", "/private/tmp", "/tmp"].map(Wire.canonical)
  private static let temporaryFoldersLock = NSLock()
  nonisolated(unsafe) private static var temporaryFoldersOverride: [String]?
  private static var activeTemporaryFolders: [String] {
    if let folders = temporaryFoldersForTesting { return folders.map(Wire.canonical) }
    return temporaryFolders
  }
  static var temporaryFoldersForTesting: [String]? {
    get {
      temporaryFoldersLock.lock()
      defer { temporaryFoldersLock.unlock() }
      return temporaryFoldersOverride
    }
    set {
      temporaryFoldersLock.lock()
      defer { temporaryFoldersLock.unlock() }
      temporaryFoldersOverride = newValue
    }
  }
  /// Where macOS mounts volumes. A test points the default at a fixture on its own thread.
  static var volumesFolder: String {
    #if DEBUG
    if let folder = volumesForTesting { return folder }
    #endif
    return "/Volumes"
  }
  #if DEBUG
  static var volumesForTesting: String? {
    get { Thread.current.threadDictionary["MemoPier.WorkNoteRoot.volumes"] as? String }
    set { Thread.current.threadDictionary["MemoPier.WorkNoteRoot.volumes"] = newValue }
  }
  #endif
  /// Uses Git's pointer files, never a subprocess or a file in the user's project. A folder
  /// directly in `volumes` is where a disk mounts: it is refused whether or not one is mounted
  /// there, because a folder standing there while the disk is away has a key no session reaches.
  /// `volumes` is `/Volumes` unless a test names a fixture.
  public static func resolve(_ input: String, home: URL, volumes: String? = nil,
                             canRead: (String) -> Bool = { _ in true }) throws -> WorkNoteRoot {
    guard input.hasPrefix("/") else { throw MemoryAPIError("invalid_root", "Choose an absolute folder") }
    guard canRead(input), canRead(home.path) else { throw MemoryAPIError("invalid_root", "Work-note folder is unavailable") }
    let path = Wire.canonical(input), homePath = Wire.canonical(home.path)
    guard canRead(path) else { throw MemoryAPIError("invalid_root", "Work-note folder is unavailable") }
    let mounts = volumes.map(Wire.canonical) ?? volumesFolder
    func mountPoint(_ folder: String) -> Bool {
      folder == mounts || (folder as NSString).deletingLastPathComponent == mounts
    }
    if path == homePath { throw MemoryAPIError("home_root", "Work notes cannot be filed under the home folder") }
    if activeTemporaryFolders.contains(where: { Wire.under(path, $0) }) {
      throw MemoryAPIError("temporary_root", "Work notes are not kept for temporary folders")
    }
    let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey, .isVolumeKey])
    guard values?.isDirectory == true else { throw MemoryAPIError("invalid_root", "Work-note folder is unavailable") }
    if path == "/" || values?.isVolume == true || ["/Volumes", "/Users"].contains(path) || mountPoint(path) {
      throw MemoryAPIError("volume_root", "Choose a folder inside the volume")
    }
    var walk = RepositoryWalk(), blocked = false
    let repo = walk.repository(path) { candidate in
      let allowed = canRead(candidate)
      if !allowed { blocked = true }
      return allowed
    }
    // A denied Git pointer is not evidence that this is a plain folder. Never
    // file a linked worktree's note under a different identity while it is unread.
    guard !blocked else { throw MemoryAPIError("invalid_root", "Work-note folder is unavailable") }
    if let repo {
      if repo.top == homePath { throw MemoryAPIError("home_root", "Work notes cannot be filed under the home folder") }
      if repo.top != path, mountPoint(repo.top) || (try? URL(fileURLWithPath: repo.top).resourceValues(forKeys: [.isVolumeKey]))?.isVolume == true {
        throw MemoryAPIError("volume_root", "Choose a folder inside the volume")
      }
      return repository(repo)
    }
    guard let identity = Wire.persistentIdentity(path) else { throw MemoryAPIError("invalid_root", "Work-note folder is unavailable") }
    return WorkNoteRoot(key: "folder_" + IO.hash(identity), path: path)
  }
  /// A repository's root, without `resolve`'s checks of the folder asked for.
  static func repository(_ repo: RepositoryWalk.Repository) -> WorkNoteRoot {
    // The folder `git init` ran in: the parent of a common directory named .git, which linked
    // worktrees share. A Git directory kept elsewhere names no such folder; the top stands in.
    let main = repo.common.lastPathComponent == ".git" ? repo.common.deletingLastPathComponent().path : repo.top
    return WorkNoteRoot(key: "git_" + IO.hash(repo.identity), path: repo.top,
      folderKey: Wire.persistentIdentity(main).map { "folder_" + IO.hash($0) })
  }
}

extension ProjectManager {
  public var workNotesFile: URL { directory.appendingPathComponent("worknotes.sqlite") }
  public func registeredProjects() throws -> [ManagedProject] { try locked { try load().projects } }
  public func workNotesEnabled() throws -> Bool { try load().workNotesPolicy?.enabled == true }
  public func workNotesDecisionMade() throws -> Bool { try load().workNotesPolicy?.enabled != nil }
  public func setGlobalWorkNotes(_ enabled: Bool) throws {
    try locked {
      var registry = try load(), policy = registryPolicy()
      policy.enabled = enabled; policy.changedAt = Date().timeIntervalSince1970
      registry.workNotesPolicy = policy
      try save(registry)
    }
  }
  private func registryPolicy() -> WorkNotesPolicy { (try? load().workNotesPolicy) ?? WorkNotesPolicy() }
  /// Whether a registered project's own (older) switch turned notes off for this root.
  private func projectSwitchExcludes(_ root: WorkNoteRoot, in registry: ProjectRegistry) -> Bool {
    registry.projects.contains { project in
      project.workNotes == false && (try? WorkNoteRoot.resolve(project.root, home: locations.home))?.overlaps(root) == true
    }
  }
  func notesAllowed(_ root: WorkNoteRoot, in registry: ProjectRegistry) -> Bool {
    guard let policy = registry.workNotesPolicy, policy.enabled == true, !policy.excludes(root) else { return false }
    return !projectSwitchExcludes(root, in: registry)
  }
  func notesAllowed(_ root: WorkNoteRoot) throws -> Bool {
    notesAllowed(root, in: try load())
  }
  public func excludeWorkNotes(root path: String, excluded: Bool) throws {
    try locked {
      let root = try WorkNoteRoot.resolve(path, home: locations.home)
      var registry = try load(), policy = registryPolicy()
      // Under every key, so the exclusion holds if the repository's folder is ever plain again.
      if excluded { for key in root.keys { policy.excluded[key] = root.path } }
      else {
        for key in root.keys { policy.excluded[key] = nil }
        for i in registry.projects.indices where registry.projects[i].workNotes == false {
          if (try? WorkNoteRoot.resolve(registry.projects[i].root, home: locations.home))?.overlaps(root) == true { registry.projects[i].workNotes = nil }
        }
      }
      registry.workNotesPolicy = policy; try save(registry)
    }
  }
  public func workNotesExcluded(root path: String) throws -> Bool {
    let root = try WorkNoteRoot.resolve(path, home: locations.home), registry = try load()
    return registry.workNotesPolicy?.excludes(root) == true || projectSwitchExcludes(root, in: registry)
  }
  /// Old app binaries can still inspect notes. Changes now belong to the Mac-wide switch.
  public func setWorkNotes(_ id: String, enabled: Bool) throws -> ManagedProject {
    throw MemoryAPIError("global_worknotes", "Use memopier worknotes --on or --off; notes now live outside projects")
  }
  private func projectRoot(_ id: String) throws -> String {
    guard let p = try load().projects.first(where: { $0.id == id }) else { throw MemoryAPIError("authorization_failed", "Unknown project") }
    try validate(p, path: p.root)
    return p.root
  }
  func notesDatabase(writing: Bool = false, preserveJournalMode: Bool = false) throws -> Database? {
    if !writing && !FileManager.default.fileExists(atPath: workNotesFile.path) { return nil }
    if writing { try IO.mkdir(directory) }
    let db = try Database(workNotesFile, readOnly: !writing,
      managementInspection: snapshotNotesForInspection && !writing, existingOnly: !writing,
      preserveJournalMode: preserveJournalMode)
    try db.run("PRAGMA busy_timeout=250")
    if writing {
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: workNotesFile.path)
      try db.run("PRAGMA journal_mode=WAL")
      try db.run("CREATE TABLE IF NOT EXISTS notes(root_key TEXT NOT NULL,id TEXT NOT NULL,last_record REAL NOT NULL,json TEXT NOT NULL,path TEXT NOT NULL,PRIMARY KEY(root_key,id))")
      try db.run("CREATE TABLE IF NOT EXISTS audit(sequence INTEGER PRIMARY KEY AUTOINCREMENT,json TEXT NOT NULL)")
      try db.run("CREATE INDEX IF NOT EXISTS audit_op_ws ON audit(json_extract(json,'$.operation'),json_extract(json,'$.workspace'),sequence)")
      // Additive upgrades belong only to write-open. Recheck must preserve even
      // an older database byte-for-byte until its next ordinary write.
      try db.run("CREATE INDEX IF NOT EXISTS audit_op_ts ON audit(json_extract(json,'$.operation'),CAST(json_extract(json,'$.timestamp') AS REAL),sequence)")
      try db.run("CREATE INDEX IF NOT EXISTS audit_op_actor_seq ON audit(json_extract(json,'$.operation'),json_extract(json,'$.actor'),sequence)")
      try db.run("CREATE INDEX IF NOT EXISTS audit_put_note ON audit(json_extract(json,'$.operation'),json_extract(json,'$.detail.note'),sequence) WHERE json_extract(json,'$.operation')='worknote.put' AND json_extract(json,'$.detail.outcome') IN ('stored','replaced','pruned')")
      try db.run("CREATE TABLE IF NOT EXISTS audit_retention(day INTEGER PRIMARY KEY)")
      try db.run("CREATE INDEX IF NOT EXISTS notes_filing ON notes(json_extract(json,'$.fields.filed_as'),last_record)")
      // Root counts can use this covering index without fetching the JSON
      // payload of every retained session. Existing stores upgrade on a write.
      try db.run("CREATE INDEX IF NOT EXISTS notes_root_time ON notes(root_key,last_record DESC)")
      // Count coverage from a small index, without reparsing every retained report.
      try db.run("CREATE INDEX IF NOT EXISTS notes_files_unknown ON notes(json_extract(json,'$.fields.session.agent'),last_record) WHERE " + Self.unknownFilesPredicate)
    }
    return db
  }
  @discardableResult
  func noteAudit(_ operation: String, root: String? = nil, actor: String, session: String? = nil, detail: MemoryJSON, db: Database? = nil) throws -> Bool {
    let auditDB: Database
    if let db { auditDB = db }
    else {
      guard FileManager.default.fileExists(atPath: workNotesFile.path) else { return false }
      auditDB = try Database(workNotesFile, existingOnly: true)
    }
    let db = auditDB
    try db.run("PRAGMA busy_timeout=250")
    let event: MemoryJSON = .object(["operation": .string(operation), "timestamp": .number(Date().timeIntervalSince1970),
      "actor": .string((["user"] + AgentHost.identifiers).contains(actor) ? actor : "other"), "workspace": root.map(MemoryJSON.string) ?? .null,
      "session": session.map(MemoryJSON.string) ?? .null, "detail": detail])
    try db.run("INSERT INTO audit(json) VALUES(?)", [String(decoding: try Wire.encode(event), as: UTF8.self)])
    return true
  }
  func countPickupWithoutAudit(actor: String, outcome: String, characters: Int) throws {
    try withDeadline(0.25) { try locked {
      var registry = try load(), policy = registryPolicy()
      let now = Int(Date().timeIntervalSince1970)
      var counts = (policy.pickupCounters ?? [:]).filter { Int($0.key.split(separator: "|").first ?? "0") ?? 0 >= now - 366 * 86400 }
      let host = AgentHost.identifiers.contains(actor) ? actor : "other"
      counts["\(now)|\(host)|\(outcome)|\(characters)", default: 0] += 1
      policy.pickupCounters = counts; registry.workNotesPolicy = policy; try save(registry)
    } }
  }
  public func putWorkNote(root path: String, note input: MemoryJSON, now: Double = Date().timeIntervalSince1970) throws -> MemoryJSON {
    var notesEnabledVerified = false
    do {
      return try locked {
        guard try workNotesEnabled() else { throw MemoryAPIError("worknotes_off", "Work notes are off for this Mac") }
        notesEnabledVerified = true
        let root = try WorkNoteRoot.resolve(path, home: locations.home)
        guard try notesAllowed(root) else { throw MemoryAPIError("excluded_root", "Work notes are excluded for this folder") }
        let note = try WorkNote.validate(input, root: root.path, now: now)
        let policy = registryPolicy()
        let db = try notesDatabase(writing: true)!
        return try db.transaction {
          let day = String(Int(now / 86400))
          if try db.run("SELECT 1 FROM audit_retention WHERE day=?", [day]).isEmpty {
            try db.run("DELETE FROM audit WHERE json_extract(json,'$.timestamp') < CAST(? AS REAL)", [String(now - 90 * 86400)])
            try db.run("DELETE FROM audit_retention")
            try db.run("INSERT INTO audit_retention VALUES(?)", [day])
          }
          // A session filed before `git init` may hold its later copy under the folder key.
          let keys = Self.placeholders(root.keys)
          let previous = try db.run("SELECT json FROM notes WHERE root_key IN (\(keys)) AND id=? ORDER BY \(Self.laterCopyFirst) LIMIT 1", root.keys + [note.id]).first
            .flatMap { try? JSONDecoder().decode(WorkNote.self, from: Data(($0["json"] ?? "").utf8)) }
          var outcome = note.lastRecord <= policy.clearedTime(root) ? "older"
            : previous.map { $0.observed >= note.observed || $0.lastRecord > note.lastRecord ? "older" : "replaced" } ?? "stored"
          if outcome != "older" {
            try db.run("INSERT OR REPLACE INTO notes VALUES(?,?,?,?,?)", [root.key, note.id, String(note.lastRecord), String(decoding: try Wire.encode(note), as: UTF8.self), root.path])
          }
          try db.run("DELETE FROM notes WHERE last_record<CAST(? AS REAL)", [String(now - 14 * 86400)])
          // One root keeps its 20 newest sessions across its keys, each with every copy it has.
          try db.run("DELETE FROM notes WHERE root_key IN (\(keys)) AND id NOT IN (SELECT id FROM notes WHERE root_key IN (\(keys)) GROUP BY id ORDER BY MAX(last_record) DESC,id LIMIT \(WorkNote.capacity))", root.keys + root.keys)
          // Most stores fit. Only compare observations across the whole Mac when a copy must be evicted.
          if try db.run("SELECT COUNT(*) > 2000 AS over_capacity FROM notes").first?["over_capacity"] == "1" {
            try db.run("DELETE FROM notes WHERE rowid NOT IN (SELECT rowid FROM notes ORDER BY \(Self.laterCopyFirst) LIMIT 2000)")
          }
          if outcome != "older", try db.run("SELECT 1 FROM notes WHERE root_key=? AND id=?", [root.key, note.id]).isEmpty { outcome = "pruned" }
          var detail: [String: MemoryJSON] = ["note": .string(note.id), "session_agent": .string(note.agent), "outcome": .string(outcome), "characters": .number(Double(note.characters)), "redactions": .number(Double(note.redactions)),
            "put_lag_seconds": .number(max(0, note.observed - note.lastRecord))]
          if input["catch_up"] == .bool(true) { detail["catch_up"] = .bool(true) }
          try noteAudit("worknote.put", root: root.key, actor: "user", detail: .object(detail), db: db)
          var result = detail; result["id"] = .string(note.id)
          return .object(result)
        }
      }
    } catch {
      let reason = MemoryAPIError.wrapping(error).code
      // Refusals contain only a reason; rejected text and paths never enter the audit.
      // Never create worknotes.sqlite on disk while Work Notes are disabled, and never
      // run DB creation or DDL outside policy.lock on MPError.lockBusy.
      let exists = FileManager.default.fileExists(atPath: workNotesFile.path)
      if exists || (notesEnabledVerified && reason != "worknotes_off") {
        if case MPError.lockBusy = error {
          if exists, let db = try? Database(workNotesFile, existingOnly: true) {
            _ = try? db.run("PRAGMA busy_timeout=100")
            _ = try? self.noteAudit("worknote.refused", actor: "user", detail: .object(["reason": .string(reason)]), db: db)
          }
        } else {
          _ = try? locked {
            if let db = try? self.notesDatabase(writing: true) {
              _ = try? self.noteAudit("worknote.refused", actor: "user", detail: .object(["reason": .string(reason)]), db: db)
            }
          }
        }
      }
      throw error
    }
  }
  public func putWorkNote(_ id: String, note: MemoryJSON, now: Double = Date().timeIntervalSince1970) throws -> MemoryJSON {
    try putWorkNote(root: projectRoot(id), note: note, now: now)
  }
  func rootNotes(_ root: WorkNoteRoot, now: Double = Date().timeIntervalSince1970) throws -> [WorkNote] {
    let registry = try load()
    guard notesAllowed(root, in: registry), let db = try notesDatabase() else { return [] }
    return try rootNotes(root, db: db, policy: registry.workNotesPolicy ?? WorkNotesPolicy(), now: now)
  }
  func rootNotes(for roots: [WorkNoteRoot], now: Double = Date().timeIntervalSince1970) throws -> [String: [WorkNote]] {
    let registry = try load()
    guard let policy = registry.workNotesPolicy, policy.enabled == true else { return [:] }
    let allowed = roots.filter { notesAllowed($0, in: registry) }
    guard !allowed.isEmpty, let db = try notesDatabase() else { return [:] }
    var result: [String: [WorkNote]] = [:]
    for root in allowed where result[root.key] == nil {
      result[root.key] = try rootNotes(root, db: db, policy: policy, now: now)
    }
    return result
  }
  static func placeholders(_ values: [String]) -> String { values.map { _ in "?" }.joined(separator: ",") }
  /// Sort sessions by their last record. For copies of the same record, prefer the newest observation
  /// (a state change can leave the transcript clock unchanged), then the repository key on an exact tie.
  static let laterCopyFirst = "last_record DESC,id,json_extract(json,'$.fields.observed') DESC,root_key DESC"
  /// A session running across `git init` has a note under each key; `laterCopyFirst` picks one.
  func rootNotes(_ root: WorkNoteRoot, db: Database, policy: WorkNotesPolicy, now: Double) throws -> [WorkNote] {
    let rows = try db.run("SELECT json FROM notes WHERE root_key IN (\(Self.placeholders(root.keys))) AND last_record>=CAST(? AS REAL) AND last_record>CAST(? AS REAL) ORDER BY \(Self.laterCopyFirst) LIMIT \(WorkNote.capacity * root.keys.count)",
      root.keys + [String(now - 14 * 86400), String(policy.clearedTime(root))])
    var seen = Set<String>(), notes: [WorkNote] = []
    for row in rows where notes.count < WorkNote.capacity {
      let note = try JSONDecoder().decode(WorkNote.self, from: Data(row["json"]!.utf8))
      if seen.insert(note.id).inserted { notes.append(note) }
    }
    return notes
  }
  public func listWorkNotes(root path: String) throws -> MemoryJSON {
    .array(try rootNotes(WorkNoteRoot.resolve(path, home: locations.home)).map(\.summary))
  }
  public func workNoteRootStatus(_ path: String) throws -> MemoryJSON {
    let root = try WorkNoteRoot.resolve(path, home: locations.home)
    return try workNoteRootStatuses([root])[root.key]!
  }
  /// One snapshot for a writer pass. Linked worktrees share counters and note ids;
  /// the caller retains each path's own filing boundary.
  public func workNoteRootStatuses(_ roots: [WorkNoteRoot]) throws -> [String: MemoryJSON] {
    let registry = try load(), policy = registry.workNotesPolicy ?? WorkNotesPolicy()
    let db = try notesDatabase()
    let excluded = Set(registry.projects.filter { $0.workNotes == false }.flatMap {
      (try? WorkNoteRoot.resolve($0.root, home: locations.home))?.keys ?? []
    }).union(policy.excluded.keys)
    let now = Date().timeIntervalSince1970
    let unique = Dictionary(roots.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    // Each root's latest events under any of its keys.
    let keys = String(decoding: try JSONEncoder().encode(Array(Set(unique.values.flatMap(\.keys)))), as: UTF8.self)
    // The correlated lookups stop at the newest matching indexed row per root.
    // Bind the whole pass once so a large inventory does not prepare two queries per folder.
    let rows = try db?.run("""
      SELECT k.value AS root,
        (SELECT json FROM audit WHERE json_extract(json,'$.operation')='worknote.put'
          AND json_extract(json,'$.workspace')=k.value AND json_extract(json,'$.detail.outcome') IN ('stored','replaced')
          ORDER BY sequence DESC LIMIT 1) AS written,
        (SELECT json FROM audit WHERE json_extract(json,'$.operation')='read.pickup'
          AND json_extract(json,'$.workspace')=k.value AND json_extract(json,'$.detail.outcome') IN ('found','stale')
          ORDER BY sequence DESC LIMIT 1) AS pickup FROM json_each(?) k
      """, [keys]) ?? []
    let events = Dictionary(uniqueKeysWithValues: rows.compactMap { row in row["root"].map { ($0, row) } })
    var result: [String: MemoryJSON] = [:]
    for root in unique.values {
      let decoder = JSONDecoder()
      func latest(_ column: String) throws -> MemoryJSON? {
        try root.keys.compactMap { key in try events[key]?[column].map { try decoder.decode(MemoryJSON.self, from: Data($0.utf8)) } }
          .max { ($0["timestamp"]?.number ?? 0) < ($1["timestamp"]?.number ?? 0) }
      }
      let written = try latest("written"), pickup = try latest("pickup")
      let allowed = policy.enabled == true && root.keys.allSatisfy { !excluded.contains($0) }
      let notes = try allowed ? db.map { try rootNotes(root, db: $0, policy: policy, now: now) } ?? [] : []
      result[root.key] = .object(["key": .string(root.key), "path": .string(root.path), "on": .bool(allowed),
        "cleared_at": .number(policy.clearedTime(root)),
        "last_written": written?["timestamp"] ?? .null, "last_read": pickup?["timestamp"] ?? .null,
        "last_read_actor": pickup?["actor"] ?? .null, "notes": .array(notes.map(\.summary))])
    }
    return result
  }
  public func listWorkNotes(_ id: String) throws -> MemoryJSON { try listWorkNotes(root: projectRoot(id)) }
  public func clearWorkNotes(root path: String? = nil, now: Double = Date().timeIntervalSince1970) throws {
    try locked {
      let root = try path.map { try WorkNoteRoot.resolve($0, home: locations.home) }
      var registry = try load(), policy = registryPolicy()
      if let root { for key in root.keys { policy.cleared[key] = now } } else { policy.clearedAt = now }
      registry.workNotesPolicy = policy
      // Publish the watermark before deletion: an interrupted clear cannot resurrect quotes.
      try save(registry)
      if FileManager.default.fileExists(atPath: workNotesFile.path) {
        let db = try Database(workNotesFile, existingOnly: true)
        try db.run("PRAGMA busy_timeout=250")
        if let root { try db.run("DELETE FROM notes WHERE root_key IN (\(Self.placeholders(root.keys)))", root.keys) }
        else { try db.run("DELETE FROM notes") }
      }
    }
  }
  public func clearWorkNotes(_ id: String, now: Double = Date().timeIntervalSince1970) throws { try clearWorkNotes(root: projectRoot(id), now: now) }
  public func showWorkNote(root path: String, note: String? = nil, actor: String = "codex") throws -> String {
    guard AgentHost.identifiers.contains(actor) else { throw MemoryAPIError("invalid_request", "Choose codex, claude-code or antigravity") }
    let connection = MemoryConnection(locations: locations, path: path, actor: actor, project: MemoryConnection.automatic, profile: .agent)
    return try connection.pickup(session: note, audit: false)
  }
  public func showWorkNote(_ id: String, note: String? = nil, actor: String = "codex") throws -> String { try showWorkNote(root: projectRoot(id), note: note, actor: actor) }
  /// Owner-side, paginated evidence for joining an explicit hand-off launch to a
  /// pickup. Contains local identity keys, never a path, query or quoted report.
  public func workNotePickupActivity(since: Double, after: Int = 0, limit: Int = 500) throws -> MemoryJSON {
    guard since.isFinite, since >= 0, after >= 0, (1...500).contains(limit) else {
      throw MemoryAPIError("invalid_request", "Invalid activity window or limit (1–500)")
    }
    let rows = try notesDatabase()?.run("SELECT sequence,json FROM audit WHERE sequence>? AND json_extract(json,'$.operation')='read.pickup' AND CAST(json_extract(json,'$.timestamp') AS REAL)>=CAST(? AS REAL) ORDER BY sequence LIMIT ?", [String(after), String(since), String(limit + 1)]) ?? []
    let items = try rows.prefix(limit).map { row -> MemoryJSON in
      let event = try JSONDecoder().decode(MemoryJSON.self, from: Data(row["json"]!.utf8))
      return .object(["sequence": .number(Double(row["sequence"]!)!), "timestamp": event["timestamp"] ?? .null,
        "actor": event["actor"] ?? .null, "workspace": event["workspace"] ?? .null,
        "selection": event["detail"]?["selection"] ?? .null,
        "outcome": event["detail"]?["outcome"] ?? .null])
    }
    return .object(["items": .array(items), "more": .bool(rows.count > limit), "after": items.last?["sequence"] ?? .number(Double(after))])
  }
  static let rootCountsQuery = "SELECT root_key,COUNT(*) AS n,MAX(last_record) AS last_record FROM notes WHERE last_record>=CAST(? AS REAL) GROUP BY root_key"
  /// Stored notes per root. A folder key's notes count with the repository the folder became,
  /// which names that key as its own earlier one: by the folder's identity, so a folder renamed
  /// before `git init` is joined and a later folder at the same path is not.
  private func noteRootCounts(_ db: Database, since: Double) throws -> (roots: [(notes: Int, lastRecord: String)], became: [String: String]) {
    let rows = try db.run(Self.rootCountsQuery, [String(since)])
    let folderKeys = Set(rows.compactMap { $0["root_key"] }.filter { $0.hasPrefix("folder_") })
    var became: [String: String] = [:]
    if !folderKeys.isEmpty {
      // A repository's stored path is the canonical top a put accepted; Git's pointer files there
      // still name the repository and its main folder, unless the folder has changed since. Probe
      // distinct recent paths so a removed linked worktree does not hide the surviving main folder.
      var walk = RepositoryWalk()
      for key in rows.compactMap({ $0["root_key"] }) where key.hasPrefix("git_") {
        let paths = try db.run("SELECT DISTINCT path FROM notes WHERE root_key=? ORDER BY last_record DESC LIMIT 8", [key]).compactMap { $0["path"] }
        for path in paths {
          guard let root = walk.repository(path).map(WorkNoteRoot.repository), root.key == key, let folder = root.folderKey else { continue }
          if folderKeys.contains(folder) { became[folder] = key }
          break
        }
      }
    }
    // A session running across `git init` has a note under each key; it is one stored note, as
    // `rootNotes` reads it. Counted per joined pair through the (root_key, id) key, so only a
    // folder that became a repository costs a query.
    var shared: [String: Int] = [:]
    for (folder, repository) in became {
      let n = try db.run("SELECT COUNT(*) AS n FROM notes a JOIN notes b ON b.root_key=? AND b.id=a.id WHERE a.root_key=? AND a.last_record>=CAST(? AS REAL) AND b.last_record>=CAST(? AS REAL)",
                         [repository, folder, String(since), String(since)]).first?["n"]
      shared[repository, default: 0] += Int(n ?? "") ?? 0
    }
    var roots: [String: (notes: Int, lastRecord: String)] = [:]
    for row in rows {
      guard let stored = row["root_key"] else { continue }
      let key = became[stored] ?? stored
      let notes = Int(row["n"] ?? "") ?? 0, last = row["last_record"] ?? "0"
      if let known = roots[key] {
        roots[key] = (known.notes + notes, (Double(known.lastRecord) ?? 0) >= (Double(last) ?? 0) ? known.lastRecord : last)
      } else { roots[key] = (notes, last) }
    }
    return (roots.map { key, value in (max(0, value.notes - shared[key, default: 0]), value.lastRecord) }, became)
  }
  // Shared with query-plan tests so they inspect the exact production statements.
  static let unknownFilesPredicate = "(json_extract(json,'$.fields.files_incomplete')=1 OR (json_extract(json,'$.fields.files_total') IS NULL AND COALESCE(json_type(json,'$.fields.files'),'')!='array'))"
  static let unknownFilesQuery = "SELECT json_extract(json,'$.fields.session.agent') AS outcome,COUNT(*) AS n FROM notes WHERE last_record>=CAST(? AS REAL) AND last_record<=CAST(? AS REAL) AND " + unknownFilesPredicate + " GROUP BY outcome"
  static let statusWindow = "CAST(json_extract(json,'$.timestamp') AS REAL)>=CAST(? AS REAL) AND CAST(json_extract(json,'$.timestamp') AS REAL)<=CAST(? AS REAL)"
  static let statusEventsQuery = "SELECT sequence,json FROM audit WHERE json_extract(json,'$.operation') IN ('read.pickup','worknote.startup','worknote.refused') AND " + statusWindow + " ORDER BY sequence"
  static let statusPutsQuery = "SELECT json_extract(json,'$.detail.outcome') AS outcome, COUNT(*) AS n FROM audit WHERE json_extract(json,'$.operation')='worknote.put' AND " + statusWindow + " GROUP BY outcome"

  /// Antigravity's MCP initialize and SessionStart hook both record the same line.
  /// Correct the displayed counts, including history, without changing delivery or
  /// the exact actor/session join. Compare against the last counted row, not a
  /// suppressed row, so a chain of repeats cannot erase later sessions. Every count
  /// of lines uses this, so a part (lines with a run sentence) never exceeds the whole.
  static func countedStartupLines(_ startup: [MemoryJSON]) -> [MemoryJSON] {
    var lastCounted: [String: [String: Double]] = [:]
    return startup.sorted { ($0["timestamp"]?.number ?? 0) < ($1["timestamp"]?.number ?? 0) }.filter { event in
      guard event["actor"] == .string("antigravity"), let workspace = event["workspace"]?.string,
        let note = event["detail"]?["note"]?.string, let at = event["timestamp"]?.number else { return true }
      if let previous = lastCounted[workspace]?[note], at - previous <= 60 { return false }
      lastCounted[workspace, default: [:]][note] = at
      return true
    }
  }
  public func workNotesStatus(days: Int = 14, roots: Bool = false, now: Double = Date().timeIntervalSince1970) throws -> MemoryJSON {
    try workNotesStatus(days: days, roots: roots, now: now, db: nil)
  }
  func workNotesStatus(days: Int = 14, roots: Bool = false, now: Double = Date().timeIntervalSince1970, db existingDB: Database?) throws -> MemoryJSON {
    // The audit keeps 90 days (see the prune in put); a longer window would be labelled
    // with days it cannot count.
    guard (1...90).contains(days), now.isFinite, now >= 0 else { throw MemoryAPIError("invalid_request", "Choose 1 to 90 days and a valid observation time") }
    let since = now - Double(days) * 86400
    let retainedSince = now - 14 * 86400
    let policy = registryPolicy()
    let db = try existingDB ?? notesDatabase()
    let rows = try db?.run(Self.statusEventsQuery, [String(since), String(now)]) ?? []
    let putRows = try db?.run(Self.statusPutsQuery, [String(since), String(now)]) ?? []
    let putCount = putRows.reduce(0) { $0 + (Int($1["n"] ?? "") ?? 0) }
    func counts(_ rows: [[String: String]], keys: [String]) -> MemoryJSON {
      var result = Dictionary(uniqueKeysWithValues: keys.map { ($0, MemoryJSON.number(0)) })
      for row in rows { if let key = row["outcome"], result[key] != nil { result[key] = .number(Double(row["n"] ?? "") ?? 0) } }
      return .object(result)
    }
    let events = try rows.map { try JSONDecoder().decode(MemoryJSON.self, from: Data($0["json"]!.utf8)) }
    let calls = events.filter { $0["operation"] == .string("read.pickup") }
    func histogram(_ values: [MemoryJSON], key: (MemoryJSON) -> String) -> MemoryJSON {
      .object(Dictionary(grouping: values, by: key).mapValues { .number(Double($0.count)) })
    }
    var samples = calls.map { (actor: $0["actor"]?.string ?? "unknown", outcome: $0["detail"]?["outcome"]?.string ?? "unknown", characters: Int($0["detail"]?["characters"]?.number ?? 0), count: 1) }
    for (key, count) in policy.pickupCounters ?? [:] {
      let fields = key.split(separator: "|", omittingEmptySubsequences: false)
      guard fields.count == 4, let at = Double(fields[0]), at >= since, at <= now,
            let characters = Int(fields[3]), count > 0 else { continue }
      samples.append((String(fields[1]), String(fields[2]), characters, count))
    }
    let count = samples.reduce(0) { $0 + $1.count }
    func middle(_ rank: Int) -> Double {
      var seen = 0
      for sample in samples.sorted(by: { $0.characters < $1.characters }) {
        seen += sample.count; if seen > rank { return Double(sample.characters) }
      }
      return 0
    }
    let median = count == 0 ? 0 : (middle((count - 1) / 2) + middle(count / 2)) / 2
    let actors = Dictionary(grouping: samples, by: \.actor).mapValues { MemoryJSON.number(Double($0.reduce(0) { $0 + $1.count })) }
    let outcomes = Dictionary(grouping: samples, by: \.outcome).mapValues { MemoryJSON.number(Double($0.reduce(0) { $0 + $1.count })) }
    let startupEvents = events.filter { $0["operation"] == .string("worknote.startup") }
    let startup = startupEvents.filter { $0["detail"]?["outcome"] != .string("busy") }
    let countedStartup = Self.countedStartupLines(startup)
    // Read the first line even when a connection opened before this window.
    // Only four scalar fields are needed across the retained history. Avoid
    // decoding every startup metadata object just to find each connection's line.
    let lineRows = try db?.run("SELECT json_extract(json,'$.actor') AS actor,json_extract(json,'$.session') AS session,json_extract(json,'$.timestamp') AS timestamp,json_extract(json,'$.detail.outcome') AS outcome FROM audit WHERE json_extract(json,'$.operation')='worknote.startup' AND CAST(json_extract(json,'$.timestamp') AS REAL)<=CAST(? AS REAL)", [String(now)]) ?? []
    var firstLine: [String: Double] = [:]
    func connectionKey(_ event: MemoryJSON) -> String? {
      guard let session = event["session"]?.string, !session.isEmpty else { return nil }
      return (event["actor"]?.string ?? "unknown") + "|" + session
    }
    for row in lineRows {
      guard row["outcome"] != "busy", let session = row["session"], !session.isEmpty,
        let at = row["timestamp"].flatMap(Double.init) else { continue }
      let key = (row["actor"] ?? "unknown") + "|" + session
      firstLine[key] = min(firstLine[key] ?? at, at)
    }
    let joined = Dictionary(grouping: calls.filter { connectionKey($0) != nil }, by: { connectionKey($0)! })
    var afterLine: [String: MemoryJSON] = Dictionary(uniqueKeysWithValues: AgentHost.identifiers.map { ($0, .number(0)) })
    var withoutLine = afterLine
    for (key, values) in joined {
      let actor = values[0]["actor"]?.string ?? "unknown"
      let followed = values.contains { (firstLine[key] ?? .infinity) <= ($0["timestamp"]?.number ?? 0) }
      if followed { afterLine[actor] = .number((afterLine[actor]?.number ?? 0) + 1) }
      else { withoutLine[actor] = .number((withoutLine[actor]?.number ?? 0) + 1) }
    }
    let unjoined = count - calls.count + calls.filter { connectionKey($0) == nil }.count
    var selection: [String: MemoryJSON] = ["default": .number(0), "agent": .number(0), "session": .number(0)]
    var surfaces: [String: MemoryJSON] = ["unspecified": .number(Double(count - calls.count))]
    for call in calls {
      let key = call["detail"]?["selection"]?.string ?? "unknown"
      selection[key] = .number((selection[key]?.number ?? 0) + 1)
      let surface = call["detail"]?["surface"]?.string ?? "unspecified"
      surfaces[surface] = .number((surfaces[surface]?.number ?? 0) + 1)
    }
    if count > calls.count { selection["unknown"] = .number((selection["unknown"]?.number ?? 0) + Double(count - calls.count)) }
    var startupByActor = histogram(countedStartup) { $0["actor"]?.string ?? "unknown" }.object!
    for actor in AgentHost.identifiers where startupByActor[actor] == nil { startupByActor[actor] = .number(0) }
    // A session can be filed under several roots or replaced after the window.
    // Always choose its first accepted put, never the latest surviving note row.
    let firstPuts = try db?.run("SELECT json_extract(a.json,'$.detail.put_lag_seconds') AS lag,json_extract(a.json,'$.detail.catch_up') AS catch_up,json_extract(a.json,'$.detail.session_agent') AS agent FROM audit a JOIN (SELECT MIN(sequence) AS first FROM audit WHERE json_extract(json,'$.operation')='worknote.put' AND json_extract(json,'$.detail.outcome') IN ('stored','replaced','pruned') GROUP BY json_extract(json,'$.detail.note')) p ON a.sequence=p.first WHERE CAST(json_extract(a.json,'$.timestamp') AS REAL)>=CAST(? AS REAL) AND CAST(json_extract(a.json,'$.timestamp') AS REAL)<=CAST(? AS REAL)", [String(since), String(now)]) ?? []
    let lags = firstPuts.compactMap { $0["lag"].flatMap(Double.init) }.sorted()
    let late = firstPuts.filter { (Double($0["lag"] ?? "") ?? 0) > 600 }
    let catchUp = late.filter { $0["catch_up"] == "1" }.count
    let filings = try db?.run("SELECT json_extract(json,'$.fields.filed_as') AS outcome,COUNT(*) AS n FROM notes WHERE last_record>=CAST(? AS REAL) GROUP BY json_extract(json,'$.fields.filed_as')", [String(retainedSince)]) ?? []
    // The delivery rule in WorkNoteText.filesChanged, counted in SQLite without
    // decoding report text or changing the status latency bound.
    let unknownFiles = try db?.run(Self.unknownFilesQuery, [String(max(since, retainedSince)), String(now)]) ?? []
    let served = joined.values.filter { calls in calls.contains { ["found", "stale"].contains($0["detail"]?["outcome"]?.string ?? "") } }.count
    let onlyEmpty = joined.values.filter { calls in calls.allSatisfy { $0["detail"]?["outcome"] == .string("none") } }.count
    // The earlier sessions a result listed, what they reported, the abandoned starts it passed
    // over, and whether one was then asked for by id. Older rows have none of these fields and
    // count as zero.
    func detail(_ event: MemoryJSON, _ key: String) -> Double { event["detail"]?[key]?.number ?? 0 }
    let withRows = calls.filter { detail($0, "rows") > 0 }
    // A connection served rows before this window still counts as served.
    let servedRows = try db?.run("SELECT json_extract(json,'$.actor') AS actor,json_extract(json,'$.session') AS session,MIN(sequence) AS first FROM audit WHERE json_extract(json,'$.operation')='read.pickup' AND json_extract(json,'$.detail.rows')>0 AND CAST(json_extract(json,'$.timestamp') AS REAL)<=CAST(? AS REAL) GROUP BY actor,session", [String(now)]) ?? []
    var firstRows: [String: Int] = [:]
    for row in servedRows {
      if let session = row["session"], !session.isEmpty, let first = Int(row["first"] ?? "") { firstRows[(row["actor"] ?? "unknown") + "|" + session] = first }
    }
    let followUps = zip(rows, events).filter { row, event in
      guard event["operation"] == .string("read.pickup"), event["detail"]?["selection"] == .string("session"),
        let key = connectionKey(event), let first = firstRows[key], let sequence = Int(row["sequence"] ?? "") else { return false }
      return first < sequence
    }.count
    let lagSummary: MemoryJSON = lags.isEmpty ? .null : .object([
      "median": .number((lags[(lags.count - 1) / 2] + lags[lags.count / 2]) / 2),
      "p95": .number(lags[max(0, Int(ceil(Double(lags.count) * 0.95)) - 1)]),
      "over_600": .number(Double(late.count)), "over_600_live": .number(Double(late.count - catchUp)),
      "over_600_catch_up": .number(Double(catchUp))])
    let lagByAgent = Dictionary(grouping: firstPuts, by: { $0["agent"] ?? "unknown" }).mapValues { samples -> MemoryJSON in
      let measured = samples.compactMap { $0["lag"].flatMap(Double.init) }.sorted()
      let late = samples.filter { (Double($0["lag"] ?? "") ?? 0) > 600 }
      return .object([
        "measured": .number(Double(measured.count)),
        "median": measured.isEmpty ? .null : .number((measured[(measured.count - 1) / 2] + measured[measured.count / 2]) / 2),
        "p95": measured.isEmpty ? .null : .number(measured[max(0, Int(ceil(Double(measured.count) * 0.95)) - 1)]),
        "over_60": .number(Double(measured.filter { $0 > 60 }.count)),
        "over_600": .number(Double(late.count)),
        "over_600_catch_up": .number(Double(late.filter { $0["catch_up"] == "1" }.count))])
    }
    let rootSummary = try db.map { try noteRootCounts($0, since: retainedSince) } ?? (roots: [], became: [:])
    let retainedRoots = rootSummary.roots
    let becameRoots = rootSummary.became
    var filingTotals = Dictionary(uniqueKeysWithValues: ["started_here", "changed_files_here"].map { ($0, 0) })
    for row in filings { if let key = row["outcome"], filingTotals[key] != nil { filingTotals[key]! += Int(row["n"] ?? "") ?? 0 } }
    var unknownFileTotals = Dictionary(uniqueKeysWithValues: AgentHost.identifiers.map { ($0, 0) })
    for row in unknownFiles { if let key = row["outcome"], unknownFileTotals[key] != nil { unknownFileTotals[key]! += Int(row["n"] ?? "") ?? 0 } }
    if let db, !becameRoots.isEmpty {
      let unknownSince = String(max(since, retainedSince))
      let unknownPredicateA = Self.unknownFilesPredicate.replacingOccurrences(of: "json_extract(json,", with: "json_extract(a.json,").replacingOccurrences(of: "json_type(json,", with: "json_type(a.json,")
      for (folder, repository) in becameRoots {
        for row in try db.run("SELECT json_extract(a.json,'$.fields.filed_as') AS outcome,COUNT(*) AS n FROM notes a JOIN notes b ON b.root_key=? AND b.id=a.id WHERE a.root_key=? AND a.last_record>=CAST(? AS REAL) AND b.last_record>=CAST(? AS REAL) GROUP BY outcome",
                              [repository, folder, String(retainedSince), String(retainedSince)]) {
          if let key = row["outcome"], filingTotals[key] != nil { filingTotals[key] = max(0, filingTotals[key]! - (Int(row["n"] ?? "") ?? 0)) }
        }
        for row in try db.run("SELECT json_extract(a.json,'$.fields.session.agent') AS outcome,COUNT(*) AS n FROM notes a JOIN notes b ON b.root_key=? AND b.id=a.id WHERE a.root_key=? AND a.last_record>=CAST(? AS REAL) AND a.last_record<=CAST(? AS REAL) AND b.last_record>=CAST(? AS REAL) AND b.last_record<=CAST(? AS REAL) AND " + unknownPredicateA + " GROUP BY outcome",
                              [repository, folder, unknownSince, String(now), unknownSince, String(now)]) {
          if let key = row["outcome"], unknownFileTotals[key] != nil { unknownFileTotals[key] = max(0, unknownFileTotals[key]! - (Int(row["n"] ?? "") ?? 0)) }
        }
      }
    }
    var result: [String: MemoryJSON] = ["on": .bool(policy.enabled == true), "decision_made": .bool(policy.enabled != nil), "changed_at": policy.changedAt.map(MemoryJSON.number) ?? .null, "days": .number(Double(days)),
      "stored": .number(Double(retainedRoots.reduce(0) { $0 + $1.notes })),
      "roots": .number(Double(retainedRoots.count)),
      "pickups_with_rows": .number(Double(withRows.count)),
      "rows_listed": .number(withRows.reduce(0) { $0 + detail($1, "rows") }),
      "rows_same_request": .number(withRows.reduce(0) { $0 + detail($1, "rows_same") }),
      "session_pickups_after_rows": .number(Double(followUps)),
      "startup_lines_with_run_sentence": .number(Double(countedStartup.filter { $0["detail"]?["run_sentence"] == .bool(true) }.count)),
      "pickups_naming_claude_notes": .number(Double(calls.filter { detail($0, "claude_notes") > 0 }.count)),
      "rows_reported": .number(calls.reduce(0) { $0 + detail($1, "rows_reported") }),
      "rows_last_said": .number(calls.reduce(0) { $0 + detail($1, "rows_last_said") }),
      "rows_files_unknown": .number(calls.reduce(0) { $0 + detail($1, "rows_files_unknown") }),
      "notes_files_unknown_by_agent": .object(unknownFileTotals.mapValues { .number(Double($0)) }),
      "pickups_with_reported_rows": .number(Double(calls.filter { detail($0, "rows_reported") > 0 }.count)),
      "pickups_skipping_abandoned_starts": .number(Double(calls.filter { detail($0, "abandoned_skipped") > 0 }.count)),
      "startup_lines_skipping_abandoned_starts": .number(Double(countedStartup.filter { detail($0, "abandoned_skipped") > 0 }.count)),
      "puts": .number(Double(putCount)), "refusals": histogram(events.filter { $0["operation"] == .string("worknote.refused") }) { $0["detail"]?["reason"]?.string ?? "unknown" },
      "startup_lines": .number(Double(countedStartup.count)), "startup_lines_by_actor": .object(startupByActor),
      "pickups_after_line_by_actor": .object(afterLine), "pickups_without_line_by_actor": .object(withoutLine),
      "pickups_unjoined": .number(Double(unjoined)), "pickups_by_selection": .object(selection),
      "put_lag_seconds": lagSummary,
      "put_lag_samples": .object(["measured": .number(Double(lags.count)), "missing": .number(Double(firstPuts.count - lags.count))]),
      "put_lag_by_agent": .object(lagByAgent), "window": .object(["since": .number(since), "until": .number(now)]),
      "pickups": .number(Double(count)), "pickups_by_actor": .object(actors),
      "pickups_by_surface": .object(surfaces),
      "pickups_by_outcome": .object(Dictionary(uniqueKeysWithValues: ["found","stale","none","busy","unavailable"].map { ($0, MemoryJSON.number(0)) }).merging(outcomes) { _, count in count }),
      "connections_called": .number(Double(joined.count)), "connections_served": .number(Double(served)),
      "connections_never_served": .number(Double(joined.count - served - onlyEmpty)),
      "startup_by_outcome": .object(["line": .number(Double(startup.count)), "busy": .number(Double(startupEvents.count - startup.count))]),
      "puts_by_outcome": counts(putRows, keys: ["stored", "replaced"]),
      "pickups_while_writer_down": .number(Double(calls.filter { $0["detail"]?["writer_down"] == .bool(true) }.count)),
      "notes_by_filed_as": .object(filingTotals.mapValues { .number(Double($0)) }), "writer": noteWriterStatus().json,
      "characters": .object(["sum": .number(Double(samples.reduce(0) { $0 + $1.characters * $1.count })), "median": .number(median)])]
    if roots {
      result["root_details"] = .array(retainedRoots.map { .object(["n": .string(String($0.notes)), "last_record": .string($0.lastRecord)]) })
    }
    return .object(result)
  }
}

enum GlobalWorkNotesCommand {
  static func run(_ raw: [String]) throws {
    do {
      let args = try Arguments(raw)
      if args.has("--help") || args.has("-h") {
        try MemoryOutput.write(Data("worknotes --on | --off | --status [--json] [--days N] [--roots] | --clear [--root PATH] | --exclude PATH | --include PATH\n".utf8))
        return
      }
      let actions = ["--on", "--off", "--status", "--clear"].filter(args.has).count + ["--exclude", "--include"].filter { args.value($0) != nil }.count
      guard args.words == ["worknotes"], actions == 1,
        args.flags.isSubset(of: ["--on", "--off", "--status", "--clear", "--json", "--roots"]),
        Set(args.values.keys).isSubset(of: ["--root", "--exclude", "--include", "--days"]), args.values.values.allSatisfy({ $0.count == 1 }),
        args.value("--root") == nil || args.has("--clear"),
        (!args.has("--roots") && args.value("--days") == nil) || args.has("--status") else {
        throw MemoryAPIError("invalid_request", "worknotes --on | --off | --status [--json] [--days N] [--roots] | --clear [--root PATH] | --exclude PATH | --include PATH")
      }
      let statusOnly = args.has("--status")
      let manager = ProjectManager(inspectionOnly: statusOnly)
      manager.snapshotNotesForInspection = statusOnly
      if args.has("--on") || args.has("--off") { try manager.setGlobalWorkNotes(args.has("--on")) }
      if args.has("--clear") { try manager.clearWorkNotes(root: args.value("--root")) }
      if let path = args.value("--exclude") ?? args.value("--include") { try manager.excludeWorkNotes(root: path, excluded: args.value("--exclude") != nil) }
      guard args.value("--days") == nil || Int(args.value("--days")!) != nil else { throw MemoryAPIError("invalid_request", "days must be an integer") }
      let status = try manager.workNotesStatus(days: Int(args.value("--days") ?? "14")!, roots: args.has("--roots"))
      // Preserve machine-readable output for existing piped callers. Interactive
      // status has the same counts in the owner's language; --json is explicit.
      if args.has("--status"), !args.has("--json"), isatty(STDOUT_FILENO) == 1 {
        var lines = ["Work notes are \(status["on"]?.bool == true ? "on" : "off"). \(Int(status["stored"]?.number ?? 0)) notes; \(Int(status["pickups"]?.number ?? 0)) pickups."]
        if let busy = status["pickups_by_outcome"]?["busy"]?.number, busy > 0 {
          lines.append("\(Int(busy)) of \(Int(status["pickups"]?.number ?? 0)) reads were refused because the store was busy.")
        }
        for (actor, label) in [("codex", "Codex"), ("claude-code", "Claude Code"), ("antigravity", "Antigravity")] {
          lines.append("\(label): told \(Int(status["startup_lines_by_actor"]?[actor]?.number ?? 0)) times, read \(Int(status["pickups_after_line_by_actor"]?[actor]?.number ?? 0)).")
        }
        try MemoryOutput.write(Data((lines.joined(separator: "\n") + "\n").utf8))
      } else { try MemoryCommand.emit(MemoryResponse(ok: true, result: status)) }
    } catch {
      try MemoryCommand.emit(MemoryResponse(ok: false, error: .wrapping(error))); throw MemoryCommandExit(code: 1)
    }
  }
}
