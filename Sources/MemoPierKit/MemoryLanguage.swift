import Foundation
import NaturalLanguage
import MemoPierWire

/// A count-only characterization, never a translation or a stored quotation.
public struct MemoryLanguageSummary: Codable, Equatable, Sendable {
  public var codes: [String]
  public var sampled: Int
  public static let unknown = Self(codes: [], sampled: 0)
  public var code: String { codes.count == 1 ? codes[0] : codes.count == 2 ? "mixed" : "unknown" }
  var names: [String] { codes.compactMap { Locale(identifier: "en").localizedString(forLanguageCode: $0) } }
  var valid: Bool {
    (0...2).contains(codes.count) && (0...50).contains(sampled) && Set(codes).count == codes.count
      && codes.allSatisfy { $0.range(of: #"^[a-z]{2,3}(?:-[A-Za-z0-9]{2,8})*$"#, options: .regularExpression) != nil }
      && names.count == codes.count && (codes.isEmpty || sampled >= 5)
  }
  var queryDescription: String {
    guard valid else { return "Keywords." }
    if names.count == 1 { return "Keywords. Memories here are mostly in \(names[0]): write the query in \(names[0]) and keep identifiers as written." }
    if names.count == 2 { return "Keywords. Memories here are in \(names[0]) and \(names[1]): include the key terms in both." }
    return "Keywords."
  }
  func replyHint(query: String) -> String? {
    guard valid, codes.count == 1, let name = names.first else { return nil }
    let script = MemoryQueryScript.classify(query)
    let hasHan = script == "han" || script == "mixed"
    let usesHan = codes[0] == "zh" || codes[0] == "ja"
    guard hasHan != usesHan else { return nil }
    return "Memories here are mostly in \(name); try the query in \(name)."
  }
  static func decide(_ values: [String?]) -> Self {
    guard values.count >= 5 else { return .unknown }
    let counts = Dictionary(grouping: values.compactMap { $0 }, by: { $0 }).mapValues(\.count)
      .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
    if let first = counts.first, first.value * 5 >= values.count * 4 {
      return Self(codes: [first.key], sampled: values.count)
    }
    if counts.count >= 2, counts[0].value * 5 >= values.count, counts[1].value * 5 >= values.count {
      return Self(codes: [counts[0].key, counts[1].key], sampled: values.count)
    }
    return Self(codes: [], sampled: values.count)
  }
  static func recognize(_ statements: [String]) -> Self {
    let recognizer = NLLanguageRecognizer()
    let codes = statements.map { text -> String? in
      recognizer.reset(); recognizer.processString(text)
      guard let language = recognizer.dominantLanguage, language.rawValue != "und" else { return nil }
      return language.rawValue.hasPrefix("zh") ? "zh" : language.rawValue
    }
    return decide(codes)
  }
}

/// Scripts written without spaces between words, where one character is compared as one word.
enum CJKScript {
  /// Han ideographs, including compatibility ideographs and the supplementary planes.
  static func han(_ v: UInt32) -> Bool {
    v == 0x3007 || (0x3400...0x4dbf).contains(v) || (0x4e00...0x9fff).contains(v)
      || (0xf900...0xfaff).contains(v) || (0x20000...0x323af).contains(v)
  }
  /// Han, kana (including halfwidth), Hangul and Bopomofo.
  static func contains(_ scalar: Unicode.Scalar) -> Bool {
    let v = scalar.value
    return han(v) || (0x3040...0x30ff).contains(v) || (0x31f0...0x31ff).contains(v) || (0xff66...0xff9f).contains(v)
      || (0x1100...0x11ff).contains(v) || (0x3130...0x318f).contains(v) || (0xac00...0xd7af).contains(v)
      || (0x3100...0x312f).contains(v) || (0x31a0...0x31bf).contains(v)
  }
}

public enum MemoryQueryScript {
  public static let measured = ["han", "latin", "mixed", "other"]
  public static func classify(_ query: String) -> String {
    var han = false, latin = false
    for scalar in query.unicodeScalars {
      let v = scalar.value
      if CJKScript.han(v) { han = true }
      if (0x41...0x5a).contains(v) || (0x61...0x7a).contains(v)
        || ((0xc0...0x24f).contains(v) || (0x1e00...0x1eff).contains(v) || (0xab30...0xab6f).contains(v)
          || (0xff21...0xff5a).contains(v)) && CharacterSet.letters.contains(scalar) { latin = true }
    }
    return han ? (latin ? "mixed" : "han") : latin ? "latin" : "other"
  }
}

extension MemoryService {
  func languageSamples() throws -> [MemoryRecord] {
    var base = " FROM records r JOIN memory_search s ON s.id=r.id AND s.workspace=r.workspace_id WHERE r.workspace_id=? AND r.status='active' AND json_extract(r.json,'$.handoff') IS NULL AND (json_extract(r.json,'$.expiresAt') IS NULL OR json_extract(r.json,'$.expiresAt')>CAST(? AS REAL))"
    var arguments: [String?] = [workspace, String(Date().timeIntervalSince1970)]
    // Avoid a Git process when every candidate is project-wide. Scoped stores
    // use exactly recall's applicability filter, including linked worktrees.
    if !(try store.db.run("SELECT 1" + base + " AND coalesce(json_extract(r.json,'$.applicability.scope'),'project')<>'project' LIMIT 1", arguments)).isEmpty {
      let scope = try applicabilitySQL(); base += scope.0; arguments += scope.1
    }
    return try store.db.run("SELECT r.json" + base + " ORDER BY CAST(json_extract(r.json,'$.updated') AS REAL) DESC,r.id LIMIT 50", arguments)
      .map { try decode(MemoryRecord.self, $0["json"]!) }.filter { eligible($0, applicable: true) }
  }
}

extension MemoryConnection {
  func prepareStoreLanguage() {
    guard storeLanguage == nil else { return }
    guard (try? bind()) != nil, !unbound, projectID != nil else { storeLanguage = .unknown; return }
    let allowCacheWrite = !manager.isForecast && !readOnly
    storeLanguage = (try? withStores(writing: allowCacheWrite) { stores, _ -> MemoryLanguageSummary in
      guard let own = stores.first(where: { $0.order == 0 }) else { return .unknown }
      var records: [(record: MemoryRecord, order: Int)] = []
      for entry in stores {
        for record in try entry.service.languageSamples() { records.append((record, entry.order)) }
      }
      records.sort { a, b in
        if a.record.updated != b.record.updated { return a.record.updated > b.record.updated }
        if a.order != b.order { return a.order < b.order }
        return a.record.id < b.record.id
      }
      var remaining = 4000, statements: [String] = [], refs: [String] = []
      for item in records.prefix(50) where remaining > 0 {
        let text = String(item.record.statement.prefix(remaining))
        guard !text.isEmpty else { continue }
        statements.append(text); remaining -= text.count
        refs.append(item.record.workspaceID + "|" + AgentSurface.format(own.service.reference(item.record)))
      }
      guard statements.count >= 5 else { return .unknown }
      let signature = IO.hash(Data(("language-v1|" + ProcessInfo.processInfo.operatingSystemVersionString + "|" + refs.joined(separator: "|")).utf8))
      let db = own.service.store.db
      let exists = !(try db.run("SELECT name FROM sqlite_master WHERE type='table' AND name='memory_language_cache'")).isEmpty
      if exists, let json = try db.run("SELECT json FROM memory_language_cache WHERE workspace_id=? AND sample_hash=?", [own.project.id, signature]).first?["json"],
        let summary = try? JSONDecoder().decode(MemoryLanguageSummary.self, from: Data(json.utf8)), summary.valid { return summary }
      let summary = MemoryLanguageSummary.recognize(statements)
      if !allowCacheWrite { return summary }
      // Cache codes/counts and immutable reference hash only. A cold system
      // language recognizer is too expensive to reload on every short process.
      try db.run("CREATE TABLE IF NOT EXISTS memory_language_cache(workspace_id TEXT PRIMARY KEY,sample_hash TEXT NOT NULL,json TEXT NOT NULL)")
      try db.run("INSERT OR REPLACE INTO memory_language_cache VALUES(?,?,?)", [own.project.id, signature, String(decoding: try Wire.encode(summary), as: UTF8.self)])
      return summary
    }) ?? .unknown
  }
}
