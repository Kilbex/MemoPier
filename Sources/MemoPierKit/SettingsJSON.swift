import Foundation

/// Strict, unambiguous owner settings. Foundation accepts trailing commas and
/// chooses a different duplicate-key value from JavaScript hosts. Never edit or
/// report a connection from a document whose effective meaning is ambiguous.
enum SettingsJSON {
  /// Empty owner-created settings files are an absent object for parsing only.
  /// Journals retain the original bytes, including an empty file or whitespace.
  static func normalized(_ data: Data) -> Data {
    data.allSatisfy { [9, 10, 13, 32].contains($0) } ? Data("{}".utf8) : data
  }
  static func value(_ data: Data) throws -> MemoryJSON {
    let data = normalized(data)
    _ = try object(data)
    do { return try JSONDecoder().decode(MemoryJSON.self, from: data) }
    catch { throw invalid() }
  }
  static func object(_ data: Data) throws -> [String: Any] {
    let data = normalized(data)
    let bytes = Array(data)
    struct Frame { var object: Bool; var keys: Set<String> = []; var expectingKey: Bool }
    var stack: [Frame] = []
    var i = 0
    while i < bytes.count {
      switch bytes[i] {
      case 34:
        let start = i
        i += 1
        while i < bytes.count, bytes[i] != 34 {
          if bytes[i] == 92 { i += 1 }
          i += 1
        }
        guard i < bytes.count else { throw invalid() }
        if let frame = stack.last, frame.object, frame.expectingKey {
          let key: String
          do { key = try JSONDecoder().decode(String.self, from: Data(bytes[start...i])) }
          catch { throw invalid() }
          guard !frame.keys.contains(key) else {
            throw invalid("Settings contain a duplicate JSON key. Remove the duplicate before connecting or disconnecting.")
          }
          stack[stack.count - 1].keys.insert(key)
          stack[stack.count - 1].expectingKey = false
        }
      case 123, 91:
        guard stack.count < 64 else { throw invalid("Settings nest too deeply.") }
        stack.append(Frame(object: bytes[i] == 123, expectingKey: bytes[i] == 123))
      case 125, 93:
        guard !stack.isEmpty else { throw invalid() }
        stack.removeLast()
      case 44:
        var next = i + 1
        while next < bytes.count, [9, 10, 13, 32].contains(bytes[next]) { next += 1 }
        guard next < bytes.count, bytes[next] != 125, bytes[next] != 93 else { throw invalid() }
        if stack.last?.object == true { stack[stack.count - 1].expectingKey = true }
      default: break
      }
      i += 1
    }
    guard stack.isEmpty,
      let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw invalid() }
    return result
  }

  private static func invalid(_ message: String = "Settings are not an unambiguous JSON object.") -> MemoryAPIError {
    MemoryAPIError("configuration_conflict", message)
  }
}
