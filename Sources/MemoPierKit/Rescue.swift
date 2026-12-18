import Darwin
import Foundation
import MemoPierWire

public struct RescuePlan {
  public var workspace: String
  public var memory: String
  public var sources: [String]
  public var beforeCount: Int
  public var afterCount: Int
  public var changes: [FileChange]
  public var notices: [String]
  public var duplicatePairs: [RescueDuplicate] = []
}
public struct RescueDuplicate {
  public var left: String
  public var right: String
  public var score: Double
}
public final class Rescue {
  let locations: Locations
  let discovery: Discovery
  private let processDirectories: (() throws -> [String])?
  public init(_ locations: Locations) {
    self.locations = locations
    discovery = Discovery(locations)
    processDirectories = nil
  }
  init(_ locations: Locations, processDirectories: @escaping () throws -> [String]) {
    self.locations = locations
    discovery = Discovery(locations)
    self.processDirectories = processDirectories
  }
  private func validateMemoryFolder(_ folder: URL) throws {
    let root = Wire.canonical(ClaudeMemory.projectsDirectory(locations).path)
    let canonical = Wire.canonical(folder.path)
    guard folder.lastPathComponent == "memory", Wire.under(canonical, root), canonical != root,
      (try? FileManager.default.destinationOfSymbolicLink(
        atPath: folder.appendingPathComponent("MEMORY.md").path)) == nil
    else {
      throw MPError.refused(
        "Memory folder or index redirects outside Claude memory; inspect its path")
    }
  }
  public func requireIdle(_ input: String, memory: URL? = nil) throws {
    let workspace = Wire.canonical(input)
    let target = Wire.canonical((memory ?? discovery.effectiveMemory(workspace)).path)
    var paths: Set<String> = [Wire.canonical(workspace)]
    if let worktrees = Run.git(workspace, ["worktree", "list", "--porcelain"]) {
      for line in worktrees.split(separator: "\n") where line.hasPrefix("worktree ") {
        let path = String(line.dropFirst(9))
        if Wire.canonical(discovery.effectiveMemory(path).path) == target {
          paths.insert(Wire.canonical(path))
        }
      }
    }
    // A live Claude process can wait at its prompt for hours without touching
    // its transcript. Modification time alone cannot establish that it stopped.
    for cwd in try (processDirectories?() ?? possibleClaudeDirectories()) {
      let root = Run.git(cwd, ["rev-parse", "--show-toplevel"]) ?? cwd
      if paths.contains(Wire.canonical(root)) || Wire.under(cwd, workspace)
        || Wire.canonical(discovery.effectiveMemory(root).path) == target
      {
        throw MPError.refused("A live Claude process uses this workspace or its shared memory")
      }
    }
    for path in paths {
      let root = ClaudeMemory.projectsDirectory(locations).appendingPathComponent(
        Discovery.encoded(path))
      for file in IO.files(root, suffix: ".jsonl") {
        if let modified = try file.resourceValues(forKeys: [.contentModificationDateKey])
          .contentModificationDate,
          Date().timeIntervalSince(modified) < 120
        {
          throw MPError.refused("Claude transcript active within two minutes: \(workspace)")
        }
      }
    }
  }
  /// An unreadable executable belonging to a live user process could be Claude.
  /// Check its working directory too; do not block unrelated workspaces outright.
  static func possibleClaudeDirectory(
    executable: String?, liveUserIfUnreadable: Bool, cwd: () throws -> String?
  ) throws -> String? {
    if let executable {
      guard executable.hasSuffix("/claude") || executable.contains("/claude/versions/") else {
        return nil
      }
    } else if !liveUserIfUnreadable {
      return nil
    }
    return try cwd()
  }

  private func possibleClaudeDirectories() throws -> [String] {
    let capacity = Int(proc_listallpids(nil, 0)) + 256
    guard capacity > 256, capacity <= 100_000 else {
      throw MPError.refused("Cannot enumerate processes to verify whether Claude is active")
    }
    var pids = [pid_t](repeating: 0, count: capacity)
    let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
    guard count > 0, count < capacity else {
      throw MPError.refused("Process list changed while checking Claude; retry")
    }
    var paths: [String] = []
    for pid in pids.prefix(Int(count)) where pid > 0 {
      var executable = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
      let length = executable.withUnsafeMutableBytes {
        proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
      }
      let name: String?
      let liveUser: Bool
      if length <= 0 {
        var status = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        liveUser =
          proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &status, size) == size
          && status.pbi_uid == getuid() && status.pbi_status != SZOMB && kill(pid, 0) == 0
        name = nil
      } else {
        liveUser = false
        name = String(decoding: executable.prefix { $0 != 0 }, as: UTF8.self)
      }
      let cwd = try Self.possibleClaudeDirectory(executable: name, liveUserIfUnreadable: liveUser) {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) != size {
          if kill(pid, 0) < 0 && errno == ESRCH { return nil }
          throw MPError.refused(
            "A possible Claude process has an unreadable working directory; retry after it exits")
        }
        let cwd = withUnsafeBytes(of: &info.pvi_cdir.vip_path) {
          String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard cwd.hasPrefix("/") else {
          throw MPError.refused("Cannot inspect possible Claude working directories")
        }
        return Wire.canonical(cwd)
      }
      if let cwd {
        guard paths.count < 100 else {
          throw MPError.refused("Too many possible Claude processes to verify safely")
        }
        paths.append(cwd)
      }
    }
    return paths
  }
  public func pinPlan(_ workspace: String, memory: URL) throws -> [FileChange] {
    guard
      Run.git(workspace, ["rev-parse", "--show-toplevel"]).map(Wire.canonical)
        == Wire.canonical(workspace)
    else { throw MPError.refused("Pin the repository root, not a subdirectory") }
    let file = URL(fileURLWithPath: workspace).appendingPathComponent(".claude/settings.local.json")
    guard
      let common = Run.git(workspace, ["rev-parse", "--path-format=absolute", "--git-common-dir"])
    else {
      throw MPError.refused("Pinning needs a git checkout; non-git mapping is a review proposal")
    }
    if Run.git(workspace, ["ls-files", "--error-unmatch", "--", ".claude/settings.local.json"])
      != nil
    {
      throw MPError.refused("Refusing to pin tracked .claude/settings.local.json")
    }
    var changes: [FileChange] = []
    if Run.git(workspace, ["check-ignore", "--no-index", "--", ".claude/settings.local.json"])
      == nil
    {
      let exclude = URL(fileURLWithPath: common).appendingPathComponent("info/exclude")
      let excludeBefore = try IO.existing(exclude)
      let old = String(decoding: excludeBefore ?? Data(), as: UTF8.self)
      let new =
        old + (old.isEmpty || old.hasSuffix("\n") ? "" : "\n")
        + "# MemoPier: local Claude memory pin\n/.claude/settings.local.json\n"
      changes.append(
        try FileChange(exclude, after: Data(new.utf8), expectedBefore: .some(excludeBefore)))
    }
    let old = try IO.existing(file)
    let changed = try JSONEdit.change(
      old, [.set(path: ["autoMemoryDirectory"], value: memory.path)])
    changes.append(try FileChange(file, after: changed, expectedBefore: .some(old)))
    return changes
  }
  public func plan(
    workspace input: String, sources: [String], pin: Bool = true, pinTo: String? = nil,
    dropping: Set<String> = []
  ) throws -> RescuePlan {
    let workspace = Wire.canonical(input)
    let target = URL(
      fileURLWithPath: Wire.canonical(pinTo ?? discovery.effectiveMemory(workspace).path))
    try validateMemoryFolder(target)
    try requireIdle(workspace, memory: target)
    let current = IO.files(target, suffix: ".md").filter { $0.lastPathComponent.lowercased() != "memory.md" }
    var hashes = Set(try current.map { try IO.hash(IO.read($0)) })
    var descriptions = current.compactMap { file -> (String, String)? in
      guard let text = try? IO.text(file) else { return nil }
      let fm = FrontMatter.parse(text)
      return (file.path, fm.string("description") ?? String(fm.body.prefix(300)))
    }
    var occupied = Set(
      ((try? FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil))
        ?? []).map { $0.lastPathComponent.lowercased() })
    var changes: [FileChange] = []
    var notes: [String] = []
    var added: [String] = []
    var restoredCount = 0
    let stamp = String(ISO8601DateFormatter().string(from: Date()).prefix(10)).replacingOccurrences(
      of: "-", with: "")
    for sourcePath in sources.sorted() {
      let folder = URL(fileURLWithPath: Wire.canonical(sourcePath))
      try validateMemoryFolder(folder)
      guard folder != target else {
        throw MPError.refused("Rescue source must be a different Claude memory folder")
      }
      let index = (try? IO.text(folder.appendingPathComponent("MEMORY.md"))) ?? ""
      let sourceLines = index.components(separatedBy: .newlines)
      var group: [String] = []
      for file in IO.files(folder, suffix: ".md") where file.lastPathComponent.lowercased() != "memory.md" {
        if dropping.contains(file.path) {
          notes.append("Dropped from this restoration: \(file.path)")
          continue
        }
        let data = try IO.read(file)
        let sha = IO.hash(data)
        if hashes.contains(sha) { continue }
        var name = file.lastPathComponent
        if occupied.contains(name.lowercased()) {
          let stem = file.deletingPathExtension().lastPathComponent
          name = stem + ".restored-\(stamp).md"
          var n = 2
          while occupied.contains(name.lowercased()) {
            name = stem + ".restored-\(stamp)-\(n).md"
            n += 1
          }
          notes.append("Filename collision; keep both: \(file.lastPathComponent) → \(name)")
        }
        let text = String(decoding: data, as: UTF8.self)
        let fm = FrontMatter.parse(text)
        descriptions.append((file.path, fm.string("description") ?? String(fm.body.prefix(300))))
        if TextSafety.secret(text) {
          notes.append(
            "Possible secret in existing Claude note: \(file.lastPathComponent); source contents preserved"
          )
        }
        let missing = Validity.paths(text, home: locations.home.path).filter {
          !Discovery.unmounted($0) && !FileManager.default.fileExists(atPath: $0)
        }
        if !missing.isEmpty {
          notes.append(
            "Missing local paths in \(file.lastPathComponent): " + missing.joined(separator: ", "))
        }
        let original = sourceLines.first { $0.contains("](\(file.lastPathComponent))") }
        let line =
          original?.replacingOccurrences(of: "](\(file.lastPathComponent))", with: "](\(name))")
          ?? "- [\(name)](\(name)) — "
          + (fm.string("description") ?? String(fm.body.prefix(100))).replacingOccurrences(
            of: "\n", with: " ")
        group.append(line)
        hashes.insert(sha)
        occupied.insert(name.lowercased())
        restoredCount += 1
        changes.append(
          try FileChange(
            target.appendingPathComponent(name), after: data, expectedBefore: .some(nil)))
      }
      if !group.isEmpty {
        added +=
          [
            "",
            "## Restored from \(folder.deletingLastPathComponent().lastPathComponent) on \(stamp)",
          ] + group
      }
    }
    let indexFile = target.appendingPathComponent("MEMORY.md")
    let indexBefore = try IO.existing(indexFile)
    let oldIndex = String(decoding: indexBefore ?? Data(), as: UTF8.self)
    if !added.isEmpty {
      let tail = added.joined(separator: "\n") + "\n"
      var newIndex = oldIndex + (oldIndex.isEmpty || oldIndex.hasSuffix("\n") ? "" : "\n") + tail
      if newIndex.components(separatedBy: "\n").count > 200 || newIndex.utf8.count > 25_000 {
        var name = "restored-\(stamp).md"
        var n = 2
        while occupied.contains(name.lowercased()) {
          name = "restored-\(stamp)-\(n).md"
          n += 1
        }
        occupied.insert(name.lowercased())
        changes.append(
          try FileChange(
            target.appendingPathComponent(name), after: Data(tail.utf8), expectedBefore: .some(nil))
        )
        newIndex =
          oldIndex + (oldIndex.isEmpty || oldIndex.hasSuffix("\n") ? "" : "\n")
          + "- [Restored notes](\(name))\n"
        guard newIndex.components(separatedBy: "\n").count <= 200, newIndex.utf8.count <= 25_000
        else {
          throw MPError.refused(
            "Existing index has no room for a restored-topic link; prune it first")
        }
        notes.append("Restored entries grouped in \(name) to keep the native index bounded")
      }
      changes.append(
        try FileChange(indexFile, after: Data(newIndex.utf8), expectedBefore: .some(indexBefore)))
    }
    let duplicates = Similarity.probable(descriptions)
    for (left, right, score) in duplicates {
      let a = descriptions.first { $0.0 == left }!.1
      let b = descriptions.first { $0.0 == right }!.1
      notes.append(
        "Possible duplicate (cosine \(String(format: "%.2f",score))); keeping both.\n  \(left): \(TextSafety.redact(String(a.prefix(300))))\n  \(right): \(TextSafety.redact(String(b.prefix(300))))\n  To omit a restored source: --drop <full source path>"
      )
    }
    if pin { changes += try pinPlan(workspace, memory: target) }
    if let list = Run.git(workspace, ["worktree", "list", "--porcelain"]) {
      for line in list.split(separator: "\n") where line.hasPrefix("worktree ") {
        let path = Wire.canonical(String(line.dropFirst(9)))
        if path != workspace && Wire.canonical(discovery.effectiveMemory(path).path) != target.path {
          notes.append(
            "Worktree needs its own pin: \(path); run rescue --workspace <path> --pin-only --pin-to \(target.path)"
          )
        }
      }
    }
    return RescuePlan(
      workspace: workspace, memory: target.path, sources: sources, beforeCount: current.count,
      afterCount: current.count + restoredCount, changes: changes, notices: notes,
      duplicatePairs: duplicates.map { RescueDuplicate(left: $0.0, right: $0.1, score: $0.2) })
  }
  public func apply(_ plan: RescuePlan) throws -> String? {
    try requireIdle(plan.workspace, memory: URL(fileURLWithPath: plan.memory))
    return try Journal(locations).apply(plan.changes, reason: "Restore and pin \(plan.workspace)")
  }
  public func prune(_ input: String) throws -> [FileChange] {
    let workspace = Wire.canonical(input)
    try requireIdle(workspace)
    let memory = discovery.effectiveMemory(workspace)
    try validateMemoryFolder(memory)
    let file = memory.appendingPathComponent("MEMORY.md")
    let indexBefore = try IO.read(file)
    let old = String(decoding: indexBefore, as: UTF8.self)
    let lines = old.components(separatedBy: "\n")
    var groups: [String: [(Int, String)]] = [:]
    for (i, line) in lines.enumerated() {
      if let r = line.range(of: #"(?<=\()[^()]+\.md(?=\))"#, options: .regularExpression),
        let series = Snapshot.series(String(line[r]))
      {
        groups[series.stem, default: []].append((i, series.order))
      }
    }
    var removed = Set<Int>()
    for rows in groups.values where rows.count > 1 {
      for row in rows.sorted(by: { $0.1 < $1.1 }).dropLast() { removed.insert(row.0) }
    }
    guard !removed.isEmpty else { return [] }
    let archive = memory.appendingPathComponent("snapshots-index.md")
    guard (try? FileManager.default.destinationOfSymbolicLink(atPath: archive.path)) == nil else {
      throw MPError.refused("Snapshot index is a symlink; no writes made")
    }
    let archiveBefore = try IO.existing(archive)
    let beforeArchive = String(decoding: archiveBefore ?? Data(), as: UTF8.self)
    let archived =
      beforeArchive + (beforeArchive.isEmpty || beforeArchive.hasSuffix("\n") ? "" : "\n")
      + removed.sorted().map { lines[$0] }.joined(separator: "\n") + "\n"
    var kept = lines.enumerated().filter { !removed.contains($0.offset) }.map(\.element).joined(
      separator: "\n")
    if !kept.contains("](snapshots-index.md)") {
      kept +=
        (kept.hasSuffix("\n") ? "" : "\n") + "- [Earlier revision snapshots](snapshots-index.md)\n"
    }
    return try [
      FileChange(archive, after: Data(archived.utf8), expectedBefore: .some(archiveBefore)),
      FileChange(file, after: Data(kept.utf8), expectedBefore: .some(indexBefore)),
    ]
  }
}
public enum Snapshot {
  public static func series(_ filename: String) -> (stem: String, order: String)? {
    guard
      let regex = try? NSRegularExpression(
        pattern:
          #"(?i)^(.+?)[-_.]((?:rev(?:ision)?|round|r|v|state)[-_.]?)?(\d{4}[-_.]?\d{2}[-_.]?\d{2}|\d{1,3})\.md$"#
      ),
      let m = regex.firstMatch(in: filename, range: NSRange(filename.startIndex..., in: filename)),
      let a = Range(m.range(at: 1), in: filename), let b = Range(m.range(at: 3), in: filename)
    else { return nil }
    let order = filename[b].filter(\.isNumber)
    let stem = String(filename[a])
    guard m.range(at: 2).location != NSNotFound || order.count == 8,
      stem.lowercased() != "restored", !stem.lowercased().hasSuffix(".restored")
    else { return nil }
    return (stem, String(repeating: "0", count: max(0, 10 - order.count)) + order)
  }
}
public enum Validity {
  public static func paths(_ text: String, home: String) -> [String] {
    let pattern =
      #"(?:[A-Za-z0-9_.-]+@)?[A-Za-z0-9_.-]+:/[^\s`\"'<>\]\)]+|(?:~/|/(?:Users|Volumes|Applications|opt|usr|private|tmp|var)/)[^\s`\"'<>\]\),;]+"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    return Array(
      Set(
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
          guard let r = Range(m.range, in: text) else { return nil }
          var value = String(text[r])
          // Remote host paths are unknown.
          if !value.hasPrefix("/") && !value.hasPrefix("~/") { return nil }
          while value.hasSuffix(".") { value.removeLast() }
          if value.contains("*") || value.contains("$") || value.contains("…") { return nil }
          if value.hasPrefix("~/") { value = home + value.dropFirst() }
          return value
        })
    ).sorted()
  }
}

/// Deterministic description comparison, matching the baseline's TF-IDF family.
/// A similarity is evidence for review, never authority to delete a note.
public enum Similarity {
  // MP-33: 41 privately labelled pairs were related topics or different dated
  // snapshots, not interchangeable notes. Keep all weak evidence in details.
  public static let displayThreshold = 0.40
  static let stop = Set(
    "the and for with that this from are was not but you its into when then than have has had one two can only each any all how why what where which who use used uses run runs see also does done more most other their there they them these those after before because about over under while still just like such same very will would should must never always apply"
      .split(separator: " ").map(String.init))
  public static func probable(_ descriptions: [(String, String)], threshold: Double = 0.15) -> [(
    String, String, Double
  )] {
    let regex = try! NSRegularExpression(pattern: "[a-z][a-z0-9_+.-]{2,}|[一-鿿]{2,}")
    let words = descriptions.map { item -> [String: Int] in
      let text = item.1.lowercased()
      var terms: [String: Int] = [:]
      for m in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        if let r = Range(m.range, in: text) {
          let word = String(text[r])
          if !stop.contains(word) { terms[word, default: 0] += 1 }
        }
      }
      return terms
    }
    var frequency: [String: Int] = [:]
    for row in words { for term in row.keys { frequency[term, default: 0] += 1 } }
    let vectors = words.map { row in
      row.mapValues { Double($0) }.map { term, count in
        (term, count * (log(Double(words.count + 1) / Double(frequency[term, default: 0] + 1)) + 1))
      }
    }
    let norms = vectors.map { sqrt($0.reduce(0) { $0 + $1.1 * $1.1 }) }
    var pairs: [(String, String, Double)] = []
    for i in descriptions.indices where norms[i] > 0 {
      for j in descriptions.indices where j > i && norms[j] > 0 {
        let other = Dictionary(uniqueKeysWithValues: vectors[j])
        let cosine =
          vectors[i].reduce(0) { $0 + $1.1 * other[$1.0, default: 0] } / (norms[i] * norms[j])
        if cosine >= threshold { pairs.append((descriptions[i].0, descriptions[j].0, cosine)) }
      }
    }
    return pairs
  }
}
