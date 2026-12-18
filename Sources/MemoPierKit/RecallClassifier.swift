import Foundation
import MemoPierWire

/// Deterministic tiering on the existing lexical index. The stop list is deliberately
/// identical to floor_prototype.py; thresholds are not tuned against the pilot notes.
struct RecallClassifier {
  static let stop = Set("""
a an and are as at be but by can did do does for from had has have how i if in into is it its
me my no not of on or our should so than that the their then there these they this to was we were what when
where which who why will with would you your after before every each per about over under again still also
just only any all some more most other same such via vs using use used
""".split(whereSeparator: \.isWhitespace).map(String.init))
  let terms: [String]
  let weights: [String: Double]
  init(query: String, total: Int, frequencies: [String: Int]) {
    let all = MemorySearchTerms.terms(query)
    let filtered = all.filter { !Self.stop.contains($0) }
    let informative = filtered.filter { total < 10 || (frequencies[$0] ?? 0) * 2 <= total }
    terms = informative.isEmpty ? (filtered.isEmpty ? all : filtered) : informative
    weights = Dictionary(uniqueKeysWithValues: terms.map { term in
      let df = Double(frequencies[term] ?? 0), n = Double(total)
      return (term, log(1 + (n - df + 0.5) / (df + 0.5)))
    })
  }
  func strong(title: String, body: String) -> Bool {
    let titles = Set(MemorySearchTerms.terms(title))
    let tokens = titles.union(MemorySearchTerms.terms(body))
    let present = terms.filter(tokens.contains)
    let weight = present.reduce(0) { $0 + (weights[$1] ?? 0) }
    return !present.isEmpty && (weight >= weights.values.reduce(0, +) * 0.5
      || (present.count >= 2 && present.contains(where: titles.contains)))
  }
}

extension MemoryService {
  var elapsedMilliseconds: Double {
    Double(DispatchTime.now().uptimeNanoseconds - operationStarted) / 1_000_000
  }
  func recorded(_ record: MemoryRecord) -> Double {
    if record.provenance["claude_memory_revision"] == String(record.version),
      let modified = record.provenance["claude_memory_modified"].flatMap(Double.init) { return modified }
    return record.updated
  }
}

extension AgentSurface {
  static let weakHeading = "Weak match (shares few words with the query; probably unrelated):"
  static let captureNudge = "If you establish the answer, remember it for the next agent."
  static func tieredRecall(_ items: [MemoryJSON], query: String, matched: Int, more: Bool, languageHint: String? = nil) -> String {
    let query = singleLine(query)
    let strong = items.filter { $0["strong"] == .bool(true) }
    let weak = items.filter { $0["strong"] != .bool(true) }
    var lines: [String] = []
    if strong.isEmpty {
      lines.append(weak.isEmpty && matched == 0
        ? "No project memory matches \"\(query)\"."
        : "No project memory clearly matches \"\(query)\".")
    } else {
      lines.append("\(strong.count) project memor\(strong.count == 1 ? "y" : "ies") for \"\(query)\":")
    }
    for item in strong { lines += ["- " + header(item), "  " + singleLine(item["assertion"]?.string ?? "")] }
    if !weak.isEmpty {
      lines.append(weakHeading)
      for item in weak { lines += ["- " + header(item), "  " + singleLine(item["assertion"]?.string ?? "")] }
    }
    if matched > strong.count {
      lines.append("(\(matched - strong.count) further strong matches; refine the query or raise limit.)")
    }
    if matched == 0, let languageHint { lines.append(languageHint) }
    lines.append(strong.isEmpty ? captureNudge : "Verify before relying on these; expand(refs) shows details and evidence.")
    return lines.joined(separator: "\n")
  }
  /// References only, safe for session caches. Does not retain surrounding memory text.
  public static func references(in text: String) -> [String] {
    guard let expression = try? NSRegularExpression(pattern: #"\b(?:mem|src)_[A-Za-z0-9_-]+@[1-9][0-9]*\b"#) else { return [] }
    return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
      Range($0.range, in: text).map { String(text[$0]) }
    }
  }
  /// Negative counts mean an older or unrecognised format, never a guessed outcome.
  /// An optional store-language hint precedes the closing line; it is metadata,
  /// not a result row, and does not change strong/weak counts.
  public static func parseRecallText(_ text: String) -> (strong: Int, weak: Int, refs: [String]) {
    let refs = text.split(separator: "\n").filter { $0.hasPrefix("- mem_") }.flatMap { references(in: String($0)) }
    // An unavailable included store adds a notice after the formatted recall.
    // Recognize the formatter's complete line independently of that suffix.
    let recognised = text.split(separator: "\n").contains(Substring(captureNudge))
      || (text.contains("Verify before relying on these;") && text.range(of: #" · \d{4}-\d{2}-\d{2}(?:\n|$)"#, options: .regularExpression) != nil)
    guard recognised else { return (-1, -1, refs) }
    var strong = 0, weak = 0, inWeak = false
    for line in text.split(separator: "\n") {
      if line == Substring(weakHeading) { inWeak = true }
      if line.hasPrefix("- mem_") { if inWeak { weak += 1 } else { strong += 1 } }
    }
    return (strong, weak, refs)
  }
}

extension MemoryConnection {
  /// Optional delivery evidence is isolated from the caller's output and exit status.
  func recordEvent(_ operation: String, detail: MemoryJSON) {
    guard let projectID, !unbound else { return }
    try? withPolicy {
      guard let p = try manager.load().projects.first(where: { $0.id == projectID }) else { return }
      let store = try Store(Locations(home: locations.home, data: URL(fileURLWithPath: p.store)),
                            access: managedAccess, lockWait: manager.remainingWait)
      let service = try MemoryService(store: store, workspace: p.id, actor: actor, path: path)
      service.instanceID = instanceID
      try service.audit(operation, detail: detail)
    }
  }
}
