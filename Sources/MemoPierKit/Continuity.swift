import Darwin
// Adapted from Kilbex/Herdway/Herdway/App/HandoffNote.swift and Core/Runtime/{LastWords,RecapReader}.swift
// @ 175bd200b34c16c12a79677932e7a1ae8f51f522. Quote-only rules, bounded reads;
// the app's SessionRecord/UI dependencies are deliberately not linked.
import Foundation
import MemoPierWire

public struct TranscriptSummary {
  public var first: (text: String, time: String)?
  public var last: (text: String, time: String)?
  public var reply: (text: String, time: String)?
  public var prompts: [(String, String)] = []
  public var files = Set<String>()
  public var failures: [String] = []
  public var openItems: [String] = []
  public var ending = "normal"
  public var bounded = false
}
public enum TranscriptReader {
  private static func forEachLine(_ data: Data, _ body: (Data) throws -> Void) rethrows {
    try data.withUnsafeBytes { bytes in
      guard let base = bytes.baseAddress else { return }
      var offset = 0
      while offset < bytes.count {
        let start = base + offset
        let end =
          memchr(start, 10, bytes.count - offset).map(UnsafeRawPointer.init)
          ?? base + bytes.count
        let length = end - start
        if length > 0 && length <= 1_048_576 {
          // Borrow only during this synchronous decode; no transcript Data
          // escapes the closure, and decoded strings own their storage.
          try body(
            Data(
              bytesNoCopy: UnsafeMutableRawPointer(mutating: start), count: length,
              deallocator: .none))
        }
        offset += length + 1
      }
    }
  }
  public static func human(_ text: String) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return !t.isEmpty
      && ![
        "<environment_context>", "<permissions instructions>", "<system-reminder>",
        "<task-notification>", "<subagent", "[Request interrupted",
        "This session is being continued", "You are running a scheduled", "Heartbeat",
        "Continue working on your active goal", "<goal_continuation>", "<automation",
      ].contains(where: t.hasPrefix)
  }
  public static func read(
    _ file: URL, vendor: String, limit: Int = 3_000_000, deadline: Date? = nil,
    includeReplies: Bool = true
  ) throws -> TranscriptSummary {
    guard limit > 0 else { throw MPError.invalid("Transcript read limit must be positive") }
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw MPError.invalid("Transcript unavailable") }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      throw MPError.refused("Transcript is not a regular file")
    }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    let size = Int(info.st_size)
    var blocks: [Data] = []
    if size > limit {
      let first = try h.read(upToCount: 64 << 10) ?? Data()
      var headEnd = 0
      if let end = first.lastIndex(of: 10) {
        blocks.append(first[...end])
        headEnd = end + 1
      }
      // The windows can overlap when a transcript only just exceeds the limit.
      // Start after the retained head, and inspect the preceding byte so a tail
      // beginning on a line boundary keeps its first complete record.
      let tailStart = max(headEnd, size - limit)
      if tailStart < size {
        try h.seek(toOffset: UInt64(tailStart - 1))
        let tail = try h.read(upToCount: size - tailStart + 1) ?? Data()
        if let firstNewline = tail.firstIndex(of: 10) {
          blocks.append(tail.dropFirst(firstNewline + 1))
        }
      }
    } else {
      blocks = [try h.read(upToCount: limit) ?? Data()]
    }
    var out = TranscriptSummary()
    out.bounded = size > limit
    var commands: [String: String] = [:]
    var hasUserEvents = false
    func addPrompt(_ text: String, _ time: String) {
      guard human(text) else { return }
      if out.first == nil { out.first = (text, time) }
      out.last = (text, time)
      out.prompts.append((text, time))
    }
    func textContent(_ value: Any?) -> String {
      if let s = value as? String { return s }
      return (value as? [[String: Any]] ?? []).filter {
        ["text", "input_text", "output_text"].contains($0["type"] as? String ?? "")
      }.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
    let decoder = JSONDecoder()
    decoder.userInfo[TranscriptRow.includeReplies] = includeReplies
    for data in blocks {
      try forEachLine(data) { line in
        if let deadline, Date() >= deadline {
          throw MPError.refused("Checkpoint deadline exceeded")
        }
        guard var o = try? decoder.decode(TranscriptRow.self, from: line).fields else {
          return
        }
        // Error descriptions are vendor-specific; preserve all their fields for
        // the usage-limit classifier instead of assuming a fixed error schema.
        if vendor == "codex", o["type"] as? String == "event_msg",
          (o["payload"] as? [String: Any])?["type"] as? String == "error",
          let raw = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        {
          o = raw
        }
        let time = o["timestamp"] as? String ?? "time unavailable"
        let type = o["type"] as? String ?? ""
        if vendor == "claude" {
          if o["forkedFrom"] != nil || o["isMeta"] as? Bool == true { return }
          let message = o["message"] as? [String: Any] ?? [:]
          let content = message["content"]
          let pieces = content as? [[String: Any]] ?? []
          if type == "user", !pieces.contains(where: { $0["type"] as? String == "tool_result" }) {
            addPrompt(textContent(content), time)
          }
          if type == "assistant" {
            let text = textContent(content)
            if o["isApiErrorMessage"] as? Bool == true {
              if text.localizedCaseInsensitiveContains("limit") { out.ending = "usage limit" }
            } else if !text.isEmpty {
              out.reply = (text, time)
            }
            for p in pieces where p["type"] as? String == "tool_use" {
              let name = p["name"] as? String ?? ""
              let input = p["input"] as? [String: Any] ?? [:]
              if name == "Bash", let id = p["id"] as? String {
                commands[id] = input["command"] as? String ?? "command unavailable"
              }
              if name == "TodoWrite" {
                out.openItems = (input["todos"] as? [[String: Any]] ?? []).filter {
                  $0["status"] as? String != "completed"
                }.compactMap { $0["content"] as? String }
              }
            }
          }
          if let result = o["toolUseResult"] as? [String: Any], result["staged"] as? Bool != true,
            result["error"] == nil,
            let file = result["filePath"] as? String
          {
            out.files.insert(file)
          }
          for p in pieces
          where p["type"] as? String == "tool_result" && p["is_error"] as? Bool == true {
            let command =
              commands[p["tool_use_id"] as? String ?? ""] ?? "command not retained in bounded tail"
            out.failures.append(
              "\(time): \(Continuity.cut(command, 140)) — \(Continuity.cut(textContent(p["content"]), 100))"
            )
          }
          if type == "system", o["subtype"] as? String == "interrupted" {
            out.ending = "interrupted"
          }
        } else {
          let p = o["payload"] as? [String: Any] ?? [:]
          let sub = p["type"] as? String ?? ""
          if type == "event_msg", sub == "user_message" {
            if !hasUserEvents {
              // Only a decoded user event establishes the authoritative stream.
              // Discard provisional response-item prompts, which duplicate it
              // and do not carry the event's automation flag.
              out.first = nil
              out.last = nil
              out.prompts.removeAll(keepingCapacity: true)
              hasUserEvents = true
            }
            if p["is_automated"] as? Bool != true {
              addPrompt(p["message"] as? String ?? "", time)
            }
          }
          if type == "response_item", sub == "message" {
            let text = textContent(p["content"])
            if p["role"] as? String == "user", !hasUserEvents { addPrompt(text, time) }
            if p["role"] as? String == "assistant", !text.isEmpty { out.reply = (text, time) }
          }
          if type == "event_msg", sub == "task_complete",
            let text = p["last_agent_message"] as? String
          {
            out.reply = (text, time)
            out.ending = "normal"
          }
          if type == "event_msg", sub == "turn_aborted" { out.ending = "interrupted" }
          if type == "event_msg", sub == "error",
            String(describing: p).localizedCaseInsensitiveContains("limit")
          {
            out.ending = "usage limit"
          }
          if type == "event_msg", ["patch_apply_end", "file_change"].contains(sub),
            p["success"] as? Bool != false
          {
            if let changes = p["changes"] as? [String: Any] { out.files.formUnion(changes.keys) }
          }
          if type == "response_item", sub == "function_call" {
            let name = p["name"] as? String ?? ""
            let raw = p["arguments"] as? String ?? "{}"
            let args =
              (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
            if ["exec_command", "shell"].contains(name), let id = p["call_id"] as? String {
              commands[id] =
                args["cmd"] as? String ?? args["command"] as? String ?? "command unavailable"
            }
            if name.hasSuffix("update_plan") {
              out.openItems = (args["plan"] as? [[String: Any]] ?? []).filter {
                $0["status"] as? String != "completed"
              }.compactMap { $0["step"] as? String }
            }
          }
          if type == "event_msg", sub == "exec_command_end", let exit = p["exit_code"] as? Int,
            exit != 0
          {
            let cmd =
              p["command"] as? String ?? (p["command"] as? [String])?.joined(separator: " ")
              ?? "command unavailable"
            out.failures.append("\(time): \(Continuity.cut(cmd, 160)) exit \(exit)")
          }
          if type == "response_item", sub == "function_call_output",
            let output = p["output"] as? String,
            let r = output.range(
              of: #"(?:exit_code[\"']?\s*:\s*|Process exited with code )([1-9]\d*)"#,
              options: .regularExpression)
          {
            out.failures.append(
              "\(time): \(Continuity.cut(commands[p["call_id"] as? String ?? ""] ?? "command unavailable", 160)) \(output[r])"
            )
          }
        }
      }
    }
    return out
  }
}
public struct HandoffPacket: Codable {
  public var workspace: String
  public var session: String
  public var vendor: String
  public var timestamp: Double
  public var text: String
  public var breadcrumb: String
  public var unfinished: Bool
}
public enum Continuity {
  private static let constraint = try? NSRegularExpression(
    pattern:
      #"(?i)\b(must|never|always|do not|only|at most|at least|no more than)\b|[≤≥]|必须|不要|不能|禁止|务必|只|至少|最多|不超过"#
  )
  static func cut(_ text: String, _ limit: Int) -> String {
    // Redact before truncation: cutting through a token may remove the suffix
    // needed to recognize a secret and otherwise expose its prefix.
    let safe = TextSafety.redact(text)
    return safe.count <= limit ? safe : String(safe.prefix(max(0, limit - 2))) + " …"
  }
  public static func packet(
    _ event: HookEvent, summary s: TranscriptSummary, gitStatus: String? = nil
  ) -> HandoffPacket? {
    guard let workspace = event.workspace else { return nil }
    let ending = event.reason.map { $0 + "; transcript: " + s.ending } ?? s.ending
    let resume =
      event.vendor == "claude"
      ? "claude --resume \(event.session)" : "codex resume \(event.session)"
    var lines = [
      "MemoPier · \(event.vendor) session \(event.session) · \(ending) · quoted from records; no generated summary"
    ]
    if let q = s.first { lines.append("First prompt (user, \(q.time)): \(cut(q.text,400))") }
    if let q = s.last, q.text != s.first?.text {
      lines.append("Last prompt (user, \(q.time)): \(cut(q.text,400))")
    }
    if let q = s.reply {
      lines.append("Last reply (\(event.vendor), \(q.time)): \(cut(q.text,800))")
    }
    if !s.files.isEmpty {
      lines.append(
        "Changed in edit records (\(s.bounded ? "bounded tail; at least " : "")\(s.files.count)): "
          + s.files.sorted().prefix(10).map { cut($0, 100) }.joined(separator: ", "))
    }
    if let gitStatus, !gitStatus.isEmpty {
      lines.append("Git now (not attributed to this session): " + cut(gitStatus, 300))
    }
    if !s.failures.isEmpty {
      lines.append("Failed commands: " + s.failures.suffix(5).joined(separator: "; "))
    }
    if !s.openItems.isEmpty {
      lines.append(
        "Open plan items: " + s.openItems.prefix(10).map { cut($0, 100) }.joined(separator: "; "))
    }
    if s.bounded {
      lines.append(
        "Transcript read bounded to first 64 KiB + last 3 MB; earlier edits/constraints may be absent."
      )
    }
    let tail = "\nResume: \(resume) · transcript: \(event.transcript ?? "unavailable")"
    let text = TextSafety.redact(
      cut(lines.joined(separator: "\n"), max(0, 3000 - tail.count)) + tail)
    let crumb = TextSafety.redact(
      cut("MemoPier · last other session: \(event.vendor) · \(ending). Resume: \(resume)", 300))
    let unfinished =
      ending.contains("limit") || ending.contains("interrupt") || !s.failures.isEmpty
      || !(gitStatus ?? "").isEmpty || !s.openItems.isEmpty
    return HandoffPacket(
      workspace: workspace, session: event.session, vendor: event.vendor,
      timestamp: event.timestamp, text: text, breadcrumb: crumb, unfinished: unfinished)
  }
  public static func checkpoint(_ event: HookEvent, locations: Locations, deadline: Date) throws {
    guard let transcript = event.transcript, let workspace = event.workspace else { return }
    guard UUID(uuidString: event.id) != nil,
      workspace.range(of: "^ws_[A-Za-z0-9-]+$", options: .regularExpression) != nil,
      ["claude", "codex"].contains(event.vendor)
    else { throw MPError.invalid("Invalid checkpoint identity") }
    let summary = try TranscriptReader.read(
      URL(fileURLWithPath: transcript), vendor: event.vendor, deadline: deadline,
      includeReplies: false)
    var lines = ["MemoPier · task pins after compaction · quoted from user prompts"]
    if let q = summary.first { lines.append("Objective (\(q.time)): " + cut(q.text, 400)) }
    var seen = Set<String>()
    var constraints: [String] = []
    prompts: for (text, time) in summary.prompts.reversed() {
      for sentence in TextSafety.redact(text).components(
        separatedBy: CharacterSet(charactersIn: "\n.!?。！？"))
      {
        let s = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        if constraint?.firstMatch(in: s, range: NSRange(location: 0, length: s.utf16.count)) != nil,
          seen.insert(s).inserted
        {
          constraints.append("\(time): " + cut(s, 200))
          if constraints.count == 8 { break prompts }
        }
      }
    }
    for c in constraints.prefix(8) where (lines.joined(separator: "\n") + c).count < 1000 {
      lines.append(c)
    }
    for item in summary.openItems where (lines.joined(separator: "\n") + item).count < 1100 {
      lines.append("Open: " + cut(item, 120))
    }
    lines.append("Changed files in read records: \(summary.files.count)")
    if let last = summary.failures.last { lines.append("Last failure: " + cut(last, 160)) }
    var text = TextSafety.redact(cut(lines.joined(separator: "\n"), 1200))
    // Checkpoints do not load BPE ranks on the 300 ms path. A rigorous byte
    // upper bound leaves headroom for framing and L1.
    while text.utf8.count > 1700 { text = String(text.dropLast()) }
    text += "\n"
    guard Date() < deadline else { return }
    let section = Section(
      id: "checkpoint_" + event.id, text: text, source: transcript,
      expires: Date().timeIntervalSince1970 + 14 * 86400, session: event.session,
      kind: "checkpoint", vendor: event.vendor, timestamp: event.timestamp)
    try IO.json(section, to: locations.file("handoffs/versions/\(section.id).json"))
    try IO.json(
      section,
      to: locations.file(
        "handoffs/\(workspace)/checkpoint-\(Wire.key(event.vendor + ":" + event.session)).json"))
  }
}
