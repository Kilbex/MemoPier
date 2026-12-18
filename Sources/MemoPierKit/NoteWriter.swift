import Darwin
import Foundation
import MemoPierWire

public enum NoteWriterStopReason: String, Codable, Sendable {
  case ownerQuit = "owner_quit"
  case install, update, other
}

private struct NoteWriterRecord: Codable {
  let writer: String
  let version: String
  let pid: Int32
  let started_at: Double
  var alive_at: Double
  var stopped_at: Double?
  var reason: NoteWriterStopReason?
  var mode: String?
  var priority: Int?
  // A pre-upgrade Herdway record has neither field. Never allow a standalone
  // writer to preempt it, even if an on-disk priority is stale.
  static func priority(for writer: String) -> Int { writer == "Herdway" ? 100 : 50 }
  var effectivePriority: Int { Self.priority(for: writer) }
  /// After a crash, force quit or power loss the record keeps its pid with no stop time.
  /// A later process holding that pid (any user's: `kill` answers EPERM) is not this
  /// writer; trusting it would refuse every relaunched Herdway and stop all notes.
  /// A reused pid belongs to a process that started after this record did.
  var running: Bool {
    guard stopped_at == nil, pid > 0 else { return false }
    switch Self.processStart(pid) {
    case .some(.some(let start)): return start <= started_at + 5
    case .some(.none): return false
    case .none: return kill(pid, 0) == 0 || errno != ESRCH
    }
  }
  /// The start time of the process with this pid: nil inside when none has it, nil
  /// outside when the kernel could not be asked. Readable for every user's process.
  static func processStart(_ pid: Int32) -> Double?? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0 else { return nil }
    guard size > 0 else { return .some(nil) }
    let start = info.kp_proc.p_starttime
    return .some(Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
  }

  func encode(to encoder: Encoder) throws {
    var fields = encoder.container(keyedBy: CodingKeys.self)
    try fields.encode(writer, forKey: .writer)
    try fields.encode(version, forKey: .version)
    try fields.encode(pid, forKey: .pid)
    try fields.encode(started_at, forKey: .started_at)
    try fields.encode(alive_at, forKey: .alive_at)
    try fields.encode(stopped_at, forKey: .stopped_at)
    try fields.encode(reason, forKey: .reason)
    try fields.encodeIfPresent(mode, forKey: .mode)
    try fields.encodeIfPresent(priority, forKey: .priority)
  }
}

struct NoteWriterStatus {
  static let herdwayPrefix = "Herdway, which writes these notes, has not been running since "
  static let standalonePrefix = "MemoPier's note writer, which writes these notes, has not been running since "
  let state: String
  let since: Double?
  var reason: NoteWriterStopReason? = nil
  var writer: String? = nil
  var mode: String? = nil
  var down: Bool { state == "stopped" || state == "gone" }
  var json: MemoryJSON {
    .object(["state": .string(state), "since": since.map(MemoryJSON.number) ?? .null])
  }
  var auditFields: [String: MemoryJSON] {
    guard down else { return [:] }
    var fields: [String: MemoryJSON] = ["writer_down": .bool(true)]
    if let reason { fields["reason"] = .string(reason.rawValue) }
    return fields
  }
  func sentence(now: Double) -> String? {
    guard down, let since else { return nil }
    let clock = DateFormatter()
    clock.locale = Locale(identifier: "en_US_POSIX")
    clock.dateFormat = "HH:mm"
    let time = clock.string(from: Date(timeIntervalSince1970: since))
    let when = "\(time) (\(WorkNoteText.age(now - since)))."
    if writer == "memopier-writer" {
      return Self.standalonePrefix + when + " Run `memopier writer enable` to resume."
    }
    return Self.herdwayPrefix + when + " A session that ended after that has no note; opening Herdway writes it."
  }
  func suffix(now: Double) -> String {
    guard down, let since else { return "" }
    if writer == "memopier-writer" {
      return " Notes stopped \(WorkNoteText.age(now - since)). Run `memopier writer enable` to resume."
    }
    return " Notes stopped \(WorkNoteText.age(now - since)); Herdway is not running."
  }
}

extension ProjectManager {
  // The separate writer uses the same configured agent homes and bounded hook
  // input as the rest of the CLI. Only MemoPierWriterKit opens transcripts.
  package var writerSessionHomes: (claudeProjects: URL, codexHome: URL) {
    // A later terminal may have different CODEX_HOME / CLAUDE_CONFIG_DIR
    // values. Honor the exact folders reviewed during setup.
    let source: Locations
    if let settings = try? writerSettings(), let environment = settings.environment {
      source = Locations(home: locations.home, data: locations.data, agentEnvironment: environment)
    } else {
      source = locations
    }
    return (ClaudeMemory.projectsDirectory(source), AgentConfiguration.codexHome(source))
  }
  package static func writerHookInput() -> MemoryJSON? { MemoryCommand.hookInput(within: 0.5) }
  package var standaloneWriterRevision: String? {
    Wire.fileIdentity(writerSettingsFile.path, trackRegularFileChanges: true)
  }

  /// An exclusion or a clear rejects the transcript without even opening
  /// worknotes.sqlite. A fresh check uses the record time before each put.
  package func standaloneWriterAllows(_ root: WorkNoteRoot, modified: Double) throws -> Bool {
    guard let policy = try load().workNotesPolicy, modified > policy.clearedTime(root) else { return false }
    return try notesAllowed(root)
  }

  /// A first put creates the database and its tables under the policy lock.
  /// A second worker must not try to inspect that half-created store.
  package func standaloneWriterSnapshots(_ roots: [WorkNoteRoot]) throws -> [String: MemoryJSON] {
    let reader = ProjectManager(locations: locations, inspectionOnly: true)
    return try reader.locked { try reader.workNoteRootStatuses(roots) }
  }

  private var writerFile: URL { directory.appendingPathComponent("note-writer.json") }

  private var writerRecord: NoteWriterRecord? {
    try? IO.decode(NoteWriterRecord.self, writerFile, limit: 4096)
  }
  package var herdwayWriterActive: Bool {
    guard let record = writerRecord, record.writer == "Herdway" else { return false }
    return record.running
  }

  /// Preserve the original lifecycle API for embedded Herdway callers.
  @discardableResult public func noteWriterStarted(writer: String, version: String, pid: Int32 = getpid(),
                                now: Double = Date().timeIntervalSince1970) throws -> Bool {
    try noteWriterStarted(writer: writer, version: version, mode: "daemon", pid: pid, now: now)
  }
  @discardableResult package func noteWriterStarted(writer: String, version: String, mode: String,
                               pid: Int32 = getpid(), now: Double = Date().timeIntervalSince1970) throws -> Bool {
    guard pid > 0, now.isFinite, now >= 0, ["daemon", "hooks"].contains(mode) else {
      throw MPError.invalid("Invalid note writer")
    }
    return try locked {
      writerIdentity = (writer, version, pid)
      let priority = NoteWriterRecord.priority(for: writer)
      if let current = writerRecord {
        if (current.pid != pid || current.writer != writer), current.running,
           current.effectivePriority >= priority { return false }
      } else if writer == "memopier-writer", try IO.mode(writerFile) != nil {
        // An unreadable lease is not permission to replace a possibly live writer.
        throw MPError.refused("Cannot verify the current note writer")
      }
      try IO.json(NoteWriterRecord(writer: writer, version: version, pid: pid, started_at: now,
        alive_at: now, mode: mode, priority: priority), to: writerFile)
      return true
    }
  }
  @discardableResult public func noteWriterAlive(now: Double = Date().timeIntervalSince1970) throws -> Bool {
    try locked {
      guard let owner = writerIdentity, owner.pid == getpid() else { return false }
      if var record = writerRecord, record.pid == owner.pid, record.writer == owner.name {
        guard record.stopped_at == nil else { return false }
        record.alive_at = now
        try IO.json(record, to: writerFile)
        return true
      }
      let mode = owner.name == "memopier-writer" ? standaloneWriterMode() ?? "daemon" : "daemon"
      return try noteWriterStarted(writer: owner.name, version: owner.version, mode: mode, pid: owner.pid, now: now)
    }
  }
  public func noteWriterStopped(reason: NoteWriterStopReason, now: Double = Date().timeIntervalSince1970) throws {
    try locked {
      var record = try IO.decode(NoteWriterRecord.self, writerFile, limit: 4096)
      guard record.pid == getpid(), record.stopped_at == nil,
            writerIdentity == nil || record.writer == writerIdentity?.name else { return }
      record.stopped_at = now
      record.reason = reason
      try IO.json(record, to: writerFile)
    }
  }
  func clearDisabledHookWriterRecord() {
    guard let record = writerRecord, record.writer == "memopier-writer", record.mode == "hooks",
          record.stopped_at == nil, !record.running else { return }
    try? FileManager.default.removeItem(at: writerFile)
  }
  func noteWriterStatus() -> NoteWriterStatus {
    let record = writerRecord
    let running = record?.running == true
    if (!running || record?.writer == "memopier-writer") && standaloneWriterMode() == "hooks" {
      return .init(state: "hooks_active", since: record?.mode == "hooks" ? record?.started_at : nil,
                   writer: "memopier-writer", mode: "hooks")
    }
    guard let record, record.pid > 0 else { return .init(state: "unknown", since: nil) }
    return .init(state: record.stopped_at != nil ? "stopped" : running ? "running" : "gone",
      since: record.stopped_at ?? (running ? record.started_at : record.alive_at),
      reason: record.reason, writer: record.writer, mode: record.mode ?? "daemon")
  }
  package func standaloneWriterStatus() -> MemoryJSON {
    let status = noteWriterStatus()
    var result = status.json.object ?? [:]
    let known = status.writer.flatMap { ["Herdway", "memopier-writer"].contains($0) ? $0 : nil }
    result["writer"] = known.map(MemoryJSON.string) ?? .null
    result["priority"] = known.map { .number(Double(NoteWriterRecord.priority(for: $0))) } ?? .null
    result["mode"] = status.mode.map { .string($0 == "hooks" ? "hooks" : "daemon") } ?? .null
    return .object(result)
  }

  /// A scan can share an active daemon's lease. Concurrent hook workers need
  /// separate session locks, but only one of them updates the lifecycle record.
  package func beginStandaloneWriterPass(mode: String, watch: Bool) throws -> Bool {
    try locked {
      guard standaloneWriterMode() == mode, try workNotesEnabled() else { return false }
      if let record = writerRecord, record.running {
        guard record.writer == "memopier-writer" else { return false }
        if record.pid != getpid() { return !watch && record.mode == mode }
        if writerIdentity != nil, record.mode == mode { return try noteWriterAlive() }
      }
      return try noteWriterStarted(writer: "memopier-writer", version: BuildInfo.version, mode: mode)
    }
  }

  /// The final lease check and the put share Herdway's lifecycle lock. Transcript
  /// parsing runs outside it. A concurrent preemption, disable, clear or changed
  /// workspace identity discards the in-flight result, including secondary copies.
  package func putStandaloneWorkNote(_ note: MemoryJSON, host: AgentHost, mode: String,
                                     launch: WorkNoteRoot, root: WorkNoteRoot, now: Double) throws -> MemoryJSON? {
    try locked {
      guard let owner = writerRecord, owner.writer == "memopier-writer", owner.mode == mode,
            owner.stopped_at == nil, standaloneWriterMode() == mode, standaloneWriterHosts().contains(host),
            let last = note["last_record"]?.number, let policy = try load().workNotesPolicy else { return nil }
      for expected in launch.path == root.path ? [launch] : [launch, root] {
        let current = try WorkNoteRoot.resolve(expected.path, home: locations.home)
        guard current.key == expected.key, current.path == expected.path, try notesAllowed(current),
              last > policy.clearedTime(current) else { return nil }
      }
      return try putWorkNote(root: root.path, note: note, now: now)
    }
  }
}
