import Foundation
import MemoPierWire

struct DiscoveryCache: Codable {
  var candidates: [String: [MappingCandidate]] = [:]
  var volumes: [String: String] = [:]
}

enum ProjectDiscovery {
  static let excluded: Set<String> = [
    "Library", ".Trash", "site-packages", "node_modules", "DerivedData", ".build", ".git", ".cache",
    "Caches", "__pycache__",
  ]
  static func allowed(_ path: String) -> Bool {
    !Wire.isMemoryArtifact(path)
      && !URL(fileURLWithPath: path).pathComponents.contains {
        excluded.contains($0) || $0.hasSuffix(".app")
      }
  }
  static func volume(_ path: String) -> String? {
    let parts = path.split(separator: "/")
    guard parts.first == "Volumes", parts.count > 1 else { return nil }
    return "/Volumes/" + parts[1]
  }
  static func volumeID(_ path: String) -> String? {
    guard let volume = volume(path) else { return nil }
    return try? URL(fileURLWithPath: volume).resourceValues(forKeys: [.volumeUUIDStringKey])
      .volumeUUIDString
  }
  static func sameVolume(_ path: String, remembered: [String: String]) -> Bool {
    guard let volume = volume(path), let expected = remembered[volume] else { return true }
    return volumeID(path) == expected
  }
  static func candidates(names: Set<String>, knownPaths: Set<String>, deadline: Date) -> Set<String>
  {
    var found = Set<String>()
    for name in names.sorted() where Date() < deadline {
      let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(
        of: "\"", with: "\\\"")
      let query = "kMDItemFSName == \"\(escaped)\" && kMDItemContentType == 'public.folder'"
      if let result = try? Run.command(
        "/usr/bin/mdfind", [query], timeout: min(2, max(0.01, deadline.timeIntervalSinceNow)),
        outputLimit: 128 << 10), result.status == 0
      {
        found.formUnion(
          result.output.components(separatedBy: "\n").filter { $0.hasPrefix("/") && allowed($0) }
            .prefix(20))
      }
    }
    let parents = Set(knownPaths.map { URL(fileURLWithPath: $0).deletingLastPathComponent() })
      .filter {
        $0.pathComponents.count >= 4 && allowed($0.path)
      }.sorted { $0.path < $1.path }
    var visited = Set<String>()
    var examined = 0
    func walk(_ directory: URL, _ depth: Int) {
      guard depth <= 4, examined < 2000, Date() < deadline, allowed(directory.path),
        visited.insert(directory.path).inserted,
        (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
      else { return }
      examined += 1
      if names.contains(directory.lastPathComponent) { found.insert(directory.path) }
      guard depth < 4 else { return }
      for child in IO.files(directory)
      where (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
        walk(child, depth + 1)
      }
    }
    for parent in parents { walk(parent, 0) }
    return Set(found.sorted().prefix(400))
  }

  static func relativePaths(_ text: String) -> [String] {
    guard
      let expression = try? NSRegularExpression(
        pattern: #"`((?:[A-Za-z0-9_.-]+/)+[A-Za-z0-9_.-]+)`"#)
    else { return [] }
    return Array(
      Set(
        expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
          Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }.filter { !$0.split(separator: "/").contains("..") })
    ).sorted()
  }
}
