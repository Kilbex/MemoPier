import Foundation
import MemoPierWire

public struct RepeatCandidate: Codable {
  public var text: String
  public var workspace: String
  public var sessions: Int
  public var agents: [String]
  public var lastSeen: Double
  public var recentSessions: Int? = nil
}
public enum RepeatLabel: String, Codable { case request, standing, workflow }
public enum Repeats {
  private struct Rules: Decodable {
    let request: String
    let standing: String
    let request_standing: String
    let task_only: String
  }
  private static let rules: Rules? = {
    guard
      let file = Resources.url("repeat-labels", "json", subdirectory: "RuleResources")
    else { return nil }
    return try? IO.decode(Rules.self, file)
  }()
  public static func label(_ text: String) throws -> RepeatLabel {
    guard let rules else { throw MPError.invalid("Missing repeat-label rules resource") }
    if text.range(of: rules.task_only, options: .regularExpression) != nil { return .request }
    if text.range(of: rules.request, options: .regularExpression) != nil {
      return text.range(of: rules.request_standing, options: .regularExpression) != nil
        ? .standing : .request
    }
    if text.range(of: rules.standing, options: .regularExpression) != nil { return .standing }
    return .workflow
  }
  public static func normalize(_ text: String) -> String {
    text.lowercased().replacingOccurrences(
      of: "[^a-z0-9一-鿿]+", with: " ", options: .regularExpression
    ).trimmingCharacters(in: .whitespaces)
  }
  public static func queue(_ candidates: [RepeatCandidate], store: Store) throws -> Int {
    var count = 0
    let grouped = Dictionary(grouping: candidates, by: { normalize($0.text) })
    let cutoff = Date().timeIntervalSince1970 - 60 * 86400
    func recent(_ group: [RepeatCandidate]) -> Int {
      group.reduce(0) { $0 + ($1.recentSessions ?? ($1.lastSeen > cutoff ? $1.sessions : 0)) }
    }
    for group in grouped.values.sorted(by: { a, b in
      let recentA = recent(a)
      let recentB = recent(b)
      if recentA != recentB { return recentA > recentB }
      let totalA = a.reduce(0) { $0 + $1.sessions }
      let totalB = b.reduce(0) { $0 + $1.sessions }
      return totalA == totalB ? normalize(a[0].text) < normalize(b[0].text) : totalA > totalB
    }) {
      guard
        let c = group.sorted(by: { $0.lastSeen > $1.lastSeen }).first(where: {
          FileManager.default.fileExists(atPath: $0.workspace)
        })
      else { continue }
      let label = try label(c.text)
      guard label != .request else { continue }
      let normalized = normalize(c.text)
      guard c.sessions >= 3, (40...400).contains(normalized.count), !TextSafety.secret(c.text),
        TranscriptReader.human(c.text),
        c.text.range(
          of:
            "(?i)(warning|deprecated|site-packages|traceback|error:|setuptools|pkg_resources|ticket reference|analysis channel)",
          options: .regularExpression) == nil,
        let workspace = try? Identity(store).resolve(c.workspace)
      else { continue }
      let records = try store.records(workspace: workspace.workspace)
      guard
        !records.contains(where: {
          $0.status == "active"
            && (normalize($0.statement).contains(normalized)
              || normalize($0.detail).contains(normalized))
        })
      else { continue }
      let instructionFiles =
        ["AGENTS.md", "CLAUDE.md"].map {
          URL(fileURLWithPath: workspace.path).appendingPathComponent($0)
        }
        + [store.locations.user(".codex/AGENTS.md"), store.locations.user(".claude/CLAUDE.md")]
        .map { URL(fileURLWithPath: Wire.canonical($0.path)) }
      if instructionFiles.contains(where: {
        (try? IO.text($0)).map { normalize($0).contains(normalized) } == true
      }) {
        continue
      }
      let item = ReviewItem(
        kind: "repeat", text: TextSafety.clean(c.text), workspace: workspace.workspace,
        evidence: [
          "sessions": String(group.reduce(0) { $0 + $1.sessions }),
          "agents": Set(group.flatMap(\.agents)).sorted().joined(separator: ","),
          "last_seen": String(c.lastSeen), "path": c.workspace,
          "paths": group.map(\.workspace).sorted().joined(separator: "\n"),
          "label": label.rawValue,
          "recent_sessions": String(recent(group)),
        ], rank: 100)
      if try store.insertReviewItem(item) { count += 1 }
    }
    return count
  }
}
