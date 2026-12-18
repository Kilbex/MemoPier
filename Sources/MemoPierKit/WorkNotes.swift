import Darwin
import Foundation
import MemoPierWire

/// Quoted owner-side observations, separate from knowledge and its search index.
public struct WorkNote: Codable, Sendable {
  /// Notes kept per project; older ones are pruned as a newer one is stored.
  public static let capacity = 20
  public static func identifier(agent: String, session: String) -> String {
    "work_" + IO.hash(agent + ":" + session).prefix(16)
  }
  static var properties: [String: MemoryJSON] {
    func object(_ properties: [String: MemoryJSON], required: [String] = []) -> MemoryJSON {
      .object(["type": .string("object"), "properties": .object(properties), "required": .array(required.map(MemoryJSON.string)), "additionalProperties": .bool(false)])
    }
    let time: MemoryJSON = .object(["type": .string("number"), "minimum": .number(0)])
    func quote(_ limit: Int) -> MemoryJSON {
      object(["text": MemoryContracts.text(max: limit), "at": time, "more": MemoryContracts.integer(min: 0)], required: ["text"])
    }
    return ["session": object(["agent": MemoryContracts.choices(AgentHost.identifiers), "id": MemoryContracts.text(max: 128), "surface": MemoryContracts.choices(["terminal", "desktop", "ide", "unknown"]), "agent_version": MemoryContracts.text(max: 32)], required: ["agent", "id"]),
      "started": time, "last_record": time, "observed": time, "folder": MemoryContracts.text(max: 1024),
      "catch_up": .object(["type": .string("boolean")]),
      "filed_as": MemoryContracts.choices(["started_here", "changed_files_here"]),
      "branch": MemoryContracts.text(max: 100), "head": MemoryContracts.text(max: 40),
      "state": MemoryContracts.choices(["ended", "waiting", "working"]),
      "ending": object(["kind": MemoryContracts.text(max: 32), "words": MemoryContracts.text(max: 300)]),
      "first_prompt": quote(600), "last_prompt": quote(600), "last_reply": quote(12000), "recap": quote(600),
      "files": MemoryContracts.list(object(["path": MemoryContracts.text(max: 240), "git": MemoryContracts.text(max: 32)], required: ["path"]), max: 30),
      "files_total": MemoryContracts.integer(min: 0), "files_incomplete": .object(["type": .string("boolean")]),
      "git_read_at": time, "commands": object(["run": MemoryContracts.integer(min: 0), "failed": MemoryContracts.integer(min: 0)]),
      "resume": MemoryContracts.text(max: 200), "transcript": MemoryContracts.text(max: 1024), "writer": MemoryContracts.text(max: 32),
      "writer_redactions": MemoryContracts.integer("Replacements made by the owner program before cutting quoted text.", min: 0)]
  }
  public var id: String
  public var fields: MemoryJSON
  public var redactions: Int
  public var agent: String { fields["session"]?["agent"]?.string ?? "" }
  public var lastRecord: Double { fields["last_record"]?.number ?? 0 }
  public var observed: Double { fields["observed"]?.number ?? 0 }
  public var state: String { fields["state"]?.string ?? "ended" }
  public var characters: Int { ((try? Wire.encode(fields)).map { String(decoding: $0, as: UTF8.self).count }) ?? 0 }
  public var summary: MemoryJSON {
    var value: [String: MemoryJSON] = ["id": .string(id), "agent": .string(agent), "started": fields["started"] ?? .null,
      "last_record": .number(lastRecord), "observed": .number(observed), "state": .string(state),
      "characters": .number(Double(characters)), "redactions": .number(Double(redactions))]
    value["commands"] = fields["commands"]
    value["files_revision"] = .string(Self.filesRevision(fields))
    return .object(value)
  }
  /// Owner-side refresh metadata, without exposing paths or quoted content in summaries.
  /// Ignore Git's observation time/state: those are refreshed only when a note is due.
  /// Apply the same path redaction and cap as validation so long or screened paths settle.
  public static func filesRevision(_ fields: MemoryJSON) -> String {
    let files = fields["files"]?.array
    let paths = files.map { rows in rows.prefix(30).map { row in
      let screened = TextSafety.redactWithCount(row["path"]?.string ?? "").text
        .replacingOccurrences(of: "[REDACTED]", with: "[redacted]")
      return MemoryJSON.string(String(screened.prefix(240)))
    } }
    let total = files.map { max(Double($0.count), fields["files_total"]?.number ?? 0) }
      ?? fields["files_total"]?.number
    let value: MemoryJSON = .object(["paths": paths.map(MemoryJSON.array) ?? .null,
      "total": total.map(MemoryJSON.number) ?? .null,
      "incomplete": .bool(fields["files_incomplete"] == .bool(true))])
    return IO.hash(String(decoding: (try? Wire.encode(value)) ?? Data(), as: UTF8.self))
  }
  static func validate(_ input: MemoryJSON, root: String, now: Double) throws -> WorkNote {
    try Resources.requireSecretRules()
    guard (try Wire.encode(input)).count <= 1 << 20, let object = input.object else {
      throw MemoryAPIError("invalid_request", "Work note must be a bounded object")
    }
    let allowed: Set<String> = ["catch_up", "session", "started", "last_record", "observed", "folder", "filed_as", "branch", "head", "state", "ending", "first_prompt", "last_prompt", "last_reply", "recap", "files", "files_total", "files_incomplete", "git_read_at", "commands", "resume", "transcript", "writer", "writer_redactions"]
    guard Set(object.keys).isSubset(of: allowed) else { throw MemoryAPIError("invalid_request", "Unknown work-note field") }
    if let catchUp = object["catch_up"], catchUp.bool == nil { throw MemoryAPIError("invalid_request", "catch_up must be boolean") }
    var redactions = 0
    func invalid() -> MemoryAPIError { .init("invalid_request", "Work-note field has an invalid type or value") }
    func fields(_ value: MemoryJSON?, keys: Set<String>) throws -> [String: MemoryJSON] {
      guard let result = value?.object, Set(result.keys).isSubset(of: keys) else { throw invalid() }
      return result
    }
    func text(_ value: MemoryJSON?, limit: Int, required: Bool = false, singleLine: Bool = true) throws -> String? {
      guard let value else { if required { throw invalid() }; return nil }
      guard let raw = value.string else { throw invalid() }
      let redacted = TextSafety.redactWithCount(raw)
      redactions += redacted.replacements
      var cleaned = redacted.text.replacingOccurrences(of: "[REDACTED]", with: "[redacted]")
      if singleLine { cleaned = cleaned.components(separatedBy: .newlines).joined(separator: " ") }
      cleaned = cleaned.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { String($0.prefix(2_000)) }.joined(separator: "\n")
      return String(cleaned.prefix(limit))
    }
    func number(_ value: MemoryJSON?, integer: Bool = false, required: Bool = false, time: Bool = false) throws -> Double? {
      guard let value else { if required { throw invalid() }; return nil }
      guard let n = value.number, n.isFinite, n >= 0, n <= 9_007_199_254_740_991,
        !integer || n.rounded() == n, !time || n <= now + 60 else { throw invalid() }
      return n
    }
    if let count = try number(object["writer_redactions"], integer: true) {
      guard count <= 1_000_000 else { throw invalid() }
      redactions += Int(count)
    }
    let session = try fields(object["session"], keys: ["agent", "id", "surface", "agent_version"])
    let agent = try text(session["agent"], limit: 32, required: true)!
    guard AgentHost.identifiers.contains(agent) else { throw invalid() }
    let sessionID = try text(session["id"], limit: 128, required: true)!
    guard !sessionID.isEmpty else { throw invalid() }
    var source: [String: MemoryJSON] = ["agent": .string(agent), "id": .string(sessionID)]
    if let surface = try text(session["surface"], limit: 32) {
      guard ["terminal", "desktop", "ide", "unknown"].contains(surface) else { throw invalid() }
      source["surface"] = .string(surface)
    }
    if let version = try text(session["agent_version"], limit: 32) { source["agent_version"] = .string(version) }
    var output: [String: MemoryJSON] = ["session": .object(source)]
    for key in ["started", "last_record", "observed"] {
      output[key] = .number(try number(object[key], required: true, time: true)!)
    }
    guard output["started"]!.number! <= output["last_record"]!.number!, output["last_record"]!.number! <= output["observed"]!.number! + 60 else { throw invalid() }
    let folder = try text(object["folder"], limit: 1024, required: true)!
    let filedAs = try text(object["filed_as"], limit: 32, required: true)!
    guard folder.hasPrefix("/"), ["started_here", "changed_files_here"].contains(filedAs) else { throw invalid() }
    output["folder"] = .string(folder); output["filed_as"] = .string(filedAs)
    let state = try text(object["state"], limit: 32, required: true)!
    guard ["ended", "waiting", "working"].contains(state) else { throw invalid() }
    output["state"] = .string(state)
    for (key, limit) in [("branch", 100), ("head", 40), ("resume", 200), ("writer", 32), ("transcript", 1024)] {
      if let value = try text(object[key], limit: limit) {
        if key == "transcript" && !value.hasPrefix("/") { throw invalid() }
        output[key] = .string(value)
      }
    }
    if object["ending"] != nil {
      let ending = try fields(object["ending"], keys: ["kind", "words"])
      var result: [String: MemoryJSON] = [:]
      for (key, limit) in [("kind", 32), ("words", 300)] {
        if let value = try text(ending[key], limit: limit) { result[key] = .string(value) }
      }
      output["ending"] = .object(result)
    }
    for (key, limit) in [("first_prompt", 600), ("last_prompt", 600), ("last_reply", 12000), ("recap", 600)] where object[key] != nil {
      let quote = try fields(object[key], keys: ["text", "at", "more"])
      guard let raw = quote["text"]?.string else { throw invalid() }
      let more = try number(quote["more"], integer: true) ?? 0
      let redacted = TextSafety.redactQuoted(raw, truncated: more > 0)
      redactions += redacted.replacements
      let cleaned = redacted.text.replacingOccurrences(of: "[REDACTED]", with: "[redacted]")
      let value = String(cleaned.prefix(limit))
      var result: [String: MemoryJSON] = ["text": .string(value), "more": .number(more + Double(max(0, cleaned.count - value.count)))]
      if let at = try number(quote["at"], time: true) { result["at"] = .number(at) }
      output[key] = .object(result)
    }
    if let files = object["files"] {
      guard let files = files.array else { throw invalid() }
      var result: [MemoryJSON] = []
      // Validate every supplied row, including rows beyond the stored cap.
      for file in files {
        let fields = try fields(file, keys: ["path", "git"])
        guard let raw = fields["path"]?.string, !raw.hasPrefix("/"), !raw.isEmpty,
          !raw.split(separator: "/", omittingEmptySubsequences: false).contains(".."),
          !raw.contains(where: \.isNewline), TextSafety.hidden(raw).isEmpty,
          Wire.under(Wire.canonical(root + "/" + raw), Wire.canonical(root)) else { throw invalid() }
        var row: [String: MemoryJSON] = ["path": .string(try text(fields["path"], limit: 240, required: true)!)]
        if let git = try text(fields["git"], limit: 32) { row["git"] = .string(git) }
        if result.count < 30 { result.append(.object(row)) }
      }
      output["files"] = .array(result)
      output["files_total"] = .number(max(Double(files.count), try number(object["files_total"], integer: true) ?? 0))
    } else if let total = try number(object["files_total"], integer: true) { output["files_total"] = .number(total) }
    if let flag = object["files_incomplete"] {
      guard let flag = flag.bool else { throw invalid() }; output["files_incomplete"] = .bool(flag)
    }
    if filedAs == "changed_files_here", output["files"]?.array?.isEmpty != false { throw invalid() }
    if let at = try number(object["git_read_at"], time: true) { output["git_read_at"] = .number(at) }
    if object["commands"] != nil {
      let commands = try fields(object["commands"], keys: ["run", "failed"])
      var result: [String: MemoryJSON] = [:]
      for key in ["run", "failed"] {
        if let n = try number(commands[key], integer: true) { result[key] = .number(n) }
      }
      output["commands"] = .object(result)
    }
    return WorkNote(id: identifier(agent: agent, session: sessionID), fields: .object(output), redactions: redactions)
  }
}

enum WorkNoteCommand {
  static func run(_ raw: [String]) throws {
    do {
      let args = try Arguments(raw)
      guard args.words == ["worknote", "put"], args.flags.isEmpty,
        Set(args.values.keys).isSubset(of: ["--project", "--root", "--file", "--writer"]),
        args.values.values.allSatisfy({ $0.count == 1 }),
        (args.value("--project") == nil) != (args.value("--root") == nil), let file = args.value("--file") else {
        throw MemoryAPIError("invalid_request", "worknote put --root PATH --file note.json [--writer NAME]")
      }
      var note = try JSONDecoder().decode(MemoryJSON.self, from: IO.read(URL(fileURLWithPath: file), limit: 1 << 20))
      if let writer = args.value("--writer"), var fields = note.object { fields["writer"] = .string(writer); note = .object(fields) }
      let manager = ProjectManager()
      let result = try args.value("--root").map { try manager.putWorkNote(root: $0, note: note) } ?? manager.putWorkNote(args.value("--project")!, note: note)
      try MemoryCommand.emit(MemoryResponse(ok: true, result: result))
    } catch {
      try MemoryCommand.emit(MemoryResponse(ok: false, error: .wrapping(error)))
      throw MemoryCommandExit(code: 1)
    }
  }
}
