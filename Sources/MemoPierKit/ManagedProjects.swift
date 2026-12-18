import Foundation
import MemoPierWire

/// Portable ownership is not authorization. Only this device's registry enables access.
public struct ManagedProject: Codable, Sendable {
  public var id: String
  public var root: String
  public var enabled: Bool
  public var initialized: Bool
  public var bindings: [ProjectBinding]
  public var storeIdentity: String
  public var generation: Int
  public var includes: [String]? = nil
  public var includeNames: [String: String]? = nil
  public var claudeFollow: ClaudeFollowState? = nil
  public var workNotes: Bool? = nil
  public var workNotesChangedAt: Double? = nil
  public var workNotesClearedAt: Double? = nil
  public var enabledAt: Double? = nil
  public var storagePath: String? = nil
  public var store: String {
    storagePath ?? (ProjectManager.registeredInFolder(self) ? ProjectManager.inFolderStore(root) : ProjectManager.storage(root).path)
  }
}
public struct ProjectBinding: Codable, Sendable {
  public var path: String
  public var identity: String
  public var gitIdentity: String?
  public var gitRelativePath: String? = nil
}
struct ProjectManifest: Codable, Equatable {
  var format = 1
  var project: String
}
public struct AgentConnection: Codable, Equatable, Sendable {
  public var actor: String
  public var client: String?
  public var clientVersion: String?
  public var firstSeen: Double
  public var lastSeen: Double
  public var sessions: Int
  /// A handshake verifies this authorization generation, never a later re-enable/rebind.
  /// Missing on older logs: preserve history but require a fresh handshake.
  public var generation: Int?
  /// A handshake also belongs to a particular effective settings snapshot.
  public var configurationFingerprint: String?
  /// A handshake from an older embedded engine does not qualify its replacement.
  public var engineSourceHash: String?
}
struct ConnectionLog: Codable {
  struct AppBinding: Codable {
    let fingerprint: String
    let timestamp: Double
    let bound: Bool
  }
  var format = 2
  var projects: [String: [AgentConnection]] = [:]
  var antigravityApp: AppBinding?
}
/// Format 2 records durable identities (`Wire.persistentIdentity`). Identities written by
/// format 1 (mount-order-dependent device numbers) are upgraded one at a time, under the
/// policy lock, the first time each still matches its folder. An unavailable folder keeps
/// its old identity until it returns; a changed folder still fails closed.
struct ProjectRegistry: Codable {
  var format = 2
  var projects: [ManagedProject] = []
  var workNotesPolicy: WorkNotesPolicy? = nil
}

/// A single local policy lock orders requests and enable/disable/rebind across processes.
/// Contention is retryable, never permission to proceed. Locks are held through commit
/// and transport delivery; disable succeeds only after previously admitted work finishes.
public final class ProjectManager {
  public let locations: Locations
  public var directory: URL { locations.user("Library/Application Support/MemoPierControl") }
  private var registryFile: URL { directory.appendingPathComponent("projects.json") }
  private let mutex = NSRecursiveLock()
  private let inspectionOnly: Bool
  /// Doctor also inspects live WAL databases without touching shared memory.
  var snapshotNotesForInspection = false
  private let forecastRegistry: ProjectRegistry?
  var isForecast: Bool { forecastRegistry != nil }
  private var depth = 0
  private struct Admission: Hashable {
    let project: String
    let generation: Int
    let path: String
    let creating: Bool
  }
  // Nested lookups in a single admitted frame share the same successful validation.
  private var admissions = Set<Admission>()
  /// Set only on Herdway's lifecycle manager. Allows a second launch to take over
  /// on a later heartbeat after the earlier writer exits.
  var writerIdentity: (name: String, version: String, pid: Int32)?
  /// Seconds a request or management change queues behind another holder before
  /// returning a retryable conflict. Agents do not retry, so contention must wait.
  public var lockWait: TimeInterval = 5
  /// Optional end of the current message's waiting budget (uptime nanoseconds). Nested
  /// acquisitions while serving one MCP message or hook share it instead of each
  /// waiting `lockWait`, so a stuck holder cannot push initialize past host timeouts.
  var deadline: UInt64?
  var remainingWait: TimeInterval {
    guard let deadline else { return lockWait }
    let now = DispatchTime.now().uptimeNanoseconds
    return min(lockWait, deadline > now ? Double(deadline - now) / 1e9 : 0)
  }
  /// Runs `body` with one shared waiting budget of `seconds`.
  func withDeadline<T>(_ seconds: TimeInterval, _ body: () throws -> T) rethrows -> T {
    let previous = deadline
    deadline = min(previous ?? .max, DispatchTime.now().uptimeNanoseconds + UInt64(max(0, seconds) * 1e9))
    defer { deadline = previous }
    return try body()
  }
  public init(locations: Locations = Locations(), inspectionOnly: Bool = false) {
    self.locations = locations
    self.inspectionOnly = inspectionOnly
    self.forecastRegistry = nil
  }
  // Only the count-only owner projection constructs this manager. Its SQLite
  // handles are read-only and its nested policy checks use this registry value.
  init(locations: Locations, forecast: ProjectRegistry) {
    self.locations = locations
    self.inspectionOnly = true
    self.forecastRegistry = forecast
  }

  func locked<T>(_ body: () throws -> T) throws -> T {
    mutex.lock()
    defer { mutex.unlock() }
    let inspectionFile = directory.appendingPathComponent("policy.lock")
    let readLock = depth == 0 && inspectionOnly && !isForecast && FileManager.default.fileExists(atPath: inspectionFile.path)
      ? try FileLock(inspectionFile, wait: remainingWait, shared: true, existingOnly: true) : nil
    let lock =
      depth == 0 && !inspectionOnly
      // Policy operations are short and interactive. A 20 ms polling backoff added
      // avoidable handover delay with two agents; keep the same lock and deadline.
      ? try FileLock(directory.appendingPathComponent("policy.lock"), wait: remainingWait,
                     maximumPause: 2_000) : nil
    if depth == 0 && !inspectionOnly { try upgradeRegistry() }
    depth += 1
    defer {
      depth -= 1
      if depth == 0 { admissions.removeAll(keepingCapacity: true) }
      withExtendedLifetime((lock, readLock)) {}
    }
    return try body()
  }
  func load() throws -> ProjectRegistry {
    if let forecastRegistry { return forecastRegistry }
    guard let data = try IO.existing(registryFile) else { return ProjectRegistry() }
    guard let r = try? JSONDecoder().decode(ProjectRegistry.self, from: data),
      [1, 2].contains(r.format),
      Set(r.projects.map(\.id)).count == r.projects.count,
      Set(r.projects.flatMap { $0.bindings.map(\.path) }).count
        == r.projects.flatMap({ $0.bindings }).count
    else {
      throw MemoryAPIError("authorization_failed", "Device-local project registry is invalid")
    }
    return inspectionOnly ? normalizedRegistry(r) : r
  }
  func save(_ registry: ProjectRegistry) throws {
    guard !inspectionOnly else { throw MemoryAPIError("read_only", "Inspection cannot change the registry") }
    var registry = registry
    registry.format = 2
    try IO.json(registry, to: registryFile)
    admissions.removeAll(keepingCapacity: true)
  }
  /// One-time format 1 → 2 conversion. An identity is re-expressed durably only when its
  /// old (device-number) form still matches this folder; otherwise it is left as is, so
  /// validation fails closed and the owner must rebind explicitly.
  private func upgradeRegistry() throws {
    let r = try load()
    let normalized = normalizedRegistry(r)
    if try Wire.encode(r) != Wire.encode(normalized) { try save(normalized) }
  }
  private func normalizedRegistry(_ registry: ProjectRegistry) -> ProjectRegistry {
    var r = registry
    // Device-number identities start with the numeric st_dev; durable ones with a UUID.
    func legacy(_ value: String?) -> Bool {
      value?.split(separator: ":").first.map { $0.allSatisfy(\.isNumber) } ?? false
    }
    func upgrade(_ value: String?, _ path: @autoclosure () -> String?) -> String? {
      guard legacy(value), let path = path(), Wire.fileIdentity(path) == value,
        let durable = Wire.persistentIdentity(path)
      else { return value }
      return durable
    }
    var walk = RepositoryWalk()
    for i in r.projects.indices {
      for j in r.projects[i].bindings.indices {
        let b = r.projects[i].bindings[j]
        if let git = b.gitIdentity, b.gitRelativePath == nil, let repo = walk.repository(b.path),
          (repo.identity == git || (legacy(git) && Wire.fileIdentity(repo.common.path) == git)),
          Wire.under(b.path, repo.top) {
          r.projects[i].bindings[j].gitRelativePath = String(b.path.dropFirst(repo.top.count))
        }
        r.projects[i].bindings[j].identity = upgrade(b.identity, b.path) ?? b.identity
        if legacy(b.gitIdentity) {
          var common = walk.repository(b.path)?.common.path
          if common.flatMap({ Wire.fileIdentity($0) }) != b.gitIdentity {
            // A bare common directory has no .git entry. Identify the original
            // directory by its recorded device/inode, including launches below it.
            var folder = URL(fileURLWithPath: b.path)
            while folder.path != "/" && Wire.fileIdentity(folder.path) != b.gitIdentity {
              folder.deleteLastPathComponent()
            }
            common = folder.path
          }
          r.projects[i].bindings[j].gitIdentity = upgrade(b.gitIdentity, common)
        }
      }
      r.projects[i].storeIdentity =
        upgrade(r.projects[i].storeIdentity, r.projects[i].store) ?? r.projects[i].storeIdentity
    }
    r.format = 2
    return r
  }
  /// Git remains the authority for managed access, including nonstandard work trees.
  /// Ask for both paths together on the common path and preserve unusual path spellings.
  private struct GitLocation {
    let common: String?
    let top: String?

    init(_ path: String) {
      let args = ["rev-parse", "--path-format=absolute"]
      if let both = Run.git(path, args + ["--git-common-dir", "--show-toplevel"]) {
        let fields = both.components(separatedBy: "\n")
        if fields.count == 2 {
          common = fields[0]
          top = Wire.canonical(fields[1])
          return
        }
        // Each result may itself contain a newline. Query them individually.
        common = Run.git(path, args + ["--git-common-dir"])
        top = Run.git(path, args + ["--show-toplevel"]).map(Wire.canonical)
      } else {
        // Bare repositories have a common directory but no work tree.
        common = Run.git(path, args + ["--git-common-dir"])
        top = nil
      }
    }
  }
  static func binding(_ path: String, relative: Bool = true) throws -> ProjectBinding {
    try binding(path, location: GitLocation(path), relative: relative)
  }
  private static func binding(_ path: String, location: GitLocation, relative: Bool = true) throws -> ProjectBinding {
    guard path.hasPrefix("/"), Wire.canonical(path) == path,
      let identity = Wire.persistentIdentity(path),
      (try URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true
    else {
      throw MemoryAPIError(
        "identity_conflict", "Project path must be an available canonical directory")
    }
    return ProjectBinding(path: path, identity: identity, gitIdentity: location.common.flatMap(Wire.persistentIdentity),
      gitRelativePath: relative ? location.top.map { String(path.dropFirst($0.count)) } : nil)
  }
  /// Accept any absolute spelling of a directory (symlinked folders, /private aliases);
  /// bindings and storage always use the canonical path.
  static func canonicalInput(_ path: String) throws -> String {
    guard path.hasPrefix("/") else {
      throw MemoryAPIError("invalid_request", "Project paths must be absolute")
    }
    return Wire.canonical(path)
  }
  /// Git metadata survives clean -x and cannot become an app resource. A selected
  /// monorepo boundary has its own store; linked worktrees share the common directory.
  static func storage(_ root: String) -> URL {
    storage(root, location: GitLocation(root))
  }
  private static func storage(_ root: String, location: GitLocation) -> URL {
    if let common = location.common, let top = location.top {
      return storage(root, top: top, common: common)
    }
    return URL(fileURLWithPath: root).appendingPathComponent(".memopier")
  }
  static func storage(_ root: String, top: String, common: String) -> URL {
    let relative = String(root.dropFirst(top.count))
    let key = relative.isEmpty ? "root" : IO.hash(Data(relative.utf8))
    return URL(fileURLWithPath: Wire.canonical(common)).appendingPathComponent("memopier/" + key)
  }
  static func manifest(_ root: String) -> URL {
    storage(root).appendingPathComponent("project.json")
  }
  /// Reuse only within this policy admission. A later frame must recheck the
  /// filesystem, the index and the registry, even on a long-lived MCP connection.
  func validateForAccess(_ p: ManagedProject, path: String, creating: Bool = false) throws {
    try locked {
      let key = Admission(project: p.id, generation: p.generation, path: path, creating: creating)
      guard !admissions.contains(key) else { return }
      try validate(p, path: path, creating: creating)
      admissions.insert(key)
    }
  }
  func validate(_ p: ManagedProject, path: String, creating: Bool = false) throws {
    guard p.enabled else { throw MemoryAPIError("project_disabled", "Project Memory is disabled") }
    let location = GitLocation(path)
    let current = try Self.binding(path, location: location, relative: false)
    let rootLocation = path == p.root ? location : GitLocation(p.root)
    let root = path == p.root ? current : try Self.binding(p.root, location: rootLocation, relative: false)
    let binding = p.bindings.first { $0.path == path }
      ?? automaticBinding(p, at: path, location: location, identity: current.gitIdentity)
    try Self.validateStore(p, binding: binding, current: current, root: root,
                           store: Self.storage(p.root, location: rootLocation).path, creating: creating)
    if rootLocation.common != nil { try Self.checkTracked(p.root, requireGit: true) }
    if path != p.root, location.common != nil { try Self.checkTracked(path, requireGit: true) }
  }
  static func inFolderStore(_ root: String) -> String {
    URL(fileURLWithPath: root).appendingPathComponent(".memopier").path
  }
  /// A folder registered while it was not in a repository keeps its in-folder store
  /// when it, or a folder above it, later becomes one. It is still the same directory
  /// (its identity is checked), the store ignores itself, and `checkTracked` refuses it
  /// once committed. Recomputing the location would point into the new `.git`, where
  /// no store exists, and refuse every session in the folder.
  static func registeredInFolder(_ p: ManagedProject) -> Bool {
    let inFolder = inFolderStore(p.root)
    return (p.storagePath ?? inFolder) == inFolder && p.bindings.count == 1
      && p.bindings[0].path == p.root && p.bindings[0].gitIdentity == nil
  }
  /// Where a registered project's store is in `root`, the folder it was moved or copied to. An
  /// in-folder store (`registeredInFolder`) moves with its folder even when that folder has since
  /// become a repository; looking only where a new store would go (inside `.git`) refused its
  /// rebind and recovery. Its binding then keeps no Git identity, as when it was registered.
  static func movedStore(_ p: ManagedProject?, root: String) -> (store: URL, inFolder: Bool) {
    let inFolder = URL(fileURLWithPath: inFolderStore(root))
    if let p, registeredInFolder(p),
       FileManager.default.fileExists(atPath: inFolder.appendingPathComponent("project.json").path) {
      return (inFolder, true)
    }
    return (storage(root), false)
  }
  static func validateStore(_ p: ManagedProject, binding: ProjectBinding?, current: ProjectBinding,
                            root: ProjectBinding, store: String, creating: Bool = false) throws {
    let inFolder = registeredInFolder(p)
    let store = inFolder ? inFolderStore(p.root) : store
    guard let b = binding,
      current.identity == b.identity, inFolder || current.gitIdentity == b.gitIdentity,
      let canonical = p.bindings.first(where: { $0.path == p.root }),
      root.identity == canonical.identity, inFolder || root.gitIdentity == canonical.gitIdentity,
      store == (p.storagePath ?? store),
      Wire.canonical(store) == store, Wire.persistentIdentity(store) == p.storeIdentity,
      // A missing or unreadable manifest is a changed store, not a malformed request.
      (try? IO.decode(ProjectManifest.self, URL(fileURLWithPath: store + "/project.json"))) == ProjectManifest(project: p.id)
    else {
      throw MemoryAPIError(
        "identity_conflict", "Project/store identity changed; explicit rebind required")
    }

    if !creating
      && (!p.initialized || !FileManager.default.fileExists(atPath: store + "/memopier.sqlite"))
    {
      throw MemoryAPIError(
        "storage_unavailable", "Canonical project store is missing; no fallback or recreation")
    }
  }
  static let trackedArtifactPaths = [".memopier", "Herdway/Memory", "Herdway/.memopier-managed"]
  static func checkTracked(_ root: String, requireGit: Bool = false) throws {
    guard let tracked = Run.git(root, ["ls-files", "--"] + trackedArtifactPaths) else {
      if requireGit { throw MemoryAPIError("storage_unavailable", "Cannot inspect the registered repository index") }
      return
    }
    if !tracked.isEmpty {
      throw MemoryAPIError(
        "tracked_artifacts",
        "Project memory artifacts are tracked; explicitly untrack them before enabling")
    }
  }
  static func protectGit(_ root: String) throws {
    try checkTracked(root)
    guard let top = Run.git(root, ["rev-parse", "--show-toplevel"]),
      let exclude = Run.git(
        root, ["rev-parse", "--path-format=absolute", "--git-path", "info/exclude"])
    else { return }
    let base = String((root + "/").dropFirst(Wire.canonical(top).count))
    guard !base.contains("\n"), !base.contains("\r") else {
      throw MemoryAPIError("invalid_request", "Unsupported Git ignore path")
    }
    // Escape every glob/comment/negation character so the rule matches only this path.
    let patterns = [base + ".memopier/", base + "Herdway/Memory/", base + "Herdway/.memopier-managed"].map { path in
      path.reduce("") { partial, c in
        partial + ("\\*?[]!# ".contains(c) ? "\\" : "") + String(c)
      }
    }
    let file = URL(fileURLWithPath: exclude)
    let before = try IO.existing(file)
    // Decoded only to look for the rules. Decoding repairs what is not UTF-8 (a Latin-1 path
    // pattern), so the bytes written back are the file's own with the missing rules appended.
    let text = String(decoding: before ?? Data(), as: UTF8.self)
    let missing = patterns.filter { !text.components(separatedBy: "\n").contains($0) }
    if !missing.isEmpty {
      let existing = before ?? Data()
      try IO.atomic(
        existing
          + Data(
            ((existing.last == 10 || existing.isEmpty ? "" : "\n") + missing.map { $0 + "\n" }.joined())
              .utf8),
        // Git's own file, shared with everyone who uses the repository: it keeps the mode it has
        // (0600, the default for MemoPier's files, shut a group checkout out of its ignore rules).
        to: file, mode: try IO.mode(file) ?? 0o644, expected: .some(before.map(IO.hash)))
    }
  }
  public func register(root: String) throws -> ManagedProject {
    let root = try Self.canonicalInput(root)
    return try locked {
      var r = try load()
      let binding = try Self.binding(root)
      guard root != locations.home.path, !Wire.under(locations.home.path, root), root != "/" else {
        throw MemoryAPIError("invalid_request", "Select a project, not home or its ancestor")
      }
      if let i = r.projects.firstIndex(where: { $0.bindings.contains { $0.path == root } }) {
        guard
          r.projects[i].bindings.contains(where: {
            $0.path == root && $0.identity == binding.identity
              && $0.gitIdentity == binding.gitIdentity
          })
        else {
          throw MemoryAPIError("identity_conflict", "Registered path changed; use explicit rebind")
        }
        if r.projects[i].storeIdentity == "pending" { return try finishRegistration(&r, index: i) }
        return r.projects[i]
      }
      guard !r.projects.contains(where: { Wire.under(root, $0.store) }) else {
        throw MemoryAPIError("identity_conflict", "Memory artifacts cannot be a project")
      }
      let directory = Self.storage(root)
      guard Wire.canonical(directory.path) == directory.path else {
        throw MemoryAPIError("identity_conflict", "Redirected memory directory")
      }
      if FileManager.default.fileExists(atPath: directory.path) {
        throw MemoryAPIError(
          "ownership_conflict",
          "Existing memory directory is unowned on this device; register never overwrites it")
      }
      try Self.protectGit(root)
      let id = "project_" + UUID().uuidString
      let p = ManagedProject(
        id: id, root: root, enabled: false, initialized: false,
        bindings: [binding], storeIdentity: "pending", generation: 1, storagePath: directory.path)
      r.projects.append(p)
      try save(r)  // Disabled intent survives interruption before any portable files exist.
      return try finishRegistration(&r, index: r.projects.count - 1)
    }
  }
  private func finishRegistration(_ r: inout ProjectRegistry, index: Int) throws -> ManagedProject {
    let p = r.projects[index]
    let directory = Self.storage(p.root)
    guard Wire.canonical(directory.path) == directory.path else {
      throw MemoryAPIError("ownership_conflict", "Registration storage was redirected")
    }
    if FileManager.default.fileExists(atPath: directory.path) {
      let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      guard Set(names).isSubset(of: [".memopier", "project.json", ".gitignore"]) else {
        throw MemoryAPIError(
          "ownership_conflict", "Interrupted registration contains foreign files")
      }
    }
    try IO.mkdir(directory)
    let marker = directory.appendingPathComponent(".memopier")
    if let data = try IO.existing(marker) {
      guard data == DataDirectory.marker else {
        throw MemoryAPIError("ownership_conflict", "Foreign ownership marker")
      }
    } else {
      try IO.atomic(DataDirectory.marker, to: marker, expected: .some(nil))
    }
    // A folder that is not a repository has no `.git/info/exclude` to protect its store. The day
    // someone runs `git init` there, `git add .` would stage private memory; the store ignores itself.
    if directory.path == p.root + "/.memopier" {
      let ignore = directory.appendingPathComponent(".gitignore")
      if try IO.existing(ignore) == nil {
        try IO.atomic(Data("*\n".utf8), to: ignore, mode: 0o644, expected: .some(nil))
      }
    }
    let manifest = Self.manifest(p.root)
    if let data = try IO.existing(manifest) {
      guard
        (try? JSONDecoder().decode(ProjectManifest.self, from: data)) == ProjectManifest(project: p.id)
      else {
        throw MemoryAPIError("ownership_conflict", "Foreign project marker")
      }
    } else {
      try IO.atomic(Wire.encode(ProjectManifest(project: p.id)), to: manifest, expected: .some(nil))
    }
    r.projects[index].storeIdentity = Wire.persistentIdentity(directory.path)!
    r.projects[index].storagePath = directory.path
    try save(r)
    return r.projects[index]
  }
  public func setEnabled(_ id: String, enabled: Bool) throws -> ManagedProject {
    try locked {
      var r = try load()
      guard let i = r.projects.firstIndex(where: { $0.id == id }) else {
        throw MemoryAPIError("authorization_failed", "Project is not registered on this device")
      }
      // Repeating the current state is a no-op: a new generation would revoke every
      // connected agent although the owner's intent did not change.
      if r.projects[i].enabled == enabled && (!enabled || r.projects[i].initialized) {
        if enabled { try validate(r.projects[i], path: r.projects[i].root) }
        return r.projects[i]
      }
      r.projects[i].enabled = enabled
      if enabled { r.projects[i].enabledAt = Date().timeIntervalSince1970 }
      r.projects[i].generation += 1
      if enabled {
        try validate(r.projects[i], path: r.projects[i].root, creating: !r.projects[i].initialized)
      }
      try save(r)
      if enabled && !r.projects[i].initialized {
        do {
          let access = ManagedAccess(
            manager: self, project: id, path: r.projects[i].root,
            generation: r.projects[i].generation, creating: true)
          // The registered store: a folder registered outside Git keeps its in-folder store when
          // it becomes a repository before it is enabled (`registeredInFolder`). Recomputing the
          // location here created the database inside the new `.git` and refused every session.
          let store = try Store(
            Locations(home: locations.home, data: URL(fileURLWithPath: r.projects[i].store)), access: access)
          try store.db.run(
            "INSERT OR IGNORE INTO workspaces VALUES(?,'managed',?,1,?)",
            [
              id, URL(fileURLWithPath: r.projects[i].root).lastPathComponent,
              String(Date().timeIntervalSince1970),
            ])
          r.projects[i].initialized = true
          try save(r)
        } catch {
          r.projects[i].enabled = false
          try save(r)
          throw error
        }
      }
      return r.projects[i]
    }
  }
  public func attach(_ id: String, path: String) throws -> ManagedProject {
    let path = try Self.canonicalInput(path)
    return try locked {
      var r = try load()
      guard let i = r.projects.firstIndex(where: { $0.id == id }) else {
        throw MemoryAPIError("authorization_failed", "Unknown project")
      }
      let b = try Self.binding(path)
      let registered = r.projects[i].bindings.first { $0.path == r.projects[i].root }
      // An unavailable registered root has no top level; refuse instead of guessing.
      guard
        let aTop = Run.git(r.projects[i].root, ["rev-parse", "--show-toplevel"]).map(
          Wire.canonical),
        let bTop = Run.git(path, ["rev-parse", "--show-toplevel"]).map(Wire.canonical),
        !r.projects.contains(where: { $0.bindings.contains { $0.path == path } }),
        b.gitIdentity != nil, b.gitIdentity == registered?.gitIdentity, aTop != bTop
      else {
        throw MemoryAPIError(
          "identity_conflict", "Attach requires an unbound worktree of the same repository")
      }
      // Preserve a selected monorepo subdirectory at the same relative path.
      guard r.projects[i].root.dropFirst(aTop.count) == path.dropFirst(bTop.count) else {
        throw MemoryAPIError("identity_conflict", "Worktree subproject boundary differs")
      }
      try Self.protectGit(path)
      r.projects[i].bindings.append(b)
      try save(r)
      return r.projects[i]
    }
  }
  public func rebind(_ id: String, root: String, adoptCopy: Bool = false) throws -> ManagedProject {
    try rebind(id, root: root, adoptCopy: adoptCopy, explicitStore: nil, markInitialized: false)
  }
  func rebind(
    _ id: String, root: String, adoptCopy: Bool = false,
    explicitStore: URL?, markInitialized: Bool
  ) throws -> ManagedProject {
    let root = try Self.canonicalInput(root)
    return try locked {
      var r = try load()
      guard let i = r.projects.firstIndex(where: { $0.id == id }) else {
        throw MemoryAPIError("authorization_failed", "Unknown project")
      }
      guard root != locations.home.path, !Wire.under(locations.home.path, root), root != "/",
        !Wire.isMemoryArtifact(root),
        !r.projects.contains(where: { Wire.under(root, $0.store) })
      else {
        throw MemoryAPIError(
          "identity_conflict", "Select a project folder outside home and memory storage")
      }
      var b = try Self.binding(root)
      let (store, inFolder): (URL, Bool)
      if let explicitStore {
        store = explicitStore
        inFolder = explicitStore.path == Self.inFolderStore(root)
      } else {
        (store, inFolder) = Self.movedStore(r.projects[i], root: root)
      }
      if inFolder { b.gitIdentity = nil; b.gitRelativePath = nil }
      guard
        !r.projects.enumerated().contains(where: {
          $0.offset != i && $0.element.bindings.contains { $0.path == root }
        }),
        (try? IO.decode(ProjectManifest.self, store.appendingPathComponent("project.json"))) == ProjectManifest(project: id),
        Wire.canonical(store.path) == store.path,
        adoptCopy
          || (b.identity
            == r.projects[i].bindings.first(where: { $0.path == r.projects[i].root })?.identity
            && Wire.persistentIdentity(store.path) == r.projects[i].storeIdentity)
      else {
        throw MemoryAPIError(
          "identity_conflict", "A copy needs explicit adoptCopy; a manifest alone is not identity")
      }
      try Self.protectGit(root)
      r.projects[i].root = root
      r.projects[i].storagePath = store.path
      r.projects[i].bindings = [b]
      r.projects[i].storeIdentity = Wire.persistentIdentity(store.path)!
      if markInitialized { r.projects[i].initialized = true }
      r.projects[i].enabled = false
      if var names = r.projects[i].includeNames {
        let ownKey = ProjectIncludeNames.key(ProjectIncludeNames.base(root))
        names = names.filter { ProjectIncludeNames.key($0.value) != ownKey }
        r.projects[i].includeNames = names
      }
      _ = try ProjectIncludeNames.resolve(r.projects[i], projects: r.projects)
      r.projects[i].generation += 1
      try save(r)
      return r.projects[i]
    }
  }
  public func inspect(_ id: String? = nil) throws -> MemoryJSON {
    let registry = try locked { try load() }
    let projects = registry.projects.filter { id == nil || $0.id == id }
    if id != nil && projects.isEmpty {
      throw MemoryAPIError("authorization_failed", "Unknown project")
    }
    let notesPolicy = registry.workNotesPolicy ?? WorkNotesPolicy()
    let notesDB = notesPolicy.enabled == true ? (try? notesDatabase()) : nil
    let now = Date().timeIntervalSince1970
    return .object([
      "projects": .array(
        try projects.map { p in
          var value = try MemoryJSON.value(p).object!
          value["store"] = .string(p.store)
          value["included"] = try includeStatus(p, in: registry)
          value["ingestion_exclusions"] = .array(
            [.string(p.store + "/")] + p.bindings.flatMap {
              [
                .string($0.path + "/.memopier/"),
                .string($0.path + "/Herdway/Memory/"),
                .string($0.path + "/Herdway/.memopier-managed"),
              ]
            })
          value["available"] = .bool(
            FileManager.default.fileExists(atPath: p.store + "/memopier.sqlite"))
          var check = p
          check.enabled = true
          do {
            try validate(check, path: p.root)
            value["binding_status"] = .string("valid")
          } catch { value["binding_status"] = .string(MemoryAPIError.wrapping(error).code) }
          let noteRoot = try? WorkNoteRoot.resolve(p.root, home: locations.home)
          let workNotesOn = noteRoot.map { notesAllowed($0, in: registry) } ?? false
          value["work_notes_on"] = .bool(workNotesOn)
          // Inspection never initializes or migrates a missing/disabled database.
          if value["binding_status"] == .string("valid"),
            let db = try? Database(
              URL(fileURLWithPath: p.store + "/memopier.sqlite"), readOnly: true,
              managementInspection: true)
          {
            let schema = Int(try db.run("PRAGMA user_version").first?["user_version"] ?? "0") ?? 0
            value["schema"] = .number(Double(schema))
            value["schema_compatible"] = .bool((1...3).contains(schema))
            if schema == 3 {
              let count = workNotesOn ? (try? noteRoot.flatMap { root in try notesDB.map { try rootNotes(root, db: $0, policy: notesPolicy, now: now).count } }) ?? 0 : 0
              value["work_notes_count"] = .number(Double(count))
              value["work_notes_store"] = .string(workNotesFile.path)
              value["activity"] = .array(
                try db.run(
                  "SELECT json FROM memory_audit WHERE workspace_id=? ORDER BY sequence DESC LIMIT 20",
                  [p.id]
                ).compactMap {
                  guard let json = $0["json"],
                    let event = try? JSONDecoder().decode(MemoryJSON.self, from: Data(json.utf8))
                  else { return nil }
                  return .object([
                    "actor": event["actor"] ?? .null, "operation": event["operation"] ?? .null,
                    "timestamp": event["timestamp"] ?? .null,
                  ])
                })
            }
          }
          return .object(value)
        })
    ])
  }
  /// Exact selected boundary, including its equivalent linked-worktree boundary.
  /// A Herdway card must never enable/disable an arbitrary containing parent project.
  public func project(at path: String) throws -> ManagedProject? {
    let path = try Self.canonicalInput(path)
    let projects = try registeredProjects()
    if let exact = projects.first(where: { $0.bindings.contains { $0.path == path } }) { return exact }
    let resolved = resolve(path, projects: projects)
    return resolved?.1 == path ? resolved?.0 : nil
  }
  /// Automatic worktree access is derived from the private Git common-directory
  /// identity, never a remote URL/name. It cannot cross a nested repository or a
  /// selected monorepo boundary, and creates no registration or worktree artifacts.
  private func automaticBinding(_ p: ManagedProject, at path: String, location: GitLocation, identity: String?) -> ProjectBinding? {
    guard let registered = p.bindings.first(where: { $0.path == p.root }),
      let git = registered.gitIdentity, git == identity, let top = location.top,
      let relative = registered.gitRelativePath
    else { return nil }
    let boundary = top + relative
    guard Wire.under(path, boundary),
      let binding = try? Self.binding(boundary, location: boundary == path ? location : GitLocation(boundary), relative: false),
      binding.gitIdentity == git
    else { return nil }
    return binding
  }
  func resolve(_ path: String) throws -> (ManagedProject, String)? {
    resolve(path, projects: try load().projects)
  }
  private func resolve(_ path: String, projects: [ManagedProject]) -> (ManagedProject, String)? {
    guard !projects.isEmpty else { return nil }
    let location = GitLocation(path)
    let identity = location.common.flatMap(Wire.persistentIdentity)
    return projects.flatMap { p -> [(ManagedProject, String)] in
      let candidates = p.bindings.filter { Wire.under(path, $0.path) }
      var matches = candidates.filter {
        $0.path == path || GitLocation($0.path).top == location.top
      }.map { (p, $0.path) }
      if let identity, p.bindings.contains(where: { $0.gitIdentity == identity }),
        matches.isEmpty,
        let b = automaticBinding(p, at: path, location: location, identity: identity) {
        matches.append((p, b.path))
      }
      return matches
    }.max { $0.1.count < $1.1.count }
  }

  /// Device-local, per-project record of agents that actually opened a session. It is
  /// evidence of a connection, not of useful memory use, and it never leaves this Mac.
  private var connectionFile: URL { directory.appendingPathComponent("connections.json") }
  /// The Work Notes audit is unavailable when handoffs are off. Retain only the
  /// last observed App binding, without a workspace, client arguments or content.
  /// Both accessors run inside the caller's policy lock.
  func recordProjectOnlyAppBinding(fingerprint: String, bound: Bool) throws {
    guard !inspectionOnly, FileManager.default.fileExists(atPath: registryFile.path) else { return }
    var log = try IO.existing(connectionFile).map { try JSONDecoder().decode(ConnectionLog.self, from: $0) }
      ?? ConnectionLog()
    log.antigravityApp = .init(fingerprint: fingerprint, timestamp: Date().timeIntervalSince1970, bound: bound)
    try IO.json(log, to: connectionFile)
  }
  func projectOnlyAppBinding() throws -> ConnectionLog.AppBinding? {
    guard let data = try IO.existing(connectionFile) else { return nil }
    return try JSONDecoder().decode(ConnectionLog.self, from: data).antigravityApp
  }
  func invalidateAgentConnections(_ agent: AgentHost, through cutoff: Double = .infinity) throws {
    guard let data = try IO.existing(connectionFile) else { return }
    var log = try JSONDecoder().decode(ConnectionLog.self, from: data)
    var changed = false
    for key in Array(log.projects.keys) {
      for i in log.projects[key]!.indices {
        let record = log.projects[key]![i]
        if record.actor == agent.rawValue, record.lastSeen <= cutoff, record.generation != nil {
          log.projects[key]![i].generation = nil
          changed = true
        }
      }
    }
    if changed { try IO.json(log, to: connectionFile) }
  }
  func recordConnection(project: String, actor: String, client: String?, version: String?)
    throws
  {
    try locked {
      guard let p = try load().projects.first(where: { $0.id == project }) else {
        throw MemoryAPIError("authorization_failed", "Unknown project")
      }
      guard p.enabled else {
        throw MemoryAPIError("project_disabled", "Project Memory is disabled")
      }
      var log =
        (try? IO.existing(connectionFile)).flatMap { $0 }.flatMap {
          try? JSONDecoder().decode(ConnectionLog.self, from: $0)
        } ?? ConnectionLog()
      let now = Date().timeIntervalSince1970
      var entries = log.projects[project] ?? []
      if let i = entries.firstIndex(where: { $0.actor == actor && $0.client == client }) {
        entries[i].lastSeen = now
        entries[i].sessions += 1
        // An unidentified new host must not inherit a previous CLI's qualification.
        entries[i].client = client
        entries[i].clientVersion = version
        entries[i].engineSourceHash = BuildInfo.sourceHash
        entries[i].generation = p.generation
        entries[i].configurationFingerprint = AgentHost(rawValue: actor).map {
          AgentConfiguration.fingerprint($0, locations: locations, project: p)
        }
      } else {
        entries.append(
          AgentConnection(
            actor: actor, client: client, clientVersion: version, firstSeen: now, lastSeen: now,
            sessions: 1, generation: p.generation,
            configurationFingerprint: AgentHost(rawValue: actor).map {
              AgentConfiguration.fingerprint($0, locations: locations, project: p)
            }, engineSourceHash: BuildInfo.sourceHash))
      }
      log.format = 2
      log.projects[project] = entries.sorted { ($0.actor, $0.client ?? "") < ($1.actor, $1.client ?? "") }
      try IO.json(log, to: connectionFile)
    }
  }
  /// Agents that have opened a Project Memory session for this project on this Mac.
  public func connections(_ project: String) throws -> [AgentConnection] {
    try locked {
      guard let data = try IO.existing(connectionFile) else { return [] }
      return (try JSONDecoder().decode(ConnectionLog.self, from: data)).projects[project] ?? []
    }
  }
  /// Used by legacy identity paths: managed folders are never routed to global storage.
  func refuseLegacy(_ path: String) throws {
    let canonical = Wire.canonical(path)
    if try resolve(canonical) != nil || load().projects.contains(where: {
      $0.bindings.contains { Wire.under(canonical, $0.path) }
    })
      || Wire.hasManagedMemoryAncestor(canonical)
    {
      throw MemoryAPIError(
        "managed_project_required", "Use a managed Project connection for this path")
    }
  }
}

final class ManagedAccess {
  let manager: ProjectManager
  let project: String
  let path: String
  let generation: Int
  let creating: Bool
  private let pathIdentity: String?
  private var depth = 0
  init(
    manager: ProjectManager, project: String, path: String, generation: Int, creating: Bool = false
  ) {
    self.manager = manager
    self.project = project
    self.path = path
    self.generation = generation
    self.creating = creating
    self.pathIdentity = Wire.persistentIdentity(path)
  }
  func withAccess<T>(_ body: () throws -> T) throws -> T {
    try manager.locked {
      if depth > 0 { return try body() }
      depth += 1
      defer { depth -= 1 }
      guard let p = try manager.load().projects.first(where: { $0.id == project }) else {
        throw MemoryAPIError("authorization_failed", "Project is not registered on this device")
      }
      guard p.enabled else {
        throw MemoryAPIError("project_disabled", "Project Memory is disabled")
      }
      guard p.generation == generation else {
        throw MemoryAPIError("authorization_changed", "Authorization changed; reconnect")
      }
      guard pathIdentity != nil, Wire.persistentIdentity(path) == pathIdentity else {
        throw MemoryAPIError("identity_conflict", "Worktree identity changed; reconnect")
      }
      try manager.validateForAccess(p, path: path, creating: creating)
      return try body()
    }
  }
}

/// Owner management CLI, shared with Herdway. No management MCP tools.
enum ProjectCommand {
  static func run(_ raw: [String]) throws {
    do {
      let args = try Arguments(raw)
      if args.has("--help") || args.has("-h") {
        try MemoryOutput.write(Data("""
          memopier project register|enable|disable|inspect|attach|rebind|import-folders|import-claude|include|follow-claude|sync-claude|activity|usage|agents|connect|disconnect|undo-connection|export|recover ...
          See memopier --help for full options.
          """.utf8))
        return
      }
      guard args.words.count == 2,
        Set(args.values.keys).isSubset(of: ["--project", "--path", "--agent", "--binary", "--review-token", "--undo", "--out", "--from", "--days", "--since", "--exclude-client", "--after", "--limit", "--member", "--remove", "--show", "--as", "--name"]),
        args.values.allSatisfy({ $0.value.count == 1 || (($0.key == "--path" && ["import-claude", "follow-claude"].contains(args.words[1])) || $0.key == "--exclude-client") }),
        args.flags.isSubset(of: ["--adopt", "--draft", "--recall-only", "--apply", "--app-bridge", "--digest-hook", "--current", "--off", "--on", "--list", "--clear", "--include-work-notes", "--dry-run"])
      else {
        throw MemoryAPIError(
          "invalid_request",
          "project register|enable|disable|inspect|attach|rebind|import-claude|agents --project ID --path ABSOLUTE_PATH"
        )
      }
      let options: Set<String>
      let flags: Set<String>
      switch args.words[1] {
      case "register": options = ["--path"]; flags = []
      case "enable", "disable", "inspect", "agents", "import-folders": options = ["--project"]; flags = []
      case "usage": options = ["--project", "--days", "--since", "--exclude-client"]; flags = []
      case "activity": options = ["--project", "--since", "--after", "--limit"]; flags = []
      case "attach": options = ["--project", "--path"]; flags = []
      case "rebind": options = ["--project", "--path"]; flags = ["--adopt"]
      case "import-claude": options = ["--project", "--path"]; flags = ["--draft", "--recall-only"]
      case "include": options = ["--project", "--member", "--remove", "--name"]; flags = []
      case "follow-claude": options = ["--project", "--path"]; flags = ["--current", "--off"]
      case "sync-claude": options = ["--project"]; flags = ["--dry-run"]
      case "connect", "disconnect":
        options = ["--project", "--agent", "--binary", "--review-token"]; flags = ["--apply", "--app-bridge", "--digest-hook"]
      case "undo-connection": options = ["--undo"]; flags = []
      case "worknotes": options = ["--project", "--show", "--as"]; flags = ["--on", "--off", "--list", "--clear"]
      case "export": options = ["--project", "--out"]; flags = []
      case "recover": options = ["--project", "--path", "--from", "--review-token"]; flags = ["--apply", "--adopt"]
      default: throw MemoryAPIError("invalid_request", "Unknown project management operation")
      }
      guard Set(args.values.keys).isSubset(of: options), args.flags.isSubset(of: flags),
        !(args.has("--adopt") && args.value("--from") != nil) else {
        throw MemoryAPIError("invalid_request", "Options do not match this project operation")
      }
      if ["import-claude", "sync-claude", "connect"].contains(args.words[1]) {
        try Resources.requireSecretRules()
      }
      let previewing = ["connect", "disconnect"].contains(args.words[1]) && !args.has("--apply")
      let manager = ProjectManager(locations: AgentDetector.cliLocations(), inspectionOnly: previewing || ["inspect", "agents", "usage", "activity", "import-folders"].contains(args.words[1]))
      let id = args.value("--project") ?? ""
      let path = args.value("--path") ?? ""
      let result: MemoryJSON
      switch args.words[1] {
      case "register": result = try .value(manager.register(root: path))
      case "enable": result = try .value(manager.setEnabled(id, enabled: true))
      case "disable": result = try .value(manager.setEnabled(id, enabled: false))
      case "inspect": result = try manager.inspect(args.value("--project"))
      case "attach": result = try .value(manager.attach(id, path: path))
      case "rebind":
        result = try .value(manager.rebind(id, root: path, adoptCopy: args.has("--adopt")))
      case "import-claude":
        guard !(args.has("--draft") && args.has("--recall-only")) else { throw MemoryAPIError("invalid_request", "Choose one import mode") }
        result = try manager.importClaudeMemory(id, folders: args.values["--path"], mode: args.has("--draft") ? .draft : args.has("--recall-only") ? .recallOnly : .approveStartup)
      case "include":
        guard (args.value("--member") != nil) != (args.value("--remove") != nil) else { throw MemoryAPIError("invalid_request", "Choose --member or --remove") }
        guard args.value("--name") == nil || args.value("--member") != nil else { throw MemoryAPIError("invalid_request", "Use --name with --member") }
        result = try .value(manager.include(id, member: args.value("--member") ?? args.value("--remove")!, remove: args.value("--remove") != nil, name: args.value("--name")))
      case "follow-claude": result = try .value(manager.followClaude(id, folders: args.values["--path"] ?? [], current: args.has("--current"), off: args.has("--off")))
      case "sync-claude": result = try manager.syncClaude(id, dryRun: args.has("--dry-run"))
      case "import-folders": result = try .value(manager.claudeImportFolders(id))
      case "usage", "activity":
        func integer(_ key: String, _ fallback: Int) throws -> Int {
          guard let text = args.value(key) else { return fallback }
          guard let n = Int(text) else { throw MemoryAPIError("invalid_request", "Invalid " + key) }
          return n
        }
        let since = try args.value("--since").map { text -> Double in
          guard let n = Double(text), n.isFinite, n >= 0 else { throw MemoryAPIError("invalid_request", "Invalid --since") }
          return n
        }
        guard !(args.value("--since") != nil && args.value("--days") != nil) else {
          throw MemoryAPIError("invalid_request", "Choose --days or --since")
        }
        result = try args.words[1] == "usage"
          ? manager.usage(id, since: since, days: integer("--days", 14), excludeClients: args.values["--exclude-client"] ?? [])
          : manager.activity(id, since: since, after: integer("--after", 0), limit: integer("--limit", 100))
      case "agents": result = try manager.agents(id)
      case "connect", "disconnect":
        guard let agent = AgentHost(rawValue: args.value("--agent") ?? "") else {
          throw MemoryAPIError("invalid_request", "Choose --agent claude-code, codex or antigravity")
        }
        let binary = args.value("--binary") ?? LauncherPath.preferred()
        let plan = try manager.previewConnection(id, agent: agent, binary: binary,
                                                 disconnect: args.words[1] == "disconnect",
                                                 digestHook: args.has("--digest-hook"),
                                                 appBridge: args.has("--app-bridge"))
        if args.has("--apply") {
          guard args.value("--review-token") == plan.reviewToken else {
            throw MemoryAPIError("configuration_conflict", "Preview first, then apply with its --review-token")
          }
          let receipt = try manager.applyConnection(plan)
          result = .object(["receipt": receipt.map(MemoryJSON.string) ?? .null, "changed": .bool(receipt != nil)])
        } else {
          result = .object(["preview": .string(plan.preview), "review_token": .string(plan.reviewToken),
                            "warnings": .array(plan.warnings.map(MemoryJSON.string)), "changed": .bool(plan.hasChanges)])
        }
      case "undo-connection":
        try manager.undoConnection(args.value("--undo") ?? "")
        result = .object(["undone": .bool(true)])
      case "worknotes":
        let actions = ["--on", "--off", "--list", "--clear"].filter(args.has).count + (args.value("--show") != nil ? 1 : 0)
        guard actions == 1, args.value("--as") == nil || args.value("--show") != nil else { throw MemoryAPIError("invalid_request", "Choose one worknotes action") }
        if args.has("--on") || args.has("--off") { result = try .value(manager.setWorkNotes(id, enabled: args.has("--on"))) }
        else if args.has("--clear") { try manager.clearWorkNotes(id); result = .object(["cleared": .bool(true)]) }
        else if let note = args.value("--show") {
          let text = try manager.showWorkNote(id, note: note, actor: args.value("--as") ?? "codex")
          try MemoryOutput.write(Data((text + "\n").utf8)); return
        } else {
          try? FileHandle.standardError.write(contentsOf: Data(("Work notes now live at " + manager.workNotesFile.path + "\n").utf8))
          result = try manager.listWorkNotes(id)
        }
      case "export":
        result = try .value(manager.exportMemory(id, to: args.value("--out") ?? ""))
      case "recover":
        let plan: MemoryRecoveryPlan
        if id.isEmpty, let backup = args.value("--from") {
          plan = try manager.previewBackupRestore(root: path, backup: backup)
        } else {
          plan = try manager.previewRecovery(id, root: path, backup: args.value("--from"), adoptCopy: args.has("--adopt"))
        }
        if args.has("--apply") {
          guard args.value("--review-token") == plan.reviewToken else {
            throw MemoryAPIError("version_conflict", "Preview first, then apply with its --review-token")
          }
          result = try .value(manager.applyRecovery(plan))
        } else {
          result = .object(["preview": .string(plan.summary), "review_token": .string(plan.reviewToken), "backup": try .value(plan.info)])
        }
      default: throw MemoryAPIError("invalid_request", "Unknown project management operation")
      }
      try MemoryCommand.emit(MemoryResponse(ok: true, result: result))
    } catch {
      try MemoryCommand.emit(MemoryResponse(ok: false, error: .wrapping(error)))
      throw MemoryCommandExit(code: 1)
    }
  }
}
