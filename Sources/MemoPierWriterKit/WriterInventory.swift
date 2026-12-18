import Darwin
import Foundation
import MemoPierKit
import MemoPierWire

struct TranscriptCandidate: Equatable {
  let host: AgentHost
  let path: String
  let modified: Double
  let size: Int64
  let inode: UInt64
  var url: URL { URL(fileURLWithPath: path) }

  init?(_ host: AgentHost, _ path: String, missingAt: Double? = nil) {
    self.host = host
    self.path = path
    var info = stat()
    if lstat(path, &info) != 0 {
      guard errno == ENOENT, let missingAt else { return nil }
      modified = missingAt
      size = 0
      inode = 0
      return
    }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else { return nil }
    modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
    size = info.st_size
    inode = info.st_ino
  }
}

/// Visit just the vendor session layouts. Never recursively search a home,
/// follow a symlink or open an arbitrary path supplied by a hook.
final class WriterInventory {
  private let claudeRoot: String
  private let codexRoot: String
  private let gravityRoots: [String]
  private let configDirectories: Set<String>
  private struct Listing {
    let inode: UInt64
    let modified: timespec
    let names: [String]
  }
  private var directories: [String: Listing] = [:]

  init(manager: ProjectManager) {
    let homes = manager.writerSessionHomes
    claudeRoot = Wire.canonical(homes.claudeProjects.path)
    codexRoot = Wire.canonical(homes.codexHome.appendingPathComponent("sessions").path)
    gravityRoots = ["antigravity", "antigravity-cli", "antigravity-ide"].map {
      Wire.canonical(manager.locations.user(".gemini/" + $0).path)
    }
    let configured = [
      homes.claudeProjects.deletingLastPathComponent().path,
      homes.claudeProjects.path,
      homes.codexHome.path,
      homes.codexHome.appendingPathComponent("sessions").path,
    ]
    configDirectories = Set((configured + [".gemini", ".claude", ".codex"].map { manager.locations.user($0).path })
      .flatMap { [$0, Wire.canonical($0)] })
  }

  private static func nativePath(_ path: String) -> String {
    if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") || path.hasPrefix("/etc/") {
      return "/private" + path
    }
    return path
  }

  private static func hasNoSymlinks(below root: String, relative: String, allowMissing: Bool) -> Bool {
    var current = root
    for component in relative.split(separator: "/") {
      current += "/" + component
      var info = stat()
      if lstat(current, &info) != 0 {
        if allowMissing && errno == ENOENT { return true }
        return false
      }
      if info.st_mode & S_IFMT == S_IFLNK { return false }
    }
    return true
  }

  private static func verifiedRelativePath(raw: String, resolved: String, under root: String, allowMissing: Bool) -> String? {
    guard resolved.hasPrefix(root + "/") else { return nil }
    let relative = String(resolved.dropFirst(root.count + 1))
    guard !relative.isEmpty else { return nil }
    let standardized = URL(fileURLWithPath: raw).standardizedFileURL.path
    guard standardized.hasSuffix("/" + relative) else { return nil }
    let prefix = String(standardized.dropLast(relative.count + 1))
    guard !prefix.isEmpty, Wire.canonical(prefix) == root,
          hasNoSymlinks(below: root, relative: relative, allowMissing: allowMissing) else { return nil }
    return relative
  }

  func agentFolder(_ path: String) -> Bool {
    configDirectories.contains { Wire.under(path, $0) } ||
      path.split(separator: "/").contains { [".claude", ".codex", ".gemini"].contains($0.lowercased()) }
  }

  func candidate(host: AgentHost, event: MemoryJSON, now: Double) -> TranscriptCandidate? {
    if let name = event["hook_event_name"] ?? event["hookEventName"] {
      guard name == .string("Stop") || (host == .claudeCode && name == .string("SessionEnd")) else { return nil }
    }
    guard let path = event[host == .antigravity ? "transcriptPath" : "transcript_path"]?.string,
      WriterTranscriptReader.validPath(path), path.hasPrefix("/"), !path.hasSuffix("/") else { return nil }
    let resolved = Wire.canonical(path)
    switch host {
    case .claudeCode:
      let claude = Wire.canonical(claudeRoot)
      guard let relative = Self.verifiedRelativePath(raw: path, resolved: resolved, under: claude, allowMissing: false),
        relative.hasSuffix(".jsonl"), relative.split(separator: "/").count == 2 else { return nil }
    case .codex:
      let codex = Wire.canonical(codexRoot)
      guard let relative = Self.verifiedRelativePath(raw: path, resolved: resolved, under: codex, allowMissing: false)
      else { return nil }
      let parts = relative.split(separator: "/")
      guard parts.count == 4, Self.datePart(parts[0], digits: 4),
        Self.datePart(parts[1], digits: 2), Self.datePart(parts[2], digits: 2),
        parts[3].hasPrefix("rollout-"), parts[3].hasSuffix(".jsonl") else { return nil }
    case .antigravity:
      guard let id = event["conversationId"]?.string, !id.isEmpty, !id.contains("/") else { return nil }
      let allowedRelative = [
        "brain/" + id + "/.system_generated/logs/transcript.jsonl",
        "brain/" + id + "/.system_generated/logs/transcript_full.jsonl",
        "conversations/" + id + ".pb",
      ]
      let gravity = gravityRoots.map(Wire.canonical)
      guard gravity.contains(where: { base in
        guard let relative = Self.verifiedRelativePath(raw: path, resolved: resolved, under: base, allowMissing: true)
        else { return false }
        return allowedRelative.contains(relative)
      }) else { return nil }
      if resolved.hasSuffix("/transcript.jsonl") {
        let full = String(resolved.dropLast("transcript.jsonl".count)) + "transcript_full.jsonl"
        if let candidate = TranscriptCandidate(host, full) { return candidate }
      }
      return TranscriptCandidate(host, resolved, missingAt: now)
    }
    return TranscriptCandidate(host, resolved)
  }

  private static func datePart(_ value: some StringProtocol, digits: Int) -> Bool {
    value.utf8.count == digits && value.utf8.allSatisfy { (48...57).contains($0) }
  }

  /// A watch pass only stats unchanged directories and transcripts. Both the
  /// directory cache and per-pass visits are bounded, even for a huge history.
  func discover(hosts: Set<AgentHost>, since: Double) -> [TranscriptCandidate] {
    let claude = Wire.canonical(claudeRoot)
    let codex = Wire.canonical(codexRoot)
    let gravity = gravityRoots.map(Wire.canonical)
    var next: [String: Listing] = [:]
    var found: [TranscriptCandidate] = []
    var remaining = 0
    func readDirectory(_ path: String, limit: Int) -> [String] {
      guard limit > 0 else { return [] }
      var info = stat()
      guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return [] }
      if let old = directories[path], old.inode == info.st_ino,
         old.modified.tv_sec == info.st_mtimespec.tv_sec, old.modified.tv_nsec == info.st_mtimespec.tv_nsec {
        next[path] = old
        return Array(old.names.prefix(limit))
      }
      let native = Self.nativePath(path)
      let fd = open(native, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
      guard fd >= 0 else { return [] }
      guard let directory = fdopendir(fd) else { close(fd); return [] }
      defer { closedir(directory) }
      var names: [String] = []
      var count = 0
      var complete = true
      while let entry = readdir(directory) {
        let length = Int(entry.pointee.d_namlen)
        let name = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
          String(decoding: bytes.prefix(length), as: UTF8.self)
        }
        guard name != ".", name != ".." else { continue }
        if count >= limit { complete = false; break }
        count += 1
        names.append(name)
      }
      names.sort(by: >)
      // A partial listing needs another chance if a later pass has more room.
      if complete { next[path] = Listing(inode: info.st_ino, modified: info.st_mtimespec, names: names) }
      return names
    }
    func children(_ path: String) -> [String] {
      guard remaining > 0 else { return [] }
      let names = readDirectory(path, limit: remaining)
      remaining -= names.count
      return names
    }
    func isTemporaryClaudeProject(_ name: String) -> Bool {
      name.hasPrefix("-tmp-") || name.hasPrefix("-private-tmp-")
        || name.hasPrefix("-var-folders-") || name.hasPrefix("-private-var-folders-")
    }
    func mtime(_ path: String) -> Double {
      var info = stat()
      guard lstat(path, &info) == 0 else { return 0 }
      return Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
    }
    func add(_ host: AgentHost, _ path: String) {
      if let item = TranscriptCandidate(host, path), item.modified >= since { found.append(item) }
    }
    if hosts.contains(.claudeCode) {
      // Read the top-level project list with its own budget and prioritize real
      // user/volume projects (newest directory mtime first) ahead of temp folders
      // so thousands of temporary test dirs cannot starve real Claude histories.
      let projects = readDirectory(claude, limit: 16_384)
      let real = projects.filter { !isTemporaryClaudeProject($0) }
        .sorted { mtime(claude + "/" + $0) > mtime(claude + "/" + $1) }
      remaining = 16_384
      for project in real {
        let folder = claude + "/" + project
        for name in children(folder) where name.hasSuffix(".jsonl") { add(.claudeCode, folder + "/" + name) }
      }
    }
    if hosts.contains(.codex) {
      remaining = 4096
      for year in children(codex) where Self.datePart(year, digits: 4) {
        let monthBase = codex + "/" + year
        for month in children(monthBase) where Self.datePart(month, digits: 2) {
          let dayBase = monthBase + "/" + month
          for day in children(dayBase) where Self.datePart(day, digits: 2) {
            let folder = dayBase + "/" + day
            for name in children(folder) where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
              add(.codex, folder + "/" + name)
            }
          }
        }
      }
    }
    if hosts.contains(.antigravity) {
      for base in gravity {
        let brain = base + "/brain"
        let ids = readDirectory(brain, limit: 16_384)
          .sorted { mtime(brain + "/" + $0) > mtime(brain + "/" + $1) }
        for id in ids.prefix(4096) {
          guard Self.hasNoSymlinks(below: base, relative: "brain/\(id)/.system_generated/logs", allowMissing: false)
          else { continue }
          let logs = brain + "/" + id + "/.system_generated/logs"
          if let full = TranscriptCandidate(.antigravity, logs + "/transcript_full.jsonl") {
            if full.modified >= since { found.append(full) }
          } else {
            add(.antigravity, logs + "/transcript.jsonl")
          }
        }
      }
    }
    directories = next
    return found.sorted { $0.modified == $1.modified ? $0.path < $1.path : $0.modified > $1.modified }
  }
}
