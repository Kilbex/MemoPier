import Foundation
import MemoPierWire

/// Ownership checks for the destructive data-removal operation. A caller-supplied
/// MEMOPIER_DATA path is a location, not permission to delete unrelated contents.
enum DataDirectory {
  static let marker = Data("MemoPier private data v1\n".utf8)
  private static let directories: Set<String> = [
    "events", "payloads", "handoffs", "journal", "installation", "mirror",
    "identity-decisions", "review-decisions", "setup", "qualification", "reports", "discovery",
  ]
  private static let files: Set<String> = [
    ".memopier", "memopier.sqlite", "memopier.sqlite-wal", "memopier.sqlite-shm",
    "store.lock", "build.lock", "build.dirty", "journal.lock", "installation.lock", "setup.lock",
  ]

  static func validateLocation(_ locations: Locations) throws {
    let data = locations.data.path
    let protected = [
      locations.home.path, locations.bin.path,
      locations.user(".claude").path, locations.user(".codex").path,
    ]
    guard Wire.canonical(data) == data,
      !protected.contains(where: { Wire.under($0, data) }),
      ![".claude", ".codex"].contains(where: { Wire.under(data, locations.user($0).path) })
    else {
      throw MPError.refused("MemoPier data must be separate from home, binaries and vendor stores")
    }
  }

  static func hasValidMarker(_ locations: Locations) throws -> Bool {
    let markerFile = locations.file(".memopier")
    if let current = try IO.existing(markerFile) {
      guard current == marker else {
        throw MPError.refused("Invalid MemoPier data ownership marker")
      }
      for entry in try FileManager.default.contentsOfDirectory(
        at: locations.data, includingPropertiesForKeys: [.isSymbolicLinkKey])
      where files.contains(entry.lastPathComponent) || directories.contains(entry.lastPathComponent)
      {
        guard try entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
          throw MPError.refused("MemoPier data entry is a symlink: \(entry.lastPathComponent)")
        }
      }
      return true
    }
    return false
  }

  static func prepare(_ locations: Locations, managed: Bool = false) throws {
    if !managed
      && (Wire.isMemoryArtifact(locations.data.path)
        || FileManager.default.fileExists(atPath: locations.file("project.json").path))
    {
      throw MemoryAPIError(
        "authorization_failed", "Legacy access to managed storage is unavailable")
    }
    try validateLocation(locations)
    let markerFile = locations.file(".memopier")
    if try hasValidMarker(locations) { return }
    if FileManager.default.fileExists(atPath: locations.data.path) {
      let entries = try FileManager.default.contentsOfDirectory(
        at: locations.data, includingPropertiesForKeys: nil)
      // 0.1 rescue/Mac-tier operations could create a journal before prepare ran.
      guard entries.allSatisfy({ ["journal", "journal.lock"].contains($0.lastPathComponent) })
      else { throw MPError.refused("Refusing to initialize a nonempty, unowned data directory") }
      for entry in entries {
        guard try entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
          throw MPError.refused("Refusing to initialize redirected data entries")
        }
      }
      if let journal = entries.first(where: { $0.lastPathComponent == "journal" }) {
        for file in try FileManager.default.contentsOfDirectory(
          at: journal, includingPropertiesForKeys: nil)
        {
          guard file.pathExtension == "json" else {
            throw MPError.refused("Unrecognized journal contents")
          }
          _ = try Journal.load(file)
        }
      }
    }
    try IO.atomic(marker, to: markerFile, expected: .some(nil))
  }

  static func validatePurge(_ locations: Locations) throws {
    guard !Wire.isMemoryArtifact(locations.data.path),
      !FileManager.default.fileExists(atPath: locations.file("project.json").path)
    else {
      throw MemoryAPIError(
        "managed_project_required",
        "Managed memory deletion is a separate, unsupported management operation")
    }
    try validateLocation(locations)
    guard try IO.existing(locations.file(".memopier")) == marker else {
      throw MPError.refused("Purge requires an initialized MemoPier data directory")
    }
    for file in try FileManager.default.contentsOfDirectory(
      at: locations.data,
      includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
    {
      let values = try file.resourceValues(forKeys: [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
      ])
      guard values.isSymbolicLink != true,
        (values.isDirectory == true && directories.contains(file.lastPathComponent))
          || (values.isRegularFile == true && files.contains(file.lastPathComponent))
      else {
        throw MPError.refused(
          "Purge refused: unowned entry \(file.lastPathComponent); move it out first")
      }
    }
  }
}
