import Darwin
import Foundation
import MemoPierWire

public struct IdentityResult: Codable, Sendable {
  public var workspace: String
  public var checkout: String
  public var path: String
  public var evidence: String
}
public struct IdentityLink: Codable {
  var id: String
  var before: [String: String]?
  var after: [String: String]
  var aliases: [String: String]
  var state: String
  var beforeBlocked: Bool?
}
public final class Identity {
  let store: Store
  public init(_ store: Store) { self.store = store }
  public func prepareLink(_ input: String, to workspace: String) throws -> IdentityLink {
    try ProjectManager(locations: store.locations).refuseLegacy(input)
    guard try !store.db.run("SELECT id FROM workspaces WHERE id=?", [workspace]).isEmpty else {
      throw MPError.refused("Unknown target workspace")
    }
    let root = Wire.canonical(Run.git(input, ["rev-parse", "--show-toplevel"]) ?? input)
    try validateRoot(root)
    guard FileManager.default.fileExists(atPath: root) else {
      throw MPError.refused("Link path unavailable")
    }
    let before = try store.db.run("SELECT * FROM checkouts WHERE path=?", [root]).first
    if let old = before?["workspace_id"], old != workspace {
      guard try store.records(workspace: old).isEmpty else {
        throw MPError.refused(
          "Path has records in another workspace; no implicit transfer is allowed")
      }
    }
    let common = Run.git(root, ["rev-parse", "--path-format=absolute", "--git-common-dir"]).map(
      Wire.canonical)
    let gitDir = Run.git(root, ["rev-parse", "--absolute-git-dir"]).map(Wire.canonical)
    var after = [
      "id": "co_" + IO.id(root), "workspace_id": workspace, "path": root,
      "is_worktree": common != gitDir ? "1" : "0",
    ]
    if let common { after["git_common_dir"] = common }
    var candidates = ["path": root, "path_identity": Self.pathIdentity(root)]
    if let directories = GitDirectories(path: root, directory: gitDir, common: common) {
      candidates["git_directories"] = String(decoding: try Wire.encode(directories), as: UTF8.self)
    }
    if let common, let identity = Wire.fileIdentity(common) {
      candidates["git_common_identity"] = identity
    }
    if let origin = Run.git(root, ["remote", "get-url", "origin"]) {
      candidates["origin"] = Self.origin(origin)
    }
    if let roots = Run.git(root, ["rev-list", "--max-parents=0", "HEAD"]), !roots.isEmpty {
      candidates["root_commit"] = roots.split(separator: "\n").sorted().joined(separator: ",")
    }
    var additions: [String: String] = [:]
    for (kind, value) in candidates where try !aliases(workspace, kind: kind).contains(value) {
      additions[kind] = value
    }
    return IdentityLink(
      id: UUID().uuidString, before: before, after: after, aliases: additions, state: "prepared",
      beforeBlocked: try !store.db.run(
        "SELECT 1 FROM aliases WHERE kind='blocked_path' AND value=?", [root]
      ).isEmpty)
  }
  public func applyLink(_ plan: IdentityLink) throws -> String {
    let file = store.locations.file("identity-decisions/\(plan.id).json")
    try IO.json(plan, to: file)
    var completed = plan
    try store.db.transaction {
      guard
        try store.db.run("SELECT * FROM checkouts WHERE path=?", [plan.after["path"]]).first
          == plan.before
      else { throw MPError.conflict("Checkout changed before linking") }
      try store.db.run("DELETE FROM checkouts WHERE path=?", [plan.after["path"]])
      try insertCheckout(plan.after)
      try store.db.run(
        "DELETE FROM aliases WHERE kind='blocked_path' AND value=?", [plan.after["path"]])
      for (kind, value) in plan.aliases {
        try alias(
          plan.after["workspace_id"]!, kind: kind, value: value,
          source: "human identity decision \(plan.id)")
      }
    }
    completed.state = "applied"
    try IO.json(completed, to: file)
    return plan.id
  }
  public func undoLink(_ id: String) throws {
    guard UUID(uuidString: id) != nil else { throw MPError.invalid("Invalid identity decision id") }
    let file = store.locations.file("identity-decisions/\(id).json")
    var plan = try IO.decode(IdentityLink.self, file)
    if plan.state == "undone" { return }
    try store.db.transaction {
      let current = try store.db.run("SELECT * FROM checkouts WHERE path=?", [plan.after["path"]])
        .first
      guard current == plan.after || current == plan.before else {
        throw MPError.conflict("Checkout changed after identity decision")
      }
      if current != plan.before {
        try store.db.run("DELETE FROM checkouts WHERE path=?", [plan.after["path"]])
        if let before = plan.before { try insertCheckout(before) }
      }
      if plan.beforeBlocked == true, let before = plan.before, let id = before["workspace_id"],
        let path = before["path"]
      {
        try alias(id, kind: "blocked_path", value: path, source: "undo identity decision")
      }
      for (kind, value) in plan.aliases {
        try store.db.run(
          "DELETE FROM aliases WHERE workspace_id=? AND kind=? AND value=?",
          [plan.after["workspace_id"], kind, value])
      }
    }
    try publishPathMap()
    plan.state = "undone"
    try IO.json(plan, to: file)
  }
  private func insertCheckout(_ row: [String: String]) throws {
    try store.db.run(
      "INSERT INTO checkouts VALUES(?,?,?,?,?)",
      [row["id"], row["workspace_id"], row["path"], row["git_common_dir"], row["is_worktree"]])
  }
  public func resolve(_ input: String, persistent: Bool = false) throws -> IdentityResult {
    try ProjectManager(locations: store.locations).refuseLegacy(input)
    let cwd = URL(fileURLWithPath: input).standardizedFileURL.resolvingSymlinksInPath().path
    guard FileManager.default.fileExists(atPath: cwd) else {
      throw MPError.refused("Workspace is unavailable: \(cwd)")
    }
    guard !Wire.under(store.locations.home.path, cwd),
      !["/Users", "/Volumes", "/Applications", "/Library", "/System"].contains(cwd)
    else {
      throw MPError.refused(
        "Choose a project directory instead of home or a shared filesystem root")
    }
    let root = Wire.canonical(Run.git(cwd, ["rev-parse", "--show-toplevel"]) ?? cwd)
    try validateRoot(root)
    let common = Run.git(root, ["rev-parse", "--path-format=absolute", "--git-common-dir"]).map(
      Wire.canonical)
    let gitDir = Run.git(root, ["rev-parse", "--absolute-git-dir"]).map(Wire.canonical)
    let origin = Run.git(root, ["remote", "get-url", "origin"]).map(Self.origin)
    let roots = (Run.git(root, ["rev-list", "--max-parents=0", "HEAD"]) ?? "").split(
      separator: "\n"
    ).map(String.init).sorted()
    let signature = roots.joined(separator: ",")
    let pathIdentity = Self.pathIdentity(root)
    let existing = try store.db.run("SELECT * FROM checkouts WHERE path=?", [root]).first
    var workspace: String?
    var evidence = common == nil ? "folder path" : "new git root"
    let binding = try persistent ? common.map(RepositoryBinding.loadOrCreate) : nil
    if let binding {
      let ids = Set(
        try store.db.run(
          "SELECT workspace_id FROM aliases WHERE kind='repository_binding' AND value=?",
          [binding.id]
        ).compactMap { $0["workspace_id"] })
      guard ids.count <= 1 else {
        throw MemoryAPIError(
          "identity_conflict", "Repository binding has ambiguous workspace ownership")
      }
      if let id = ids.first {
        let currentGit = GitDirectories(path: root, directory: gitDir, common: common)
        let prior = try store.db.run(
          "SELECT value FROM aliases WHERE workspace_id=? AND kind='git_directories'", [id]
        )
        .compactMap { row in
          row["value"].flatMap {
            try? JSONDecoder().decode(GitDirectories.self, from: Data($0.utf8))
          }
        }
        let samePhysicalRepository =
          currentGit.map { current in
            prior.contains {
              $0.commonIdentity == current.commonIdentity
                && $0.objectsIdentity == current.objectsIdentity
            }
          } ?? false
        let origins = try aliases(id, kind: "origin")
        let priorRoots = try aliases(id, kind: "root_commit")
        let sameHistory =
          !signature.isEmpty && priorRoots.contains(signature)
          && (origin == nil || origins.isEmpty || origins.contains(origin!))
        guard samePhysicalRepository || sameHistory,
          existing?["workspace_id"].map({ $0 == id }) ?? true
        else {
          throw MemoryAPIError(
            "identity_conflict",
            "Repository binding disagrees with filesystem/history evidence; no memories were exposed"
          )
        }
        workspace = id
        evidence = "persistent repository binding with verified filesystem/history evidence"
      }
    }
    if let existing, workspace == nil {
      let id = existing["workspace_id"]!
      let previousRoots = try aliases(id, kind: "root_commit")
      let sameDirectory = try aliases(id, kind: "path_identity").contains(pathIdentity)
      let currentGit = GitDirectories(path: root, directory: gitDir, common: common)
      let previousGit = try gitDirectories(id, path: root)
      // Old directory-based registrations already pin the actual .git inode.
      // A gitfile needs the explicit external-directory evidence and cannot migrate this way.
      let legacyDirectory = previousGit == nil && gitDir == common && gitDir == root + "/.git"
      let legacyObjects =
        previousGit != nil && previousGit?.objectsIdentity == nil
        && previousGit?.path == currentGit?.path
        && previousGit?.directory == currentGit?.directory
        && previousGit?.directoryIdentity == currentGit?.directoryIdentity
        && previousGit?.common == currentGit?.common
        && previousGit?.commonIdentity == currentGit?.commonIdentity
      let sameGit =
        currentGit != nil && (currentGit == previousGit || legacyDirectory || legacyObjects)
      // Reusing a path for an unrelated repository must not expose the old records.
      if (common == nil && previousRoots.isEmpty && sameDirectory)
        || (!signature.isEmpty && previousRoots.contains(signature))
        || (roots.isEmpty && previousRoots.isEmpty && common != nil
          && existing["git_common_dir"] == common
          && sameDirectory && sameGit)
        || (sameDirectory && sameGit && containsPriorRoots(previousRoots, at: root))
      {
        let origins = try aliases(id, kind: "origin")
        if origin == nil || origins.isEmpty || origins.contains(origin!) {
          workspace = id
          evidence = "known checkout; verified root commits"
        }
      }
      if workspace == nil {
        try question(root, text: "Path now identifies a different repository", candidates: [id])
        try alias(id, kind: "blocked_path", value: root, source: "identity mismatch")
        try publishPathMap()
        throw MPError.refused("Identity changed at \(root); queued for review")
      }
    }
    if workspace == nil, let common {
      let same = try store.db.run(
        "SELECT workspace_id FROM checkouts WHERE git_common_dir=?", [common])
      if Set(same.compactMap { $0["workspace_id"] }).count == 1,
        let id = same.first?["workspace_id"],
        try
          (roots.isEmpty
          ? aliases(id, kind: "git_common_identity").contains(Wire.fileIdentity(common) ?? "")
          : (aliases(id, kind: "root_commit").contains(signature)
            || (aliases(id, kind: "git_common_identity").contains(Wire.fileIdentity(common) ?? "")
              && containsPriorRoots(aliases(id, kind: "root_commit"), at: root))))
      {
        workspace = id
        evidence = "shared git common directory"
      }
    }
    if workspace == nil, !signature.isEmpty {
      let candidates = try store.db.run(
        "SELECT DISTINCT workspace_id FROM aliases WHERE kind='root_commit' AND value=?",
        [signature]
      ).compactMap { $0["workspace_id"] }
      let eligible = try candidates.filter { id in
        let origins = try aliases(id, kind: "origin")
        return origin == nil || origins.isEmpty || origins.contains(origin!)
      }
      if eligible.count == 1 {
        workspace = eligible[0]
        evidence = "same complete root-commit set and compatible origin"
      } else if !candidates.isEmpty {
        try question(
          root, text: "Root commits match, but origin differs or more than one identity matches",
          candidates: candidates)
        throw MPError.refused("Ambiguous identity at \(root); queued for review")
      }
    }
    if workspace == nil {
      workspace = "ws_" + UUID().uuidString
      try store.db.run(
        "INSERT INTO workspaces VALUES(?,?,?,?,?)",
        [
          workspace!, common == nil ? "folder" : "git",
          URL(fileURLWithPath: root).lastPathComponent, "1", String(Date().timeIntervalSince1970),
        ])
      if common == nil {
        let name = URL(fileURLWithPath: root).lastPathComponent
        let candidates = try store.db.run(
          "SELECT id FROM workspaces WHERE kind='folder' AND display_name=? AND id<>?",
          [name, workspace!]
        ).compactMap { $0["id"] }
        if !candidates.isEmpty {
          try question(
            root, text: "Possible non-git folder move; link requires review", candidates: candidates
          )
        }
      }
    }
    let id = workspace!
    if let binding {
      try alias(
        id, kind: "repository_binding", value: binding.id,
        source: "private Git common-directory binding")
    }
    try store.db.run("DELETE FROM aliases WHERE kind='blocked_path' AND value=?", [root])
    let checkout = "co_" + IO.id(root)
    try store.db.run(
      "INSERT INTO checkouts VALUES(?,?,?,?,?) ON CONFLICT(path) DO UPDATE SET git_common_dir=excluded.git_common_dir,is_worktree=excluded.is_worktree",
      [checkout, id, root, common, common != gitDir ? "1" : "0"])
    try alias(id, kind: "path", value: root, source: evidence)
    try alias(id, kind: "path_identity", value: pathIdentity, source: "filesystem identity")
    if let directories = GitDirectories(path: root, directory: gitDir, common: common) {
      try alias(
        id, kind: "git_directories",
        value: String(decoding: Wire.encode(directories), as: UTF8.self),
        source: "actual git and common directory identities")
    }
    if let common, let identity = Wire.fileIdentity(common) {
      try alias(
        id, kind: "git_common_identity", value: identity, source: "git common directory identity")
    }
    if let origin {
      try alias(id, kind: "origin", value: origin, source: "git remote get-url origin")
    }
    if !signature.isEmpty {
      try alias(
        id, kind: "root_commit", value: signature, source: "git rev-list --max-parents=0 HEAD")
    }
    return IdentityResult(workspace: id, checkout: checkout, path: root, evidence: evidence)
  }
  public func alias(_ id: String, kind: String, value: String, source: String) throws {
    let now = String(Date().timeIntervalSince1970)
    let value = kind == "origin" ? Self.origin(value) : value
    try store.db.run(
      "INSERT INTO aliases VALUES(?,?,?,?,?,?) ON CONFLICT(workspace_id,kind,value) DO UPDATE SET last_seen=excluded.last_seen",
      [id, kind, value, now, now, source])
  }
  public func aliases(_ id: String, kind: String) throws -> [String] {
    try store.db.run("SELECT value FROM aliases WHERE workspace_id=? AND kind=?", [id, kind])
      .compactMap { $0["value"] }.map { kind == "origin" ? Self.origin($0) : $0 }
  }
  public func pathMap() throws -> PathMap {
    PathMap(
      entries: try store.db.run(
        "SELECT c.* FROM checkouts c WHERE NOT EXISTS (SELECT 1 FROM aliases a WHERE a.kind='blocked_path' AND a.value=c.path)"
      ).compactMap { row in
        guard let path = row["path"], let workspace = row["workspace_id"], let checkout = row["id"]
        else { return nil }
        // Previously registered broad roots must not survive the new guard.
        guard !Wire.under(store.locations.home.path, path),
          !["/Users", "/Volumes", "/Applications", "/Library", "/System"].contains(path)
        else { return nil }
        let prefix = path + "|"
        let identity = try store.db.run(
          "SELECT value FROM aliases WHERE workspace_id=? AND kind='path_identity' ORDER BY last_seen DESC",
          [workspace]
        ).compactMap { $0["value"] }.first { $0.hasPrefix(prefix) }
        let parts =
          identity.map { String($0.dropFirst(prefix.count)).components(separatedBy: "|") } ?? []
        return PathEntry(
          path: path, workspace: workspace, checkout: checkout,
          directoryIdentity: parts.count == 2 && parts[0] != "absent" ? parts[0] : nil,
          repositoryIdentity: parts.count == 2 && parts[1] != "absent" ? parts[1] : nil,
          gitDirectories: try gitDirectories(workspace, path: path))
      })
  }
  public func seedHost() throws {
    if let r = try? Run.command("/usr/sbin/ioreg", ["-rd1", "-c", "IOPlatformExpertDevice"]),
      let regex = try? NSRegularExpression(pattern: #"\"IOPlatformUUID\"\s*=\s*\"([^\"]+)\""#),
      let m = regex.firstMatch(in: r.output, range: NSRange(r.output.startIndex..., in: r.output)),
      let range = Range(m.range(at: 1), in: r.output)
    {
      let uuid = String(r.output[range])
      try store.db.run(
        "INSERT OR IGNORE INTO hosts VALUES(?,?,?)", ["host_" + IO.id(uuid), "mac", uuid])
    }
  }
  private func publishPathMap() throws {
    let file = store.locations.file("payloads/paths.json")
    do { try IO.json(pathMap(), to: file) } catch {
      // Never retain delivery authorization after a revoked identity decision.
      try? FileManager.default.removeItem(at: file)
      throw error
    }
  }
  private func question(_ path: String, text: String, candidates: [String]) throws {
    try store.queue(
      ReviewItem(
        kind: "identity", text: text + ": " + path,
        evidence: ["path": path, "candidates": candidates.joined(separator: ",")], rank: 100))
  }
  static func origin(_ s: String) -> String {
    let raw = s.trimmingCharacters(in: .whitespacesAndNewlines)
    func trim(_ value: String) -> String {
      var value = value
      while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
      return value
    }
    func encodedPath(_ value: String) -> String {
      var components = URLComponents()
      components.path = value
      return components.percentEncodedPath
    }
    func networkPath(_ url: URLComponents, stripSuffix: Bool = false) -> String {
      var path = trim(url.percentEncodedPath)
      // Strip only a literal transport suffix, as earlier stored aliases did.
      // Decoding first would make an escaped suffix incompatible with them.
      if stripSuffix && path.hasSuffix(".git") { path.removeLast(4) }
      // Foundation's decoded path is empty for invalid UTF-8 percent escapes.
      // Preserve those bytes instead of collapsing distinct remote paths.
      return trim(path.removingPercentEncoding.map(encodedPath) ?? path)
    }
    // The scheme-relative form is our canonical network identity. Keeping an
    // encoded path and recognizing this form prevents decoding '#' into a
    // fragment, confusing IPv6 with SCP, or stripping '.git' a second time.
    if raw.hasPrefix("//"), let url = URLComponents(string: raw), let host = url.host {
      return trim(
        "//" + host.lowercased() + (url.port.map { ":\($0)" } ?? "")
          + networkPath(url))
    }
    // Strip credentials before URL parsing so malformed passwords (e.g. '#' or '@'
    // in userinfo) never cause URLComponents to fail and fall through to SCP parsing.
    func stripSchemeCredentials(_ value: String) -> String {
      guard let schemeEnd = value.range(of: "://") else { return value }
      let rest = value[schemeEnd.upperBound...]
      let authorityEnd = rest.firstIndex(of: "/") ?? rest.endIndex
      let authority = rest[..<authorityEnd]
      guard let at = authority.lastIndex(of: "@") else { return value }
      return String(value[..<schemeEnd.upperBound]) + String(rest[rest.index(after: at)...])
    }
    let candidate = raw.contains("://") ? stripSchemeCredentials(raw) : raw
    var result: String
    if let url = URLComponents(string: candidate), url.scheme == "file" {
      return trim(url.path)
    } else if let url = URLComponents(string: candidate), let host = url.host {
      let defaultPort = ["ssh": 22, "http": 80, "https": 443, "git": 9418][
        url.scheme?.lowercased() ?? ""]
      let port = url.port.map { $0 == defaultPort ? "" : ":\($0)" } ?? ""
      return trim("//" + host.lowercased() + port + networkPath(url, stripSuffix: true))
    } else if let schemeEnd = candidate.range(of: "://") {
      // Malformed scheme URL that still could not parse: never fall into SCP regex.
      let rest = candidate[schemeEnd.upperBound...]
      let authorityEnd = rest.firstIndex(of: "/") ?? rest.endIndex
      let host = rest[..<authorityEnd].lowercased()
      var path = String(rest[authorityEnd...])
      if path.hasSuffix(".git") { path.removeLast(4) }
      return trim("//" + host + encodedPath(path))
    } else if let regex = try? NSRegularExpression(
      pattern: #"^(?:[^/@]+@)?(\[[^\]]+\]|[^/:]+):(.+)$"#),
      let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
      let authority = Range(match.range(at: 1), in: raw),
      let path = Range(match.range(at: 2), in: raw)
    {
      var components = URLComponents()
      let rawPath = String(raw[path])
      components.path = rawPath.hasPrefix("/") ? rawPath : "/" + rawPath
      result = "//" + raw[authority].lowercased() + components.percentEncodedPath
    } else {
      // Older aliases used host/path without '//'. Local filesystem remotes
      // retain their actual directory names, including any '.git' suffix.
      if !raw.hasPrefix("/"), let slash = raw.firstIndex(of: "/") {
        var components = URLComponents()
        components.path = String(raw[slash...])
        return trim("//" + raw[..<slash].lowercased() + components.percentEncodedPath)
      }
      return trim(raw)
    }
    result = trim(result)
    if result.hasSuffix(".git") { result.removeLast(4) }
    return trim(result)
  }
  private func validateRoot(_ path: String) throws {
    guard !Wire.under(store.locations.home.path, path),
      !["/Users", "/Volumes", "/Applications", "/Library", "/System"].contains(path)
    else {
      throw MPError.refused(
        "Choose a project directory instead of home or a shared filesystem root")
    }
  }
  private func gitDirectories(_ workspace: String, path: String) throws -> GitDirectories? {
    try store.db.run(
      "SELECT value FROM aliases WHERE workspace_id=? AND kind='git_directories' ORDER BY last_seen DESC",
      [workspace]
    ).compactMap { row -> GitDirectories? in
      guard let value = row["value"] else { return nil }
      return try? JSONDecoder().decode(GitDirectories.self, from: Data(value.utf8))
    }.first { $0.path == path }
  }
  private func containsPriorRoots(_ signatures: [String], at path: String) -> Bool {
    let sets = signatures.map { Set($0.split(separator: ",").map(String.init)) }
    let commits = Array(Set(sets.flatMap { $0 })).sorted()
    guard !commits.isEmpty, commits.count <= 128,
      commits.allSatisfy({
        $0.range(
          of: #"^[0-9a-f]{40}(?:[0-9a-f]{24})?$"#,
          options: .regularExpression) != nil
      }),
      let output = Run.git(
        path, ["cat-file", "--batch-check=%(objecttype)"],
        input: Data((commits.joined(separator: "\n") + "\n").utf8))
    else { return false }
    let types = output.split(separator: "\n").map(String.init)
    guard types.count == commits.count else { return false }
    let present = Set(zip(commits, types).filter { $0.1 == "commit" }.map(\.0))
    return sets.contains { !$0.isEmpty && $0.isSubset(of: present) }
  }
  private static func pathIdentity(_ path: String) -> String {
    path + "|" + (Wire.fileIdentity(path) ?? "absent") + "|"
      + (Wire.fileIdentity(
        URL(fileURLWithPath: path).appendingPathComponent(".git").path,
        trackRegularFileChanges: true)
        ?? "absent")
  }
}

public struct MappingCandidate: Codable, Sendable {
  public var path: String
  public var score: Int
  public var evidence: [String]
  public var volumeUUID: String? = nil
}
public struct MemoryFolder: Codable, Sendable {
  public var folder: String
  public var oldPath: String?
  public var classification: String
  public var candidates: [MappingCandidate]
  public var entries: Int
  public var volumeUUID: String? = nil
}
public final class Discovery {
  let locations: Locations
  public init(_ locations: Locations) { self.locations = locations }
  public static func encoded(_ path: String) -> String {
    path.replacingOccurrences(of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
  }
  public func effectiveMemory(_ path: String) -> URL {
    let settings = URL(fileURLWithPath: path).appendingPathComponent(".claude/settings.local.json")
    if let data = try? IO.read(settings),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let pin = obj["autoMemoryDirectory"] as? String, pin.hasPrefix("/")
    {
      return URL(fileURLWithPath: pin).standardizedFileURL
    }
    return ClaudeMemory.projectsDirectory(locations).appendingPathComponent("\(Self.encoded(path))/memory")
  }
  public func threads() -> [[String: String]] {
    let source = locations.user(".codex/state_5.sqlite")
    guard let db = try? Database(source, readOnly: true, managementInspection: true),
      let rows = try? db.run("SELECT * FROM threads WHERE cwd IS NOT NULL")
    else { return [] }
    return rows
  }
  public func scan(extraPaths: [String] = [], remember: Bool = false) -> [MemoryFolder] {
    var cache =
      (try? IO.decode(DiscoveryCache.self, locations.file("discovery/candidates.json")))
      ?? DiscoveryCache()
    let threads = threads()
    var paths = Set(threads.compactMap { $0["cwd"] } + extraPaths)
    if let data = try? IO.read(locations.user(".claude.json")),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let projects = obj["projects"] as? [String: Any]
    {
      paths.formUnion(projects.keys)
    }
    let folders = IO.files(locations.user(".claude/projects")).filter {
      FileManager.default.fileExists(atPath: $0.appendingPathComponent("memory").path)
    }
    var recorded: [String: String] = [:]
    for folder in folders {
      let transcripts = IO.files(folder, suffix: ".jsonl").sorted {
        ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
          ?? .distantPast)
          > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? .distantPast)
      }
      for transcript in transcripts.prefix(20) {
        let fd = open(transcript.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { continue }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let head = (try? handle.read(upToCount: 64 << 10)) ?? Data()
        for line in head.split(separator: 10) {
          if let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
            let cwd = obj["cwd"] as? String, Self.encoded(cwd) == folder.lastPathComponent
          {
            paths.insert(cwd)
            recorded[folder.path] = cwd
            break
          }
        }
        if recorded[folder.path] != nil { break }
      }
    }
    let lookup = Dictionary(grouping: paths, by: Self.encoded)
    let missingNames = Set(
      folders.compactMap { folder -> String? in
        let old =
          recorded[folder.path]
          ?? lookup[folder.lastPathComponent].flatMap { $0.count == 1 ? $0.first : nil }
        guard let old, !Self.unmounted(old), !FileManager.default.fileExists(atPath: old) else {
          return nil
        }
        return URL(fileURLWithPath: old).lastPathComponent
      })
    paths.formUnion(
      ProjectDiscovery.candidates(
        names: missingNames, knownPaths: paths, deadline: Date().addingTimeInterval(3)))
    for candidate in cache.candidates.values.flatMap({ $0 }) {
      if candidate.volumeUUID == nil
        || candidate.volumeUUID == ProjectDiscovery.volumeID(candidate.path)
      {
        paths.insert(candidate.path)
      }
    }
    let liveRoots = Set(
      paths.filter { path in
        FileManager.default.fileExists(atPath: path)
          && ProjectDiscovery.sameVolume(path, remembered: cache.volumes)
      }.map { path in
        var dir = URL(fileURLWithPath: Wire.canonical(path))
        while dir.path != "/" {
          if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
            return dir.path
          }
          dir.deleteLastPathComponent()
        }
        return Wire.canonical(path)
      })
    let origins = Dictionary(
      uniqueKeysWithValues: liveRoots.map {
        ($0, Run.git($0, ["remote", "get-url", "origin"]).map(Identity.origin))
      })
    var folderCommits: [String: Set<String>] = [:]
    for folder in folders {
      let old =
        recorded[folder.path]
        ?? lookup[folder.lastPathComponent].flatMap { $0.count == 1 ? $0.first : nil }
      var commits = Set(
        threads.filter { $0["cwd"] == old }.compactMap { $0["git_sha"] }.filter {
          $0.range(of: "^[a-fA-F0-9]{7,40}$", options: .regularExpression) != nil
        })
      for file in IO.files(folder.appendingPathComponent("memory"), suffix: ".md") {
        if let text = try? IO.text(file),
          let regex = try? NSRegularExpression(pattern: "\\b[a-f0-9]{7,40}\\b")
        {
          for m in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let r = Range(m.range, in: text) { commits.insert(String(text[r])) }
          }
        }
      }
      folderCommits[folder.path] = Set(commits.sorted().prefix(12))
    }
    let allCommits = Set(folderCommits.values.flatMap { $0 }).sorted()
    var commitEvidence: [String: Set<String>] = [:]
    if !allCommits.isEmpty {
      let input = Data((allCommits.map { $0 + "^{commit}" }.joined(separator: "\n") + "\n").utf8)
      for path in liveRoots {
        if let output = Run.git(path, ["cat-file", "--batch-check"], input: input) {
          let lines = output.components(separatedBy: "\n")
          for (commit, line) in zip(allCommits, lines) where line.contains(" commit ") {
            commitEvidence[path, default: []].insert(commit)
          }
        }
      }
    }
    let result = folders.map { folder in
      let old =
        recorded[folder.path]
        ?? lookup[folder.lastPathComponent].flatMap { $0.count == 1 ? $0.first : nil }
      let memory = folder.appendingPathComponent("memory")
      let files = IO.files(memory, suffix: ".md").filter { $0.lastPathComponent.lowercased() != "memory.md" }
      if let old,
        Self.unmounted(old) || !ProjectDiscovery.sameVolume(old, remembered: cache.volumes)
      {
        return MemoryFolder(
          folder: memory.path, oldPath: old, classification: "unknown", candidates: [],
          entries: files.count,
          volumeUUID: ProjectDiscovery.volume(old).flatMap { cache.volumes[$0] })
      }
      if let old, FileManager.default.fileExists(atPath: old) {
        return MemoryFolder(
          folder: memory.path, oldPath: old, classification: "live",
          candidates: [
            MappingCandidate(
              path: Wire.canonical(Run.git(old, ["rev-parse", "--show-toplevel"]) ?? old),
              score: 1000, evidence: ["original path exists"],
              volumeUUID: ProjectDiscovery.volumeID(old))
          ], entries: files.count, volumeUUID: ProjectDiscovery.volumeID(old))
      }
      let history = threads.filter { $0["cwd"] == old }
      let commits = folderCommits[folder.path] ?? []
      let previousOrigins = Set(history.compactMap { $0["git_origin_url"] }.map(Identity.origin))
      let cited = Set(files.flatMap { ProjectDiscovery.relativePaths((try? IO.text($0)) ?? "") })
      var candidates: [MappingCandidate] = []
      for path in liveRoots.sorted() {
        var score = 0
        var evidence: [String] = []
        if let old,
          URL(fileURLWithPath: path).lastPathComponent
            == URL(fileURLWithPath: old).lastPathComponent
        {
          score += 10
          evidence.append("same folder name")
        }
        if let origin = origins[path] ?? nil, previousOrigins.contains(origin) {
          score += 50
          evidence.append("same recorded origin: " + origin)
        }
        // Probe commits only on name/origin matches, or when commits are the
        // sole evidence (a rename). Each candidate gets explicit evidence.
        for commit in commits.sorted().prefix(12) {
          if commitEvidence[path, default: []].contains(commit) {
            score += 100
            evidence.append("history contains recorded commit " + commit)
            break
          }
        }
        let present = cited.filter {
          FileManager.default.fileExists(
            atPath: URL(fileURLWithPath: path).appendingPathComponent($0).path)
        }.count
        if !cited.isEmpty && present > 0 {
          evidence.append("contains \(present) of \(cited.count) cited relative paths")
        }
        if !extraPaths.contains(path),
          ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"].contains(where: path.hasPrefix)
        {
          score -= 50
          evidence.append("temporary directory penalty")
        }
        if score > 0 {
          candidates.append(
            MappingCandidate(
              path: path, score: score, evidence: evidence,
              volumeUUID: ProjectDiscovery.volumeID(path)))
        }
      }
      return MemoryFolder(
        folder: memory.path, oldPath: old, classification: candidates.isEmpty ? "gone" : "moved",
        candidates: candidates.sorted {
          $0.score == $1.score ? $0.path < $1.path : $0.score > $1.score
        }, entries: files.count)
    }
    if remember {
      for folder in result {
        if !folder.candidates.isEmpty { cache.candidates[folder.folder] = folder.candidates }
        for path in [folder.oldPath].compactMap({ $0 }) + folder.candidates.map(\.path) {
          if ProjectDiscovery.sameVolume(path, remembered: cache.volumes),
            let volume = ProjectDiscovery.volume(path), let uuid = ProjectDiscovery.volumeID(path)
          {
            cache.volumes[volume] = uuid
          }
        }
      }
      try? IO.json(cache, to: locations.file("discovery/candidates.json"))
    }
    return result
  }
  public static func unmounted(_ path: String) -> Bool {
    let parts = path.split(separator: "/")
    guard parts.first == "Volumes", parts.count > 1 else { return false }
    return !FileManager.default.fileExists(atPath: "/Volumes/" + parts[1])
  }
}
