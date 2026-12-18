import Darwin
import Foundation
import MemoPierWire
import SQLite3

public final class Database {
  private var db: OpaquePointer?
  private var inspectionSnapshot: URL?
  private var transactionDepth = 0
  private let access: ManagedAccess?
  #if DEBUG
  static var beforeWALClone: (() -> Void)? {
    get { Thread.current.threadDictionary["MemoPier.Database.beforeWALClone"] as? () -> Void }
    set { Thread.current.threadDictionary["MemoPier.Database.beforeWALClone"] = newValue }
  }
  #endif
  public convenience init(_ file: URL, readOnly: Bool = false) throws {
    try self.init(file, readOnly: readOnly, access: nil, preserveJournalMode: readOnly)
  }
  init(
    _ file: URL, readOnly: Bool = false, access: ManagedAccess? = nil,
    managementInspection: Bool = false, existingOnly: Bool = false,
    preserveJournalMode: Bool = false, busyTimeoutMs: Int32 = 100
  ) throws {
    self.access = access
    if access == nil && !managementInspection
      && (Wire.isMemoryArtifact(file.path)
        || FileManager.default.fileExists(
          atPath: file.deletingLastPathComponent().appendingPathComponent("project.json").path))
    {
      throw MemoryAPIError("authorization_failed", "Managed database requires a Project connection")
    }
    try access?.withAccess {}
    var openedFile = file
    var useImmutableURI = false
    if readOnly && (managementInspection || Self.isClosedWAL(file)) {
      // A read-only WAL connection still updates the source's -shm file. Inspect
      // disposable copy-on-write clones instead; never use immutable=1 on a live
      // database or when non-empty WAL frames exist.
      let directory = IO.temporaryDirectory.appendingPathComponent("memopier-inspect-" + UUID().uuidString)
      try IO.mkdir(directory)
      do {
        let snapshot = directory.appendingPathComponent("snapshot.sqlite")
        let wal = URL(fileURLWithPath: file.path + "-wal")
        let copiedWAL = URL(fileURLWithPath: snapshot.path + "-wal")
        var copied = false
        var walHasFrames = false
        for _ in 0..<3 {
          let before = [
            Wire.fileIdentity(file.path, trackRegularFileChanges: true) ?? "missing",
            Wire.fileIdentity(wal.path, trackRegularFileChanges: true) ?? "missing",
          ]
          try Self.cloneOrCopy(from: file, to: snapshot, limit: 512 << 20)
          _ = unlink(copiedWAL.path)
          var walInfo = stat()
          if lstat(wal.path, &walInfo) == 0 {
            guard walInfo.st_mode & S_IFMT == S_IFREG, walInfo.st_size <= 512 << 20 else {
              throw MPError.invalid("Refusing unreadable or oversized WAL file")
            }
            if walInfo.st_size > 0 {
              #if DEBUG
              Self.beforeWALClone?()
              #endif
              guard try Self.cloneOrCopy(from: wal, to: copiedWAL, limit: 512 << 20, allowMissing: true) else {
                continue
              }
              walHasFrames = true
            } else {
              walHasFrames = false
            }
          } else if errno == ENOENT {
            walHasFrames = false
          } else {
            throw MPError.invalid("Cannot inspect WAL file")
          }
          if !walHasFrames && preserveJournalMode {
            // System SQLite can rebuild its index beside an empty WAL so
            // PRAGMA journal_mode still reports "wal" after clean WAL closure.
            try Data().write(to: copiedWAL)
          }
          let after = [
            Wire.fileIdentity(file.path, trackRegularFileChanges: true) ?? "missing",
            Wire.fileIdentity(wal.path, trackRegularFileChanges: true) ?? "missing",
          ]
          if before == after { copied = true; break }
        }
        guard copied else { throw MPError.conflict("Store changed during read-only inspection; retry") }
        inspectionSnapshot = directory
        openedFile = snapshot
        useImmutableURI = !walHasFrames && !preserveJournalMode
      } catch {
        try? FileManager.default.removeItem(at: directory)
        throw error
      }
    }
    let flags: Int32
    let openTarget: String
    if useImmutableURI {
      flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX
      openTarget = Self.immutableURI(openedFile.path)
    } else {
      flags =
        (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | (existingOnly ? 0 : SQLITE_OPEN_CREATE))
        | SQLITE_OPEN_FULLMUTEX
      openTarget = openedFile.path
    }
    guard sqlite3_open_v2(openTarget, &db, flags, nil) == SQLITE_OK else {
      let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
      sqlite3_close(db)
      db = nil
      if let inspectionSnapshot { try? FileManager.default.removeItem(at: inspectionSnapshot) }
      throw MPError.invalid(message)
    }
    sqlite3_busy_timeout(db, max(100, busyTimeoutMs))
  }

  @discardableResult
  private static func cloneOrCopy(
    from source: URL, to destination: URL, limit: Int, allowMissing: Bool = false
  ) throws -> Bool {
    var info = stat()
    guard lstat(source.path, &info) == 0 else {
      if allowMissing && errno == ENOENT { return false }
      throw MPError.invalid("Refusing unreadable or oversized file")
    }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else {
      throw MPError.invalid("Refusing unreadable or oversized file")
    }
    _ = unlink(destination.path)
    if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 {
      var cloned = stat()
      if lstat(destination.path, &cloned) == 0, cloned.st_mode & S_IFMT == S_IFREG, cloned.st_size <= limit {
        return true
      }
      _ = unlink(destination.path)
      throw MPError.invalid("Refusing non-regular or oversized file")
    }
    if allowMissing && errno == ENOENT { return false }
    let fd = open(source.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
      if allowMissing && errno == ENOENT { return false }
      throw MPError.invalid("Cannot read \(source.path)")
    }
    defer { close(fd) }
    try IO.read(fd, path: source.path, limit: limit).write(to: destination)
    return true
  }

  private static func immutableURI(_ path: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "/-._~")
    return "file:" + (path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path) + "?immutable=1"
  }

  private static func isClosedWAL(_ file: URL) -> Bool {
    guard !FileManager.default.fileExists(atPath: file.path + "-wal") else { return false }
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    // SQLite header bytes 18 and 19 are both 2 for WAL. Ordinary rollback-mode
    // files remain directly readable, independent of the inspection copy's size limit.
    var versions: UInt16 = 0
    return pread(fd, &versions, 2, 18) == 2 && versions == 0x0202
  }
  deinit {
    sqlite3_close(db)
    if let inspectionSnapshot { try? FileManager.default.removeItem(at: inspectionSnapshot) }
  }
  @discardableResult public func run(_ sql: String, _ values: [String?] = []) throws -> [[String:
    String]]
  {
    if let access { return try access.withAccess { try rawRun(sql, values) } }
    return try rawRun(sql, values)
  }
  private func rawRun(_ sql: String, _ values: [String?]) throws -> [[String: String]] {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw error() }
    defer { sqlite3_finalize(stmt) }
    for (index, value) in values.enumerated() {
      let rc: Int32
      if let value {
        rc = value.withCString {
          sqlite3_bind_text64(stmt, Int32(index + 1), $0, UInt64(value.utf8.count),
            unsafeBitCast(-1, to: sqlite3_destructor_type.self), UInt8(SQLITE_UTF8))
        }
      } else {
        rc = sqlite3_bind_null(stmt, Int32(index + 1))
      }
      guard rc == SQLITE_OK else { throw error() }
    }
    var rows: [[String: String]] = []
    while true {
      let rc = sqlite3_step(stmt)
      if rc == SQLITE_DONE { return rows }
      guard rc == SQLITE_ROW else { throw error() }
      var row: [String: String] = [:]
      for col in 0..<sqlite3_column_count(stmt) {
        if let value = sqlite3_column_text(stmt, col) {
          let bytes = UnsafeBufferPointer(start: value, count: Int(sqlite3_column_bytes(stmt, col)))
          row[String(cString: sqlite3_column_name(stmt, col))] = String(decoding: bytes, as: UTF8.self)
        }
      }
      rows.append(row)
    }
  }
  public var changes: Int { Int(sqlite3_changes(db)) }
  /// SQLite's online backup includes committed WAL pages. Copying the .sqlite file
  /// alone does not. Destination must be a newly reserved, private staging file.
  func backup(to file: URL) throws {
    if let access { return try access.withAccess { try backupBody(to: file) } }
    try backupBody(to: file)
  }
  private func backupBody(to file: URL) throws {
    let destination = try Database(file, managementInspection: true)
    try copyPages(to: destination)
    try destination.run("PRAGMA journal_mode=DELETE")
    guard try destination.run("PRAGMA integrity_check").first?["integrity_check"] == "ok" else {
      throw MemoryAPIError("invalid_backup", "SQLite snapshot failed its integrity check")
    }
  }

  /// An empty SQLite filename selects a private temporary database that SQLite
  /// removes on close. Older stores can be sized under current rules without an upgrade on disk.
  private init(temporaryFor access: ManagedAccess) throws {
    self.access = access
    guard sqlite3_open_v2("", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
      sqlite3_close(db)
      db = nil
      throw MPError.invalid("Could not open a temporary database for the forecast")
    }
  }

  func forecastCopy() throws -> Database {
    guard let access, access.manager.isForecast else { throw MPError.refused("A forecast snapshot is required") }
    return try access.withAccess {
      let destination = try Database(temporaryFor: access)
      try copyPages(to: destination)
      return destination
    }
  }

  private func copyPages(to destination: Database) throws {
    guard let backup = sqlite3_backup_init(destination.db, "main", db, "main") else {
      throw destination.error()
    }
    let deadline = Date().addingTimeInterval(5)
    var result: Int32
    repeat {
      result = sqlite3_backup_step(backup, 256)
      if result == SQLITE_BUSY || result == SQLITE_LOCKED { Thread.sleep(forTimeInterval: 0.01) }
    } while [SQLITE_OK, SQLITE_BUSY, SQLITE_LOCKED].contains(result) && Date() < deadline
    let finished = sqlite3_backup_finish(backup)
    guard result == SQLITE_DONE, finished == SQLITE_OK else {
      throw MPError.conflict("SQLite snapshot could not finish; retry when the store is idle")
    }
  }
  private func error() -> MPError {
    let text = String(cString: sqlite3_errmsg(db))
    let code = sqlite3_errcode(db)
    return code == SQLITE_BUSY || code == SQLITE_LOCKED ? .conflict(text) : .invalid(text)
  }
  public func transaction<T>(_ body: () throws -> T) throws -> T {
    try transaction(deferred: false, body)
  }
  func transaction<T>(deferred: Bool, _ body: () throws -> T) throws -> T {
    if let access { return try access.withAccess { try transactionBody(deferred: deferred, body) } }
    return try transactionBody(deferred: deferred, body)
  }
  private func transactionBody<T>(deferred: Bool, _ body: () throws -> T) throws -> T {
    let savepoint = "memopier_\(transactionDepth)"
    let nested = transactionDepth > 0
    try run(nested ? "SAVEPOINT \(savepoint)" : (deferred ? "BEGIN DEFERRED" : "BEGIN IMMEDIATE"))
    transactionDepth += 1
    defer { transactionDepth -= 1 }
    do {
      let value = try body()
      try run(nested ? "RELEASE SAVEPOINT \(savepoint)" : "COMMIT")
      return value
    } catch {
      if nested {
        _ = try? run("ROLLBACK TO SAVEPOINT \(savepoint)")
        _ = try? run("RELEASE SAVEPOINT \(savepoint)")
      } else {
        _ = try? run("ROLLBACK")
      }
      throw error
    }
  }
}
public struct MemoryRecord: Codable, Equatable, Sendable {
  public var id: String
  public var version = 1
  public var startupAllowed: Bool? = nil
  public var kind = "fact"
  public var scopeLevel = "workspace"
  public var workspaceID: String
  public var statement: String
  public var detail: String
  public var audience = "any"
  public var about = "workspace"
  public var authority = "imported"
  public var status = "active"
  public var confidentiality = "private"
  public var provenance: [String: String] = [:]
  public var supersedes: [String] = []
  public var expiresAt: Double?
  public var created = Date().timeIntervalSince1970
  public var updated = Date().timeIntervalSince1970
  // Optional fields keep all schema-1 record/version JSON readable.
  public var createdBy: String?
  public var sessionID: String?
  public var topicKey: String?
  public var evidence: [MemoryReference]?
  public var reviewedBy: String?
  public var reviewReason: String?
  public var supersededBy: MemoryReference?
  public var handoff: MemoryHandoff?
  public var applicability: MemoryApplicability?
  public var rememberFingerprint: String?
  public init(
    id: String = RecordID.random("mem_"), workspace: String, statement: String,
    detail: String = ""
  ) {
    self.id = id
    self.workspaceID = workspace
    self.statement = statement
    self.detail = detail
  }

  var safetyTexts: [String] {
    [statement + "\n" + detail]
      + [handoff?.safetyText, createdBy, sessionID, topicKey, reviewedBy, reviewReason].compactMap {
        $0
      }
  }
  var safeForSearch: Bool {
    safetyTexts.allSatisfy { !TextSafety.secret($0) && TextSafety.hidden($0).isEmpty }
  }
  var unsafeProvenance: Bool {
    guard let data = try? Wire.encode(provenance) else { return true }
    return TextSafety.secret(String(decoding: data, as: UTF8.self))
      || provenance.contains { TextSafety.secret($0.key) || TextSafety.secret($0.value) }
  }
}
public struct ReviewItem: Codable, Sendable {
  public var id: String
  public var kind: String
  public var text: String
  public var workspace: String?
  public var evidence: [String: String]
  public var rank: Int
  public var created = Date().timeIntervalSince1970
  public var status = "pending"
  public var seenWeek: String?
  public init(
    kind: String, text: String, workspace: String? = nil, evidence: [String: String] = [:],
    rank: Int = 0
  ) {
    self.id = IO.id(kind + "|" + (workspace ?? "") + "|" + text)
    self.kind = kind
    self.text = text
    self.workspace = workspace
    self.evidence = evidence
    self.rank = rank
  }
}
public final class Store {
  static let currentSchema = 3
  public let db: Database
  public let locations: Locations
  private let writer: FileLock?
  let access: ManagedAccess?
  public convenience init(_ locations: Locations) throws { try self.init(locations, access: nil) }
  /// Memory API requests pass a bounded `lockWait` so concurrent agents queue briefly;
  /// legacy builders keep try-once locking and skip work while another writer runs.
  init(_ locations: Locations, access: ManagedAccess?, lockWait: TimeInterval = 0, sharedRead: Bool = false) throws {
    self.access = access
    if access == nil
      && (Wire.isMemoryArtifact(locations.data.path)
        || FileManager.default.fileExists(atPath: locations.file("project.json").path))
    {
      throw MemoryAPIError("authorization_failed", "Managed store requires a Project connection")
    }
    try access?.withAccess {}
    self.locations = locations
    let forecasting = access?.manager.isForecast == true
    if forecasting {
      try DataDirectory.validateLocation(locations)
      let file = locations.file("memopier.sqlite")
      guard try DataDirectory.hasValidMarker(locations) else { throw MemoryAPIError("identity_conflict", "Project store ownership changed") }
      writer = nil
      let reader = try Database(file, readOnly: true, access: access, existingOnly: true)
      // Pin one SQLite read transaction through sizing. WAL writers can commit concurrently.
      try reader.run("BEGIN DEFERRED")
      let version = Int(try reader.run("PRAGMA user_version").first?["user_version"] ?? "") ?? 0
      guard version <= Self.currentSchema else { throw MPError.refused("Newer database schema \(version); upgrade MemoPier") }
      if version == Self.currentSchema,
         (try? reader.run("SELECT value FROM memory_meta WHERE key='secret_rules'").first?["value"]) == IO.hash(TextSafety.rulesDescription) {
        db = reader
        return
      }
      db = try reader.forecastCopy()
    } else {
      try DataDirectory.prepare(locations, managed: access != nil)
      writer = try FileLock(locations.file("store.lock"), wait: lockWait, shared: sharedRead)
      let dbFile = locations.file("memopier.sqlite")
      let busyMs = Int32(max(100, min(lockWait.isFinite ? lockWait : 10, 10) * 1000))
      db = try Database(dbFile, access: access, busyTimeoutMs: busyMs)
      try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbFile.path)
      if !sharedRead || (try? db.run("PRAGMA journal_mode").first?["journal_mode"]?.lowercased()) != "wal" {
        try db.run("PRAGMA journal_mode=WAL")
      }
      try db.run("PRAGMA synchronous=FULL")
    }
    try db.run("PRAGMA foreign_keys=ON")
    let version = Int(try db.run("PRAGMA user_version").first?["user_version"] ?? "0") ?? 0
    guard version <= Self.currentSchema else {
      throw MPError.refused("Newer database schema \(version); upgrade MemoPier")
    }
    if sharedRead && !forecasting && version < Self.currentSchema { throw MemoryAPIError("upgrade_required", "Open this project without includes once to upgrade its store") }
    if version == 0 {
      try db.transaction {
        let schema = [
          "CREATE TABLE workspaces(id TEXT PRIMARY KEY, kind TEXT NOT NULL, display_name TEXT NOT NULL, private INTEGER NOT NULL DEFAULT 1, created REAL NOT NULL)",
          "CREATE TABLE aliases(workspace_id TEXT NOT NULL REFERENCES workspaces(id), kind TEXT NOT NULL, value TEXT NOT NULL, first_seen REAL NOT NULL, last_seen REAL NOT NULL, source TEXT NOT NULL, PRIMARY KEY(workspace_id,kind,value))",
          "CREATE INDEX alias_lookup ON aliases(kind,value)",
          "CREATE TABLE checkouts(id TEXT PRIMARY KEY, workspace_id TEXT NOT NULL REFERENCES workspaces(id), path TEXT UNIQUE NOT NULL, git_common_dir TEXT, is_worktree INTEGER NOT NULL)",
          "CREATE TABLE hosts(id TEXT PRIMARY KEY, kind TEXT NOT NULL, hardware_uuid TEXT NOT NULL)",
          "CREATE TABLE records(id TEXT PRIMARY KEY, version INTEGER NOT NULL, workspace_id TEXT NOT NULL REFERENCES workspaces(id), status TEXT NOT NULL, source TEXT, json TEXT NOT NULL)",
          "CREATE INDEX record_workspace ON records(workspace_id,status)",
          "CREATE TABLE versions(record_id TEXT NOT NULL, version INTEGER NOT NULL, json TEXT NOT NULL, PRIMARY KEY(record_id,version))",
          "CREATE TABLE events(id TEXT PRIMARY KEY, timestamp REAL NOT NULL, vendor TEXT NOT NULL, session TEXT NOT NULL, workspace TEXT, json TEXT NOT NULL)",
          "CREATE TRIGGER events_no_update BEFORE UPDATE ON events BEGIN SELECT RAISE(ABORT,'events are append only'); END",
          "CREATE TRIGGER events_no_delete BEFORE DELETE ON events BEGIN SELECT RAISE(ABORT,'events are append only'); END",
          "CREATE TABLE processed_events(id TEXT PRIMARY KEY)",
          "CREATE TABLE review(id TEXT PRIMARY KEY, status TEXT NOT NULL, json TEXT NOT NULL)",
          "CREATE VIRTUAL TABLE search_words USING fts5(id UNINDEXED,workspace UNINDEXED,text,tokenize='unicode61')",
          "CREATE VIRTUAL TABLE search_tri USING fts5(id UNINDEXED,workspace UNINDEXED,text,tokenize='trigram')",
          "PRAGMA user_version=1",
        ]
        for statement in schema { try db.run(statement) }
      }
    }
    if version < 2 {
      try migrateMemoryAPI()
    } else if version < 3 {
      try rebuildSafeMemoryIndex()
    }
    try recheckSafetyAfterRuleChange()
  }
  /// The search index holds only records that passed the secret rules in force when they were
  /// indexed. Rules are added between releases; without this a memory holding what a newer rule
  /// calls a credential stayed in every agent's recall. An extra table, not a schema version:
  /// an older helper sharing the store ignores it.
  private func recheckSafetyAfterRuleChange() throws {
    let current = IO.hash(TextSafety.rulesDescription)
    let stamp = "SELECT value FROM memory_meta WHERE key='secret_rules'"
    if (try? db.run(stamp).first?["value"]) == current { return }
    try db.transaction {
      // Included stores can have concurrent readers. Re-read after taking SQLite's write lock.
      try db.run("CREATE TABLE IF NOT EXISTS memory_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
      let stored = try db.run(stamp).first?["value"]
      guard stored != current else { return }
      // A store created just now has nothing indexed under other rules.
      let hasRecords = try db.run("SELECT 1 FROM records LIMIT 1").first != nil
      if stored != nil || hasRecords { try rebuildSafeIndexes() }
      try db.run(
        "INSERT INTO memory_meta(key,value) VALUES('secret_rules',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
        [current])
    }
  }
  public func record(_ id: String) throws -> MemoryRecord? {
    if let row = try db.run("SELECT json FROM records WHERE id=?", [id]).first {
      return try decode(MemoryRecord.self, row["json"])
    }
    guard id.range(of: #"^mem_[a-f0-9]{8,32}$"#, options: .regularExpression) != nil else {
      return nil
    }
    let matches = try db.run("SELECT id,json FROM records").filter {
      $0["id"].map { RecordID.suffix($0).hasPrefix(id.dropFirst(4)) } == true
    }
    guard matches.count <= 1 else {
      throw MPError.refused("Ambiguous record id; use a longer prefix")
    }
    return try matches.first.flatMap { try decode(MemoryRecord.self, $0["json"]) }
  }
  public func records(workspace: String? = nil) throws -> [MemoryRecord] {
    try db.run(
      "SELECT json FROM records"
        + (workspace == nil ? " ORDER BY id" : " WHERE workspace_id=? ORDER BY id"),
      workspace.map { [$0] } ?? []
    )
    .compactMap { try decode(MemoryRecord.self, $0["json"]) }
  }
  public func save(_ record: MemoryRecord, expected: Int?) throws {
    guard record.statement.count <= 400,
      record.authority == "imported"
        ? record.detail.count <= 2000 : record.detail.utf8.count <= 32_768,
      !record.workspaceID.isEmpty,
      ["workspace", "user", "host"].contains(record.scopeLevel),
      ["human", "imported", "agent"].contains(record.authority),
      ["any", "claude", "codex"].contains(record.audience)
    else {
      throw MPError.refused("Invalid record bounds, scope, authority or audience")
    }
    try db.transaction {
      // Exact lookup: abbreviated-ID matching would scan every record for each new ID.
      let old = try db.run("SELECT json FROM records WHERE id=?", [record.id]).first.flatMap {
        try decode(MemoryRecord.self, $0["json"])
      }
      guard old?.version == expected, record.version == (expected ?? 0) + 1 else {
        throw MPError.conflict("Record version changed: \(record.id)")
      }
      let json = try String(decoding: Wire.encode(record), as: UTF8.self)
      if let expected {
        try db.run(
          "UPDATE records SET version=?,workspace_id=?,status=?,source=?,json=? WHERE id=? AND version=?",
          [
            String(record.version), record.workspaceID, record.status, record.provenance["file"],
            json, record.id, String(expected),
          ])
        guard db.changes == 1 else { throw MPError.conflict("Record version changed") }
      } else {
        try db.run(
          "INSERT INTO records VALUES(?,?,?,?,?,?)",
          [
            record.id, String(record.version), record.workspaceID, record.status,
            record.provenance["file"], json,
          ])
      }
      try db.run("INSERT INTO versions VALUES(?,?,?)", [record.id, String(record.version), json])
      for table in ["search_words", "search_tri"] {
        try db.run("DELETE FROM \(table) WHERE id=?", [record.id])
        // Do not put secrets or inactive records into a searchable index.
        if record.status == "active" && record.safeForSearch {
          try db.run(
            "INSERT INTO \(table)(id,workspace,text) VALUES(?,?,?)",
            [
              record.id, record.workspaceID,
              TextSafety.clean(record.statement + "\n" + record.detail),
            ])
        }
      }
      try indexMemory(record)
    }
  }
  public func queue(_ item: ReviewItem) throws {
    _ = try insertReviewItem(item)
  }
  func insertReviewItem(_ item: ReviewItem) throws -> Bool {
    try !db.run(
      "INSERT OR IGNORE INTO review VALUES(?,?,?) RETURNING id",
      [item.id, item.status, String(decoding: Wire.encode(item), as: UTF8.self)]).isEmpty
  }
  public func reviewItems() throws -> [ReviewItem] {
    try db.run("SELECT json FROM review").compactMap { try decode(ReviewItem.self, $0["json"]) }
  }
  public func updateReview(_ item: ReviewItem) throws {
    try db.run(
      "UPDATE review SET status=?,json=? WHERE id=?",
      [item.status, String(decoding: Wire.encode(item), as: UTF8.self), item.id])
  }
  @discardableResult public func ingest() throws -> Int {
    var count = 0
    try db.transaction {
      for file in IO.files(locations.file("events"), suffix: ".jsonl") {
        // Open without following symlinks or blocking on FIFOs; skip non-regular entries.
        let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { continue }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
        // Process lines in bounded chunks; ignore an incomplete final append until next build.
        // Skip oversized lines consistently even when they straddle a 64 KiB chunk boundary.
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var pending = Data()
        var discarding = false
        while let chunk = try handle.read(upToCount: 64 << 10), !chunk.isEmpty {
          var start = chunk.startIndex
          while start < chunk.endIndex {
            if let end = chunk[start...].firstIndex(of: 10) {
              if !discarding {
                let piece = chunk[start..<end]
                if pending.count + piece.count <= 16_384 {
                  pending.append(contentsOf: piece)
                  if let event = try? JSONDecoder().decode(HookEvent.self, from: pending) {
                    try db.run(
                      "INSERT OR IGNORE INTO events VALUES(?,?,?,?,?,?)",
                      [
                        event.id, String(event.timestamp), event.vendor, event.session, event.workspace,
                        String(decoding: pending, as: UTF8.self),
                      ])
                    count += db.changes
                  }
                }
              }
              pending.removeAll(keepingCapacity: true)
              discarding = false
              start = chunk.index(after: end)
            } else {
              if !discarding {
                let piece = chunk[start...]
                if pending.count + piece.count > 16_384 {
                  pending.removeAll(keepingCapacity: true)
                  discarding = true
                } else {
                  pending.append(contentsOf: piece)
                }
              }
              break
            }
          }
        }
      }
    }
    return count
  }
  public func events() throws -> [HookEvent] {
    try db.run("SELECT json FROM events ORDER BY timestamp,id").compactMap {
      try decode(HookEvent.self, $0["json"])
    }
  }
  public func search(_ query: String, workspace: String) throws -> [MemoryRecord] {
    let clean = query.replacingOccurrences(of: "\0", with: "")
    guard !clean.isEmpty else { return [] }
    let literal = "\"" + clean.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    var ids = Set<String>()
    for table in ["search_words", "search_tri"] {
      for row in try db.run(
        "SELECT id FROM \(table) WHERE \(table) MATCH ? AND workspace=? LIMIT 50",
        [literal, workspace])
      { if let id = row["id"] { ids.insert(id) } }
    }
    return try ids.sorted().compactMap { id in
      guard var record = try record(id), record.safeForSearch else { return nil }
      if record.unsafeProvenance { record.provenance = [:] }
      return record
    }
  }
  private func decode<T: Decodable>(_ type: T.Type, _ string: String?) throws -> T? {
    try string.map { try JSONDecoder().decode(type, from: Data($0.utf8)) }
  }

  private func migrateMemoryAPI() throws {
    try db.transaction {
      for sql in [
        "CREATE VIRTUAL TABLE memory_search USING fts5(id UNINDEXED,workspace UNINDEXED,title,body,tokenize='unicode61')",
        "CREATE TABLE memory_sources(id TEXT PRIMARY KEY,workspace_id TEXT NOT NULL REFERENCES workspaces(id),json TEXT NOT NULL)",
        "CREATE TABLE memory_audit(sequence INTEGER PRIMARY KEY AUTOINCREMENT,workspace_id TEXT NOT NULL REFERENCES workspaces(id),record_id TEXT,session_id TEXT,json TEXT NOT NULL)",
        "CREATE INDEX memory_audit_scope ON memory_audit(workspace_id,sequence)",
        "CREATE INDEX memory_audit_record ON memory_audit(workspace_id,record_id,sequence)",
        "CREATE INDEX memory_audit_session ON memory_audit(workspace_id,session_id,sequence)",
        "CREATE TABLE memory_requests(workspace_id TEXT NOT NULL REFERENCES workspaces(id),actor TEXT NOT NULL,request_id TEXT NOT NULL,hash TEXT NOT NULL,json TEXT NOT NULL,PRIMARY KEY(workspace_id,actor,request_id))",
      ] { try db.run(sql) }
      for table in ["versions", "memory_sources", "memory_audit", "memory_requests"] {
        for action in ["UPDATE", "DELETE"] {
          try db.run(
            "CREATE TRIGGER \(table)_no_\(action.lowercased()) BEFORE \(action) ON \(table) BEGIN SELECT RAISE(ABORT,'immutable memory history'); END"
          )
        }
      }
      try rebuildSafeIndexes()
      try db.run("PRAGMA user_version=3")
    }
  }

  private func rebuildSafeMemoryIndex() throws {
    try db.transaction {
      try rebuildSafeIndexes()
      try db.run("PRAGMA user_version=3")
    }
  }

  private func rebuildSafeIndexes() throws {
    try db.run("DELETE FROM memory_search")
    for record in try records() {
      if !record.safeForSearch {
        for table in ["search_words", "search_tri"] {
          try db.run("DELETE FROM \(table) WHERE id=?", [record.id])
        }
      }
      try indexMemory(record)
    }
  }

  private func indexMemory(_ record: MemoryRecord) throws {
    try db.run("DELETE FROM memory_search WHERE id=?", [record.id])
    let handoff =
      try record.handoff.map { String(decoding: try Wire.encode($0), as: UTF8.self) } ?? ""
    guard
      ["active", "candidate", "observation", "retired", "superseded", "rejected"].contains(
        record.status),
      record.safeForSearch
    else { return }
    try db.run(
      "INSERT INTO memory_search(id,workspace,title,body) VALUES(?,?,?,?)",
      [
        record.id, record.workspaceID, MemorySearchTerms.projection(record.statement),
        MemorySearchTerms.projection(record.detail + "\n" + handoff),
      ])
  }
}
