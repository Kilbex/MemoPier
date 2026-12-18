import Foundation

struct AcceptedSentence {
  var text: String
  var acceptedAt: Double
  var paths: Set<String>
}
struct ReentryPrompt {
  var session: String  // vendor-qualified; the same UUID in two vendors is distinct
  var path: String
  var time: Double
  var text: String
}
struct ReentryReport: Codable {
  var matureSentences = 0
  var pendingSentences = 0
  var beforeReentries = 0
  var afterReentries = 0
  var reduction: Double?
  var basis =
    "Distinct vendor/session in complete 14-day windows; first pre-acceptance mention excluded"
}

enum Reentries {
  static func sentences(_ text: String) -> [String] {
    text.replacingOccurrences(of: #"(?<=[.!?。！？])\s+|\n+"#, with: "\n", options: .regularExpression)
      .components(separatedBy: "\n").map(Repeats.normalize).filter { (40...400).contains($0.count) }
  }
  static func measure(_ accepted: [AcceptedSentence], prompts: [ReentryPrompt], now: Double)
    -> ReentryReport
  {
    var result = ReentryReport()
    var seen = Set<String>()
    let prompts = prompts.filter { !Ledger.temporary($0.path) && TranscriptReader.human($0.text) }
      .map {
        ReentryPrompt(
          session: $0.session, path: $0.path, time: $0.time, text: Repeats.normalize($0.text))
      }
    for item in accepted.sorted(by: { $0.acceptedAt < $1.acceptedAt }) {
      for sentence in sentences(item.text) {
        let key = item.paths.sorted().joined(separator: "\n") + "\n" + sentence
        guard seen.insert(key).inserted else { continue }
        guard now >= item.acceptedAt + 14 * 86400 else {
          result.pendingSentences += 1
          continue
        }
        var before = Set<String>()
        var after = Set<String>()
        for prompt in prompts
        where (item.paths.isEmpty || item.paths.contains(prompt.path))
          && prompt.text.contains(sentence)
        {
          if prompt.time >= item.acceptedAt - 14 * 86400 && prompt.time < item.acceptedAt {
            before.insert(prompt.session)
          }
          if prompt.time > item.acceptedAt && prompt.time <= item.acceptedAt + 14 * 86400 {
            after.insert(prompt.session)
          }
        }
        result.matureSentences += 1
        result.beforeReentries += max(0, before.count - 1)
        result.afterReentries += after.count
      }
    }
    if result.matureSentences > 0 && result.beforeReentries > 0 {
      result.reduction = 1 - Double(result.afterReentries) / Double(result.beforeReentries)
    }
    return result
  }
}
