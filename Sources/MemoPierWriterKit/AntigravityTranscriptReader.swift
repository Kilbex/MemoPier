import Foundation
import MemoPierWire

struct AntigravityTranscriptReader {
  private var steps = Set<Int>()
  private var pendingTools: [String?] = []
  private var nextToolIndex = 0

  /// In a multi-root window an exact match wins, otherwise the launch
  /// directory must belong to just one of the declared workspaces.
  static func admits(_ cwd: String, in workspaces: [String]?) -> Bool {
    guard let workspaces, !workspaces.isEmpty else { return true }
    guard workspaces.count <= 64,
      workspaces.allSatisfy({ $0.hasPrefix("/") && $0 != "/" && WriterTranscriptReader.validPath($0) })
    else { return false }
    let paths = workspaces.map(Wire.canonical)
    return paths.contains(cwd) || paths.filter({ Wire.under(cwd, $0) }).count == 1
  }

  static func id(_ url: URL) -> String? {
    let components = url.pathComponents
    if components.count >= 5, components[components.count - 5] == "brain" {
      return components[components.count - 4]
    }
    if url.pathExtension == "pb" { return url.deletingPathExtension().lastPathComponent }
    return nil
  }

  static func surface(_ url: URL) -> String? {
    let product = url.pathComponents.dropLast(url.pathExtension == "pb" ? 2 : 5).last
    switch product {
    case "antigravity-cli": return "terminal"
    case "antigravity": return "desktop"
    case "antigravity-ide": return "ide"
    default: return nil
    }
  }

  static func ending(_ reason: String?) -> String? {
    switch reason {
    case "NO_TOOL_CALL": "finished"
    case "MAX_TOKEN_BUDGET_EXCEEDED", "MAX_INVOCATIONS": "usage_limit"
    case "USER_CANCELED": "stopped_by_user"
    case "ERROR": "error"
    default: nil
    }
  }

  mutating func consume(_ row: WriterRow, into facts: inout TranscriptFacts) {
    if let id = row["conversationId"] as? String, id != facts.identity.id { facts.conflict = true; return }
    // A log can repeat an entire conversation from step zero.
    if let step = row["step_index"] as? Int {
      if step != steps.count && !steps.contains(step) { facts.incomplete = true }
      if !steps.insert(step).inserted { return }
    }
    let at = facts.record(row["created_at"] ?? row["timestamp"])
    let type = row["type"] as? String
    let text = TranscriptFacts.content(row["content"])
    switch type {
    case "USER_INPUT", "user":
      facts.recognized = true
      pendingTools.removeAll()
      if let start = text.range(of: "<USER_REQUEST>") {
        guard let end = text.range(of: "</USER_REQUEST>", range: start.upperBound..<text.endIndex) else { return }
        facts.prompt(text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines), at)
      } else if !text.hasPrefix("<ADDITIONAL_METADATA>") {
        facts.prompt(text, at)
      }
    case "PLANNER_RESPONSE", "assistant":
      facts.recognized = true
      facts.answer(text, at)
      facts.ending = nil
      pendingTools.removeAll()
      if let calls = row["tool_calls"] {
        guard let calls = calls as? [WriterRow] else { facts.incomplete = true; return }
        for call in calls { tool(call, into: &facts) }
      }
    case "tool_call": tool(row, into: &facts)
    default:
      let failed = ["ERROR", "CANCELED", "INVALID", "INTERRUPTED"].contains(row["status"] as? String ?? "")
        || (row["exit_code"] as? Int ?? 0) != 0
      if let id = row["tool_call_id"] as? String {
        if let index = pendingTools.firstIndex(of: id) { pendingTools.remove(at: index) }
        if failed { facts.failed(id) }
      } else if type == "GENERIC", !pendingTools.isEmpty {
        let syntheticID = pendingTools.removeFirst()
        if failed, let syntheticID { facts.failed(syntheticID) }
      }
      if row["tool_calls"] != nil || type == nil { facts.incomplete = true }
    }
    if let reason = Self.ending(row["terminationReason"] as? String) { facts.ending = reason }
  }

  private mutating func tool(_ call: WriterRow, into facts: inout TranscriptFacts) {
    guard let name = call["name"] as? String else { facts.incomplete = true; return }
    let explicitID = call["id"] as? String
    let failed = ["ERROR", "CANCELED", "INVALID", "INTERRUPTED"].contains(call["status"] as? String ?? "")
      || call["success"] as? Bool == false
    switch name {
    case "run_command":
      let id = explicitID ?? { nextToolIndex += 1; return "ag-tool-\(nextToolIndex)" }()
      facts.command(id)
      if failed { facts.failed(id) }
      pendingTools.append(id)
    case "write_to_file", "replace_file_content", "multi_replace_file_content", "write_file", "edit_file":
      guard !failed else { pendingTools.append(nil); return }
      let id = explicitID ?? { nextToolIndex += 1; return "ag-tool-\(nextToolIndex)" }()
      let args = TranscriptFacts.object(call["args"] ?? call["arguments"] ?? call["input"])
      let path = args?["TargetFile"] ?? args?["Path"] ?? args?["path"] ?? args?["file_path"]
      facts.edit(path as? String, id: id)
      pendingTools.append(id)
    default:
      pendingTools.append(nil)
    }
  }
}
