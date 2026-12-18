import Darwin
import Foundation
import MemoPierWire

// Foundation, Darwin and CryptoKit only. No SQLite, transcript readers, network or models.
private enum Failure: Error { case invalid, io }
private let locations = Locations()
private let started = DispatchTime.now().uptimeNanoseconds

private func readFile(_ file: URL, limit: Int = 1 << 20, tail: Bool = false) throws -> Data {
  let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
  guard fd >= 0 else { throw Failure.io }
  defer { close(fd) }
  var s = stat()
  guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { throw Failure.io }
  guard tail || s.st_size <= limit else { throw Failure.invalid }
  let h = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
  if tail && s.st_size > limit { try h.seek(toOffset: UInt64(s.st_size - Int64(limit))) }
  return try h.read(upToCount: limit) ?? Data()
}
private let maxEventLineBytes = 16_384
private let maxCaptureUTF8Bytes = 8_192
private let maxSourceUTF8Bytes = 64
private let maxTranscriptUTF8Bytes = 4_096
private let maxReasonUTF8Bytes = 256

private func prefixUTF8(_ text: String, limit: Int) -> String {
  guard text.utf8.count > limit else { return text }
  var bytes = 0
  var result = String.UnicodeScalarView()
  for scalar in text.unicodeScalars {
    let size = scalar.utf8.count
    if bytes + size > limit { break }
    bytes += size
    result.append(scalar)
  }
  return String(result)
}

private func append(_ data: Data, to file: URL, durable: Bool = false) throws {
  guard data.count <= maxEventLineBytes else { throw Failure.invalid }
  let fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK, 0o600)
  guard fd >= 0 else { throw Failure.io }
  defer { close(fd) }
  var info = stat()
  guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, flock(fd, LOCK_EX | LOCK_NB) == 0
  else { throw Failure.io }
  defer { flock(fd, LOCK_UN) }
  try data.withUnsafeBytes { bytes in
    var offset = 0
    while offset < bytes.count {
      let n = write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
      if n < 0 && errno == EINTR { continue }
      guard n > 0 else { throw Failure.io }
      offset += n
    }
  }
  if durable && fsync(fd) != 0 { throw Failure.io }
}
@discardableResult private func spawn(_ arguments: [String], waitUntil: Date? = nil) -> String? {
  let sibling = Bundle.main.executableURL?
    .resolvingSymlinksInPath()
    .deletingLastPathComponent()
    .appendingPathComponent("memopier").path
  let fallback = locations.bin.appendingPathComponent("memopier").path
  guard let executable = [sibling, fallback].compactMap({ $0 }).first(where: { candidate in
    var info = stat()
    return stat(candidate, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
      && access(candidate, X_OK) == 0
  }) else { return "builder_missing" }
  var actions: posix_spawn_file_actions_t?
  var attributes: posix_spawnattr_t?
  guard posix_spawn_file_actions_init(&actions) == 0 else {
    return "spawn_initialization_failed"
  }
  defer { posix_spawn_file_actions_destroy(&actions) }
  guard posix_spawnattr_init(&attributes) == 0 else { return "spawn_initialization_failed" }
  defer { posix_spawnattr_destroy(&attributes) }
  for fd in 0...2 {
    posix_spawn_file_actions_addopen(
      &actions, Int32(fd), "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
  }
  // Vendor workers can block signals. Start the child with a clean signal mask;
  // only background builders need a new session.
  var mask = sigset_t()
  sigemptyset(&mask)
  posix_spawnattr_setsigmask(&attributes, &mask)
  posix_spawnattr_setflags(
    &attributes,
    Int16(
      POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        | (waitUntil == nil ? POSIX_SPAWN_SETSID : 0)))
  let strings = ([executable] + arguments).map { strdup($0) }
  defer { strings.forEach { free($0) } }
  let environment = ProcessInfo.processInfo.environment.map { strdup($0.key + "=" + $0.value) }
  defer { environment.forEach { free($0) } }
  var argv = strings + [nil]
  var env = environment + [nil]
  var pid: pid_t = 0
  let code = argv.withUnsafeMutableBufferPointer { args in
    env.withUnsafeMutableBufferPointer { vars in
      posix_spawn(&pid, executable, &actions, &attributes, args.baseAddress!, vars.baseAddress!)
    }
  }
  guard code == 0 else { return "spawn_error_\(code)" }
  guard let deadline = waitUntil else { return nil }
  var status: Int32 = 0
  while Date() < deadline {
    let result = waitpid(pid, &status, WNOHANG)
    if result == pid { return status == 0 ? nil : "checkpoint_child_status_\(status)" }
    if result < 0 && errno != EINTR { return "checkpoint_wait_failed" }
    usleep(1000)
  }
  kill(pid, SIGKILL)
  while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
  return "checkpoint_deadline"
}
private func sessionFile(_ vendor: String, _ session: String) -> URL {
  locations.file("events/sessions/\(Wire.key(vendor + ":" + session)).jsonl")
}
private func recent(_ vendor: String, _ session: String) -> [HookEvent] {
  guard let data = try? readFile(sessionFile(vendor, session), limit: 64 << 10, tail: true) else {
    return []
  }
  return data.split(separator: 10).compactMap {
    try? JSONDecoder().decode(HookEvent.self, from: Data($0))
  }
}
private func log(_ event: HookEvent) throws {
  var line = try Wire.encode(event)
  line.append(10)
  var timestamp = time(nil)
  var utc = tm()
  gmtime_r(&timestamp, &utc)
  var buffer = [CChar](repeating: 0, count: 11)
  strftime(&buffer, buffer.count, "%Y-%m-%d", &utc)
  let day = String(decoding: buffer.prefix(10).map { UInt8(bitPattern: $0) }, as: UTF8.self)
  do {
    try append(line, to: locations.file("events/\(day).jsonl"), durable: event.captureID != nil)
  } catch {
    // Keep the hot path nonblocking without losing a capture when another hook
    // owns the daily-log lock. The builder ingests every top-level JSONL file
    // and deduplicates by event ID, including an interrupted primary append.
    try append(
      line, to: locations.file("events/spill-\(event.id).jsonl"), durable: event.captureID != nil)
  }
  // The daily/spill receipt above is authoritative. Failure of this bounded
  // session-history cache must not suppress a durably saved capture or payload.
  try? append(line, to: sessionFile(event.vendor, event.session))
}

// Keep the selected entry immutable while checking repository boundaries.
// Mutating the optional inside its own binding crashes Swift 6.1 in Release.
private func validatedEntry(in map: PathMap, cwd: String, pathChecks: inout Int) -> PathEntry? {
  guard let known = map.resolveCanonical(cwd) else { return nil }
  if known.directoryIdentity == nil || Wire.fileIdentity(known.path) != known.directoryIdentity
    || Wire.fileIdentity(
      URL(fileURLWithPath: known.path).appendingPathComponent(".git").path,
      trackRegularFileChanges: true)
      != known.repositoryIdentity
    || (known.repositoryIdentity != nil
      && (known.gitDirectories?.path != known.path || known.gitDirectories?.isCurrent != true))
  {
    return nil
  }
  if Wire.under(locations.home.path, known.path)
    || ["/Users", "/Volumes", "/Applications", "/Library", "/System"].contains(known.path)
  {
    return nil
  }
  // Do not leak a parent's notes into a newly created, as-yet-unregistered nested repo.
  var dir = URL(fileURLWithPath: cwd)
  while dir.path != known.path && pathChecks < 50 {
    pathChecks += 1
    if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
      return nil
    }
    let parent = dir.deletingLastPathComponent()
    guard parent != dir else { return nil }
    dir = parent
  }
  guard pathChecks < 50 else { return nil }
  return known
}

private func run() throws {
  let args = Array(CommandLine.arguments.dropFirst())
  guard args.count == 1, ["claude", "codex"].contains(args[0]) else { throw Failure.invalid }
  // Read in chunks so a pipe returning a short first read cannot hide an oversized input.
  var input = Data()
  while let chunk = try FileHandle.standardInput.read(
    upToCount: min(65_536, 1_048_577 - input.count)), !chunk.isEmpty
  {
    input.append(chunk)
    guard input.count <= 1_048_576 else { throw Failure.invalid }
  }
  guard TextSafety.hasBundledSecretRules,
    let obj = try JSONSerialization.jsonObject(with: input) as? [String: Any],
    let name = obj["hook_event_name"] as? String, Wire.events.contains(name),
    let session = obj["session_id"] as? String, !session.isEmpty, session.utf8.count <= 128,
    let inputCWD = obj["cwd"] as? String, inputCWD.hasPrefix("/"), inputCWD.utf8.count <= 4096
  else { throw Failure.invalid }
  let vendor = args[0]
  let cwd = URL(fileURLWithPath: inputCWD).standardizedFileURL.resolvingSymlinksInPath().path
  guard cwd.utf8.count <= 4096 else { throw Failure.invalid }
  // Managed projects never use cached global payloads or legacy hook writes.
  if Wire.hasManagedMemoryAncestor(cwd) || Wire.isMemoryArtifact(locations.data.path) { return }
  let registry = locations.user("Library/Application Support/MemoPierControl/projects.json")
  if FileManager.default.fileExists(atPath: registry.path) {
    guard let data = try? Data(contentsOf: registry),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let projects = object["projects"] as? [[String: Any]]
    else { return }
    for project in projects {
      guard let bindings = project["bindings"] as? [[String: Any]] else { return }
      if bindings.contains(where: { ($0["path"] as? String).map { Wire.under(cwd, $0) } ?? true }) {
        return
      }
    }
  }
  let map = try JSONDecoder().decode(
    PathMap.self, from: readFile(locations.file("payloads/paths.json")))
  guard map.schema == Wire.schema else { throw Failure.invalid }
  var pathChecks = 0
  let entry = validatedEntry(in: map, cwd: cwd, pathChecks: &pathChecks)
  var event = HookEvent(vendor: vendor, event: name, session: session, cwd: cwd)
  if let versionData = try? readFile(locations.file("qualification/versions.json"), limit: 16384),
    let versions = try? JSONSerialization.jsonObject(with: versionData) as? [String: Any]
  {
    event.vendorVersion = (versions["versions"] as? [String: String])?[vendor]
    event.memoPierVersion = versions["memoPierVersion"] as? String
  }
  event.workspace = entry?.workspace
  event.source = (obj["source"] as? String).map { prefixUTF8($0, limit: maxSourceUTF8Bytes) }
  event.transcript = (obj["transcript_path"] as? String).flatMap {
    $0.utf8.count <= maxTranscriptUTF8Bytes ? $0 : nil
  }
  event.reason = (obj["reason"] as? String).map {
    prefixUTF8(String($0.prefix(100)), limit: maxReasonUTF8Bytes)
  }
  if let entry {
    let suffix = entry.workspace.dropFirst(3)
    guard entry.workspace.hasPrefix("ws_"), !suffix.isEmpty, suffix.utf8.count <= 64,
      suffix.utf8.allSatisfy({
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
      })
    else { throw Failure.invalid }
  }
  let history = recent(vendor, session)
  let previous = history.last { !$0.delivered.isEmpty }
  let state = history.last
  event.workspaceDelivered = state?.workspaceDelivered ?? false
  event.handoffDelivered = state?.handoffDelivered ?? false
  event.lastPayloadVersion = state?.lastPayloadVersion
  var response = ""
  var tokens = 0
  var needsBuild = entry == nil || ["Stop", "SessionEnd"].contains(name)
  if entry == nil { event.error = "unknown_path" }
  if name == "UserPromptSubmit", obj["is_automated"] as? Bool != true,
    obj["is_goal_continuation"] as? Bool != true,
    !["heartbeat", "goal_continuation", "automation", "internal"].contains(
      obj["source"] as? String ?? ""),
    let prompt = obj["prompt"] as? String, let capture = TextSafety.capture(prompt)
  {
    let cleaned = TextSafety.clean(capture.text)
    if TextSafety.secret(capture.text) {
      response =
        "MemoPier refused a possible secret. Store it in Keychain and remember its reference instead."
    } else if capture.text.count > 2000 || cleaned.count > 2000
      || capture.text.utf8.count > maxCaptureUTF8Bytes || cleaned.utf8.count > maxCaptureUTF8Bytes
      || cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      response = "MemoPier did not save: a memory must contain 1–2,000 visible characters."
    } else if let entry {
      let id = "mem_" + event.id
      var candidate = event
      candidate.captureID = id
      candidate.captureText = capture.text
      candidate.captureScope = capture.scope
      if ((try? Wire.encode(candidate).count) ?? Int.max) + 1 > maxEventLineBytes,
        candidate.transcript != nil
      {
        candidate.transcript = nil
      }
      if ((try? Wire.encode(candidate).count) ?? Int.max) + 1 <= maxEventLineBytes {
        event.captureID = id
        event.captureText = capture.text
        event.captureScope = capture.scope
        event.transcript = candidate.transcript
        needsBuild = true
        response =
          capture.scope == "workspace"
          ? "MemoPier queued this durably for \(entry.workspace) as \(id); both agents receive it after the builder finishes. Undo: memopier retire \(id)"
          : "MemoPier queued this broader-scope memory for review; it is not active. Run memopier review."
      } else {
        response = "MemoPier did not save: a memory must contain 1–2,000 visible characters."
      }
    } else {
      response =
        "MemoPier did not save: workspace identity is unresolved. Run memopier build --resolve <workspace>, then retry."
    }
    tokens = Wire.tokenBound(response)
  }
  let captureResponse = response
  do {
    if let entry,
      name == "SessionStart" || (name == "UserPromptSubmit" && !event.workspaceDelivered)
    {
      let payload = try JSONDecoder().decode(
        Payload.self,
        from: readFile(locations.file("payloads/\(entry.workspace)/\(vendor).json"), limit: 8 << 20)
      )
      guard payload.schema == Wire.schema, payload.workspace == entry.workspace,
        payload.headingTokens >= 0, payload.headingTokens <= payload.heading.utf8.count,
        payload.moreTokens >= 0, payload.moreTokens <= payload.more.utf8.count
      else { throw Failure.invalid }
      if payload.withheldStatementsRedacted != true { needsBuild = true }
      event.payloadVersion = payload.version
      let source = event.source ?? "startup"
      let unchangedResume =
        source == "resume"
        && (state?.lastPayloadVersion ?? previous?.payloadVersion) == payload.version
      if !unchangedResume {
        var sections: [Section] = []
        if source == "compact",
          let data = try? readFile(
            locations.file(
              "handoffs/\(entry.workspace)/checkpoint-\(Wire.key(vendor + ":" + session)).json")),
          let checkpoint = try? JSONDecoder().decode(Section.self, from: data),
          checkpoint.session == session, checkpoint.vendor == vendor
        {
          sections.append(checkpoint)
        }
        var haveHandoff = event.handoffDelivered
        for section in payload.sections {
          if section.nativeCheckouts.contains(entry.checkout) { continue }
          if section.kind == "handoff" {
            if haveHandoff || !["startup", "clear"].contains(source) || section.session == session
              || section.vendor == vendor || (section.expires ?? 0) <= Date().timeIntervalSince1970
            {
              continue
            }
            haveHandoff = true
          }
          sections.append(section)
        }
        event.withheld = payload.withheld
        var selectedCharacters = 0
        var selectedLines = 0
        var selectedSections: [Section] = []
        var sourceFolders = Set<String>()
        var checkedFolders = Set<String>()
        var absentVolumes: [String: Int] = [:]
        var statCount = pathChecks
        var existence: [String: Bool] = [:]
        func exists(_ path: String) -> Bool? {
          if let cached = existence[path] { return cached }
          guard statCount < 50 else { return nil }
          statCount += 1
          let value = FileManager.default.fileExists(atPath: path)
          existence[path] = value
          return value
        }
        var cut = 0
        let framingCharacters = response.unicodeScalars.count + payload.heading.unicodeScalars.count
        let baseTokens = tokens + payload.headingTokens + 4
        var used = baseTokens
        // Reserve a bounded summary and footer before choosing whole records.
        let reserveTokens = payload.moreTokens + 420
        for section in sections {
          guard section.tokens >= 0, section.tokens <= section.text.utf8.count,
            TextSafety.hidden(section.text).isEmpty, !TextSafety.secret(section.text)
          else { throw Failure.invalid }
          if let expires = section.expires, expires < Date().timeIntervalSince1970 {
            event.withheld[section.id] = "expired"
            continue
          }
          if section.source.hasPrefix("/Volumes/") {
            let parts = section.source.split(separator: "/")
            if parts.count > 1 {
              let volume = "/Volumes/" + parts[1]
              guard let mounted = exists(volume) else {
                event.withheld[section.id] = "validity budget exceeded"
                continue
              }
              if !mounted {
                event.withheld[section.id] = "volume not mounted"
                absentVolumes[volume, default: 0] += 1
                continue
              }
            }
          }
          var reason: String?
          for path in section.paths {
            if path.hasPrefix("/Volumes/") {
              let parts = path.split(separator: "/")
              if parts.count > 1 {
                guard let mounted = exists("/Volumes/" + parts[1]) else {
                  reason = "validity budget exceeded"
                  break
                }
                if !mounted { continue }
              }
            }
            guard let present = exists(path) else {
              reason = "validity budget exceeded"
              break
            }
            if !present {
              reason = "path missing"
              break
            }
          }
          if let reason {
            event.withheld[section.id] = reason
            continue
          }
          let folderLine = section.sourceFolder.map { "Files: " + $0 } ?? ""
          let newFolder = section.sourceFolder.map { !sourceFolders.contains($0) } ?? false
          let rawFolderTokens = section.sourceFolderTokens ?? Wire.tokenBound(folderLine)
          guard rawFolderTokens >= 0, rawFolderTokens <= folderLine.utf8.count else {
            throw Failure.invalid
          }
          if checkedFolders.insert(folderLine).inserted {
            guard TextSafety.hidden(folderLine).isEmpty, !TextSafety.secret(folderLine) else {
              throw Failure.invalid
            }
          }
          let folderTokens = newFolder ? rawFolderTokens + 2 : 0
          let sectionCharacters = section.text.unicodeScalars.count
          let folderCharacters = newFolder ? folderLine.unicodeScalars.count : 0
          let chars =
            framingCharacters + selectedCharacters + sectionCharacters
            + (newFolder ? folderCharacters + 1 : 0)
          if used + section.tokens + folderTokens + 2 + reserveTokens > 2000 || chars + 700 > 6000 {
            cut += 1
            continue
          }
          selectedCharacters += sectionCharacters + (selectedLines == 0 ? 0 : 1)
          selectedLines += 1
          if newFolder, let folder = section.sourceFolder {
            sourceFolders.insert(folder)
            selectedCharacters += folderCharacters + 1
            selectedLines += 1
          }
          selectedSections.append(section)
          used += section.tokens + folderTokens + 2
          event.delivered.append(section.id)
        }
        var summaries: [String] = []
        let stale = event.withheld.filter { ["expired", "path missing"].contains($0.value) }
        if let first = stale.keys.sorted().first {
          // Older titles can contain credential fragments that no longer match detection.
          let title =
            payload.withheldStatementsRedacted == true
            ? TextSafety.redact(payload.withheldStatements?[first] ?? "note") : "note"
          let statement = String(
            String.UnicodeScalarView(title.unicodeScalars.prefix(60)))
          summaries.append("Withheld \(stale.count) as stale: \"\(statement)\" (\(stale[first]!))")
        }
        for volume in absentVolumes.keys.sorted() {
          summaries.append("\(absentVolumes[volume]!) notes on \(volume), which is not mounted")
        }
        var summary = ""
        for line in summaries {
          let next = summary.isEmpty ? line : summary + "\n" + line
          if next.utf8.count <= 330 { summary = next }
        }
        if !selectedSections.isEmpty {
          // Select in priority order, then group by source so every filename has
          // one unambiguous Files line, paid for in the budget above.
          var rendered: [String] = []
          var emitted = Set<String>()
          for section in selectedSections {
            if let folder = section.sourceFolder {
              if emitted.insert(folder).inserted {
                rendered.append("Files: " + folder)
                rendered += selectedSections.filter { $0.sourceFolder == folder }.map(\.text)
              }
            } else {
              rendered.append(section.text)
            }
          }
          let noteCount = selectedSections.filter { $0.kind == "record" }.count
          let counts = " · \(noteCount) notes (about \(used + 80) tokens)"
          var heading = payload.heading
          if let newline = heading.firstIndex(of: "\n") {
            heading.insert(contentsOf: counts, at: newline)
          } else {
            heading += counts
          }
          used += Wire.tokenBound(counts)
          var context = heading + "\n" + rendered.joined(separator: "\n")
          if cut > 0 {
            let footer = "+\(cut) more. " + payload.more
            context += "\n" + footer
            used += payload.moreTokens + 30
          }
          if !summary.isEmpty {
            context += "\n" + summary
            used += Wire.tokenBound(summary) + 2
          }
          if !response.isEmpty { context = response + "\n" + context }
          guard Wire.fits(context, tokens: used), TextSafety.hidden(context).isEmpty,
            !TextSafety.secret(context)
          else { throw Failure.invalid }
          response = context
          tokens = used
        } else if !summary.isEmpty && response.isEmpty && Wire.fits(summary) {
          response = summary
          tokens = Wire.tokenBound(summary)
        }
      }
    }
  } catch {
    // An unavailable cache must not discard an otherwise valid explicit capture.
    response = captureResponse
    tokens = Wire.tokenBound(response)
    event.delivered = []
    event.withheld = [:]
    event.payloadVersion = nil
    event.error = "payload_unavailable_or_invalid"
    needsBuild = true
  }
  if name == "PreCompact" {
    let deadline = Date().addingTimeInterval(0.285)
    let encoded = try Wire.encode(event).base64EncodedString()
    event.error =
      spawn(
        ["checkpoint", "--event", encoded, "--deadline", String(deadline.timeIntervalSince1970)],
        waitUntil: deadline) ?? event.error
  }
  if !event.delivered.isEmpty && ["SessionStart", "UserPromptSubmit"].contains(name) {
    event.workspaceDelivered = true
    event.lastPayloadVersion = event.payloadVersion ?? event.lastPayloadVersion
  }
  event.handoffDelivered =
    event.handoffDelivered || event.delivered.contains { $0.hasPrefix("handoff_") }
  event.tokens = tokens
  event.characters = response.unicodeScalars.count
  event.elapsedMS = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
  func fitsEventLimit(_ value: HookEvent) -> Bool {
    ((try? Wire.encode(value).count) ?? Int.max) + 1 <= maxEventLineBytes
  }
  if !fitsEventLimit(event), !event.withheld.isEmpty {
    event.withheld = [:]
  }
  if !fitsEventLimit(event), name != "PreCompact", name != "Stop", event.transcript != nil {
    event.transcript = nil
  }
  if !fitsEventLimit(event), event.captureID != nil {
    event.captureID = nil
    event.captureText = nil
    event.captureScope = nil
    let refusal = "MemoPier did not save: a memory must contain 1–2,000 visible characters."
    if response == captureResponse {
      response = refusal
    } else if !captureResponse.isEmpty, response.hasPrefix(captureResponse + "\n") {
      response = refusal + "\n" + response.dropFirst(captureResponse.count + 1)
    } else {
      response = refusal
    }
    event.tokens = Wire.tokenBound(response)
    event.characters = response.unicodeScalars.count
  }
  try log(event)
  if needsBuild { spawn(["build", "--background", "--resolve", cwd]) }
  if !response.isEmpty && ["SessionStart", "UserPromptSubmit"].contains(name) {
    let result: [String: Any] = [
      "hookSpecificOutput": ["hookEventName": name, "additionalContext": response]
    ]
    var data = try JSONSerialization.data(
      withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
    data.append(10)
    try FileHandle.standardOutput.write(contentsOf: data)
  }
}
signal(SIGPIPE, SIG_IGN)
do { try run() } catch { /* fail open: no text, no block, always exit zero */  }
