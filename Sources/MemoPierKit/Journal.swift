import Foundation
import MemoPierWire

public struct FileChange: Codable, Sendable {
  public var path: String
  public var before: Data?
  public var after: Data?
  public var mode: Int16
  public var beforeMode: Int16?
  public var shaBefore: String? { before.map(IO.hash) }
  public var shaAfter: String? { after.map(IO.hash) }
  public var hasChanges: Bool { before != after || (after != nil && beforeMode != mode) }
  public init(
    _ file: URL, after: Data?, mode: Int16? = nil, expectedBefore: Data?? = nil
  ) throws {
    // Write through a real symlink without replacing the link itself.
    if (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil,
      !FileManager.default.fileExists(atPath: file.path)
    {
      throw MPError.refused("Dangling symlink: \(file.path)")
    }
    let target = URL(fileURLWithPath: Wire.canonical(file.path))
    path = target.path
    before = try IO.existing(target)
    if let expectedBefore, before != expectedBefore {
      throw MPError.conflict("Changed while preparing write: \(file.path)")
    }
    self.after = after
    guard (after?.count ?? 0) <= IO.maximumWriteFileSize else {
      throw MPError.refused("A journaled file exceeds 64 MiB")
    }
    beforeMode =
      (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?
      .int16Value
    self.mode = mode ?? beforeMode ?? 0o600
  }
}
public struct JournalEntry: Codable {
  public var id: String
  public var time: Double
  public var reason: String
  public var command: [String]
  public var state: String
  public var changes: [FileChange]
  public var hashesBefore: [String?]
  public var hashesAfter: [String?]
  public var sizes: [Int]
  public var undoneAt: Double? = nil
  public var appliedPaths: [String]? = nil
  public var ownershipEnded: [String]? = nil
  public var preservedPaths: [String]? = nil
  var effectiveChanges: [FileChange] {
    guard let appliedPaths else { return changes }
    let paths = Set(appliedPaths)
    return changes.filter { paths.contains($0.path) }
  }
}
public final class Journal {
  let locations: Locations
  public init(_ locations: Locations) { self.locations = locations }
  public static func load(_ file: URL) throws -> JournalEntry {
    try IO.decode(JournalEntry.self, file, limit: 256 << 20)
  }
  static func isContinuous(_ changes: [FileChange]) -> Bool {
    zip(changes, changes.dropFirst()).allSatisfy { previous, next in
      previous.after == next.before
        && (previous.after == nil ? nil : previous.mode) == next.beforeMode
    }
  }
  /// A completed uninstall starts a new ownership period for each affected file.
  /// Reinstallation must restore the user's newer bytes, not the first-ever backup.
  public static func ownedChanges(
    _ locations: Locations, includePreserved: Bool = true,
    matching: (String) -> Bool
  ) throws
    -> [String:
    [FileChange]]
  {
    guard FileManager.default.fileExists(atPath: locations.file("journal").path) else { return [:] }
    let lock = try FileLock(locations.file("journal.lock"))
    defer { withExtendedLifetime(lock) {} }
    try reconcileIncomplete(locations) { matching($0.reason) || $0.reason == "Uninstall MemoPier" }
    let entries = try IO.files(locations.file("journal"), suffix: ".json").map { try load($0) }
      .filter { ["applied", "reconciled", "undone_preserving_conflicts"].contains($0.state) }
      .sorted { $0.time < $1.time }
    var result: [String: [FileChange]] = [:]
    var released = Set<String>()
    for entry in entries {
      if entry.reason == "Uninstall MemoPier" {
        if entry.state == "undone_preserving_conflicts" {
          if !includePreserved { released.formUnion(entry.preservedPaths ?? []) }
          continue
        }
        for path in entry.ownershipEnded ?? entry.effectiveChanges.map(\.path) {
          result.removeValue(forKey: path)
          released.remove(path)
        }
      } else if matching(entry.reason) {
        for change in entry.effectiveChanges {
          if entry.state == "undone_preserving_conflicts",
            !(entry.preservedPaths ?? []).contains(change.path)
          {
            continue
          }
          if entry.state == "undone_preserving_conflicts" && !includePreserved {
            released.insert(change.path)
          } else {
            if !includePreserved, let previous = result[change.path]?.last,
              !isContinuous([previous, change])
            {
              // Replacing a complete file after an outside edit acquires a new
              // baseline. Continuous upgrades retain the original backup.
              result.removeValue(forKey: change.path)
            }
            released.remove(change.path)
          }
          result[change.path, default: []].append(change)
        }
      }
    }
    for path in released { result.removeValue(forKey: path) }
    return result
  }
  /// Reconcile interrupted groups before a retry can make their successful
  /// writes look like no-ops. Preserve the full proposal as recovery evidence.
  private static func reconcileIncomplete(_ locations: Locations, include: (JournalEntry) -> Bool)
    throws
  {
    for file in IO.files(locations.file("journal"), suffix: ".json") {
      var entry = try load(file)
      guard ["prepared", "partial"].contains(entry.state), include(entry) else { continue }
      var applied: [String] = []
      for change in entry.effectiveChanges {
        guard Wire.canonical(change.path) == change.path else {
          throw MPError.conflict("Interrupted journal path redirected; inspect \(entry.id)")
        }
        let target = URL(fileURLWithPath: change.path)
        let current = try IO.existing(target)
        let mode = try IO.mode(target)
        if current == change.after && mode == (change.after == nil ? nil : change.mode) {
          applied.append(change.path)
        } else if current != change.before || mode != change.beforeMode {
          throw MPError.conflict(
            "Interrupted journal conflicts with later edits; inspect \(entry.id), then use memopier undo \(entry.id) --preserve-conflicts to retain edited files"
          )
        }
      }
      entry.appliedPaths = applied
      if let ended = entry.ownershipEnded {
        let changed = Set(entry.changes.map(\.path))
        entry.ownershipEnded = ended.filter { !changed.contains($0) || applied.contains($0) }
      }
      entry.state = "reconciled"
      try IO.json(entry, to: file)
    }
  }
  public func apply(
    _ proposed: [FileChange], reason: String, command: [String] = CommandLine.arguments,
    operationID: String? = nil
  ) throws -> String? {
    let changes = proposed.filter(\.hasChanges)
    let ended = reason == "Uninstall MemoPier" ? proposed.map(\.path) : []
    guard !proposed.isEmpty else { return nil }
    guard changes.reduce(0, { $0 + ($1.before?.count ?? 0) + ($1.after?.count ?? 0) }) <= 128 << 20
    else { throw MPError.refused("Journal group exceeds 128 MiB; split the operation") }
    guard Set(changes.map(\.path)).count == changes.count else {
      throw MPError.invalid("Multiple writes to the same path in one transaction")
    }
    try DataDirectory.prepare(locations)
    let lock = try FileLock(locations.file("journal.lock"))
    defer { withExtendedLifetime(lock) {} }
    if let operationID {
      guard UUID(uuidString: operationID) != nil else {
        throw MPError.invalid("Invalid journal operation id")
      }
      let file = locations.file("journal/\(operationID).json")
      if FileManager.default.fileExists(atPath: file.path) {
        var entry = try Self.load(file)
        guard entry.id == operationID, entry.reason == reason,
          try Wire.encode(entry.changes) == Wire.encode(changes)
        else { throw MPError.conflict("Setup operation differs from its journal") }
        if entry.state == "applied" { return entry.id }
        guard ["prepared", "partial"].contains(entry.state) else {
          throw MPError.refused("Setup operation was undone or reconciled; inspect \(operationID)")
        }
        // A process may die between a file replacement and updating the journal.
        // Inspect every proposed file, including paths absent from appliedPaths.
        var applied: [String] = []
        var remaining: [FileChange] = []
        for change in entry.changes {
          try validatePath(change)
          let target = URL(fileURLWithPath: change.path)
          let current = try IO.existing(target)
          let mode = try IO.mode(target)
          if current == change.after && mode == (change.after == nil ? nil : change.mode) {
            applied.append(change.path)
            continue
          }
          guard current == change.before, mode == change.beforeMode else {
            throw MPError.conflict(
              "Interrupted setup conflicts with later edits; undo \(operationID)")
          }
          remaining.append(change)
        }
        // Clear stale partial appliedPaths before writing remaining files so an
        // unexpected crash leaves all changes inspectable for undo/reconciliation.
        entry.state = "prepared"
        entry.appliedPaths = nil
        try IO.json(entry, to: file)
        do {
          for change in remaining {
            try write(
              change, data: change.after, expected: change.shaBefore, expectedMode: change.beforeMode)
            applied.append(change.path)
          }
          entry.appliedPaths = entry.changes.map(\.path)
          entry.state = "applied"
          try IO.json(entry, to: file)
          return entry.id
        } catch {
          entry.state = "partial"
          entry.appliedPaths = applied
          try? IO.json(entry, to: file)
          throw error
        }
      }
    }
    let proposedPaths = Set(proposed.map(\.path))
    try Self.reconcileIncomplete(locations) {
      !proposedPaths.isDisjoint(with: $0.changes.map(\.path))
    }
    guard !changes.isEmpty || !ended.isEmpty else { return nil }
    // Ending ownership is a write to metadata even when the file proposal is
    // a no-op. Its snapshot must not silently close a newer installation.
    for c in ended.isEmpty ? changes : proposed {
      try check(c, expected: c.shaBefore, mode: c.beforeMode)
    }
    var entry = JournalEntry(
      id: operationID ?? UUID().uuidString, time: Date().timeIntervalSince1970, reason: reason,
      command: command,
      state: "prepared", changes: changes, hashesBefore: changes.map(\.shaBefore),
      hashesAfter: changes.map(\.shaAfter), sizes: changes.map { $0.after?.count ?? 0 },
      ownershipEnded: ended.isEmpty ? nil : ended)
    let file = locations.file("journal/\(entry.id).json")
    try IO.json(entry, to: file)  // durable before any external write
    var applied: [String] = []
    do {
      for c in changes {
        try write(c, data: c.after, expected: c.shaBefore, expectedMode: c.beforeMode)
        applied.append(c.path)
      }
      entry.state = "applied"
      try IO.json(entry, to: file)
    } catch {
      // A failed group remains recoverable with undo. Never overwrite a third-party edit.
      entry.state = "partial"
      entry.appliedPaths = applied
      try? IO.json(entry, to: file)
      throw error
    }
    return entry.id
  }
  public func undo(_ id: String, preserveConflicts: Bool = false) throws {
    guard UUID(uuidString: id) != nil else { throw MPError.invalid("Invalid journal id") }
    let lock = try FileLock(locations.file("journal.lock"))
    defer { withExtendedLifetime(lock) {} }
    let file = locations.file("journal/\(id).json")
    var entry = try Self.load(file)
    if ["undone", "undone_preserving_conflicts"].contains(entry.state) { return }
    var preserved = Set<String>()
    // Preflight all paths before changing any. Prepared/partial groups can include untouched files.
    for c in entry.effectiveChanges {
      do {
        try validatePath(c)
        let current = try IO.existing(URL(fileURLWithPath: c.path)).map(IO.hash)
        let mode = try IO.mode(URL(fileURLWithPath: c.path))
        guard
          (current == c.shaAfter && mode == (c.after == nil ? nil : c.mode))
            || (current == c.shaBefore && mode == c.beforeMode)
        else {
          throw MPError.conflict(
            "Undo refused: \(c.path) was edited. Before/after bytes are retained in \(file.path). Use --preserve-conflicts to keep edited files."
          )
        }
      } catch {
        guard preserveConflicts else { throw error }
        preserved.insert(c.path)
      }
    }
    for c in entry.effectiveChanges.reversed() where !preserved.contains(c.path) {
      try validatePath(c)
      if try IO.existing(URL(fileURLWithPath: c.path)).map(IO.hash) == c.shaAfter,
        try IO.mode(URL(fileURLWithPath: c.path)) == (c.after == nil ? nil : c.mode)
      {
        var original = c
        original.mode = c.beforeMode ?? c.mode
        try write(
          original, data: c.before, expected: c.shaAfter,
          expectedMode: c.after == nil ? nil : c.mode)
      }
    }
    entry.undoneAt = Date().timeIntervalSince1970
    entry.state = preserved.isEmpty ? "undone" : "undone_preserving_conflicts"
    entry.preservedPaths = preserved.isEmpty ? nil : preserved.sorted()
    try IO.json(entry, to: file)
    for path in preserved.sorted() { print("Retained edited file: \(path)") }
  }
  private func validatePath(_ c: FileChange) throws {
    guard c.path.hasPrefix("/"), Wire.canonical(c.path) == c.path else {
      throw MPError.conflict("Journal path was redirected: \(c.path)")
    }
  }
  private func check(_ c: FileChange, expected: String?, mode: Int16?) throws {
    try validatePath(c)
    let file = URL(fileURLWithPath: c.path)
    guard try IO.existing(file).map(IO.hash) == expected, try IO.mode(file) == mode else {
      throw MPError.conflict("Concurrent change: \(c.path)")
    }
  }
  private func write(_ c: FileChange, data: Data?, expected: String?, expectedMode: Int16?) throws {
    let file = URL(fileURLWithPath: c.path)
    try check(c, expected: expected, mode: expectedMode)
    if let data {
      try IO.atomic(
        data, to: file, mode: c.mode, expected: .some(expected),
        expectedMode: .some(expectedMode))
    } else {
      try IO.remove(file, expected: expected, expectedMode: expectedMode)
    }
  }
  public static func preview(_ changes: [FileChange]) -> String {
    changes.filter(\.hasChanges).map {
      "\($0.path)\n  \($0.shaBefore ?? "absent") → \($0.shaAfter ?? "absent") (\($0.before?.count ?? 0) → \($0.after?.count ?? 0) bytes; mode \($0.beforeMode.map { String($0, radix: 8) } ?? "absent") → \($0.after == nil ? "absent" : String($0.mode, radix: 8)))\n"
        // The changed lines of any text file, whatever its size: an ordinary `~/.claude.json` is
        // several hundred kilobytes, and a 64 KB limit on before + after left the owner approving
        // an edit to it from two hashes. Only what is not text, or absurdly large, is summarised.
        + (($0.before?.count ?? 0) + ($0.after?.count ?? 0) > 16 << 20
          || String(data: $0.before ?? Data(), encoding: .utf8) == nil
          || String(data: $0.after ?? Data(), encoding: .utf8) == nil
          ? "[Large/binary change; inspect hashes and byte counts]"
          : LineDiff.between(
            TextSafety.redact(String(decoding: $0.before ?? Data(), as: UTF8.self)),
            TextSafety.redact(String(decoding: $0.after ?? Data(), as: UTF8.self))
          ).hunks.flatMap(\.lines).map {
            let text = TextSafety.redact($0.text)
            return ($0.op == .add ? "+" : $0.op == .remove ? "-" : " ")
              + (text.count > 400 ? String(text.prefix(400)) + " …" : text)
          }.joined(separator: "\n"))
    }.joined(separator: "\n")
  }
}
