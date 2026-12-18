import Foundation
import MemoPierWire

/// A read-only classification of a recorded launch folder. Project organization in a
/// host UI is not authorization and must never substitute for this cwd binding.
public struct SessionMemoryScope: Codable, Hashable, Sendable {
  /// Actual resolved launch boundary, retaining the linked worktree's branch.
  public var path: String
  /// Canonical registry root for aggregating sessions sharing one memory store.
  public var projectRoot: String?
  public var groupPath: String { projectRoot ?? path }
  public var groupIdentity: String? = nil
  public var groupKey: String { groupIdentity ?? groupPath }
  public var projectID: String?
  public var enabled: Bool
  public var readable: Bool
  public init(path: String, projectRoot: String? = nil, groupIdentity: String? = nil,
              projectID: String? = nil, enabled: Bool, readable: Bool) {
    self.path = path; self.projectRoot = projectRoot; self.groupIdentity = groupIdentity
    self.projectID = projectID; self.enabled = enabled; self.readable = readable
  }
}
extension ProjectManager {
  public func sessionScopes(paths: [String], canRead: (String) -> Bool = { _ in true }) throws -> [String: SessionMemoryScope] {
    let projects = FileManager.default.fileExists(atPath: directory.appendingPathComponent("projects.json").path)
      ? try locked { try load().projects } : []
    var walk = RepositoryWalk()
    var scopes: [String: SessionMemoryScope] = [:]
    var validated: [String: SessionMemoryScope] = [:]
    var trackedByTop: [String: Set<String>] = [:]
    func current(_ path: String, _ repo: RepositoryWalk.Repository?) -> ProjectBinding? {
      guard canRead(path), let id = Wire.persistentIdentity(path) else { return nil }
      return ProjectBinding(path: path, identity: id, gitIdentity: repo?.identity)
    }
    func clearOfTrackedArtifacts(_ path: String, _ repo: RepositoryWalk.Repository?) -> Bool {
      guard let repo else { return true }
      if trackedByTop[repo.top] == nil {
        // Check all registered subprojects of this checkout with one index read.
        // A linked worktree maps the canonical subproject's relative path to its own top.
        var boundaries = Set(projects.flatMap(\.bindings).map(\.path).filter { Wire.under($0, repo.top) })
        for project in projects {
          if let root = project.bindings.first(where: { $0.path == project.root }),
             root.gitIdentity == repo.identity, let relative = root.gitRelativePath {
            boundaries.insert(repo.top + relative)
          }
        }
        let prefixLength = repo.top == "/" ? 1 : repo.top.count + 1
        let artifacts = boundaries.flatMap { boundary in
          let base = boundary == "/" ? "" : boundary
          return Self.trackedArtifactPaths.map { (boundary, String((base + "/" + $0).dropFirst(prefixLength))) }
        }
        guard let output = Run.git(repo.top, ["--literal-pathspecs", "ls-files", "-z", "--"] + artifacts.map(\.1)) else {
          trackedByTop[repo.top] = boundaries
          return false
        }
        let files = output.split(separator: "\0").map(String.init)
        trackedByTop[repo.top] = Set(artifacts.compactMap { boundary, artifact in
          files.contains(where: { Wire.under($0, artifact) }) ? boundary : nil
        })
      }
      return trackedByTop[repo.top]?.contains(path) == false
    }
    for raw in Set(paths) {
      guard raw.hasPrefix("/") else { scopes[raw] = .init(path: raw, enabled: false, readable: false); continue }
      guard canRead(raw) else { scopes[raw] = .init(path: raw, enabled: false, readable: false); continue }
      let path = Wire.canonical(raw)
      guard canRead(path) else { scopes[raw] = .init(path: path, enabled: false, readable: false); continue }
      var blocked = false
      let repo = walk.repository(path) { candidate in
        let allowed = canRead(candidate)
        if !allowed { blocked = true }
        return allowed
      }
      guard !blocked else { scopes[raw] = .init(path: path, enabled: false, readable: false); continue }
      var match: (ManagedProject, String)?
      for project in projects {
        var boundaries = project.bindings.compactMap { binding -> String? in
          guard canRead(binding.path), Wire.under(path, binding.path), walk.repository(binding.path, canRead: canRead)?.top == repo?.top else { return nil }
          return binding.path
        }
        if boundaries.isEmpty, let repo, let root = project.bindings.first(where: { $0.path == project.root }),
           root.gitIdentity == repo.identity, let relative = root.gitRelativePath, Wire.under(path, repo.top + relative) {
          boundaries.append(repo.top + relative)
        }
        for boundary in boundaries where boundary.count > (match?.1.count ?? 0) { match = (project, boundary) }
      }
      guard let (project, boundary) = match else {
        scopes[raw] = .init(path: repo?.top ?? path, groupIdentity: repo?.identity, enabled: false, readable: false)
        continue
      }
      if let scope = validated[boundary] { scopes[raw] = scope; continue }
      // Registry metadata is safe to consult before touching its canonical store.
      // A linked worktree may be readable while that store's folder is still pending.
      guard canRead(project.root), project.storagePath.map(canRead) != false else {
        let scope = SessionMemoryScope(path: boundary, projectRoot: project.root, projectID: project.id,
                                       enabled: project.enabled, readable: false)
        validated[boundary] = scope; scopes[raw] = scope; continue
      }
      let rootRepo = walk.repository(project.root, canRead: canRead)
      let store = rootRepo.map { Self.storage(project.root, top: $0.top, common: $0.common.path) }
        ?? URL(fileURLWithPath: project.root).appendingPathComponent(".memopier")
      let checkedStore = Self.registeredInFolder(project) ? URL(fileURLWithPath: Self.inFolderStore(project.root)) : store
      var readable = false
      if project.enabled, canRead(checkedStore.path), canRead(checkedStore.appendingPathComponent("project.json").path),
         let root = current(project.root, rootRepo), let here = current(boundary, repo) {
        // Linked worktrees derive an ephemeral binding from the common directory.
        // Classification is advisory. A memory request still validates its own binding.
        let binding = project.bindings.first { $0.path == boundary } ?? here
        readable = (try? Self.validateStore(project, binding: binding, current: here, root: root, store: store.path)) != nil
          && clearOfTrackedArtifacts(project.root, rootRepo) && clearOfTrackedArtifacts(boundary, repo)
      }
      let scope = SessionMemoryScope(path: boundary, projectRoot: project.root, projectID: project.id,
                                     enabled: project.enabled, readable: readable)
      validated[boundary] = scope
      scopes[raw] = scope
    }
    return scopes
  }
}
