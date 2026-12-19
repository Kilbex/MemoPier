import Foundation
import MemoPierWire

extension DoctorCommand {
  func workNotes() {
    lines.append("\n" + MemoPierLocalization.string("Work Notes"))
    var result: [String: MemoryJSON] = [:]
    defer { report["work_notes"] = .object(result) }
    let file = manager.workNotesFile
    let wal = file.path + "-wal"
    let size = (try? FileManager.default.attributesOfItem(atPath: wal)[.size] as? NSNumber)?.int64Value ?? 0
    result["wal_bytes"] = .number(Double(size))
    if size > 50 << 20 {
      issue("wal_size", "The worknotes.sqlite WAL exceeds 50 MiB.",
            "Close idle sessions and check again after the next write. Keep SQLite sidecars together.")
    }
    do {
      let mode = try IO.mode(file).map { String(format: "%04o", $0) }
      result["mode"] = mode.map(MemoryJSON.string) ?? .null
      if let mode, mode != "0600" {
        issue("worknotes_permissions", "worknotes.sqlite has permissions \(mode).",
              "Restrict worknotes.sqlite to its owner with chmod 600.")
      }
      let notesDB = try manager.notesDatabase(preserveJournalMode: true)
      if let db = notesDB {
        try quickCheck(db)
        let journal = try db.run("PRAGMA journal_mode").first?["journal_mode"]
        result["wal"] = .bool(journal == "wal")
        result["quick_check"] = .string("ok")
        let last = try db.run("""
          SELECT json_extract(json,'$.timestamp') AS written FROM audit WHERE json_extract(json,'$.operation')='worknote.put'
            AND json_extract(json,'$.detail.outcome') IN ('stored','replaced') ORDER BY sequence DESC LIMIT 1
          """).first?["written"].flatMap(Double.init)
        if let last, last.isFinite {
          result["last_write"] = .number(last)
          row(MemoPierLocalization.string("Last write"), WorkNoteText.age(Date().timeIntervalSince1970 - last))
        }
        row(MemoPierLocalization.string("Storage"), "worknotes.sqlite (\(mode ?? "unknown")\(journal == "wal" ? " WAL" : ""))")
      } else {
        row(MemoPierLocalization.string("Storage"), MemoPierLocalization.string("No database yet"))
      }
      // Reuse the production retention, root de-duplication, lag and refusal
      // calculations. In particular, busy reads may only have a fallback counter.
      let status = try manager.workNotesStatus(days: 14, db: notesDB)
      let enabled = status["on"] == .bool(true)
      let excluded = hasProjectFolder ? (try? manager.workNotesExcluded(root: folder)) : nil
      let stored = status["stored"]?.number ?? 0
      let roots = status["roots"]?.number ?? 0
      var busy = status["pickups_by_outcome"]?["busy"]?.number ?? 0
      busy += status["startup_by_outcome"]?["busy"]?.number ?? 0
      busy += status["refusals"]?["busy"]?.number ?? 0
      busy += status["refusals"]?["conflict"]?.number ?? 0
      result["enabled"] = .bool(enabled)
      result["excluded"] = excluded.map(MemoryJSON.bool) ?? .null
      result["stored"] = .number(stored)
      result["roots"] = .number(roots)
      result["busy_refusals_14d"] = .number(busy)
      result["put_lag_seconds"] = status["put_lag_seconds"] ?? .null
      let policy = enabled ? MemoPierLocalization.string("Enabled") : MemoPierLocalization.string("Off")
      let scope = excluded.map { $0 ? MemoPierLocalization.string("excluded here") : MemoPierLocalization.string("included here") } ?? MemoPierLocalization.string("ineligible folder")
      row(MemoPierLocalization.string("Status"), MemoPierLocalization.format("%@, %@ (%lld notes across %lld roots)", policy, scope, Int(stored), Int(roots)))
      if verbose || busy > 0 { row(MemoPierLocalization.string("Busy refusals"), MemoPierLocalization.format("%lld in 14 days", Int(busy))) }
      if let lag = status["put_lag_seconds"]?["median"]?.number {
        row(MemoPierLocalization.string("Median write lag"), String(format: "%.1f seconds", lag))
      }
    } catch {
      issue("worknotes_store", "worknotes.sqlite is unreadable or failed validation.",
            "Check permissions and restore from a known good backup if needed.", error: true)
    }
    result["writer"] = writer(enabled: (try? manager.workNotesEnabled()) == true)
  }

  private func writer(enabled: Bool) -> MemoryJSON {
    var configured: String?
    var valid = true
    do {
      if let settings = try manager.writerSettings() {
        configured = settings.mode
        guard LauncherPath.isExecutable(settings.binary) else { throw MPError.invalid("Missing writer") }
        // The lifecycle lease describes a hook writer even between invocations.
        // Confirm its reviewed hooks have not been removed or edited since setup.
        let preview = try manager.previewWriter(mode: settings.mode, agents: settings.agents,
                                                binary: settings.binary, environment: settings.environment)
        valid = !preview.hasChanges
      }
    } catch { valid = false }
    if !valid {
      issue("writer_settings", "Writer settings, hooks or executable need repair.",
            "Run memopier writer status and review memopier writer enable.", error: true)
    }
    let status = manager.standaloneWriterStatus()
    let owner = status["writer"]?.string
    let mode = configured ?? status["mode"]?.string
    let state: String
    let description: String
    if manager.herdwayWriterActive {
      state = configured == nil ? "running" : "yielded"
      description = configured == nil ? "Herdway (active)" : "memopier-writer yielded to Herdway (active)"
    } else if !valid {
      state = "invalid"
      description = "Review writer settings"
    } else if status["state"] == .string("hooks_active") {
      state = "hooks_active"
      description = "memopier-writer (hooks active)"
    } else if status["state"] == .string("running") {
      state = "running"
      description = "\(owner ?? "Writer") (\(mode ?? "daemon") active)"
    } else {
      let stopped = configured != nil || ["stopped", "gone"].contains(status["state"]?.string ?? "")
      state = stopped ? "stopped" : "not_configured"
      description = stopped ? "\(owner ?? "memopier-writer") stopped" : MemoPierLocalization.string("Not configured")
      if enabled {
        issue("writer_" + state, "Automatic work note capture is \(stopped ? "stopped" : "not configured").",
              "Open Herdway or review memopier writer enable.")
      }
    }
    row(MemoPierLocalization.string("Writer"), description)
    return .object(["state": .string(state), "writer": status["writer"] ?? .null,
                    "mode": mode.map(MemoryJSON.string) ?? .null, "since": status["since"] ?? .null])
  }
}
