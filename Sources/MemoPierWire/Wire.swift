import CryptoKit
import Darwin
import Foundation

public enum Wire {
  /// Lower-case hex SHA-256. Stored keys and ids are these strings, so the output never changes.
  package static func sha256(_ data: Data) -> String {
    // From a table: `String(format:)` per byte took forty times as long as the digest itself.
    var hex: [UInt8] = []
    hex.reserveCapacity(2 * SHA256.byteCount)
    for byte in SHA256.hash(data: data) { hex.append(hexDigits[Int(byte >> 4)]); hex.append(hexDigits[Int(byte & 0x0f)]) }
    return String(decoding: hex, as: UTF8.self)
  }
  private static let hexDigits = Array("0123456789abcdef".utf8)

  public static let schema = 1
  package static let bundleName = "MemoPier_MemoPierKit.bundle"
  private final class Finder {}

  /// Use the same installed resources for secret screening and token accounting. Never
  /// search the working directory, the user's PATH, or SwiftPM's original build path.
  public static func resourceBundle() -> Bundle? { installedBundle }

  private static let installedBundle: Bundle? = {
    let own = Bundle(for: Finder.self)
    let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
    let prefix = executable?.deletingLastPathComponent()
    return resourceBundle(in: [
      Bundle.main.resourceURL, Bundle.main.bundleURL, executable,
      prefix?.appendingPathComponent("Resources"),
      prefix?.appendingPathComponent("share/memopier"),
      own.resourceURL, own.bundleURL.deletingLastPathComponent(),
    ])
  }()

  package static func resourceBundle(in directories: [URL?]) -> Bundle? {
    for case let directory? in directories {
      if let bundle = Bundle(url: directory.appendingPathComponent(bundleName)) { return bundle }
    }
    return nil
  }

  public static let maximumCharacters = 6_000
  public static let maximumTokens = 2_000
  public static let events = [
    "SessionStart", "UserPromptSubmit", "PreCompact", "Stop", "SessionEnd",
  ]
  // A byte-level BPE cannot emit more tokens than UTF-8 bytes. Unlike chars/4,
  // this bound also holds for random identifiers, rare CJK and emoji. The builder
  // may provide tighter counts; the hook never tokenizes a transcript.
  public static func tokenBound(_ text: String) -> Int { text.utf8.count }
  public static func fits(_ text: String, tokens: Int? = nil) -> Bool {
    text.unicodeScalars.count <= maximumCharacters && (tokens ?? tokenBound(text)) <= maximumTokens
  }
  public static func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
  }
  public static func key(_ value: String) -> String {
    Data(value.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
  }
  public static func canonical(_ path: String) -> String {
    // Foundation normalizes /private/var aliases only while the path exists.
    // Resolve the nearest existing ancestor so a new data/file path retains
    // exactly the same identity after it is created.
    var ancestor = URL(fileURLWithPath: path).standardizedFileURL
    var missing: [String] = []
    while !FileManager.default.fileExists(atPath: ancestor.path),
      (try? FileManager.default.destinationOfSymbolicLink(atPath: ancestor.path)) == nil
    {
      let parent = ancestor.deletingLastPathComponent()
      if parent == ancestor { break }
      missing.append(ancestor.lastPathComponent)
      ancestor = parent
    }
    var resolved = ancestor.resolvingSymlinksInPath()
    for part in missing.reversed() { resolved.appendPathComponent(part) }
    return resolved.path
  }
  public static func under(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
  }
  public static func fileIdentity(_ path: String, trackRegularFileChanges: Bool = false) -> String?
  {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    let identity =
      "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
    if trackRegularFileChanges && info.st_mode & S_IFMT == S_IFREG {
      return identity + ":\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
        + ":\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec):\(info.st_size)"
    }
    return identity
  }
}

extension Wire {
  public static func hasManagedMemoryAncestor(_ path: String) -> Bool {
    var dir = URL(fileURLWithPath: canonical(path))
    while dir.path != "/" {
      if FileManager.default.fileExists(atPath: dir.appendingPathComponent("Herdway/Memory").path)
        || FileManager.default.fileExists(
          atPath: dir.appendingPathComponent("Herdway/.memopier-managed").path)
        || FileManager.default.fileExists(atPath: dir.appendingPathComponent(".memopier/project.json").path)
        || gitCommonDirectory(dir).map({
          FileManager.default.fileExists(atPath: $0.appendingPathComponent("memopier").path)
        }) == true
      {
        return true
      }
      dir.deleteLastPathComponent()
    }
    return false
  }
  /// Hooks cannot spawn Git. Read its small worktree pointer files instead, including
  /// `commondir` for sibling worktrees. This is a refusal check, never authorization.
  public static func gitCommonDirectory(_ root: URL, canRead: (String) -> Bool = { _ in true }) -> URL? {
    var blocked = false
    func admitted(_ path: String) -> Bool {
      let allowed = canRead(path)
      if !allowed { blocked = true }
      return allowed
    }
    guard admitted(root.path) else { return nil }
    var git = root.appendingPathComponent(".git")
    var directory: ObjCBool = false
    guard admitted(git.path), FileManager.default.fileExists(atPath: git.path, isDirectory: &directory) else { return nil }
    if !directory.boolValue {
      guard let path = GitDirectories.pointer(git, relativeTo: root.path, prefix: "gitdir:", canRead: admitted) else { return nil }
      git = URL(fileURLWithPath: path)
    }
    if let path = GitDirectories.pointer(git.appendingPathComponent("commondir"), relativeTo: git.path, canRead: admitted) {
      git = URL(fileURLWithPath: path)
    }
    return !blocked && admitted(git.path) ? git : nil
  }
  /// Durable directory identity for persisted bindings. Darwin assigns `st_dev` per
  /// mount, so it changes when external volumes mount in a different order; the
  /// volume UUID, inode and birth time survive remounts and reboots. A copy or a
  /// cross-volume move still produces a new identity.
  public static func persistentIdentity(_ path: String) -> String? {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    let volume =
      (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]))?
      .volumeUUIDString ?? "dev\(info.st_dev)"
    return
      "\(volume):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
  }
  public static func isMemoryArtifact(_ path: String) -> Bool {
    let parts = URL(fileURLWithPath: canonical(path)).pathComponents
    return parts.contains(".memopier")
      || zip(parts, parts.dropFirst()).contains {
        ($0 == "Herdway" && $1 == "Memory") || ($0 == ".git" && $1 == "memopier")
      }
  }
}
public struct Locations: Sendable {
  public let home: URL
  public let data: URL
  /// GUI hosts can supply the agent locations resolved from their login shell.
  /// nil retains CLI environment lookup; an explicit dictionary is also fixture-safe.
  public let agentEnvironment: [String: String]?
  public var bin: URL { home.appendingPathComponent(".local/bin") }
  public static var currentUserHome: String {
    Wire.canonical(FileManager.default.homeDirectoryForCurrentUser.path)
  }
  public var isCurrentUserHome: Bool { home.path == Self.currentUserHome }
  public init(home: URL? = nil, data: URL? = nil, agentEnvironment: [String: String]? = nil) {
    let env = ProcessInfo.processInfo.environment
    let homeURL =
      home ?? env["MEMOPIER_HOME"].map { URL(fileURLWithPath: $0) }
      ?? FileManager.default.homeDirectoryForCurrentUser
    self.home = URL(fileURLWithPath: Wire.canonical(homeURL.path))
    let dataURL =
      data ?? env["MEMOPIER_DATA"].map { URL(fileURLWithPath: $0) }
      ?? self.home.appendingPathComponent("Library/Application Support/MemoPier")
    self.data = URL(fileURLWithPath: Wire.canonical(dataURL.path))
    self.agentEnvironment = agentEnvironment
  }
  public func file(_ relative: String) -> URL { data.appendingPathComponent(relative) }
  public func user(_ relative: String) -> URL { home.appendingPathComponent(relative) }
}

public enum TextSafety {
  private static func plainASCII(_ text: String) -> Bool {
    text.utf8.allSatisfy { (32...126).contains($0) || $0 == 10 || $0 == 9 }
  }
  public static func hidden(_ text: String) -> [String] {
    if plainASCII(text) { return [] }
    return Array(
      Set(
        text.unicodeScalars.filter {
          $0.properties.generalCategory == .format
            || ($0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t")
        }.map { String(format: "U+%04X", $0.value) })
    ).sorted()
  }
  public static func clean(_ text: String) -> String {
    if plainASCII(text) { return text }
    return String(
      String.UnicodeScalarView(
        text.unicodeScalars.filter {
          $0.properties.generalCategory != .format
            && ($0.properties.generalCategory != .control || $0 == "\n" || $0 == "\t")
        }))
  }
  private static let patterns = [
    #"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"#,
    #"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{20,})\b"#,
    #"-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----[\s\S]*?(?:-----END (?:[A-Z ]+ )?PRIVATE KEY-----|$)"#,
    #"\bBearer\s+[A-Za-z0-9._~+/=-]{16,}"#,
    // A password inside a connection string: `postgres://admin:S3cr3t@db.internal/prod`.
    #"\b[A-Za-z][A-Za-z0-9+.-]{1,30}://[^\s/:@]{1,128}:[^\s/@]{4,256}@"#,
    #"\bBasic\s+[A-Za-z0-9+/]{16,}={0,2}"#,
    // Boundary-safe fallbacks for tokens terminated by URL/JSON/prose punctuation (, ) ] } . & ? # >).
    #"(?<![A-Za-z0-9_])(?:AIza[A-Za-z0-9_-]{35}|hf_[A-Za-z]{34}|api_org_[A-Za-z]{34}|(?i:npm_[a-z0-9]{36})|(?:sk|rk)_(?:test|live|prod)_[A-Za-z0-9]{10,99}|ey[A-Za-z0-9]{17,}\.ey[A-Za-z0-9/_-]{17,}\.(?:[A-Za-z0-9/_-]{10,}={0,2})?)(?![A-Za-z0-9_])"#,
  ]
  private static let expressions = patterns.compactMap { try? NSRegularExpression(pattern: $0) }
  private struct SecretRule: Decodable {
    var id: String
    var pattern: String
  }
  /// Validate the same bytes we compile. A partial or substituted rule set must
  /// never authorize a write, even when it contains some valid expressions.
  private static let addedExpressions: [(String, NSRegularExpression)] = {
    guard let file = Wire.resourceBundle()?.url(
      forResource: "secret-rules", withExtension: "json", subdirectory: "RuleResources")
    else { return [] }
    let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return [] }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 1 << 20,
          let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 1 << 20),
          Wire.sha256(data) == "d226ab151114faf501d6c21ca0c4193923df2c30832326f5082151d91bbdbb2c"
    else { return [] }
    let rules = compileSecretRules(data)
    return rules.count == 18 ? rules : []
  }()
  package static var hasBundledSecretRules: Bool { !addedExpressions.isEmpty }
  public static var addedSecretRuleCount: Int { addedExpressions.count }
  private static let redactionExpressions = expressions + addedExpressions.map(\.1)
  static func compileSecretRules(_ data: Data?) -> [(String, NSRegularExpression)] {
    guard let data, let rules = try? JSONDecoder().decode([SecretRule].self, from: data) else { return [] }
    return rules.compactMap { rule in
      (try? NSRegularExpression(pattern: rule.pattern)).map { (rule.id, $0) }
    }
  }
  public static func addedSecretMatches(_ text: String) -> [String] {
    let visible = clean(text)
    let range = NSRange(location: 0, length: visible.utf16.count)
    return addedExpressions.compactMap { $0.1.firstMatch(in: visible, range: range) == nil ? nil : $0.0 }
  }
  // Anchor on the credential keyword first and walk back up to 48 identifier characters
  // in Swift so hyphenated payloads scan in O(N) without regex backtracking at every `-`.
  private static let credentialKeyPattern =
    #"(?im)(?:password|passwd|api[_-]?key|(?:secret[_-]?)?access[_-]?(?:key|token)|secret[_-]?key|client[_-]?secret|auth[_-]?token)[\"']?\s*[:=]\s*"#
  private static let credentialKey = try? NSRegularExpression(pattern: credentialKeyPattern)
  private static let assignmentSeparators = CharacterSet(charactersIn: ":=")
  private static func isKeyPrefixUnit(_ unit: UInt16) -> Bool {
    (48...57).contains(unit) || (65...90).contains(unit) || (97...122).contains(unit)
      || unit == 95 || unit == 45
  }
  /// Changes whenever what counts as a secret changes. A store indexed under other rules
  /// re-checks its records once, so a memory an added rule matches stops being recalled.
  public static let rulesDescription: String =
    (patterns + [credentialKeyPattern] + addedExpressions.map { $0.0 + "\u{1F}" + $0.1.pattern })
    .joined(separator: "\u{1E}")

  /// Scan assignment values as adjacent quoted/unquoted segments. Treat an
  /// unfinished quote or escape conservatively through the end of input.
  private static func credentialRanges(_ text: String, firstOnly: Bool = false) -> [NSRange] {
    guard let credentialKey, text.rangeOfCharacter(from: assignmentSeparators) != nil else { return [] }
    var units: [UInt16]?
    var ranges: [NSRange] = []
    credentialKey.enumerateMatches(in: text, range: NSRange(location: 0, length: text.utf16.count))
    {
      match, _, stop in
      guard let match else { return }
      if units == nil { units = Array(text.utf16) }
      let units = units!
      let floor = ranges.last.map(NSMaxRange) ?? 0
      guard match.range.location >= floor else { return }
      var keyStart = match.range.location
      let minStart = max(floor, keyStart - 48)
      while keyStart > minStart && isKeyPrefixUnit(units[keyStart - 1]) { keyStart -= 1 }
      let valueStart = NSMaxRange(match.range)
      let startsQuoted =
        valueStart < units.count && (units[valueStart] == 34 || units[valueStart] == 39)
      var index = valueStart
      var quote: UInt16?
      var closedQuote = false
      while index < units.count {
        let unit = units[index]
        if unit == 92 {
          // The final backslash is itself part of a truncated credential.
          index += index + 1 < units.count ? 2 : 1
          continue
        }
        if unit == quote {
          quote = nil
          closedQuote = true
        } else if quote == nil && (unit == 34 || unit == 39) {
          quote = unit
        } else if quote == nil {
          if startsQuoted && closedQuote
            && (unit == 44 || unit == 125 || unit == 93 || unit == 59)
          {
            break
          }
          if let scalar = UnicodeScalar(unit),
            CharacterSet.whitespacesAndNewlines.contains(scalar)
          {
            break
          }
        }
        index += 1
      }
      // Count literal syntax conservatively: YAML plain scalars can contain
      // quotes and backslashes that a shell would interpret as delimiters.
      let endsQuoted =
        startsQuoted && quote == nil && index > valueStart + 1
        && units[index - 1] == units[valueStart]
      let characters = index - valueStart - (startsQuoted ? 1 : 0) - (endsQuoted ? 1 : 0)
      if characters >= 4 {
        ranges.append(NSRange(location: keyStart, length: index - keyStart))
        if firstOnly { stop.pointee = true }
      }
    }
    return ranges
  }
  public static func secret(_ text: String) -> Bool {
    let visible = clean(text)
    let range = NSRange(location: 0, length: visible.utf16.count)
    return redactionExpressions.contains { $0.firstMatch(in: visible, range: range) != nil }
      || !credentialRanges(visible, firstOnly: true).isEmpty
  }
  public static func redact(_ text: String) -> String { redactWithCount(text).text }
  private static let trailingCredential = try? NSRegularExpression(pattern:
    #"\b(?:(?:AKIA|ASIA)[A-Z0-9]*|gh[pousr]_[A-Za-z0-9_./+=-]*|github_pat_[A-Za-z0-9_./+=-]*|sk-[A-Za-z0-9_./+=-]*|(?:sk|rk)_(?:test|live|prod)_[A-Za-z0-9_./+=-]*|AIza[A-Za-z0-9_./+=-]*|hf_[A-Za-z0-9_./+=-]*|api_org_[A-Za-z0-9_./+=-]*|(?i:npm_|xapp-|xoxe[.-])[A-Za-z0-9_./+=-]*|xox[bpoesra]-[A-Za-z0-9_./+=-]*|eyJ[A-Za-z0-9_./+=-]*)$|\b(?i:Bearer)\s+\S+$"#)
  /// Quoted prefixes can already have been cut by an index or another writer.
  /// Conservatively screen a provider-shaped unfinished token at the end too;
  /// this does not broaden rejection rules for knowledge saves or imports.
  public static func redactQuoted(_ text: String, truncated: Bool = false) -> (text: String, replacements: Int) {
    let redacted = redactWithCount(text)
    guard truncated, let trailingCredential else { return redacted }
    let output = NSMutableString(string: redacted.text)
    let count = trailingCredential.replaceMatches(in: output, range: NSRange(location: 0, length: output.length), withTemplate: "[REDACTED]")
    return (output as String, redacted.replacements + count)
  }
  public static func redactWithCount(_ text: String) -> (text: String, replacements: Int) {
    let output = NSMutableString(string: clean(text))
    var replacements = 0
    for expression in redactionExpressions {
      replacements += expression.replaceMatches(in: output, range: NSRange(location: 0, length: output.length), withTemplate: "[REDACTED]")
    }
    let credentials = credentialRanges(output as String)
    for range in credentials.reversed() { output.replaceCharacters(in: range, with: "[REDACTED]") }
    return (output as String, replacements + credentials.count)
  }
  public static func capture(_ prompt: String) -> (text: String, scope: String)? {
    // Only the first line, at column zero, is an instruction to capture.
    let line = prompt.components(separatedBy: .newlines).first ?? ""
    for (prefix, scope) in [
      ("remember for all projects:", "user"), ("全局记住：", "user"), ("全局记住:", "user"),
      ("remember:", "workspace"), ("记住：", "workspace"), ("记住:", "workspace"),
    ] {
      if line.lowercased().hasPrefix(prefix) {
        let text = String(prompt.dropFirst(prefix.count)).trimmingCharacters(
          in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : (text, scope)
      }
    }
    return nil
  }
}

public struct GitDirectories: Codable, Sendable, Equatable {
  public let path: String
  public let directory: String
  public let directoryIdentity: String
  public let common: String
  public let commonIdentity: String
  public let objectsIdentity: String?
  public init?(path: String, directory: String?, common: String?) {
    guard let directory, let common,
      let directoryIdentity = Wire.fileIdentity(directory),
      let commonIdentity = Wire.fileIdentity(common),
      let objectsIdentity = Wire.fileIdentity(
        URL(fileURLWithPath: common).appendingPathComponent("objects").path)
    else { return nil }
    self.path = path
    self.directory = directory
    self.directoryIdentity = directoryIdentity
    self.common = common
    self.commonIdentity = commonIdentity
    self.objectsIdentity = objectsIdentity
  }
  public var isCurrent: Bool {
    guard
      Wire.fileIdentity(directory) == directoryIdentity
        && Wire.fileIdentity(common) == commonIdentity
        && objectsIdentity != nil
        && Wire.fileIdentity(URL(fileURLWithPath: common).appendingPathComponent("objects").path)
          == objectsIdentity
    else { return false }
    let dotGit = URL(fileURLWithPath: path).appendingPathComponent(".git")
    var info = stat()
    guard stat(dotGit.path, &info) == 0 else { return false }
    let routed: String?
    if info.st_mode & S_IFMT == S_IFDIR {
      routed = Wire.canonical(dotGit.path)
    } else {
      routed = Self.pointer(dotGit, relativeTo: path, prefix: "gitdir:")
    }
    guard routed == directory else { return false }
    let commonPointer = URL(fileURLWithPath: directory).appendingPathComponent("commondir")
    if lstat(commonPointer.path, &info) == 0 {
      return Self.pointer(commonPointer, relativeTo: directory) == common
    }
    return errno == ENOENT && directory == common
  }
  fileprivate static func pointer(_ file: URL, relativeTo base: String, prefix: String = "",
                                  canRead: (String) -> Bool = { _ in true }) -> String?
  {
    guard canRead(file.path) else { return nil }
    let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4096 else {
      return nil
    }
    var buffer = [UInt8](repeating: 0, count: 4097)
    let count = read(fd, &buffer, buffer.count)
    guard count > 0, count <= 4096, let text = String(bytes: buffer.prefix(count), encoding: .utf8),
      text.hasPrefix(prefix)
    else { return nil }
    let value = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, !value.contains("\0"), !value.contains("\n") else { return nil }
    let spelled = URL(fileURLWithPath: value.hasPrefix("/") ? value : base + "/" + value).standardizedFileURL.path
    guard canRead(spelled) else { return nil }
    let canonical = Wire.canonical(spelled)
    return canRead(canonical) ? canonical : nil
  }
}

public struct PathEntry: Codable, Sendable {
  public var path: String
  public var workspace: String
  public var checkout: String
  public var directoryIdentity: String?
  public var repositoryIdentity: String?
  public var gitDirectories: GitDirectories?
  public init(
    path: String, workspace: String, checkout: String,
    directoryIdentity: String? = nil, repositoryIdentity: String? = nil,
    gitDirectories: GitDirectories? = nil
  ) {
    self.path = path
    self.workspace = workspace
    self.checkout = checkout
    self.directoryIdentity = directoryIdentity
    self.repositoryIdentity = repositoryIdentity
    self.gitDirectories = gitDirectories
  }
}
public struct PathMap: Codable, Sendable {
  public var schema = Wire.schema
  public var entries: [PathEntry] = []
  public init(entries: [PathEntry] = []) { self.entries = entries }
  public func resolve(_ cwd: String) -> PathEntry? {
    let path = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath().path
    return resolveCanonical(path)
  }
  public func resolveCanonical(_ path: String) -> PathEntry? {
    return entries.filter { Wire.under(path, $0.path) }.max { $0.path.count < $1.path.count }
  }
}
public struct Section: Codable, Sendable {
  public var id: String
  public var text: String
  public var tokens: Int
  public var source: String
  public var paths: [String]
  public var expires: Double?
  public var session: String?
  public var kind: String
  public var vendor: String?
  public var timestamp: Double?
  public var nativeCheckouts: [String] = []
  public var sourceFolder: String?
  public var sourceFolderTokens: Int?
  public init(
    id: String, text: String, source: String = "", paths: [String] = [], expires: Double? = nil,
    session: String? = nil, kind: String = "record", vendor: String? = nil, timestamp: Double? = nil
  ) {
    self.id = id
    self.text = text
    self.tokens = Wire.tokenBound(text)
    self.source = source
    self.paths = paths
    self.expires = expires
    self.session = session
    self.kind = kind
    self.vendor = vendor
    self.timestamp = timestamp
  }
}
public struct Payload: Codable, Sendable {
  public var schema = Wire.schema
  public var workspace: String
  public var version: String
  public var built: Double
  public var heading: String
  public var sections: [Section]
  public var more: String
  public var headingTokens = 0
  public var moreTokens = 0
  public var withheld: [String: String] = [:]
  public var withheldStatements: [String: String]?
  // Optional for older caches, whose titles may have been truncated before redaction.
  public var withheldStatementsRedacted: Bool?
  public init(
    workspace: String, version: String, heading: String, sections: [Section], more: String
  ) {
    self.workspace = workspace
    self.version = version
    self.built = Date().timeIntervalSince1970
    self.heading = heading
    self.sections = sections
    self.more = more
  }
}
public struct HookEvent: Codable, Sendable {
  public var id = UUID().uuidString
  public var timestamp = Date().timeIntervalSince1970
  public var vendor: String
  public var event: String
  public var session: String
  public var cwd: String
  public var workspace: String?
  public var source: String?
  public var payloadVersion: String?
  public var delivered: [String] = []
  public var withheld: [String: String] = [:]
  public var tokens = 0
  public var characters = 0
  public var elapsedMS = 0.0
  public var transcript: String?
  public var reason: String?
  public var lastPayloadVersion: String?
  public var workspaceDelivered = false
  public var handoffDelivered = false
  public var captureID: String?
  public var captureText: String?
  public var captureScope: String?
  public var error: String?
  public var vendorVersion: String?
  public var memoPierVersion: String?
  public init(vendor: String, event: String, session: String, cwd: String) {
    self.vendor = vendor
    self.event = event
    self.session = session
    self.cwd = cwd
  }
}
