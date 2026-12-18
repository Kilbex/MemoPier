import Foundation
import MemoPierWire

enum JSONEdit {
  static func change(_ data: Data?, _ edits: [JSONSplice.Edit]) throws -> Data {
    let text = String(decoding: SettingsJSON.normalized(data ?? Data("{}\n".utf8)), as: UTF8.self)
    _ = try SettingsJSON.object(Data(text.utf8))
    guard let edited = JSONSplice.apply(edits, to: text)
    else { throw MPError.refused("Unsupported JSON document; no changes made") }
    _ = try SettingsJSON.object(Data(edited.utf8))
    return Data(edited.utf8)
  }
}
public final class MacTier {
  let locations: Locations
  let counter: TokenCounter
  static let end = "<!-- memopier:end mac-tier -->"
  public init(_ locations: Locations, counter: TokenCounter) {
    self.locations = locations
    self.counter = counter
  }
  public func content(_ draft: String) -> String {
    // Review-only preamble ends at the first second-level heading.
    if draft.contains("This is a review draft"), let range = draft.range(of: "\n## ") {
      return String(draft[range.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        + "\n"
    }
    return draft.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
  }
  public func block(_ text: String) throws -> (
    range: Range<String.Index>, body: String, hash: String
  )? {
    let starts = text.components(separatedBy: "<!-- memopier:begin mac-tier").count - 1
    let ends = text.components(separatedBy: Self.end).count - 1
    if starts == 0 && ends == 0 { return nil }
    guard starts == 1, ends == 1,
      let regex = try? NSRegularExpression(
        pattern:
          #"<!-- memopier:begin mac-tier v1 sha256=([a-f0-9]{64}) -->\n([\s\S]*?)<!-- memopier:end mac-tier -->"#
      ),
      let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
      let range = Range(match.range, in: text), let body = Range(match.range(at: 2), in: text),
      let hash = Range(match.range(at: 1), in: text)
    else { throw MPError.refused("Malformed or duplicate Mac-tier markers") }
    return (range, String(text[body]), String(text[hash]))
  }
  public func plan(_ draft: String, adopt: Bool = false) throws -> [FileChange] {
    let body = content(draft)
    guard !TextSafety.secret(body) else {
      throw MPError.refused("Possible secret; use a Keychain reference instead")
    }
    let hidden = TextSafety.hidden(body)
    guard hidden.isEmpty else {
      throw MPError.refused("Hidden Unicode: " + hidden.joined(separator: ", "))
    }
    guard body.split(separator: "\n", omittingEmptySubsequences: false).count - 1 <= 40,
      counter.count(body) <= 500
    else {
      throw MPError.refused(
        "Mac tier exceeds 40 lines / 500 tokens (\(counter.count(body)) tokens); edit the proposal")
    }
    let agents = URL(fileURLWithPath: Wire.canonical(locations.user(".codex/AGENTS.md").path))
    let claude = URL(fileURLWithPath: Wire.canonical(locations.user(".claude/CLAUDE.md").path))
    let agentsBefore = try IO.existing(agents)
    let before = String(decoding: agentsBefore ?? Data(), as: UTF8.self)
    let rendered = "<!-- memopier:begin mac-tier v1 sha256=\(IO.hash(body)) -->\n" + body + Self.end
    let after: String
    if let current = try block(before) {
      guard adopt || IO.hash(current.body) == current.hash else {
        throw MPError.refused("Mac tier edited outside MemoPier; use --adopt after reviewing")
      }
      after = before.replacingCharacters(in: current.range, with: rendered)
    } else {
      after = before + (before.isEmpty || before.hasSuffix("\n") ? "" : "\n") + rendered + "\n"
    }
    guard after.utf8.count < 32_768 else {
      throw MPError.refused("Global AGENTS.md exhausts the 32768-byte budget")
    }
    let claudeBefore = try IO.existing(claude)
    let cc = String(decoding: claudeBefore ?? Data(), as: UTF8.self)
    let importLine = "@~/.codex/AGENTS.md"
    let newCC =
      cc.components(separatedBy: .newlines).contains(importLine)
      ? cc : cc + (cc.isEmpty || cc.hasSuffix("\n") ? "" : "\n") + importLine + "\n"
    return try [
      FileChange(agents, after: Data(after.utf8), expectedBefore: .some(agentsBefore)),
      FileChange(claude, after: Data(newCC.utf8), expectedBefore: .some(claudeBefore)),
    ]
  }
}
public struct HookOwnership: Codable {
  var vendor: String
  var original: Data?
  var installed: Data
  var command: String
  var events: [String]
  var journal: String?
}
struct InstallationReceipt: Codable {
  let version: String
  let sourceHash: String
  let commit: String?
  let sourceDirty: Bool
  let installedAt: Double
  let vendors: [String]
  let binaries: [String: String]

  static func save(_ locations: Locations, vendors: [String]) throws {
    var binaries: [String: String] = [:]
    for name in ["memopier", "memopier-hook"] {
      binaries[name] = try IO.hash(
        IO.read(
          locations.bin.appendingPathComponent(name), limit: IO.maximumWriteFileSize))
    }
    try IO.json(
      Self(
        version: BuildInfo.version, sourceHash: BuildInfo.sourceHash, commit: BuildMetadata.commit,
        sourceDirty: BuildMetadata.sourceDirty, installedAt: Date().timeIntervalSince1970,
        vendors: vendors, binaries: binaries), to: locations.file("installation/receipt.json"))
  }
}

public final class Installer {
  let locations: Locations
  public init(_ locations: Locations) { self.locations = locations }
  public func hasOwnedHooks(_ vendor: String) throws -> Bool {
    try containsCommand(vendor, in: IO.existing(config(vendor)))
  }
  func containsCommand(_ vendor: String, in data: Data?) throws -> Bool {
    try Self.hooksContain(command(vendor), in: data)
  }
  private static func hooksContain(_ targetCommand: String, in data: Data?) throws -> Bool {
    let normalized = SettingsJSON.normalized(data ?? Data("{}".utf8))
    let object = try JSONSerialization.jsonObject(with: normalized) as? [String: Any]
    let hooks = object?["hooks"] as? [String: Any] ?? [:]
    return hooks.values.compactMap { $0 as? [[String: Any]] }.flatMap { $0 }
      .flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
      .contains { $0["command"] as? String == targetCommand }
  }
  public func config(_ vendor: String) -> URL {
    let raw = locations.user(vendor == "claude" ? ".claude/settings.json" : ".codex/hooks.json")
    return URL(fileURLWithPath: Wire.canonical(raw.path))
  }
  public func command(_ vendor: String) -> String {
    locations.bin.appendingPathComponent("memopier-hook").path + " " + vendor
  }
  private func ownership(_ vendor: String) -> URL { locations.file("installation/\(vendor).json") }
  public func plan(_ vendor: String, events: [String] = Wire.events) throws -> [FileChange] {
    guard ["claude", "codex"].contains(vendor),
      locations.bin.path.unicodeScalars.allSatisfy({
        CharacterSet.alphanumerics.contains($0) || "/._-".unicodeScalars.contains($0)
      })
    else {
      throw MPError.refused(
        "Hook executable requires a path without shell metacharacters or spaces")
    }
    let old = try IO.existing(config(vendor))
    let obj = try SettingsJSON.object(old ?? Data("{}".utf8))
    let hooks = obj["hooks"] as? [String: Any] ?? [:]
    var edits: [JSONSplice.Edit] = []
    for event in events {
      let groups = hooks[event] as? [[String: Any]] ?? []
      let own = groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }.filter {
        $0["command"] as? String == command(vendor)
      }
      if own.isEmpty {
        var group: [String: Any] = [
          "hooks": [["type": "command", "command": command(vendor), "timeout": 2]]
        ]
        if event == "SessionStart" { group["matcher"] = "startup|resume|clear|compact" }
        edits.append(.append(path: ["hooks", event], value: group))
      }
    }
    return try [
      FileChange(config(vendor), after: JSONEdit.change(old, edits), expectedBefore: .some(old))
    ]
  }
  public func install(
    _ vendor: String, events: [String] = Wire.events,
    expectedChanges: [FileChange]? = nil, operationID: String? = nil
  ) throws -> String? {
    try DataDirectory.prepare(locations)
    let lock = try FileLock(locations.file("installation.lock"))
    defer { withExtendedLifetime(lock) {} }
    if let operationID, let expectedChanges,
      FileManager.default.fileExists(atPath: locations.file("journal/\(operationID).json").path)
    {
      return try Journal(locations).apply(
        expectedChanges, reason: "Install \(vendor) hooks", operationID: operationID)
    }
    let changes = try plan(vendor, events: events)
    if let expectedChanges, try Wire.encode(changes) != Wire.encode(expectedChanges) {
      throw MPError.conflict("Vendor configuration changed after setup preview")
    }
    var previous = try? IO.decode(HookOwnership.self, ownership(vendor))
    if let saved = previous {
      let stillOwned = try Self.hooksContain(saved.command, in: changes[0].before)
      if !stillOwned { previous = nil }
    }
    if previous == nil, try hasOwnedHooks(vendor) {
      throw MPError.refused(
        "Existing \(vendor) hooks have no ownership receipt; restore the receipt before reinstalling"
      )
    }
    // A no-op reinstall must not claim unrelated intervening edits. Otherwise
    // uninstall would mistake the user's current file for our original output.
    if previous != nil && !changes[0].hasChanges { return nil }
    var original = previous == nil ? changes[0].before : previous!.original
    if let saved = previous, changes[0].before != saved.installed {
      original = try uninstallPlan(vendor).first?.after ?? changes[0].before
    }
    // Ownership is durable before configuration changes, so interruption is recoverable.
    let own = HookOwnership(
      vendor: vendor, original: original,
      installed: changes[0].after!, command: command(vendor),
      events: Array(Set((previous?.events ?? []) + events)).sorted(), journal: nil)
    try IO.json(own, to: ownership(vendor))
    return try Journal(locations).apply(
      changes, reason: "Install \(vendor) hooks", operationID: operationID)
  }
  public func uninstallPlan(_ vendor: String) throws -> [FileChange] {
    guard let own = try? IO.decode(HookOwnership.self, ownership(vendor)) else { return [] }
    let old = try IO.existing(config(vendor))
    if old == own.original || old == nil { return [] }
    if old == own.installed {
      return try [FileChange(config(vendor), after: own.original, expectedBefore: .some(old))]
    }
    guard let old, let obj = try? SettingsJSON.object(old) else {
      throw MPError.refused("Hook configuration is no longer JSON")
    }
    let hooks = obj["hooks"] as? [String: Any] ?? [:]
    var text = String(decoding: old, as: UTF8.self)
    for event in own.events {
      let groups = hooks[event] as? [[String: Any]] ?? []
      for index in groups.indices.reversed() {
        let handlers = groups[index]["hooks"] as? [[String: Any]] ?? []
        let kept = handlers.filter { $0["command"] as? String != own.command }
        if kept.count != handlers.count {
          guard kept.isEmpty else {
            throw MPError.refused("MemoPier hook group now contains other handlers: \(event)")
          }
          guard let array = JSONSplice.parse(text)?.array(at: ["hooks", event]),
            index < array.members.count
          else { throw MPError.refused("Cannot locate owned hook group") }
          let member = array.members[index]
          let range: Range<String.Index>
          if array.members.count == 1 {
            range = text.index(after: array.open)..<array.close
          } else if index < array.members.count - 1 {
            range = member.start..<array.members[index + 1].start
          } else {
            range = array.members[index - 1].valueRange.upperBound..<member.valueRange.upperBound
          }
          text.removeSubrange(range)
        }
      }
    }
    _ = try SettingsJSON.object(Data(text.utf8))
    return try [FileChange(config(vendor), after: Data(text.utf8), expectedBefore: .some(old))]
  }
}

extension MacTier {
  public func uninstallPlan() throws -> [FileChange] {
    let owned = try Journal.ownedChanges(locations) {
      $0 == "Install Mac tier" || $0.hasPrefix("Accepted Mac-tier review")
    }
    var changes: [FileChange] = []
    for rawFile in [locations.user(".codex/AGENTS.md"), locations.user(".claude/CLAUDE.md")] {
      let file = URL(fileURLWithPath: Wire.canonical(rawFile.path))
      let writes = owned[file.path] ?? owned[rawFile.resolvingSymlinksInPath().path] ?? []
      guard let first = writes.first, let last = writes.last else { continue }
      guard let current = try IO.existing(file) else {
        changes.append(try FileChange(file, after: nil, expectedBefore: .some(nil)))
        continue
      }
      let originalRestoredBeforeReinstall =
        last.before == first.before && last.beforeMode == first.beforeMode
      if current == last.after && (Journal.isContinuous(writes) || originalRestoredBeforeReinstall),
        try IO.mode(file) == last.mode
      {
        changes.append(
          try FileChange(
            file, after: first.before, mode: first.beforeMode, expectedBefore: .some(current)))
        continue
      }
      var text = String(decoding: current, as: UTF8.self)
      if file.lastPathComponent == "AGENTS.md", let block = try block(text) {
        guard IO.hash(block.body) == block.hash else {
          throw MPError.refused(
            "Mac tier was edited outside MemoPier; adopt or restore before uninstall")
        }
        let original = String(decoding: first.before ?? Data(), as: UTF8.self)
        let replacement = try self.block(original).map { String(original[$0.range]) } ?? ""
        text.replaceSubrange(block.range, with: replacement)
      } else if file.lastPathComponent == "CLAUDE.md",
        !String(decoding: first.before ?? Data(), as: UTF8.self).components(separatedBy: .newlines)
          .contains("@~/.codex/AGENTS.md")
      {
        let sep = text.contains("\r\n") ? "\r\n" : "\n"
        text = text.components(separatedBy: .newlines).filter { $0 != "@~/.codex/AGENTS.md" }.joined(
          separator: sep)
      }
      changes.append(try FileChange(file, after: Data(text.utf8), expectedBefore: .some(current)))
    }
    return changes
  }
}
