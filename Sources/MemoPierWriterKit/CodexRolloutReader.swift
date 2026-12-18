import Foundation
import MemoPierWire

struct CodexRolloutReader {
  private var userEvents = false
  private var cwd: String?
  private var replayUntil: Double?

  mutating func consume(_ row: WriterRow, into facts: inout TranscriptFacts) {
    guard let type = row["type"] as? String else { facts.incomplete = true; return }
    guard let payload = row["payload"] as? WriterRow else {
      if type == "event_msg" || type == "response_item" { facts.incomplete = true }
      return
    }
    let rowAt = Self.parseTimestamp(row["timestamp"] ?? payload["timestamp"])
    if let cutoff = replayUntil, type != "session_meta" {
      if type == "inter_agent_communication_metadata" {
        replayUntil = nil
      } else if let rowAt, rowAt <= cutoff {
        return
      } else if rowAt != nil {
        replayUntil = nil
      }
    }
    let at = facts.record(row["timestamp"] ?? payload["timestamp"])
    let id = payload["call_id"] as? String
    switch type {
    case "session_meta":
      let hasParent = (payload["parent_thread_id"] as? String).map { !$0.isEmpty } ?? false
      let subagentSource = (payload["source"] as? WriterRow)?["subagent"] != nil
        || (payload["source"] as? String)?.lowercased().contains("subagent") == true
      guard !hasParent, !subagentSource,
        payload["id"] as? String == facts.identity.id,
        let root = payload["cwd"] as? String, root.hasPrefix("/"), WriterTranscriptReader.validPath(root),
        Wire.canonical(root) == facts.identity.cwd else { facts.conflict = true; return }
      facts.version = payload["cli_version"] as? String
      facts.branch = (payload["git"] as? WriterRow)?["branch"] as? String
      let metaAt = facts.record(payload["timestamp"])
      if let forked = payload["forked_from_id"] as? String, !forked.isEmpty, let metaAt {
        replayUntil = metaAt + 2.0
      }
    case "turn_context":
      cwd = payload["cwd"] as? String
    case "response_item":
      switch payload["type"] as? String {
      case "message":
        let text = TranscriptFacts.content(payload["content"])
        if payload["role"] as? String == "assistant" {
          facts.recognized = true
          facts.answer(text, at)
        } else if payload["role"] as? String == "user", !userEvents, !text.hasPrefix("# AGENTS.md instructions") {
          facts.recognized = true
          facts.prompt(text, at)
        }
      case "function_call", "custom_tool_call":
        facts.recognized = true
        call(payload, id: id, into: &facts)
      case "function_call_output", "custom_tool_call_output":
        let output = TranscriptFacts.content(payload["output"])
        let prefix = output.prefix(512)
        let wrapper = output.hasPrefix("{") ? TranscriptFacts.object(output) : nil
        let exit = (wrapper?["metadata"] as? WriterRow)?["exit_code"] as? Int ?? wrapper?["exit_code"] as? Int
        if payload["success"] as? Bool == false || payload["is_error"] as? Bool == true
          || (exit ?? 0) != 0 || prefix.hasPrefix("apply_patch verification failed")
          || prefix.range(of: #"(?m)^Process exited with code -?[1-9]\d*"#, options: .regularExpression) != nil {
          facts.failed(id)
        }
      default: break
      }
    case "event_msg":
      // New rollouts wrap the same user turns, file changes and command
      // completions in item_completed. Both shapes can coexist in a session.
      let item = payload["type"] as? String == "item_completed" ? payload["item"] as? WriterRow : payload
      guard let item, let kind = item["type"] as? String else { facts.incomplete = true; return }
      let key = item["id"] as? String ?? id
      let status = item["status"] as? String
      switch kind {
      case "UserMessage", "user_message":
        // Unlike a response_item, the event distinguishes automated turns.
        if !userEvents {
          if !facts.afterGap { facts.first = nil }
          facts.last = nil
          userEvents = true
        }
        guard item["is_automated"] as? Bool != true else { return }
        facts.prompt(TranscriptFacts.content(item["message"] ?? item["content"]), at)
      case "AgentMessage", "agent_message":
        facts.answer(TranscriptFacts.content(item["message"] ?? item["content"]), at)
      case "task_started": facts.ending = nil
      case "task_complete":
        if let text = item["last_agent_message"] as? String { facts.answer(text, at) }
        if let error = item["error"], !(error is NSNull), (error as? String) != "" {
          Self.error(error, into: &facts)
        } else { facts.ending = "finished" }
      case "error": Self.error(item["error"] ?? item, into: &facts)
      case "turn_aborted":
        let reason = item["reason"] as? String ?? "interrupted"
        facts.ending = reason == "interrupted" ? "stopped_by_user" : "error"
      case "CommandExecution", "exec_command_end":
        guard status != "declined" else { return }
        facts.command(key)
        if status == "failed" || (item["exit_code"] as? Int ?? 0) != 0 { facts.failed(key) }
      case "FileChange", "patch_apply_end", "file_change":
        if item["success"] as? Bool == false || status == "failed" || status == "declined" {
          facts.failed(key)
          return
        }
        guard (kind != "FileChange" || status == "completed"),
          let changes = item["changes"] as? WriterRow else { facts.incomplete = true; return }
        for path in changes.keys.sorted() {
          let moved = (changes[path] as? WriterRow)?["move_path"] as? String
          facts.edit(moved ?? path, id: key, cwd: cwd)
        }
      default: return
      }
      facts.recognized = true
    default: break
    }
  }

  private static func parseTimestamp(_ value: Any?) -> Double? {
    var time = value as? Double
    if let string = value as? String, string.utf8.count <= 64 {
      time = Double(string)
        ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string))?.timeIntervalSince1970
        ?? (try? Date.ISO8601FormatStyle().parse(string))?.timeIntervalSince1970
    }
    guard var at = time, at.isFinite, at >= 0 else { return nil }
    if at > 1e11 { at /= 1000 }
    return at
  }

  private static func error(_ value: Any, into facts: inout TranscriptFacts) {
    let error = value as? WriterRow
    let info = error?["codex_error_info"]
    let code = info as? String ?? (info as? WriterRow)?.keys.first
    facts.error(code: code, text: error?["message"] as? String ?? value as? String)
  }

  private func call(_ call: WriterRow, id: String?, into facts: inout TranscriptFacts) {
    guard (call["namespace"] as? String)?.hasPrefix("mcp__") != true else { return }
    let raw = call["arguments"] ?? call["input"]
    switch call["name"] as? String {
    case "exec_command", "shell", "shell_command": facts.command(id)
    case "apply_patch":
      let args = TranscriptFacts.object(raw)
      guard let text = args?["patch"] as? String ?? args?["input"] as? String ?? raw as? String else {
        facts.incomplete = true
        return
      }
      let lines = text.split(whereSeparator: \.isNewline)
      guard lines.first == "*** Begin Patch", lines.last == "*** End Patch" else {
        facts.incomplete = true
        return
      }
      var path: String?
      for line in lines.dropFirst().dropLast() where line.hasPrefix("*** ") {
        if line == "*** End of File" { continue }
        if line.hasPrefix("*** Move to: "), path != nil {
          path = String(line.dropFirst("*** Move to: ".count))
        } else if let prefix = ["*** Add File: ", "*** Update File: ", "*** Delete File: "].first(where: line.hasPrefix) {
          if let path { facts.edit(path, id: id, cwd: cwd) }
          path = String(line.dropFirst(prefix.count))
        } else { facts.incomplete = true }
      }
      facts.edit(path, id: id, cwd: cwd)
    case "write_file", "edit_file", "create_file", "replace_file_content", "write_to_file":
      let args = TranscriptFacts.object(raw)
      let path = args?["path"] ?? args?["file_path"] ?? args?["TargetFile"]
      facts.edit(path as? String, id: id, cwd: cwd)
    case nil: facts.incomplete = true
    default: break
    }
  }
}
