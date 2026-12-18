import Foundation
import MemoPierWire

/// JSON is the agent-facing wire format. No display strings or vendor instructions are generated.
public enum MemoryJSON: Codable, Equatable, Sendable {
  case object([String: MemoryJSON])
  case array([MemoryJSON])
  case string(String)
  case number(Double)
  case bool(Bool)
  case null

  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() {
      self = .null
    } else if let v = try? c.decode(Bool.self) {
      self = .bool(v)
    } else if let v = try? c.decode(String.self) {
      self = .string(v)
    } else if let v = try? c.decode(Double.self) {
      self = .number(v)
    } else if let v = try? c.decode([MemoryJSON].self) {
      self = .array(v)
    } else {
      self = .object(try c.decode([String: MemoryJSON].self))
    }
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .object(let v): try c.encode(v)
    case .array(let v): try c.encode(v)
    case .string(let v): try c.encode(v)
    case .number(let v): try c.encode(v)
    case .bool(let v): try c.encode(v)
    case .null: try c.encodeNil()
    }
  }
  public static func value<T: Encodable>(_ value: T) throws -> MemoryJSON {
    try JSONDecoder().decode(MemoryJSON.self, from: Wire.encode(value))
  }
  public var object: [String: MemoryJSON]? { if case .object(let v) = self { v } else { nil } }
  public var array: [MemoryJSON]? { if case .array(let v) = self { v } else { nil } }
  public var string: String? { if case .string(let v) = self { v } else { nil } }
  public var number: Double? { if case .number(let v) = self { v } else { nil } }
  public var bool: Bool? { if case .bool(let v) = self { v } else { nil } }
  public subscript(_ key: String) -> MemoryJSON? { object?[key] }
}

public struct MemoryAPIError: LocalizedError, Codable, Sendable {
  public var code: String
  public var message: String
  public var retryable: Bool
  public var details: MemoryJSON?
  public var errorDescription: String? { message + " (" + code + ")" }
  public init(
    _ code: String, _ message: String, retryable: Bool = false, details: MemoryJSON? = nil
  ) {
    self.code = code
    self.message = message
    self.retryable = retryable
    self.details = details
  }
  static func wrapping(_ error: Error) -> Self {
    if let e = error as? Self { return e }
    if let e = error as? MPError {
      switch e {
      case .lockBusy: return Self("conflict", e.description, retryable: true)
      case .conflict(let message):
        return Self(
          "conflict", message, retryable: message.contains("writer") || message.contains("locked"))
      case .refused(let message): return Self("refused", message)
      case .invalid(let message): return Self("invalid_request", message)
      }
    }
    if error is DecodingError {
      return Self("invalid_request", "Request does not match the JSON contract")
    }
    return Self("storage_error", "Memory storage operation failed")
  }
}

public struct MemoryReference: Codable, Equatable, Hashable, Sendable {
  public var kind: String
  public var id: String
  public var version: Int
  public init(kind: String = "memory", id: String, version: Int) {
    self.kind = kind
    self.id = id
    self.version = version
  }
  public var uri: String { "\(kind)/\(id)@\(version)" }
}

public struct MemorySource: Codable, Equatable, Sendable {
  public var reference: MemoryReference
  public var workspace: String
  public var content: String
  public var sha256: String
  public var origin: String?
  public var actor: String
  public var session: String?
  public var created: Double
}

public struct MemoryHandoff: Codable, Equatable, Sendable {
  public var goal: String
  public var constraints: [String]
  public var completed: [String]
  public var next: [String]
  public var questions: [String]

  /// Inspect original field values; JSON escaping can conceal credential syntax.
  var safetyText: String {
    ([goal] + constraints + completed + next + questions).joined(separator: "\n")
  }
}

struct MemoryAudit: Codable {
  var id: String = "evt_" + UUID().uuidString
  var operation: String
  var actor: String
  var session: String?
  var reference: MemoryReference?
  var evidence: [MemoryReference]
  var detail: MemoryJSON
  var timestamp: Double = Date().timeIntervalSince1970
}

public struct MemoryRequest: Codable {
  public var operation: String
  public var requestID: String?
  public var parameters: [String: MemoryJSON]
  enum CodingKeys: String, CodingKey {
    case operation
    case requestID = "request_id"
    case parameters
  }
  public init(operation: String, requestID: String? = nil, parameters: [String: MemoryJSON] = [:]) {
    self.operation = operation
    self.requestID = requestID
    self.parameters = parameters
  }
  var safeResponseID: String? {
    guard let requestID, !TextSafety.secret(requestID), TextSafety.hidden(requestID).isEmpty else {
      return nil
    }
    return requestID
  }
  public init(from decoder: Decoder) throws {
    let raw = try MemoryJSON(from: decoder)
    let p = try MemoryParameters(
      raw.object ?? [:], allowed: ["operation", "request_id", "parameters"])
    operation = try p.text("operation", required: true, max: 80)!
    requestID = try p.text("request_id", max: 160)
    if let value = raw["parameters"] {
      guard let object = value.object else {
        throw MemoryAPIError("invalid_request", "parameters must be an object")
      }
      parameters = object
    } else {
      parameters = [:]
    }
  }
}

public struct MemoryResponse: Codable {
  public var apiVersion = 1
  public var replayed: Bool?
  public var requestID: String?
  public var workspace: String?
  public var ok: Bool
  public var result: MemoryJSON?
  public var error: MemoryAPIError?
  enum CodingKeys: String, CodingKey {
    case apiVersion = "api_version"
    case requestID = "request_id"
    case workspace, ok, result, error, replayed
  }
}

struct MemoryParameters {
  let values: [String: MemoryJSON]
  init(_ values: [String: MemoryJSON], allowed: Set<String>) throws {
    let unknown = Set(values.keys).subtracting(allowed)
    guard unknown.isEmpty else {
      throw MemoryAPIError(
        "invalid_request", "Unknown parameters: " + unknown.sorted().joined(separator: ", "))
    }
    self.values = values
  }
  func text(_ key: String, required: Bool = false, max: Int = 4096, empty: Bool = false) throws
    -> String?
  {
    guard let value = values[key] else {
      if required { throw MemoryAPIError("invalid_request", "Missing \(key)") }
      return nil
    }
    // Quoted command output arrives with CRLF line ends and a file's first line with a byte-order
    // mark. Neither hides anything; both were refused, with an error that named no character.
    guard let raw = value.string, raw.utf8.count <= max else {
      throw MemoryAPIError("invalid_request", "Invalid \(key): expected text of at most \(max) bytes")
    }
    var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
    if text.unicodeScalars.first == "\u{FEFF}" { text = String(String.UnicodeScalarView(text.unicodeScalars.dropFirst())) }
    guard empty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw MemoryAPIError("invalid_request", "Invalid \(key): expected non-empty text")
    }
    let hidden = TextSafety.hidden(text)
    guard hidden.isEmpty else {
      throw MemoryAPIError(
        "invalid_request",
        "Invalid \(key): remove invisible or control characters (\(hidden.prefix(6).joined(separator: ", ")))")
    }
    return text
  }
  func integer(_ key: String, default fallback: Int? = nil, min: Int = 0, max: Int = 1_000_000)
    throws -> Int?
  {
    guard let value = values[key] else { return fallback }
    guard let n = value.number, n.isFinite, n.rounded() == n, n >= Double(min), n <= Double(max)
    else {
      throw MemoryAPIError("invalid_request", "Invalid integer \(key)")
    }
    return Int(n)
  }
  func boolean(_ key: String, default fallback: Bool = false) throws -> Bool {
    guard let value = values[key] else { return fallback }
    guard let b = value.bool else {
      throw MemoryAPIError("invalid_request", "Invalid boolean \(key)")
    }
    return b
  }
  func strings(_ key: String, maxItems: Int = 32, maxBytes: Int = 2000) throws -> [String] {
    guard let value = values[key] else { return [] }
    guard let array = value.array, array.count <= maxItems else {
      throw MemoryAPIError("invalid_request", "Invalid array \(key)")
    }
    return try array.map {
      try MemoryParameters(["item": $0], allowed: ["item"]).text(
        "item", required: true, max: maxBytes)!
    }
  }
  func references(_ key: String, required: Bool = false, max: Int = 32) throws -> [MemoryReference]
  {
    guard let value = values[key] else {
      if required { throw MemoryAPIError("invalid_request", "Missing \(key)") }
      return []
    }
    guard let array = value.array, array.count <= max else {
      throw MemoryAPIError("invalid_request", "Invalid references \(key)")
    }
    let refs = try array.map(Self.reference)
    guard Set(refs).count == refs.count else {
      throw MemoryAPIError("invalid_request", "Duplicate references in \(key)")
    }
    return refs
  }
  static func reference(_ value: MemoryJSON) throws -> MemoryReference {
    guard let object = value.object else {
      throw MemoryAPIError("invalid_request", "Reference must be an object")
    }
    let p = try Self(object, allowed: ["kind", "id", "version"])
    let kind = try p.text("kind", required: true, max: 16)!
    let id = try p.text("id", required: true, max: 100)!
    guard ["memory", "source"].contains(kind),
      id.range(of: #"^(mem|src)_[A-Za-z0-9-]{8,64}$"#, options: .regularExpression) != nil,
      id.hasPrefix(kind == "memory" ? "mem_" : "src_"),
      let version = try p.integer("version", min: 1, max: Int32.max.int)
    else { throw MemoryAPIError("invalid_request", "Invalid immutable reference") }
    return MemoryReference(kind: kind, id: id, version: version)
  }
}

extension Int32 { fileprivate var int: Int { Int(self) } }

/// A deterministic lexical projection. Bigrams give two-character Han queries recall
/// without changing canonical text, downloading dictionaries, or calling an embedding model.
enum MemorySearchTerms {
  static func terms(_ text: String) -> [String] {
    var tokens: [String] = []
    var word = ""
    var han: [Unicode.Scalar] = []
    func flushWord() {
      if !word.isEmpty {
        tokens.append(
          word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX")))
        word = ""
      }
    }
    func flushHan() {
      if han.count == 1 { tokens.append(String(han[0])) }
      if han.count >= 2 {
        for i in 0..<(han.count - 1) {
          tokens.append(String(String.UnicodeScalarView(han[i...i + 1])))
        }
      }
      han = []
    }
    for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
      if (0x3400...0x4DBF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value)
        || (0x20000...0x323AF).contains(scalar.value)
      {
        flushWord()
        han.append(scalar)
      } else if CharacterSet.alphanumerics.contains(scalar) {
        flushHan()
        word.unicodeScalars.append(scalar)
      } else {
        flushWord()
        flushHan()
      }
    }
    flushWord()
    flushHan()
    var seen = Set<String>()
    return tokens.filter { seen.insert($0).inserted }
  }
  static func projection(_ text: String) -> String {
    terms(TextSafety.clean(text)).joined(separator: " ")
  }
  static func query(_ text: String, requireAll: Bool = false) throws -> String {
    // A long question is still a question: 66 Han characters, well inside the 1,024-byte limit,
    // make more than 64 bigrams. The first 64 terms are searched; the rest were a hard error.
    let terms = Array(terms(text).prefix(64))
    guard !terms.isEmpty else {
      throw MemoryAPIError("invalid_query", "Query needs at least one searchable term")
    }
    return terms.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(
      separator: requireAll ? " AND " : " OR ")
  }
}

struct MemoryBudget {
  var maxItems: Int
  var maxBytes: Int
  var maxTokens: Int
  init(_ p: MemoryParameters) throws {
    maxItems = try p.integer("limit", default: 20, min: 1, max: 100)!
    maxBytes = try p.integer("max_bytes", default: 16_384, min: 256, max: 262_144)!
    maxTokens = try p.integer("max_tokens", default: 4000, min: 64, max: 65_536)!
  }
  static let parameters: Set<String> = ["limit", "max_bytes", "max_tokens"]
}
