import Foundation
import MemoPierWire

/// Byte-pair merge ranks from OpenAI's tiktoken (MIT), pinned by SHA-256 in
/// tools/token-corpus.py. No model or network is used at runtime.
public final class TokenCounter {
  private struct Encoding {
    var ranks: [Data: Int]
    var pattern: NSRegularExpression
    func count(_ text: String) -> Int {
      var total = 0
      for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        guard let r = Range(match.range, in: text) else { continue }
        let bytes = Data(text[r].utf8)
        if ranks[bytes] != nil {
          total += 1
          continue
        }
        // Very long uninterrupted strings use the byte upper bound. This
        // prevents quadratic work on hostile notes and never undercounts.
        if bytes.count > 256 {
          total += bytes.count
          continue
        }
        var pieces = bytes.map { Data([$0]) }
        while pieces.count > 1 {
          var best: (Int, Int)?
          for i in 0..<(pieces.count - 1) {
            if let rank = ranks[pieces[i] + pieces[i + 1]], best == nil || rank < best!.1 {
              best = (i, rank)
            }
          }
          guard let best else { break }
          pieces[best.0].append(pieces[best.0 + 1])
          pieces.remove(at: best.0 + 1)
        }
        total += pieces.count
      }
      return total
    }
  }
  private let encodings: [Encoding]
  public init() throws {
    let cl =
      #"'(?i:[sdmt]|ll|ve|re)|[^\r\n\p{L}\p{N}]?+\p{L}++|\p{N}{1,3}+| ?[^\s\p{L}\p{N}]++[\r\n]*+|\s++$|\s*[\r\n]|\s+(?!\S)|\s"#
    let o = [
      #"[^\r\n\p{L}\p{N}]?[\p{Lu}\p{Lt}\p{Lm}\p{Lo}\p{M}]*[\p{Ll}\p{Lm}\p{Lo}\p{M}]+(?i:'s|'t|'re|'ve|'m|'ll|'d)?"#,
      #"[^\r\n\p{L}\p{N}]?[\p{Lu}\p{Lt}\p{Lm}\p{Lo}\p{M}]+[\p{Ll}\p{Lm}\p{Lo}\p{M}]*(?i:'s|'t|'re|'ve|'m|'ll|'d)?"#,
      #"\p{N}{1,3}"#, #" ?[^\s\p{L}\p{N}]+[\r\n/]*"#, #"\s*[\r\n]+"#, #"\s+(?!\S)"#, #"\s+"#,
    ].joined(separator: "|")
    encodings = try [("cl100k_base", cl), ("o200k_base", o)].map { name, pattern in
      guard
        let file = Resources.url(name, "bpe", subdirectory: "TokenizerResources")
      else {
        throw MPError.invalid(
          "Missing tokenizer resources: keep \(Resources.bundleName) beside the memopier executable")
      }
      let data = try Data(contentsOf: file)
      var cursor = 0
      var ranks: [Data: Int] = [:]
      ranks.reserveCapacity(200_000)
      while cursor + 6 <= data.count {
        let rank = (0..<4).reduce(0) { $0 | Int(data[cursor + $1]) << ($1 * 8) }
        let size = Int(data[cursor + 4]) | Int(data[cursor + 5]) << 8
        cursor += 6
        guard cursor + size <= data.count else {
          throw MPError.invalid("Corrupt tokenizer resource")
        }
        ranks[data[cursor..<(cursor + size)]] = rank
        cursor += size
      }
      guard cursor == data.count else { throw MPError.invalid("Corrupt tokenizer trailing bytes") }
      return Encoding(ranks: ranks, pattern: try NSRegularExpression(pattern: pattern))
    }
  }
  public func counts(_ text: String) -> [Int] { encodings.map { $0.count(text) } }
  public func count(_ text: String) -> Int { counts(text).max() ?? Wire.tokenBound(text) }
}
