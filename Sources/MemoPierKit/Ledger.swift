import Foundation
import MemoPierWire

struct LedgerSession {
  var vendor: String
  var id: String
  var path: String
  var workspace: String
  var start: Double
  var end: Double
  var client: String
  var version: String
  var expected: Bool
  var subagent = false
  var compactions = 0
  var restoredReads = 0
  var key: String { vendor + ":" + id }
}
struct Coverage: Codable {
  var received = 0
  var total = 0
  var ratio: Double? { total == 0 ? nil : Double(received) / Double(total) }
}
struct LedgerReport: Codable {
  var schemaVersion = 1
  var since: Double
  var until: Double
  var sessions: [String: Coverage] = [:]
  var switches = Coverage()
  var compactions = Coverage()
  var captures = 0
  var staleWithheld = 0
  var restoredNotesRead = 0
  var notesRestored = 0
  var hooksWithErrors = 0
  var p95MS: [String: Double] = [:]
  var excludedTemporarySessions = 0
  var excludedSubagents = 0
  var reviewMinutes = 0.0
  var reviewSamples = Coverage()
  var acceptedSentenceReentries = ReentryReport()
  var sessionsByMemoPierVersion: [String: [String: Coverage]] = [:]
  var vendorVersions: [String: String] = [:]
  var selfTestPassed: [String: Bool] = [:]
  var memoPierVersions: [String: Int] = [:]
  var limitations: [String] = []
  var summary: String {
    let codex = sessions.filter { $0.key.hasPrefix("codex/") }.values.reduce(Coverage()) {
      Coverage(received: $0.received + $1.received, total: $0.total + $1.total)
    }
    return
      "This week: Codex started with notes in \(codex.received) of \(codex.total) sessions; \(switches.received) of \(switches.total) switches opened with a hand-off; \(compactions.received) checkpoints returned; Claude read \(restoredNotesRead) restored notes."
  }
  func markdown() throws -> String {
    let object = try JSONSerialization.jsonObject(with: Wire.encode(self))
    let json = try JSONSerialization.data(
      withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    return "# MemoPier pilot receipt\n\n" + summary
      + "\n\nCounts from retained local evidence; delivery does not establish model usefulness.\n\n```json\n"
      + String(decoding: json, as: UTF8.self) + "\n```\n"
  }
}

enum Ledger {
  static func temporary(_ path: String) -> Bool {
    ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"].contains {
      Wire.under(path, $0)
    }
  }
  static func measure(
    _ sessions: [LedgerSession], events: [HookEvent], since: Double, until: Double
  ) -> LedgerReport {
    var report = LedgerReport(since: since, until: until)
    let inside = sessions.filter { $0.start >= since && $0.start < until }
    report.excludedSubagents = inside.filter(\.subagent).count
    report.excludedTemporarySessions = inside.filter { !$0.subagent && temporary($0.path) }.count
    let usable = sessions.filter { !$0.subagent && !temporary($0.path) }
    let eligible = Set(usable.map(\.key))
    let receipts = Dictionary(
      grouping: events.filter {
        $0.timestamp >= since && $0.timestamp < until
          && eligible.contains($0.vendor + ":" + $0.session) && !temporary($0.cwd)
      }, by: \.id
    )
    .compactMap { $0.value.first }.sorted { $0.timestamp < $1.timestamp }
    let bySession = Dictionary(grouping: receipts, by: { $0.vendor + ":" + $0.session })
    var previous: [String: LedgerSession] = [:]
    for session in usable.sorted(by: { $0.start < $1.start }) {
      let now = session.start >= since && session.start < until
      let received = bySession[session.key] ?? []
      if now && session.expected {
        let key = session.vendor + "/" + session.client + "/" + session.version
        let engine = received.first?.memoPierVersion ?? "unqualified: no hook receipt"
        report.sessions[key, default: Coverage()].total += 1
        report.sessionsByMemoPierVersion[engine, default: [:]][key, default: Coverage()].total += 1
        if received.contains(where: {
          ["SessionStart", "UserPromptSubmit"].contains($0.event)
            && ["startup", "clear", ""].contains($0.source ?? "")
            && $0.delivered.contains(where: { $0.hasPrefix("mem_") })
        }) {
          report.sessions[key, default: Coverage()].received += 1
          report.sessionsByMemoPierVersion[engine, default: [:]][key, default: Coverage()]
            .received += 1
        }
      }
      // A switch can occur while the earlier session remains open. Stop is a
      // turn boundary, not a session end; hand-offs also work without any notes.
      if now, let old = previous[session.workspace], old.vendor != session.vendor,
        session.start - old.end <= 86400
      {
        report.switches.total += 1
        if received.contains(where: { $0.delivered.contains(where: { $0.hasPrefix("handoff_") }) })
        {
          report.switches.received += 1
        }
      }
      previous[session.workspace] = session
      report.restoredNotesRead += session.restoredReads
    }
    var pending = Set<String>()
    var covered: [String: Int] = [:]
    var precompact: [String: Int] = [:]
    for event in receipts {
      let key = event.vendor + ":" + event.session
      if event.event == "PreCompact" {
        pending.insert(key)
        precompact[key, default: 0] += 1
      }
      if event.event == "SessionStart", event.source == "compact", pending.remove(key) != nil,
        event.delivered.contains(where: { $0.hasPrefix("checkpoint_") })
      {
        covered[key, default: 0] += 1
      }
      report.captures += event.captureID == nil ? 0 : 1
      report.staleWithheld +=
        event.withheld.values.filter { ["expired", "path missing"].contains($0) }.count
      report.hooksWithErrors += event.error == nil ? 0 : 1
      report.memoPierVersions[event.memoPierVersion ?? "unqualified", default: 0] += 1
    }
    for session in usable {
      let total = max(session.compactions, precompact[session.key, default: 0])
      report.compactions.total += total
      report.compactions.received += min(total, covered[session.key, default: 0])
    }
    for (kind, rows) in Dictionary(grouping: receipts, by: { $0.vendor + "/" + $0.event }) {
      let values = rows.map(\.elapsedMS).filter { $0.isFinite && $0 >= 0 }.sorted()
      if !values.isEmpty { report.p95MS[kind] = values[Int(ceil(Double(values.count) * 0.95)) - 1] }
    }
    return report
  }

  private static func stamp(_ value: Any?) -> Double? {
    if let number = value as? Double { return number > 1e12 ? number / 1000 : number }
    guard let raw = value as? String else { return nil }
    if let number = Double(raw) { return number > 1e12 ? number / 1000 : number }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return (formatter.date(from: raw) ?? ISO8601DateFormatter().date(from: raw))?
      .timeIntervalSince1970
  }

  static func collect(_ locations: Locations, since: Double, until: Double) throws -> LedgerReport {
    let map = (try? IO.decode(PathMap.self, locations.file("payloads/paths.json"))) ?? PathMap()
    let discovery = Discovery(locations)
    let decisions = IO.files(locations.file("review-decisions"), suffix: ".json").compactMap {
      try? IO.decode(ReviewDecision.self, $0)
    }
    .filter { ($0.time ?? 0) < until && $0.state == "applied" }
    let accepted = decisions.compactMap { decision -> AcceptedSentence? in
      guard decision.itemBefore.kind == "repeat", decision.itemAfter.status == "accepted",
        let time = decision.time
      else { return nil }
      let paths =
        decision.itemAfter.kind == "mac_tier"
        ? [] : map.entries.filter { $0.workspace == decision.recordAfter?.workspaceID }.map(\.path)
      guard decision.itemAfter.kind == "mac_tier" || !paths.isEmpty else { return nil }
      return AcceptedSentence(text: decision.itemAfter.text, acceptedAt: time, paths: Set(paths))
    }
    let auditSince = min(
      since - 86400, accepted.map(\.acceptedAt).min().map { $0 - 14 * 86400 } ?? since - 86400)
    var prompts: [ReentryPrompt] = []
    let journals = IO.files(locations.file("journal"), suffix: ".json").compactMap {
      try? Journal.load($0)
    }
    var restored: [String: Double] = [:]
    for journal in journals
    where journal.state == "applied" && journal.reason.hasPrefix("Restore and pin") {
      for change in journal.changes
      where change.before == nil && change.path.hasSuffix(".md")
        && URL(fileURLWithPath: change.path).lastPathComponent.lowercased() != "memory.md"
      {
        restored[change.path] = journal.time
      }
    }
    var limitations: [String] = []
    var sessions: [LedgerSession] = []
    func expected(_ path: String, _ vendor: String) -> Bool {
      if let entry = map.resolve(path),
        let payload = try? IO.decode(
          Payload.self, locations.file("payloads/\(entry.workspace)/\(vendor).json"))
      {
        return payload.sections.contains {
          $0.kind == "record" && !$0.nativeCheckouts.contains(entry.checkout)
        }
      }
      return vendor == "codex"
        && IO.files(discovery.effectiveMemory(path), suffix: ".md").contains {
          $0.lastPathComponent.lowercased() != "memory.md"
        }
    }
    func readRows(_ file: URL) -> [[String: Any]] {
      guard let data = try? IO.read(file, limit: 64 << 20) else {
        limitations.append("A vendor transcript is unavailable or exceeds the 64 MiB audit bound")
        return []
      }
      return data.split(separator: 10).compactMap {
        try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
      }
    }
    let threads = discovery.threads()
    for row in threads {
      guard let id = row["id"], let path = row["cwd"], let start = stamp(row["created_at"]),
        start < until,
        (stamp(row["updated_at"]) ?? start) >= auditSince
      else { continue }
      let originator = row["originator"] ?? ""
      if originator.isEmpty {
        limitations.append("Codex threads lack originator; client coverage is unqualified")
      }
      let client =
        originator.lowercased().contains("desktop")
        ? "desktop"
        : originator.contains("tui") || originator.contains("cli") ? "terminal" : "other"
      var session = LedgerSession(
        vendor: "codex", id: id, path: path, workspace: map.resolve(path)?.workspace ?? path,
        start: start, end: stamp(row["updated_at"]) ?? start, client: client,
        version: VendorQualification.version(row["cli_version"] ?? "") ?? "unqualified",
        expected: expected(path, "codex"),
        subagent: !(row["agent_role"] ?? "").isEmpty
          || (row["thread_source"] ?? row["source"] ?? "").contains("subagent"))
      if !session.subagent && !temporary(path), let rollout = row["rollout_path"],
        FileManager.default.fileExists(atPath: rollout)
      {
        let rows = readRows(URL(fileURLWithPath: rollout))
        session.compactions =
          rows.filter {
            let time = stamp($0["timestamp"]) ?? 0
            let payload = $0["payload"] as? [String: Any]
            return time >= since && time < until
              && ($0["type"] as? String == "compacted"
                || payload?["type"] as? String == "context_compacted")
          }.count
        if !accepted.isEmpty {
          for row in rows {
            guard let time = stamp(row["timestamp"]),
              let payload = row["payload"] as? [String: Any],
              row["type"] as? String == "event_msg", payload["type"] as? String == "user_message",
              payload["is_automated"] as? Bool != true, let text = payload["message"] as? String
            else { continue }
            prompts.append(
              ReentryPrompt(
                session: session.key, path: Wire.canonical(path), time: time, text: text))
          }
        }
      }
      sessions.append(session)
    }
    let claudeProjects = ClaudeMemory.projectsDirectory(locations)
    let claudeHistory = claudeProjects.deletingLastPathComponent().appendingPathComponent(
      "history.jsonl")
    if !accepted.isEmpty {
      for row in readRows(claudeHistory) {
        guard let id = row["sessionId"] as? String, let path = row["project"] as? String,
          let time = stamp(row["timestamp"]), let text = row["display"] as? String
        else { continue }
        prompts.append(
          ReentryPrompt(session: "claude:" + id, path: Wire.canonical(path), time: time, text: text)
        )
      }
    }
    for folder in IO.files(claudeProjects) {
      for file in IO.files(folder, suffix: ".jsonl") {
        let modified =
          (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
          .timeIntervalSince1970 ?? 0
        guard modified >= since - 86400 else { continue }
        let rows = readRows(file)
        guard let path = rows.compactMap({ $0["cwd"] as? String }).first,
          let start = rows.compactMap({ stamp($0["timestamp"]) }).min(), start < until
        else { continue }
        let id =
          rows.compactMap { $0["sessionId"] as? String }.first
          ?? file.deletingPathExtension().lastPathComponent
        var read = Set<String>()
        var compactions = 0
        for row in rows {
          guard let time = stamp(row["timestamp"]), time >= since && time < until else { continue }
          if row["subtype"] as? String == "compact_boundary" { compactions += 1 }
          let message = row["message"] as? [String: Any]
          for block in message?["content"] as? [[String: Any]] ?? []
          where block["type"] as? String == "tool_use" && block["name"] as? String == "Read" {
            if let input = block["input"] as? [String: Any],
              let file = input["file_path"] as? String,
              let restoredAt = restored[file], time >= restoredAt
            {
              read.insert(file)
            }
          }
        }
        sessions.append(
          LedgerSession(
            vendor: "claude", id: id, path: path, workspace: map.resolve(path)?.workspace ?? path,
            start: start, end: rows.compactMap { stamp($0["timestamp"]) }.max() ?? start,
            client: "terminal",
            version: VendorQualification.version(
              rows.compactMap { $0["version"] as? String }.first ?? "") ?? "unqualified",
            expected: expected(path, "claude"),
            subagent: rows.contains { $0["isSidechain"] as? Bool == true },
            compactions: compactions, restoredReads: read.count))
      }
    }
    let events = IO.files(locations.file("events"), suffix: ".jsonl").flatMap {
      file -> [HookEvent] in
      guard let bytes = try? IO.read(file, limit: 64 << 20) else { return [] }
      return bytes.split(separator: 10).compactMap {
        try? JSONDecoder().decode(HookEvent.self, from: Data($0))
      }
    }
    var report = measure(sessions, events: events, since: since, until: until)
    report.notesRestored = restored.values.filter { $0 >= since && $0 < until }.count
    report.acceptedSentenceReentries = Reentries.measure(accepted, prompts: prompts, now: until)
    report.limitations = Array(
      Set(
        limitations + [
          "Session eligibility uses the current workspace payload; hook arrival does not prove model use",
          "Broken sessions require the pilot audit; re-entry counts use retained transcripts and history",
        ])
    ).sorted()
    let recentDecisions = decisions.filter { ($0.time ?? 0) >= since }
    report.reviewMinutes = recentDecisions.reduce(0) { $0 + $1.seconds } / 60
    let samples = recentDecisions.filter { $0.itemBefore.kind.hasPrefix("sample_") }
    report.reviewSamples = Coverage(
      received: samples.filter { $0.itemAfter.status == "accepted" }.count, total: samples.count)
    if let snapshot = try? IO.decode(
      VendorSnapshot.self, locations.file("qualification/versions.json"))
    {
      report.vendorVersions = snapshot.versions
      let hash =
        (try? IO.read(locations.bin.appendingPathComponent("memopier-hook"), limit: 64 << 20)).map(
          IO.hash)
      report.selfTestPassed = snapshot.versions.mapValues { _ in false }
      for vendor in snapshot.versions.keys {
        report.selfTestPassed[vendor] =
          VendorQualification.failure(
            vendor, current: snapshot, locations: locations, hookHash: hash) == nil
      }
    }
    return report
  }

  static func daily(_ locations: Locations, now: Date = Date()) throws {
    let end = Calendar.current.startOfDay(for: now)
    guard let start = Calendar.current.date(byAdding: .day, value: -1, to: end) else { return }
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd"
    formatter.locale = Locale(identifier: "en_US_POSIX")
    let file = locations.file("reports/\(formatter.string(from: start)).json")
    guard !FileManager.default.fileExists(atPath: file.path) else { return }
    try IO.json(
      collect(locations, since: start.timeIntervalSince1970, until: end.timeIntervalSince1970),
      to: file)
    if let installation = try? IO.decode(
      InstallationReceipt.self, locations.file("installation/receipt.json"))
    {
      let epoch = locations.file("reports/pilot-start.json")
      let began = (try? IO.decode(Double.self, epoch)) ?? installation.installedAt
      if !FileManager.default.fileExists(atPath: epoch.path) { try IO.json(began, to: epoch) }
      for days in [7, 14] where end.timeIntervalSince1970 >= began + Double(days) * 86400 {
        let output = locations.file("reports/pilot-day-\(days).md")
        guard !FileManager.default.fileExists(atPath: output.path) else { continue }
        let report = try collect(locations, since: began, until: began + Double(days) * 86400)
        try IO.atomic(Data(report.markdown().utf8), to: output)
      }
    }
  }

  static func queueSamples(_ store: Store) throws {
    let week = Calendar(identifier: .iso8601).dateComponents(
      [.yearForWeekOfYear, .weekOfYear], from: Date())
    let tag = "\(week.yearForWeekOfYear ?? 0)-\(week.weekOfYear ?? 0)"
    let events = try store.events().filter {
      $0.timestamp > Date().timeIntervalSince1970 - 7 * 86400 && !temporary($0.cwd)
    }
    let existing = try store.reviewItems()
    for (kind, prefix) in [
      ("delivery", "mem_"), ("handoff", "handoff_"), ("checkpoint", "checkpoint_"),
    ] {
      guard !existing.contains(where: { $0.kind == "sample_" + kind && $0.evidence["week"] == tag })
      else { continue }
      if let event = events.last(where: { $0.delivered.contains { $0.hasPrefix(prefix) } }) {
        try store.queue(
          ReviewItem(
            kind: "sample_" + kind, text: "Was this \(kind) useful for the session? (\(tag))",
            workspace: event.workspace,
            evidence: [
              "session": event.session, "vendor": event.vendor, "event": event.id, "week": tag,
            ], rank: 200))
      }
    }
  }
}
