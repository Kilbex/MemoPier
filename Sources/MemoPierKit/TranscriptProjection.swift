import Foundation

/// Common Codex envelopes avoid probing the unrelated Claude fields for every
/// record. Unknown envelopes retain the general projection below.
struct TranscriptRow: Decodable {
  static let includeReplies = CodingUserInfoKey(rawValue: "memopier.includeReplies")!
  var fields: [String: Any]
  private enum Key: String, CodingKey { case type, timestamp, payload }
  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    let type = try? container.decode(String.self, forKey: .type)
    if ["session_meta", "turn_context", "compacted"].contains(type) {
      fields = [:]
    } else if type == "event_msg" || type == "response_item" {
      fields = ["type": type!]
      fields["timestamp"] = try? container.decode(String.self, forKey: .timestamp)
      fields["payload"] = (try? container.decode(CodexPayload.self, forKey: .payload))?.fields
    } else {
      fields = try TranscriptProjection(from: decoder).fields
    }
  }
}

private struct CodexPayload: Decodable {
  var fields: [String: Any]
  private enum Key: String, CodingKey { case type, output, call_id, role, content }
  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    let type = try? container.decode(String.self, forKey: .type)
    switch type {
    case "function_call_output":
      fields = ["type": type!]
      fields["output"] = try? container.decode(String.self, forKey: .output)
      fields["call_id"] = try? container.decode(String.self, forKey: .call_id)
    case "message":
      fields = ["type": type!]
      let role = try? container.decode(String.self, forKey: .role)
      fields["role"] = role
      if role != "assistant" || decoder.userInfo[TranscriptRow.includeReplies] as? Bool != false {
        fields["content"] =
          (try? container.decode([TranscriptProjection].self, forKey: .content))?.map(\.fields)
          ?? (try? container.decode(String.self, forKey: .content))
      }
    case "reasoning", "token_count":
      fields = ["type": type!]
    default:
      fields = try TranscriptProjection(from: decoder).fields
    }
  }
}

/// Decode only fields consumed by the quotation reader. In particular, successful
/// tool results, reasoning, images and file bodies are never materialized. The
/// decoder still validates JSON and handles reordered keys and escaped strings.
struct TranscriptProjection: Decodable {
  var fields: [String: Any] = [:]

  private enum Key: String, CodingKey {
    case type, subtype, timestamp, role, name, id, call_id, tool_use_id
    case isMeta, isApiErrorMessage, is_error, is_automated, success, staged, exit_code
    case forkedFrom, error, payload, message, content, text, input, toolUseResult
    case arguments, output, command, last_agent_message, filePath, changes, todos, status
  }
  private struct KeysOnly: Decodable {
    struct Key: CodingKey {
      var stringValue: String
      var intValue: Int? { nil }
      init?(stringValue: String) { self.stringValue = stringValue }
      init?(intValue: Int) { return nil }
    }
    var names: [String]
    init(from decoder: Decoder) throws {
      names = try decoder.container(keyedBy: Key.self).allKeys.map(\.stringValue)
    }
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    func string(_ key: Key) -> String? {
      guard container.contains(key) else { return nil }
      return try? container.decode(String.self, forKey: key)
    }
    let type = string(.type)
    let name = string(.name)
    for key in [
      Key.type, .subtype, .timestamp, .role, .name, .id, .call_id, .tool_use_id,
      .text, .last_agent_message, .filePath, .status,
    ]
    where container.contains(key) {
      fields[key.rawValue] = string(key)
    }
    for key in [Key.isMeta, .isApiErrorMessage, .is_error, .is_automated, .success, .staged]
    where container.contains(key) {
      fields[key.rawValue] = try? container.decode(Bool.self, forKey: key)
    }
    if container.contains(.exit_code) {
      fields[Key.exit_code.rawValue] = try? container.decode(Int.self, forKey: .exit_code)
    }
    for key in [Key.forkedFrom, .error] where container.contains(key) {
      if (try? container.decodeNil(forKey: key)) == true { continue }
      if key == .error {
        if let flag = try? container.decode(Bool.self, forKey: key), !flag { continue }
        if let text = try? container.decode(String.self, forKey: key), text.isEmpty { continue }
      }
      fields[key.rawValue] = NSNull()  // Presence is the only fact the reader consumes.
    }
    for key in [Key.payload, .toolUseResult] where container.contains(key) {
      fields[key.rawValue] = (try? container.decode(Self.self, forKey: key))?.fields
    }
    if container.contains(.message) {
      fields["message"] =
        string(.message)
        ?? (try? container.decode(Self.self, forKey: .message))?.fields
    }
    if container.contains(.content), type != "tool_result" || fields["is_error"] as? Bool == true {
      fields["content"] =
        string(.content)
        ?? (try? container.decode([Self].self, forKey: .content))?.map(\.fields)
    }
    if type == "tool_use", ["Bash", "TodoWrite"].contains(name) {
      fields["input"] = (try? container.decode(Self.self, forKey: .input))?.fields
    }
    if type == "function_call",
      ["exec_command", "shell"].contains(name) || name?.hasSuffix("update_plan") == true
    {
      fields["arguments"] = string(.arguments)
    }
    if type == "function_call_output" { fields["output"] = string(.output) }
    if container.contains(.command) {
      fields["command"] =
        string(.command)
        ?? (try? container.decode([String].self, forKey: .command))
    }
    if container.contains(.changes),
      let changes = try? container.decode(KeysOnly.self, forKey: .changes)
    {
      fields["changes"] = Dictionary(uniqueKeysWithValues: changes.names.map { ($0, NSNull()) })
    }
    if container.contains(.todos) {
      fields["todos"] = (try? container.decode([Self].self, forKey: .todos))?.map(\.fields)
    }
  }
}
