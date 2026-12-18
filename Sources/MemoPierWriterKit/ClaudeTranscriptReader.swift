import Foundation

enum ClaudeTranscriptReader {
  static func consume(_ row: WriterRow, into facts: inout TranscriptFacts) {
    guard row["forkedFrom"] == nil, row["isSidechain"] as? Bool != true else { return }
    if let id = row["sessionId"] as? String, id != facts.identity.id { facts.conflict = true; return }
    guard row["isMeta"] as? Bool != true, row["isCompactSummary"] as? Bool != true else { return }
    let at = facts.record(row["timestamp"])
    facts.version = row["version"] as? String ?? facts.version
    facts.branch = row["gitBranch"] as? String ?? facts.branch
    let message = row["message"] as? WriterRow
    let pieces = message?["content"] as? [WriterRow] ?? []
    let text = TranscriptFacts.content(message?["content"])
    switch row["type"] as? String {
    case "user":
      guard message != nil else { facts.incomplete = true; return }
      facts.recognized = true
      let results = pieces.filter { $0["type"] as? String == "tool_result" || $0["tool_use_id"] != nil }
      if !results.isEmpty || row["toolUseResult"] != nil {
        let detail = row["toolUseResult"] as? WriterRow
        let rejected = detail?["staged"] as? Bool == true || (detail?["error"] != nil && !(detail?["error"] is NSNull))
        for result in results where rejected || result["is_error"] as? Bool == true {
          facts.failed(result["tool_use_id"] as? String)
        }
        // A tool result naming a file may also be a read. Only a real edit
        // result can supply an additional path when the call is outside the tail.
        let changed = ["create", "update"].contains(detail?["type"] as? String ?? "")
          || detail?["structuredPatch"] != nil || detail?["originalFile"] != nil
        if changed, !rejected, let file = detail?["filePath"] as? String,
          !results.contains(where: { $0["is_error"] as? Bool == true }) {
          facts.edit(file, id: nil, cwd: row["cwd"] as? String)
        }
      } else if text.hasPrefix("[Request interrupted by user") {
        facts.ending = "stopped_by_user"
      } else if let prompt = promptText(text) {
        facts.prompt(prompt, at)
      }
    case "assistant":
      guard message != nil else { facts.incomplete = true; return }
      facts.recognized = true
      if row["isApiErrorMessage"] as? Bool == true {
        facts.error(code: row["error"] as? String, text: text)
        return
      }
      facts.answer(text, at)
      // Only an explicit end_turn is a finished report. A tool call might be
      // the last assistant record when the session is interrupted.
      facts.ending = message?["stop_reason"] as? String == "end_turn" ? "finished" : nil
      for piece in pieces where piece["type"] as? String == "tool_use" {
        let id = piece["id"] as? String
        switch piece["name"] as? String {
        case "Bash": facts.command(id)
        case "Edit", "Write", "MultiEdit", "NotebookEdit":
          let input = piece["input"] as? WriterRow
          facts.edit(input?["file_path"] as? String ?? input?["notebook_path"] as? String,
                     id: id, cwd: row["cwd"] as? String)
        case nil: facts.incomplete = true
        default: break
        }
      }
    case "system":
      switch row["subtype"] as? String {
      case "interrupted": facts.ending = "stopped_by_user"
      case "away_summary":
        guard var recap = row["content"] as? String else { return }
        let configNote = " (disable recaps in /config)"
        if recap.hasSuffix(configNote) { recap.removeLast(configNote.count) }
        if !recap.isEmpty { facts.recap = (recap, at) }
      case "error": facts.error(code: row["error"] as? String, text: row["content"] as? String)
      default: break
      }
    default: break
    }
  }

  private static func promptText(_ text: String) -> String? {
    if !text.hasPrefix("<") { return text }
    if text.hasPrefix("<command-message>") {
      let name = tag("command-name", in: text) ?? tag("command-message", in: text)
      guard let name, !name.isEmpty else { return nil }
      let args = tag("command-args", in: text)
      let combined = [name, args].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
      return combined.isEmpty ? nil : combined
    }
    if text.hasPrefix("<pasted_content>") || text.hasPrefix("<pasted_content ") {
      let stripped = text.replacingOccurrences(of: #"</?pasted_content(?:\s+[^>]*)?>"#, with: "", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return stripped.isEmpty ? nil : stripped
    }
    return nil
  }

  private static func tag(_ name: String, in text: String) -> String? {
    guard let start = text.range(of: "<\(name)>"),
          let end = text.range(of: "</\(name)>", range: start.upperBound..<text.endIndex)
    else { return nil }
    let value = text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
  }
}
