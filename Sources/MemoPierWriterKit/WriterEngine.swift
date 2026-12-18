import Foundation
import MemoPierKit
import MemoPierWire

struct WriterReport {
  let dryRun: Bool
  var status = "scanned"
  var candidates = 0, inspected = 0, planned = 0, written = 0, failures = 0, deferred = 0

  var json: MemoryJSON {
    .object(["status": .string(status), "dry_run": .bool(dryRun),
      "candidates": .number(Double(candidates)), "inspected": .number(Double(inspected)),
      "planned": .number(Double(planned)), "written": .number(Double(written)),
      "failures": .number(Double(failures)), "deferred": .number(Double(deferred))])
  }
}

/// A pass holds no registry or database lock while discovering sessions,
/// inspecting transcripts or asking Git about paths.
final class WriterEngine {
  private struct Pass {
    let now: Double
    let since: Double
    let mode: String
    let event: MemoryJSON?
    var report: WriterReport
    var puts: [String: Int] = [:]
    var gitBudget: Double
    var retryAt: Double?
  }

  let manager: ProjectManager
  private let waitUntil: (Double) throws -> Double
  private var cachedInventory: WriterInventory?
  private var writerRevision: String?
  private var settled: [String: TranscriptCandidate] = [:]
  private var policyRevision: String?

  private var inventory: WriterInventory {
    let revision = manager.standaloneWriterRevision
    if let existing = cachedInventory, revision == writerRevision {
      return existing
    }
    let fresh = WriterInventory(manager: manager)
    cachedInventory = fresh
    writerRevision = revision
    settled.removeAll()
    return fresh
  }

  init(manager: ProjectManager, waitUntil: @escaping (Double) throws -> Double = { deadline in
    let initialNow = Date().timeIntervalSince1970
    let requested = max(0, deadline - initialNow)
    let bounded = min(60, requested)
    let monotonicEnd = ProcessInfo.processInfo.systemUptime + bounded
    while true {
      let remaining = monotonicEnd - ProcessInfo.processInfo.systemUptime
      if remaining <= 0 { break }
      Thread.sleep(forTimeInterval: remaining)
    }
    let current = Date().timeIntervalSince1970
    return requested <= 60 ? max(deadline, current) : current
  }) {
    self.manager = manager
    self.waitUntil = waitUntil
  }

  func scan(hours: Int = 72, dryRun: Bool = false, watch: Bool = false,
            now: Double = Date().timeIntervalSince1970) throws -> WriterReport {
    try run(hours: hours, dryRun: dryRun, watch: watch, now: now, hook: nil)
  }

  func capture(host: AgentHost, event: MemoryJSON, now: Double = Date().timeIntervalSince1970) throws -> WriterReport {
    try run(hours: 72, dryRun: false, watch: false, now: now, hook: (host, event))
  }

  private func run(hours: Int, dryRun: Bool, watch: Bool, now: Double,
                   hook: (AgentHost, MemoryJSON)?) throws -> WriterReport {
    var report = WriterReport(dryRun: dryRun)
    guard let mode = manager.standaloneWriterMode(), !watch || mode == "daemon" else {
      report.status = "disabled"
      return report
    }
    let hosts = manager.standaloneWriterHosts()
    if let hook, !hosts.contains(hook.0) { report.status = "disabled"; return report }
    guard try manager.workNotesEnabled() else { report.status = "off"; return report }
    if manager.herdwayWriterActive { report.status = "yielded"; return report }
    guard TextSafety.hasBundledSecretRules else {
      throw MPError.refused("Secret screening rules are unavailable. Reinstall MemoPier.")
    }
    let since = now - Double(min(72, max(1, hours))) * 3600
    let candidates: [TranscriptCandidate]
    if let (host, event) = hook {
      guard let item = inventory.candidate(host: host, event: event, now: now), item.modified >= since else { return report }
      candidates = [item]
    } else {
      candidates = []
    }
    if !dryRun, try !manager.beginStandaloneWriterPass(mode: mode, watch: watch) {
      report.status = "yielded"
      return report
    }

    var pass = Pass(now: now, since: since, mode: mode, event: hook?.1, report: report, gitBudget: dryRun ? 0 : 3)
    let items = hook == nil ? inventory.discover(hosts: hosts, since: since) : candidates
    pass.report.candidates = items.count
    if watch {
      let projectsRevision = Wire.fileIdentity(manager.directory.appendingPathComponent("projects.json").path,
                                               trackRegularFileChanges: true) ?? ""
      let revision = projectsRevision + "|" + (writerRevision ?? "")
      if revision != policyRevision { settled.removeAll(); policyRevision = revision }
      let current = Set(items.map(\.path))
      settled = settled.filter { current.contains($0.key) }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + (watch ? 5 : 20)
    var visited = 0
    for item in items {
      if watch, settled[item.path] == item { continue }
      if watch && item.modified > now - 20 || visited >= 128 || ProcessInfo.processInfo.systemUptime >= deadline {
        pass.report.deferred += 1
        continue
      }
      if manager.herdwayWriterActive { pass.report.status = "yielded"; break }
      visited += 1
      do {
        let complete = try autoreleasepool { try process(item, pass: &pass) }
        if complete {
          if watch { settled[item.path] = item }
        } else { pass.report.deferred += 1 }
      } catch MPError.lockBusy {
        pass.report.deferred += 1
      } catch {
        // Never surface a path, a hook error or a quote in a scan summary.
        pass.report.failures += 1
      }
    }
    return pass.report
  }

  private func allowed(_ path: String, modified: Double) throws -> WorkNoteRoot? {
    guard WriterTranscriptReader.validPath(path), !inventory.agentFolder(path),
          let root = try? WorkNoteRoot.resolve(path, home: manager.locations.home),
          !inventory.agentFolder(root.path), try manager.standaloneWriterAllows(root, modified: modified) else { return nil }
    return root
  }

  /// False means the watch loop should retry even if the transcript is unchanged.
  private func process(_ item: TranscriptCandidate, pass: inout Pass) throws -> Bool {
    let event = pass.event
    // A hook already knows its workspace. A scan first projects just the
    // identity from a bounded header, never prompts, replies or tool inputs.
    if let path = event?["cwd"]?.string, !path.isEmpty, try allowed(path, modified: item.modified) == nil { return true }
    guard WriterTranscriptReader.validPath(item.path),
          let identity = try WriterTranscriptReader.inspect(host: item.host, url: item.url, hook: event),
          let launch = try allowed(identity.cwd, modified: item.modified) else { return true }
    let noteID = WorkNote.identifier(agent: item.host.rawValue, session: identity.id)
    let lockFile = manager.directory.appendingPathComponent("writer-state/" + noteID + ".lock")
    let lock: FileLock?
    do { lock = pass.report.dryRun ? nil : try FileLock(lockFile) }
    catch MPError.lockBusy {
      if let event, pass.mode == "hooks" { WriterHooks.notify(lockFile, event: event) }
      throw MPError.lockBusy
    }
    defer { withExtendedLifetime(lock) {} }
    guard let event, pass.mode == "hooks" else {
      return try compose(item, identity: identity, launch: launch, pass: &pass)
    }
    let consent = manager.standaloneWriterRevision
    let signal = Wire.fileIdentity(lockFile.path, trackRegularFileChanges: true)
    let complete = try autoreleasepool { try compose(item, identity: identity, launch: launch, pass: &pass) }
    guard pass.retryAt != nil || signal != Wire.fileIdentity(lockFile.path, trackRegularFileChanges: true)
      else { return complete }
    // Keep only routing metadata during the wait. Revalidate and re-read the
    // latest turn once, even if several more Stop events arrived meanwhile.
    let deadline = pass.retryAt ?? pass.now + (pass.report.written > 0 ? 60 : 0.1)
    guard deadline <= pass.now + 60 else { return false }
    let now = try waitUntil(deadline)
    let latest = WriterHooks.latest(event, lock: lockFile, previous: signal)
    guard now >= deadline, let consent, manager.standaloneWriterRevision == consent,
          !manager.herdwayWriterActive, try manager.workNotesEnabled(),
          let fresh = inventory.candidate(host: item.host, event: latest, now: now),
          let current = try allowed(identity.cwd, modified: fresh.modified),
          current.key == launch.key, current.path == launch.path,
          try manager.beginStandaloneWriterPass(mode: pass.mode, watch: false) else { return false }
    pass = Pass(now: now, since: now - 72 * 3600, mode: pass.mode, event: latest,
                report: pass.report, gitBudget: pass.gitBudget)
    return try compose(fresh, identity: identity, launch: launch, pass: &pass)
  }

  private func compose(_ item: TranscriptCandidate, identity: TranscriptIdentity, launch: WorkNoteRoot,
                       pass: inout Pass) throws -> Bool {
    let event = pass.event
    let noteID = WorkNote.identifier(agent: item.host.rawValue, session: identity.id)
    guard manager.standaloneWriterMode() == pass.mode, manager.standaloneWriterHosts().contains(item.host),
      !manager.herdwayWriterActive, try manager.workNotesEnabled() else { return false }
    pass.report.inspected += 1
    guard let session = try WriterTranscriptReader.read(host: item.host, url: item.url, hook: event, expected: identity),
      session.identity == identity, let last = session.fields["last_record"]?.number,
      last >= pass.since, last <= pass.now + 60 else { return true }
    guard item == TranscriptCandidate(item.host, item.path, missingAt: pass.now) else {
      if pass.mode == "hooks" {
        pass.retryAt = min(pass.retryAt ?? .infinity, pass.now + 0.1)
      }
      return false
    }

    let filings = WriterFiling.partition(session.files, launch: launch, home: manager.locations.home, inventory: inventory)
    let snapshots = try manager.standaloneWriterSnapshots(filings.map(\.root))
    guard let initial = snapshots[launch.key], initial["on"] == .bool(true),
          last > (initial["cleared_at"]?.number ?? 0) else { return true }
    var secondary = 0, complete = true
    for filing in filings {
      let root = filing.root, primary = root.key == launch.key
      guard let status = snapshots[root.key], status["on"] == .bool(true),
        last > (status["cleared_at"]?.number ?? 0) else { continue }
      if !primary {
        guard secondary < 3 else { break }
        secondary += 1
      }
      let storedNotes = status["notes"]?.array ?? []
      if let prior = storedNotes.first(where: { $0["id"] == .string(noteID) }) {
        if (prior["last_record"]?.number ?? 0) >= last { continue }
        if let seen = prior["observed"]?.number, seen > pass.now - 60 {
          pass.retryAt = max(pass.retryAt ?? 0, seen + 60)
          complete = false
          continue
        }
      } else if storedNotes.count >= WorkNote.capacity,
                let oldest = storedNotes.compactMap({ $0["last_record"]?.number }).min(),
                last <= oldest {
        continue
      }
      guard pass.puts[root.key, default: 0] < 5 else { complete = false; continue }
      pass.puts[root.key, default: 0] += 1
      pass.report.planned += 1
      if pass.report.dryRun { continue }
      let fields = filing.fields(session, primary: primary, catchUp: event == nil, now: pass.now,
                                 gitBudget: &pass.gitBudget)
      guard let result = try manager.putStandaloneWorkNote(fields, host: item.host, mode: pass.mode,
        launch: launch, root: root, now: pass.now) else { return false }
      if result["outcome"] == .string("stored") || result["outcome"] == .string("replaced") {
        pass.report.written += 1
      }
    }
    return complete
  }
}
