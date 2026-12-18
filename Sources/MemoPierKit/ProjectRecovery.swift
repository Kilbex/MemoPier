import CryptoKit
import Darwin
import Foundation
import MemoPierWire

public struct MemoryBackupInfo: Codable, Sendable {
  public let project: String
  public let records: Int
  public let revisions: Int
  public let sources: Int
  public let sha256: String
}

public struct MemoryRecoveryPlan: Sendable {
  public let project: String
  public let previousRoot: String
  public let destination: String
  public let backup: String?
  public let adoptCopy: Bool
  public let info: MemoryBackupInfo
  public let reviewToken: String
  public var summary: String {
    "\(backup == nil ? "Rebind" : "Restore") \(info.records) memories, \(info.revisions) revisions and \(info.sources) evidence snapshots.\n"
      + "From: \(backup ?? previousRoot)\nTo: \(destination)\n"
      + "Project identity stays \(project). Existing files are kept. Worktree attachments are cleared. Project Memory will be disabled until you enable it again."
  }
}

extension ProjectManager {
  /// One standalone SQLite snapshot, with all revisions, evidence and retry receipts.
  /// No authorization or device registry is exported. Existing destinations are refused.
  public func exportMemory(_ id: String, to path: String) throws -> MemoryBackupInfo {
    try locked {
      guard let project = try load().projects.first(where: { $0.id == id }) else {
        throw MemoryAPIError("authorization_failed", "Unknown project")
      }
      // An owner may back up a disabled project without granting agents access.
      var check = project
      check.enabled = true
      try validate(check, path: project.root)
      let destination = try recoveryFile(path)
      guard !Wire.isMemoryArtifact(destination.path),
        !(try load().projects.contains { Wire.under(destination.path, $0.store) }),
        !FileManager.default.fileExists(atPath: destination.path)
      else {
        throw MemoryAPIError(
          "ownership_conflict", "Choose a new backup file outside the memory store")
      }
      // The lock of the store being read: an in-folder store kept after `git init` is not where
      // the repository would put a new one.
      let writer = try FileLock(
        URL(fileURLWithPath: project.store).appendingPathComponent("store.lock"), wait: remainingWait)
      defer { withExtendedLifetime(writer) {} }
      let source = try Database(
        URL(fileURLWithPath: project.store + "/memopier.sqlite"),
        readOnly: true, managementInspection: true)
      let staged = try Self.reserveSnapshot(in: destination.deletingLastPathComponent())
      defer { try? FileManager.default.removeItem(at: staged) }
      try source.backup(to: staged)
      do {
        let filtered = try Database(staged, managementInspection: true)
        if !(try filtered.run("SELECT name FROM sqlite_master WHERE type='table' AND name='work_notes'")).isEmpty {
          try filtered.run("DELETE FROM work_notes")
          try filtered.run("VACUUM")
        }
      }
      let info = try Self.backupInfo(staged, project: id)
      // link is exclusive and atomic; unlike rename it can never replace a raced-in file.
      guard link(staged.path, destination.path) == 0 else {
        throw MemoryAPIError(
          "ownership_conflict", "Backup destination already exists or cannot be written")
      }
      try Self.syncDirectory(destination.deletingLastPathComponent())
      return info
    }
  }

  /// Restore into a new folder's empty canonical store. Never overwrite/merge a live
  /// store or silently discard edits made since the snapshot. The previous store stays.
  public func previewRecovery(
    _ id: String, root: String, backup: String? = nil, adoptCopy: Bool = false
  ) throws -> MemoryRecoveryPlan {
    try locked {
      let registry = try load()
      let current = registry.projects.first(where: { $0.id == id })
      guard current != nil || backup != nil else {
        throw MemoryAPIError("authorization_failed", "Unknown project")
      }
      let root = try Self.canonicalInput(root)
      var binding = try Self.binding(root)
      // A copy's in-folder store, kept after `git init`, is where `rebind` will look for it.
      let (store, inFolder) = backup == nil ? Self.movedStore(current, root: root) : (Self.storage(root), false)
      if inFolder { binding.gitIdentity = nil; binding.gitRelativePath = nil }
      guard root != locations.home.path, !Wire.under(locations.home.path, root), root != "/",
        !registry.projects.contains(where: {
          ($0.id != id && $0.bindings.contains(where: { $0.path == root }))
            || Wire.under(root, $0.store)
        }), Wire.canonical(store.path) == store.path
      else {
        throw MemoryAPIError(
          "identity_conflict", "Select an unbound project folder, outside memory storage")
      }
      try Self.checkTracked(root)
      let file: URL
      if let backup {
        guard root != current?.root,
          !FileManager.default.fileExists(atPath: Self.storage(root).path)
        else {
          throw MemoryAPIError(
            "ownership_conflict",
            "Restore requires a new folder with no Project Memory store; existing memories are never overwritten"
          )
        }
        file = try recoveryFile(backup)
      } else {
        guard
          (try? IO.decode(ProjectManifest.self, store.appendingPathComponent("project.json"))) == ProjectManifest(project: id),
          adoptCopy
            || (binding.identity
              == current?.bindings.first(where: { $0.path == current?.root })?.identity
              && Wire.persistentIdentity(store.path) == current?.storeIdentity)
        else {
          throw MemoryAPIError(
            "identity_conflict",
            "A copied folder requires explicit adoption; its manifest alone is not identity")
        }
        file = store.appendingPathComponent("memopier.sqlite")
      }
      let info = try Self.backupInfo(file, project: id, standalone: backup != nil)
      let token = IO.hash(
        try Wire.encode(current) + Wire.encode(binding) + Wire.encode(info)
          + Data("\(root)|\(backup ?? "")|\(adoptCopy)".utf8))
      return MemoryRecoveryPlan(
        project: id, previousRoot: current?.root ?? "Unregistered backup", destination: root,
        backup: backup, adoptCopy: adoptCopy, info: info, reviewToken: token)
    }
  }

  /// Recover on a new device with no local registration. Portable identity is retained,
  /// but access starts disabled. Existing registrations use the normal CAS preview.
  public func previewBackupRestore(root: String, backup: String) throws -> MemoryRecoveryPlan {
    let file = try recoveryFile(backup)
    _ = try Self.fileHash(file)
    guard !FileManager.default.fileExists(atPath: file.path + "-wal"),
      !FileManager.default.fileExists(atPath: file.path + "-journal")
    else {
      throw MemoryAPIError("invalid_backup", "Select an exported standalone snapshot")
    }
    let db = try Database(file, readOnly: true, managementInspection: true)
    let ids = try db.run("SELECT id FROM workspaces").compactMap { $0["id"] }
    guard ids.count == 1, ids[0].hasPrefix("project_"),
      UUID(uuidString: String(ids[0].dropFirst(8))) != nil
    else {
      throw MemoryAPIError("invalid_backup", "Backup has no unique managed project identity")
    }
    return try previewRecovery(ids[0], root: root, backup: backup)
  }

  public func applyRecovery(_ plan: MemoryRecoveryPlan) throws -> ManagedProject {
    try locked {
      let fresh = try previewRecovery(
        plan.project, root: plan.destination, backup: plan.backup,
        adoptCopy: plan.adoptCopy)
      guard fresh.reviewToken == plan.reviewToken else {
        throw MemoryAPIError("version_conflict", "Project or backup changed; review recovery again")
      }
      if let backup = plan.backup {
        let parent = Self.storage(plan.destination).deletingLastPathComponent()
        try IO.mkdir(parent)
        let staging = parent.appendingPathComponent(".memopier-restore-" + UUID().uuidString)
        try IO.mkdir(staging)
        defer { try? FileManager.default.removeItem(at: staging) }
        let file = staging.appendingPathComponent("memopier.sqlite")
        // The source is a verified standalone snapshot; make the destination through
        // SQLite again, never pair an old database with live -wal/-shm sidecars.
        let source = try Database(
          URL(fileURLWithPath: backup), readOnly: true, managementInspection: true)
        try source.backup(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        _ = try Self.backupInfo(file, project: plan.project)
        guard try Self.fileHash(URL(fileURLWithPath: backup)) == plan.info.sha256 else {
          throw MemoryAPIError("version_conflict", "Backup changed during recovery")
        }
        try IO.atomic(DataDirectory.marker, to: staging.appendingPathComponent(".memopier"))
        try IO.json(
          ProjectManifest(project: plan.project), to: staging.appendingPathComponent("project.json")
        )
        // Outside a repository there is no `.git/info/exclude`; as at registration, the store
        // ignores itself so a later `git init && git add .` never stages private memory.
        if Self.storage(plan.destination).path == Self.inFolderStore(plan.destination) {
          try IO.atomic(Data("*\n".utf8), to: staging.appendingPathComponent(".gitignore"), mode: 0o644, expected: .some(nil))
        }
        try Self.protectGit(plan.destination)
        // An interrupted publish leaves a complete, unregistered store which can be
        // explicitly rebound. Old device authorization is never exported or copied.
        guard
          renamex_np(staging.path, Self.storage(plan.destination).path, UInt32(RENAME_EXCL)) == 0
        else {
          throw MemoryAPIError("ownership_conflict", "Recovery destination changed")
        }
        try Self.syncDirectory(parent)
      }
      var registry = try load()
      if !registry.projects.contains(where: { $0.id == plan.project }), plan.backup != nil {
        let binding = try Self.binding(plan.destination)
        let project = ManagedProject(
          id: plan.project, root: plan.destination, enabled: false,
          initialized: true, bindings: [binding],
          storeIdentity: Wire.persistentIdentity(Self.storage(plan.destination).path)!,
          generation: 1, storagePath: Self.storage(plan.destination).path)
        registry.projects.append(project)
        try save(registry)
        return project
      }
      return try rebind(
        plan.project, root: plan.destination, adoptCopy: plan.backup != nil || plan.adoptCopy,
        explicitStore: plan.backup != nil ? Self.storage(plan.destination) : nil,
        markInitialized: plan.backup != nil)
    }
  }

  private func recoveryFile(_ path: String) throws -> URL {
    let file = URL(fileURLWithPath: path)
    // Foundation normalizes the system /private/var alias on an existing directory.
    // The proposed backup does not exist yet, so standardize its parent separately.
    let destination = file.deletingLastPathComponent().standardizedFileURL.appendingPathComponent(file.lastPathComponent)
    guard path.hasPrefix("/"), !path.contains("\0"),
      Wire.canonical(path) == destination.path
    else {
      throw MemoryAPIError("invalid_request", "Use an absolute, non-symlink backup path")
    }
    return destination
  }

  private static func reserveSnapshot(in parent: URL) throws -> URL {
    let file = parent.appendingPathComponent(".memopier-backup-" + UUID().uuidString)
    let fd = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      throw MemoryAPIError("storage_unavailable", "Cannot create backup in selected folder")
    }
    close(fd)
    return file
  }

  private static func syncDirectory(_ directory: URL) throws {
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw MPError.invalid("Cannot sync backup directory") }
    defer { close(fd) }
    guard fsync(fd) == 0 else { throw MPError.invalid("Cannot sync backup directory") }
  }

  static func fileHash(_ file: URL) throws -> String {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw MemoryAPIError("invalid_backup", "Backup is unavailable") }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      throw MemoryAPIError("invalid_backup", "Backup must be a regular SQLite file")
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    var digest = SHA256()
    while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
      digest.update(data: data)
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
  }

  private static func backupInfo(_ file: URL, project: String, standalone: Bool = true) throws
    -> MemoryBackupInfo
  {
    let hash = try fileHash(file)
    if standalone {
      guard !FileManager.default.fileExists(atPath: file.path + "-wal"),
        !FileManager.default.fileExists(atPath: file.path + "-journal")
      else {
        throw MemoryAPIError(
          "invalid_backup", "Select an exported standalone snapshot, not a live SQLite file")
      }
    }
    let db = try Database(file, readOnly: true, managementInspection: true)
    guard try db.run("PRAGMA user_version").first?["user_version"] == "3",
      try db.run("PRAGMA integrity_check").first?["integrity_check"] == "ok",
      try db.run("PRAGMA foreign_key_check").isEmpty,
      try db.run("SELECT id FROM workspaces").map({ $0["id"] }) == [project]
    else {
      throw MemoryAPIError(
        "invalid_backup", "Backup schema, integrity or project identity does not match")
    }
    for table in ["records", "memory_sources", "memory_audit", "memory_requests"] {
      guard
        try db.run("SELECT COUNT(*) AS n FROM \(table) WHERE workspace_id != ?", [project]).first?[
          "n"] == "0"
      else {
        throw MemoryAPIError("invalid_backup", "Backup contains another project's data")
      }
    }
    func count(_ table: String) throws -> Int {
      Int(try db.run("SELECT COUNT(*) AS n FROM \(table)").first?["n"] ?? "0") ?? 0
    }
    return try MemoryBackupInfo(
      project: project, records: count("records"), revisions: count("versions"),
      sources: count("memory_sources"), sha256: hash)
  }
}
