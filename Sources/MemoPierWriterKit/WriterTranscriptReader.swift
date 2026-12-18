import Darwin
import Foundation
import MemoPierKit
import MemoPierWire

struct TranscriptIdentity: Equatable {
  let id: String
  let cwd: String
}

struct TranscriptSession {
  let identity: TranscriptIdentity
  let fields: [String: MemoryJSON]
  /// Absolute paths until the writer has resolved, checked and partitioned the filing roots.
  let files: [String]
}

enum WriterTranscriptReader {
  private static let headBytes = 64 << 10
  private static let tailBytes = 3_000_000

  /// The scan needs a policy key before it may parse any prompts or tool calls.
  /// Project just the routing metadata from the first 64 KiB. A hook cannot override
  /// a different recorded identity, and an edit path never determines the launch root.
  private struct Header: Decodable {
    struct Meta: Decodable {
      let id: String?, cwd: String?
      let parent_thread_id: String?
      let source: MemoryJSON?
      var isSubagent: Bool {
        if let parent_thread_id, !parent_thread_id.isEmpty { return true }
        if case .object(let map) = source, map["subagent"] != nil { return true }
        if case .string(let text) = source, text.lowercased().contains("subagent") { return true }
        return false
      }
    }
    struct Copied: Decodable {}
    let type: String?
    let sessionId: String?, conversationId: String?, cwd: String?, workspacePaths: [String]?
    let isSidechain: Bool?, forkedFrom: Copied?
    let payload: Meta?
  }

  private struct Source {
    let identity: TranscriptIdentity
    let handle: FileHandle?
    let header: Data
    let size: Int
    let modified: Double
  }

  static func inspect(host: AgentHost, url: URL, hook: MemoryJSON?) throws -> TranscriptIdentity? {
    try source(host, url, hook)?.identity
  }

  private static func source(_ host: AgentHost, _ url: URL, _ hook: MemoryJSON?) throws -> Source? {
    guard url.isFileURL, validPath(url.path) else { return nil }
    let gravity = host == .antigravity
    let hookSession = hook?[gravity ? "conversationId" : "session_id"]
    guard hookSession == nil || hookSession?.string != nil,
          hook?["cwd"] == nil || hook?["cwd"]?.string != nil else { return nil }
    let hookID = hookSession?.string
    let hookPaths = hook?["workspacePaths"]?.array
    let hookCwd = hook?["cwd"]?.string.flatMap { $0.isEmpty ? nil : $0 }
    let hookRoot = hookCwd ?? (gravity && hookPaths?.count == 1 ? hookPaths?.first?.string : nil)
    let locationID = gravity ? AntigravityTranscriptReader.id(url) : nil
    let metadataOnly = gravity && hookID != nil && hookRoot != nil
      && AntigravityTranscriptReader.ending(hook?["terminationReason"]?.string) != nil
    var handle: FileHandle?, header = Data()
    var size = 0, modified = Date().timeIntervalSince1970
    var recordedID: String?, recordedRoot: String?, recordedPaths: [String]?
    var skipSubagent = false
    if url.pathExtension == "jsonl" {
      // Foundation presents /private/var and /private/tmp without /private on macOS.
      // Open through the actual directories so O_NOFOLLOW_ANY can reject all other links.
      let path = url.path
      let native = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") || path.hasPrefix("/etc/") ? "/private" + path : path
      let fd = open(native, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
      if fd >= 0 {
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == geteuid(), info.st_nlink == 1 else { return nil }
        handle = file
        size = Int(info.st_size)
        modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        header = try file.read(upToCount: min(size, headBytes)) ?? Data()
        guard header.count == min(size, headBytes) else { return nil }
        let decoder = JSONDecoder()
        lines(header) { line in
          if recordedRoot != nil, recordedID != nil { return }
          guard let row = try? decoder.decode(Header.self, from: line) else { return }
          switch host {
          case .codex:
            guard row.type == "session_meta" else { return }
            if row.payload?.isSubagent == true { skipSubagent = true; return }
            recordedID = row.payload?.id
            recordedRoot = row.payload?.cwd
          case .claudeCode:
            guard row.forkedFrom == nil, row.isSidechain != true else { return }
            recordedID = recordedID ?? row.sessionId
            recordedRoot = recordedRoot ?? row.cwd
          case .antigravity:
            recordedID = recordedID ?? row.conversationId
            recordedPaths = recordedPaths ?? row.workspacePaths
            recordedRoot = recordedRoot ?? row.cwd ?? (row.workspacePaths?.count == 1 ? row.workspacePaths?.first : nil)
          }
        }
      } else if !metadataOnly || errno != ENOENT { return nil }
    } else if !metadataOnly || url.pathExtension != "pb" {
      return nil
    }
    if skipSubagent { return nil }
    if host == .codex, recordedID == nil || recordedRoot == nil { return nil }
    guard let id = recordedID ?? hookID ?? locationID,
      id.utf8.count <= 128, id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil,
      !TextSafety.secret(id), hookID == nil || hookID == id, locationID == nil || locationID == id,
      let cwd = recordedRoot ?? hookRoot, validPath(cwd), cwd.hasPrefix("/") else { return nil }
    let canonical = Wire.canonical(cwd)
    if let hookRoot, !validPath(hookRoot) || !hookRoot.hasPrefix("/") || Wire.canonical(hookRoot) != canonical { return nil }
    if gravity {
      let declared = hookPaths?.compactMap(\.string)
      guard hook?["workspacePaths"] == nil || (hookPaths != nil && hookPaths?.count == declared?.count),
        AntigravityTranscriptReader.admits(canonical, in: declared),
        AntigravityTranscriptReader.admits(canonical, in: recordedPaths) else { return nil }
    }
    return Source(identity: TranscriptIdentity(id: id, cwd: canonical), handle: handle, header: header,
                  size: size, modified: modified)
  }

  static func read(host: AgentHost, url: URL, hook: MemoryJSON?,
                   expected: TranscriptIdentity? = nil) throws -> TranscriptSession? {
    // The path may have been replaced while the writer checked the root's policy.
    guard let source = try source(host, url, hook),
          expected == nil || source.identity == expected else { return nil }
    var facts = TranscriptFacts(identity: source.identity)
    var codex = CodexRolloutReader(), gravity = AntigravityTranscriptReader()
    func consume(_ data: Data) {
      lines(data) { line in
        guard line.count <= 1 << 20,
              let row = try? JSONSerialization.jsonObject(with: line) as? WriterRow else {
          facts.gap()
          return
        }
        switch host {
        case .claudeCode: ClaudeTranscriptReader.consume(row, into: &facts)
        case .codex: codex.consume(row, into: &facts)
        case .antigravity: gravity.consume(row, into: &facts)
        }
      }
    }
    if let file = source.handle {
      if source.size > tailBytes {
        facts.incomplete = true
        let head = source.header
        let end = head.lastIndex(of: 10).map { $0 + 1 } ?? 0
        consume(head.prefix(end))
        // Avoid double counting in overlapping windows. Include the preceding
        // byte so a tail starting on an exact newline boundary keeps its first row.
        let start = max(end, source.size - tailBytes)
        try file.seek(toOffset: UInt64(start - 1))
        let tail = try file.read(upToCount: source.size - start + 1) ?? Data()
        guard tail.count == source.size - start + 1 else { return nil }
        if let newline = tail.firstIndex(of: 10) {
          if start > end || newline > 0 { facts.gap() }
          consume(tail.dropFirst(newline + 1))
        } else { facts.gap() }
      } else {
        var data = source.header
        if data.count < source.size {
          data.append(try file.read(upToCount: source.size - data.count) ?? Data())
        }
        guard data.count == source.size else { return nil }
        consume(data)
      }
    }
    if host == .antigravity {
      facts.surface = AntigravityTranscriptReader.surface(url)
      if let ending = AntigravityTranscriptReader.ending(hook?["terminationReason"]?.string) {
        facts.ending = ending
        if ending == "error" { facts.words = hook?["error"]?.string ?? hook?["error"]?["message"]?.string }
      }
    }
    guard !facts.conflict, facts.recognized || (host == .antigravity && facts.ending != nil) else { return nil }
    if !facts.recognized { facts.incomplete = true }
    return facts.session(host, url: source.handle == nil ? nil : url, modified: source.modified)
  }

  private static func lines(_ data: Data, _ body: (Data) -> Void) {
    var start = data.startIndex
    while start < data.endIndex {
      let end = data[start...].firstIndex(of: 10) ?? data.endIndex
      if end > start { autoreleasepool { body(data[start..<end]) } }
      start = end + 1
    }
  }

  static func validPath(_ path: String) -> Bool {
    !path.isEmpty && path.utf8.count <= 1024 && !path.contains(where: \.isNewline)
      && TextSafety.hidden(path).isEmpty && !path.split(separator: "/").contains("..")
  }
}

typealias WriterRow = [String: Any]

/// Temporary projections for one bounded read. No command text, file contents,
/// thinking, tool output or unrecognized record is copied to the work note.
struct TranscriptFacts {
  let identity: TranscriptIdentity
  var recognized = false, conflict = false, incomplete = false
  var version: String?, branch: String?, surface: String?
  var ending: String? { didSet { words = nil } }
  var words: String?
  var started: Double?, lastRecord: Double?
  typealias Quote = (text: String, at: Double?)
  var first: Quote?, last: Quote?, reply: Quote?, recap: Quote?
  private(set) var afterGap = false
  private var edits: [String: Set<String>] = [:]
  private var commands = Set<String>(), failures = Set<String>()
  private var unkeyedCommands = 0

  init(identity: TranscriptIdentity) { self.identity = identity }

  mutating func gap() {
    incomplete = true
    afterGap = true
    // Retain the opening prompt but don't mislabel a quote or ending from
    // before a skipped region as the last one.
    last = nil
    reply = nil
    recap = nil
    ending = nil
  }

  mutating func record(_ value: Any?) -> Double? {
    var time = value as? Double
    if let string = value as? String, string.utf8.count <= 64 {
      time = Double(string) ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string))?.timeIntervalSince1970
        ?? (try? Date.ISO8601FormatStyle().parse(string))?.timeIntervalSince1970
    }
    guard var at = time, at.isFinite, at >= 0 else { return nil }
    if at > 1e11 { at /= 1000 }
    started = min(started ?? at, at)
    lastRecord = max(lastRecord ?? at, at)
    return at
  }

  mutating func prompt(_ text: String, _ at: Double?) {
    guard MemoPierKit.TranscriptReader.human(text) else { return }
    if !afterGap, first == nil { first = (text, at) }
    last = (text, at)
    recap = nil
    ending = nil
  }

  mutating func answer(_ text: String, _ at: Double?) {
    guard text.contains(where: { !$0.isWhitespace }) else { return }
    reply = (text, at)
  }

  static func content(_ value: Any?) -> String {
    if let text = value as? String { return text }
    return (value as? [WriterRow] ?? []).compactMap { block -> String? in
      guard let kind = (block["type"] as? String)?.lowercased(),
        ["text", "input_text", "output_text"].contains(kind)
      else { return nil }
      return block["text"] as? String
    }.joined(separator: "\n")
  }

  static func object(_ value: Any?) -> WriterRow? {
    if let row = value as? WriterRow { return row }
    guard let text = value as? String else { return nil }
    return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? WriterRow
  }

  mutating func error(code: String?, text: String?) {
    let message = (code ?? "") + " " + (text ?? "")
    ending = ["limit", "quota", "billing_error"].contains(where: message.localizedCaseInsensitiveContains)
      ? "usage_limit" : "error"
    words = text
  }

  mutating func command(_ id: String?) {
    if let id, !id.isEmpty { commands.insert(id) } else { unkeyedCommands += 1 }
  }

  mutating func failed(_ id: String?) {
    if let id, !id.isEmpty { failures.insert(id) }
  }

  mutating func edit(_ raw: String?, id: String?, cwd: String? = nil) {
    guard let raw, WriterTranscriptReader.validPath(raw), !raw.hasSuffix("/"),
          !raw.hasPrefix("~/"), !raw.contains("://") else { incomplete = true; return }
    let base = cwd ?? identity.cwd
    guard base.hasPrefix("/"), WriterTranscriptReader.validPath(base) else { incomplete = true; return }
    let path = raw.hasPrefix("/") ? raw : base + "/" + raw
    guard path.utf8.count <= 1024, (id?.utf8.count ?? 0) <= 256,
          edits.count < 500 || edits[path] != nil else { incomplete = true; return }
    edits[path, default: []].insert(id ?? "")
  }

  func session(_ host: AgentHost, url: URL?, modified: Double) -> TranscriptSession {
    var files = Set<String>(), partial = incomplete
    for (path, ids) in edits where !ids.isSubset(of: failures) {
      let resolved = Wire.canonical(path)
      // Never turn an apparent in-root edit through an escaping symlink into
      // permission to forward the conversation to an unrelated repository.
      guard !Wire.under(path, identity.cwd) || Wire.under(resolved, identity.cwd),
        WriterTranscriptReader.validPath(resolved), resolved != identity.cwd else { partial = true; continue }
      files.insert(resolved)
    }
    var session: [String: MemoryJSON] = ["agent": .string(host.rawValue), "id": .string(identity.id)]
    if let version { session["agent_version"] = .string(version) }
    if let surface { session["surface"] = .string(surface) }
    var fields: [String: MemoryJSON] = [
      "session": .object(session), "folder": .string(identity.cwd), "state": .string("ended"),
      "started": .number(started ?? modified), "last_record": .number(lastRecord ?? modified),
      "files_incomplete": .bool(partial),
    ]
    if let url { fields["transcript"] = .string(url.path) }
    if let branch { fields["branch"] = .string(branch) }
    switch host {
    case .claudeCode: fields["resume"] = .string("claude --resume " + identity.id)
    case .codex: fields["resume"] = .string("codex resume " + identity.id)
    case .antigravity: break
    }
    let count = commands.count + unkeyedCommands
    if count > 0 || (!partial && host != .antigravity) {
      fields["commands"] = .object(["run": .number(Double(count)),
        "failed": .number(Double(commands.intersection(failures).count))])
    }
    var redactions = 0
    if let ending {
      var row: [String: MemoryJSON] = ["kind": .string(ending)]
      if let words {
        let safe = TextSafety.redactQuoted(words)
        redactions += safe.replacements
        row["words"] = .string(String(safe.text.prefix(300)))
      }
      fields["ending"] = .object(row)
    }
    for (key, quote, limit) in [("first_prompt", first, 600), ("last_prompt", last, 600),
                                 ("last_reply", reply, 12_000), ("recap", recap, 600)] {
      guard let quote else { continue }
      // Screening the prefix alone would disclose credentials straddling a cut.
      let safe = TextSafety.redactQuoted(quote.text)
      redactions += safe.replacements
      var row: [String: MemoryJSON] = ["text": .string(String(safe.text.prefix(limit))),
        "more": .number(Double(max(0, safe.text.count - limit)))]
      if let at = quote.at { row["at"] = .number(at) }
      fields[key] = .object(row)
    }
    fields["writer_redactions"] = .number(Double(redactions))
    return TranscriptSession(identity: identity, fields: fields, files: files.sorted())
  }
}
