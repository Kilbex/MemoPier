import Foundation
import MemoPierWire

public enum RecordID {
  /// 64 random bits as 16 lowercase hex digits: half the model tokens of a UUID
  /// (11 vs 22 per reference) and still within the legacy `mem_[a-f0-9]{8,32}` form.
  /// Primary keys reject the improbable collision instead of overwriting.
  public static func random(_ prefix: String) -> String {
    var generator = SystemRandomNumberGenerator()
    return prefix + String(format: "%016llx", UInt64.random(in: .min ... .max, using: &generator))
  }
  static func suffix(_ id: String) -> String {
    String(id.dropFirst(4)).replacingOccurrences(of: "-", with: "").lowercased()
  }
  static func abbreviations(_ ids: [String]) -> [String: String] {
    var result: [String: String] = [:]
    let normalized = ids.map { ($0, suffix($0)) }
    for (id, value) in normalized {
      var length = min(8, value.count)
      while length < value.count
        && normalized.contains(where: { $0.0 != id && $0.1.hasPrefix(value.prefix(length)) })
      {
        length += 1
      }
      result[id] = "mem_" + value.prefix(length)
    }
    return result
  }
}

enum PayloadFormat {
  static func statement(_ record: MemoryRecord) -> String {
    let body = record.detail.trimmingCharacters(in: .whitespacesAndNewlines)
    let raw =
      record.kind == "rule" && !body.isEmpty && body.unicodeScalars.count <= 280
      ? body : record.statement
    return TextSafety.clean(raw).components(separatedBy: .whitespacesAndNewlines).filter {
      !$0.isEmpty
    }.joined(separator: " ")
  }
  static func line(_ record: MemoryRecord, shortID: String) -> String {
    let reference =
      record.provenance["file"].map { TextSafety.clean(URL(fileURLWithPath: $0).lastPathComponent) }
      ?? "memopier show \(shortID)"
    return "- \(statement(record)) (\(reference))"
  }
}
