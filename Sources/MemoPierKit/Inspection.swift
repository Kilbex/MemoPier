import Darwin
import Foundation
import MemoPierWire

public enum Inspection {
  public static func explain(_ store: Store, session: String? = nil, vendor: String? = nil) throws
    -> [[String: Any]]
  {
    try store.ingest()
    let matches = try store.events().filter {
      (session == nil || $0.session == session) && (vendor == nil || $0.vendor == vendor)
        && $0.payloadVersion != nil
    }
    let chosen = session == nil ? Array(matches.suffix(1)) : matches
    return chosen.map { event in
      let payload = event.payloadVersion.flatMap {
        try? IO.decode(Payload.self, store.locations.file("payloads/versions/\($0).json"))
      }
      let records: [[String: Any]] = event.delivered.map { id in
        let s =
          payload?.sections.first { $0.id == id }
          ?? (id.hasPrefix("checkpoint_")
            ? try? IO.decode(Section.self, store.locations.file("handoffs/versions/\(id).json"))
            : nil)
        return [
          "id": id, "text": s?.text ?? "session checkpoint (see checkpoint file)",
          "source": s?.source ?? "session transcript", "tokens": s?.tokens ?? 0,
        ]
      }
      return [
        "event_id": event.id, "event": event.event, "source": event.source ?? "",
        "session": event.session, "vendor": event.vendor, "workspace": event.workspace ?? "unknown",
        "payload_version": event.payloadVersion ?? "", "records": records,
        "withheld": event.withheld, "tokens": event.tokens, "characters": event.characters,
        "elapsed_ms": event.elapsedMS,
        "resolution": "longest registered checkout path prefix; \(event.cwd)",
      ]
    }
  }
  public static func report(_ store: Store, since: Double = 0, share: Bool = false) throws
    -> [String: Any]
  {
    try store.ingest()
    let events = try store.events().filter { $0.timestamp >= since }
    let delivered = events.filter { !$0.delivered.isEmpty }
    let latencies = events.map(\.elapsedMS).sorted()
    let decisions = IO.files(store.locations.file("review-decisions"), suffix: ".json").compactMap {
      try? IO.decode(ReviewDecision.self, $0)
    }.filter { since == 0 || ($0.time ?? 0) >= since }
    let journals: [JournalEntry] = IO.files(store.locations.file("journal"), suffix: ".json")
      .compactMap { try? Journal.load($0) }
    let rescueWrites = journals.filter {
      $0.state == "applied" && $0.reason.hasPrefix("Restore and pin") && $0.time >= since
    }.flatMap { $0.changes }
    let rescued = rescueWrites.filter {
      $0.before == nil && $0.path.hasSuffix(".md")
        && URL(fileURLWithPath: $0.path).lastPathComponent.lowercased() != "memory.md"
        && !URL(fileURLWithPath: $0.path).lastPathComponent.hasPrefix("restored-")
    }.count
    var result: [String: Any] = [
      "entries_rescued": rescued, "deliveries": delivered.count,
      "folders_found": Discovery(store.locations).scan().count,
      "pins": rescueWrites.filter { $0.path.hasSuffix(".claude/settings.local.json") }.count,
      "undos": journals.filter { $0.state.hasPrefix("undone") && $0.time >= since }.count,
      "review_minutes": decisions.reduce(0) { $0 + $1.seconds } / 60,
      "broken_sessions": "not measured; requires pilot observation",
      "still_installed": ["claude", "codex"].filter {
        (try? IO.text(Installer(store.locations).config($0)))?.contains(
          Installer(store.locations).command($0)) == true
      }.count,
    ]
    if !share {
      result["evidence_level"] =
        "hook receipts only; vendor denominator requires qualification/measure_pilot.py"
      result["hook_events"] = events.count
      result["withheld_records"] = events.reduce(0) { $0 + $1.withheld.count }
      result["handoff_deliveries"] =
        delivered.filter { $0.delivered.contains { $0.hasPrefix("handoff_") } }.count
      result["checkpoint_deliveries"] =
        delivered.filter { $0.delivered.contains { $0.hasPrefix("checkpoint_") } }.count
      result["p95_ms"] =
        latencies.isEmpty
        ? 0 : latencies[min(latencies.count - 1, Int(ceil(Double(latencies.count) * 0.95)) - 1)]
      result["median_tokens"] =
        delivered.isEmpty ? 0 : delivered.map(\.tokens).sorted()[delivered.count / 2]
      result["unknown_paths"] = events.filter { $0.error == "unknown_path" }.count
    }
    return result
  }
  public static func doctor(_ locations: Locations, since: Double? = nil) -> [String: Any] {
    var result: [String: Any] = [
      "data_directory": locations.data.path, "network": "none",
    ]
    let snapshot = try? VendorQualification.detect(locations)
    let hookHash =
      (try? IO.read(locations.bin.appendingPathComponent("memopier-hook"), limit: 64 << 20)).map(
        IO.hash)
    result["vendor_versions"] = snapshot?.versions ?? [:]
    result["codex_features"] =
      snapshot?.features.mapValues { ["stage": $0.stage, "enabled": $0.enabled] as [String: Any] }
      ?? [:]
    result["binaries"] = ["memopier", "memopier-hook"].map { name -> [String: Any] in
      let file = locations.bin.appendingPathComponent(name)
      return [
        "path": file.path,
        "sha256": (try? IO.read(file, limit: 64 << 20)).map(IO.hash) ?? "missing",
      ]
    }
    // Read bounded tails without opening the writer's SQLite store. Doctor must
    // still work while the builder holds its lock or when the store is corrupt.
    var receipts: [HookEvent] = []
    let logs = IO.files(locations.file("events"), suffix: ".jsonl")
    let days = logs.filter {
      $0.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}\.jsonl$"#, options: .regularExpression)
        != nil
    }.suffix(7)
    let spills = logs.filter { $0.lastPathComponent.hasPrefix("spill-") }.sorted {
      let a =
        (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        ?? .distantPast
      let b =
        (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        ?? .distantPast
      return a < b
    }.suffix(128)
    for file in Array(days) + spills {
      let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { continue }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      let limit = file.lastPathComponent.hasPrefix("spill-") ? 16_384 : 1_048_576
      if let size = try? handle.seekToEnd() {
        try? handle.seek(toOffset: size > limit ? size - UInt64(limit) : 0)
      }
      if let data = try? handle.read(upToCount: limit) {
        receipts += data.split(separator: 10).compactMap {
          try? JSONDecoder().decode(HookEvent.self, from: Data($0))
        }
      }
    }
    receipts = Dictionary(grouping: receipts, by: \.id).compactMap { $0.value.first }
    receipts.sort { $0.timestamp < $1.timestamp }
    result["receipt_window"] =
      "last 1 MiB of each of the seven newest daily logs plus up to 128 recent spill receipts"
    result["last_deliveries"] = Dictionary(grouping: receipts.filter { !$0.delivered.isEmpty }) {
      $0.vendor + ":" + ($0.workspace ?? "unknown")
    }.values.compactMap(\.last).map {
      [
        "vendor": $0.vendor, "workspace": $0.workspace ?? "unknown", "timestamp": $0.timestamp,
        "records": $0.delivered.count, "tokens": $0.tokens, "characters": $0.characters,
      ] as [String: Any]
    }
    result["budget_breaches"] =
      receipts.filter { $0.tokens > Wire.maximumTokens || $0.characters > Wire.maximumCharacters }
      .count
    result["hook_errors"] = receipts.compactMap { event -> [String: Any]? in
      event.error.map {
        ["vendor": event.vendor, "event": event.event, "error": $0, "timestamp": event.timestamp]
      }
    }
    result["unknown_paths"] = Array(Set(receipts.filter { $0.error == "unknown_path" }.map(\.cwd)))
      .sorted()
    let installer = Installer(locations)
    let codexConfig = URL(
      fileURLWithPath: Wire.canonical(
        AgentConfiguration.codexHome(locations).appendingPathComponent("config.toml").path))
    let doc = (try? IO.text(codexConfig)).map(TOMLParser.parse)
    let trust = doc?.root["hooks"]?["state"]?.table ?? [:]
    result["hooks"] = ["claude", "codex"].map { vendor -> [String: Any] in
      let file = installer.config(vendor)
      let command = installer.command(vendor)
      let obj = (try? IO.read(file)).flatMap {
        try? JSONSerialization.jsonObject(with: SettingsJSON.normalized($0)) as? [String: Any]
      }
      let hooks = obj?["hooks"] as? [String: Any] ?? [:]
      var entries: [[String: Any]] = []
      for event in Wire.events {
        for (g, group) in (hooks[event] as? [[String: Any]] ?? []).enumerated() {
          for (h, handler) in (group["hooks"] as? [[String: Any]] ?? []).enumerated()
          where handler["command"] as? String == command {
            let key = "\(file.path):\(event):\(g):\(h)"
            entries.append([
              "event": event, "command": command,
              "trust_record_present": trust[key]?["trusted_hash"]?.string != nil,
            ])
          }
        }
      }
      let version = snapshot?.versions[vendor] ?? "unavailable"
      let failure =
        snapshot.map {
          VendorQualification.failure(vendor, current: $0, locations: locations, hookHash: hookHash)
        } ?? "Cannot inspect vendor version"
      return [
        "vendor": vendor, "entries": entries, "version": version,
        "qualified": failure == nil,
        "qualification": failure ?? "self-test passed",
        "requalify": "memopier selftest --\(vendor)",
      ]
    }
    if let counter = try? TokenCounter() {
      do {
        let tier = MacTier(locations, counter: counter)
        let agentsFile = URL(
          fileURLWithPath: Wire.canonical(locations.user(".codex/AGENTS.md").path))
        let text = (try? IO.text(agentsFile)) ?? ""
        if let block = try tier.block(text) {
          result["mac_tier"] =
            IO.hash(block.body) == block.hash ? "intact" : "edited outside MemoPier"
        } else {
          result["mac_tier"] = "not installed"
        }
      } catch { result["mac_tier"] = String(describing: error) }
    }
    if let map = try? IO.decode(PathMap.self, locations.file("payloads/paths.json")) {
      var worktreePins: [[String: Any]] = []
      for entry in map.entries {
        let expected = Discovery(locations).effectiveMemory(entry.path).path
        let list = Run.git(entry.path, ["worktree", "list", "--porcelain"]) ?? ""
        for line in list.split(separator: "\n") where line.hasPrefix("worktree ") {
          let path = Wire.canonical(String(line.dropFirst(9)))
          if path != entry.path && Discovery(locations).effectiveMemory(path).path != expected {
            worktreePins.append([
              "worktree": path, "expected_memory": expected,
              "action":
                "Preview rescue --workspace <worktree> --pin-only --pin-to <expected_memory>",
            ])
          }
        }
      }
      result["worktree_pin_mismatches"] = worktreePins
      result["pins"] = map.entries.map {
        [
          "path": $0.path, "memory": Discovery(locations).effectiveMemory($0.path).path,
          "settings_ignored": Run.git(
            $0.path, ["check-ignore", "--", ".claude/settings.local.json"]) != nil,
        ] as [String: Any]
      }
      result["payloads"] = map.entries.flatMap { entry in
        ["claude", "codex"].map { vendor -> [String: Any] in
          guard
            let payload = try? IO.decode(
              Payload.self, locations.file("payloads/\(entry.workspace)/\(vendor).json"))
          else {
            return ["workspace": entry.workspace, "vendor": vendor, "status": "missing/corrupt"]
          }
          return [
            "workspace": entry.workspace, "vendor": vendor,
            "age_seconds": Date().timeIntervalSince1970 - payload.built,
            "candidate_records": payload.sections.count,
          ]
        }
      }
    }
    if let since {
      do {
        let ledger = try Ledger.collect(
          locations, since: since, until: Date().timeIntervalSince1970)
        result["coverage"] = try JSONSerialization.jsonObject(with: Wire.encode(ledger))
      } catch { result["coverage_error"] = "Vendor session audit unavailable" }
    }
    return result
  }
}
