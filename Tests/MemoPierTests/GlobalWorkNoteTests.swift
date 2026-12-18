import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

extension WorkNoteTests {
  func testRootDetailsOmitExpiredNotesBeforeTheNextWrite() throws {
    let (_, manager, project) = try setup()
    _ = try manager.putWorkNote(project.id, note: note(), now: time)
    let status = try manager.workNotesStatus(roots: true, now: time + 15 * 86400)
    XCTAssertEqual(status["stored"], .number(0))
    XCTAssertEqual(status["roots"], .number(0))
    XCTAssertEqual(status["root_details"], .array([]))
  }
  func testProjectDiagnosticsFollowTheEffectiveWorkNotePolicy() throws {
    let (repo, manager, project) = try setup()
    func check(_ enabled: Bool, notes: Int) throws {
      let inspected = try manager.inspect(project.id)["projects"]?.array?.first
      XCTAssertEqual(inspected?["work_notes_on"], .bool(enabled))
      XCTAssertEqual(inspected?["work_notes_count"], .number(Double(notes)))
      let usage = try manager.usage(project.id)["work_notes"]
      XCTAssertEqual(usage?["on"], .bool(enabled))
      XCTAssertEqual(usage?["stored"], .number(Double(notes)))
    }
    _ = try manager.putWorkNote(project.id, note: note(), now: time)
    try check(true, notes: 1)
    try manager.excludeWorkNotes(root: repo.path, excluded: true)
    try check(false, notes: 0)
    try manager.excludeWorkNotes(root: repo.path, excluded: false)
    _ = try manager.setEnabled(project.id, enabled: false)
    try check(true, notes: 1)
    try manager.setGlobalWorkNotes(false)
    try check(false, notes: 0)
  }

  func testPickupActivityPreservesDeliveryOutcomesWithoutQuotedText() throws {
    let (_, manager, project) = try setup()
    _ = try manager.notesDatabase(writing: true)
    let receiving = connection(project)
    let missing = "work_0000000000000000"
    _ = try receiving.pickup(session: missing)
    _ = try manager.putWorkNote(project.id, note: note(), now: time)
    _ = try receiving.pickup(session: missing)
    try manager.setGlobalWorkNotes(false)
    _ = try receiving.pickup(session: missing)
    let activity = try manager.workNotePickupActivity(since: time - 1)
    XCTAssertEqual(activity["items"]?.array?.map { $0["outcome"] }, [.string("none"), .string("found"), .string("none")])
    let encoded = String(decoding: try Wire.encode(activity), as: UTF8.self)
    XCTAssertFalse(encoded.contains(project.root))
    XCTAssertFalse(encoded.contains("fixture exporter"))
  }

  func testNotesOnlyPickupHoldsPolicyUntilDeliveryCompletes() throws {
    let folder = root.appendingPathComponent("notes-only-delivery")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    _ = try manager.putWorkNote(root: folder.path, note: note(), now: time)
    let receiving = MemoryConnection(locations: locations, path: folder.path, actor: "claude-code", project: "auto", profile: .agent)
    let owner = ProjectManager(locations: locations)
    owner.lockWait = 0
    try receiving.withDeliveryPolicy(pickup: true) {
      let response = receiving.execute(MemoryRequest(operation: "pickup"))
      XCTAssertNotNil(AgentSurface.parsePickupText(response.result?["text"]?.string ?? "").note)
      // A second process must not complete off/exclude/clear while an admitted quote
      // is still being delivered, even when the folder has no memory registration.
      XCTAssertThrowsError(try owner.setGlobalWorkNotes(false))
      XCTAssertThrowsError(try owner.excludeWorkNotes(root: folder.path, excluded: true))
      XCTAssertThrowsError(try owner.clearWorkNotes(root: folder.path))
    }
    try owner.setGlobalWorkNotes(false)
    XCTAssertEqual(try receiving.pickup(), "Work notes are off for this project.")
  }

  func testUnreadablePolicyReturnsUnavailableRatherThanClaimingNotesAreOff() throws {
    let (_, manager, project) = try setup()
    _ = try manager.putWorkNote(project.id, note: note(), now: time)
    let file = manager.directory.appendingPathComponent("projects.json")
    let registry = try Data(contentsOf: file)
    defer { try? registry.write(to: file) }
    try Data("invalid registry".utf8).write(to: file)
    let response = connection(project).execute(MemoryRequest(operation: "pickup"))
    XCTAssertTrue(response.ok)
    XCTAssertEqual(response.result?["text"]?.string, "Work notes are unavailable right now; continue without them.")
    try registry.write(to: file)
    XCTAssertEqual(try manager.workNotesStatus()["pickups_by_outcome"]?["unavailable"], .number(1))
    XCTAssertEqual(try manager.listWorkNotes(project.id).array?.count, 1)
  }

  func testPickupSharesOneBudgetAndDistinguishesBusyFromAnUnreadableStore() throws {
    let (repo, manager, project) = try setup()
    _ = try manager.putWorkNote(root: repo.path, note: note(), now: time)
    let reader = connection(project)
    for seconds in [1, 3] {
      let file = manager.directory.appendingPathComponent("policy.lock")
      let acquired = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
      DispatchQueue.global().async {
        let lock = try! FileLock(file)
        acquired.signal()
        withExtendedLifetime(lock) { Thread.sleep(forTimeInterval: Double(seconds)) }
        done.signal()
      }
      acquired.wait()
      defer { done.wait() }
      let start = Date()
      let result = try reader.withDeliveryPolicy(pickup: true) { try reader.pickup() }
      let elapsed = Date().timeIntervalSince(start)
      if seconds == 1 {
        XCTAssertNotNil(AgentSurface.parsePickupText(result).note)
        XCTAssertGreaterThan(elapsed, 0.9)
        XCTAssertLessThan(elapsed, 2.0)
      } else {
        XCTAssertEqual(result, "Work notes are busy right now. Call pickup once more before you continue.")
        XCTAssertGreaterThan(elapsed, 1.9)
        XCTAssertLessThan(elapsed, 3.0)
      }
    }
    try Data("broken database".utf8).write(to: manager.workNotesFile)
    XCTAssertEqual(try reader.pickup(), "Work notes are unavailable right now; continue without them.")
  }

  func testNotesOnlyConnectionNeedsNoRegisteredProjectAndNeverCreatesAReaderStore() throws {
    let folder = root.appendingPathComponent("ordinary-folder")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    let off = MemoryConnection(locations: locations, path: folder.path, actor: "codex", project: "auto", profile: .agent)
    XCTAssertEqual(try off.agentToolDefinitions(), .array([]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.workNotesFile.path))
    try manager.setGlobalWorkNotes(true)
    let empty = MemoryConnection(locations: locations, path: folder.path, actor: "codex", project: "auto", profile: .agent)
    XCTAssertEqual(try empty.agentToolDefinitions().array?.map { $0["name"]?.string }, ["pickup"])
    XCTAssertEqual(try empty.startupText(), AgentSurface.notesOnlyInstructions)
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.workNotesFile.path))
    _ = try manager.putWorkNote(root: folder.path, note: note(agent: "claude-code"), now: time)
    let receiving = MemoryConnection(locations: locations, path: folder.path, actor: "codex", project: "auto", profile: .agent)
    XCTAssertTrue(try receiving.startupText()!.hasPrefix("Claude Code worked"))
    XCTAssertTrue(receiving.execute(MemoryRequest(operation: "pickup")).ok)
    XCTAssertFalse(receiving.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("fixture")])).ok)
    let other = root.appendingPathComponent("unrelated"); try IO.mkdir(other)
    let unrelated = MemoryConnection(locations: locations, path: other.path, actor: "codex", project: "auto", profile: .agent)
    XCTAssertNil(unrelated.pickupLine())
    XCTAssertTrue(try unrelated.pickup().hasPrefix("No work note"))
    try manager.setGlobalWorkNotes(false)
    XCTAssertEqual(try receiving.agentToolDefinitions(), .array([]))
    XCTAssertNil(try receiving.startupText())
  }

  func testIdentitySurvivesMoveAndLinkedWorktreeButNeverPathReuse() throws {
    let (repo, manager, _) = try setup()
    let id = try manager.putWorkNote(root: repo.path, note: note(), now: time)["id"]!
    let tree = root.appendingPathComponent("linked")
    XCTAssertEqual(try Run.command("/usr/bin/git", ["-C", repo.path, "worktree", "add", "--detach", tree.path]).status, 0)
    XCTAssertEqual(try manager.listWorkNotes(root: tree.path).array?.first?["id"], id)
    let moved = root.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: repo, to: moved)
    XCTAssertEqual(try manager.listWorkNotes(root: moved.path).array?.first?["id"], id)
    _ = try repository("work")
    XCTAssertEqual(try manager.listWorkNotes(root: repo.path).array?.count, 0)
    let folder = root.appendingPathComponent("plain"); try IO.mkdir(folder)
    _ = try manager.putWorkNote(root: folder.path, note: note(id: "plain"), now: time)
    let renamed = root.appendingPathComponent("plain-renamed"); try FileManager.default.moveItem(at: folder, to: renamed)
    XCTAssertEqual(try manager.listWorkNotes(root: renamed.path).array?.count, 1)
  }

  func testExclusionsUnsafeRootsAndWholeStoreClearWatermark() throws {
    let (repo, manager, _) = try setup()
    for (path, code) in [(locations.home.path, "home_root"), ("/", "volume_root"), ("/tmp", "temporary_root")] {
      XCTAssertThrowsError(try manager.putWorkNote(root: path, note: note())) { XCTAssertEqual(MemoryAPIError.wrapping($0).code, code) }
    }
    try manager.excludeWorkNotes(root: repo.path, excluded: true)
    XCTAssertThrowsError(try manager.putWorkNote(root: repo.path, note: note())) { XCTAssertEqual(MemoryAPIError.wrapping($0).code, "excluded_root") }
    XCTAssertFalse(MemoryConnection(locations: locations, path: repo.path, actor: "codex", project: "auto", profile: .agent).workNotesAvailable())
    try manager.excludeWorkNotes(root: repo.path, excluded: false)
    _ = try manager.putWorkNote(root: repo.path, note: note(), now: time)
    try manager.clearWorkNotes(now: time)
    XCTAssertEqual(try manager.putWorkNote(root: repo.path, note: note(observed: time + 1), now: time + 1)["outcome"], .string("older"))
    XCTAssertEqual(try manager.listWorkNotes(root: repo.path).array?.count, 0)
    let status = try manager.workNotesStatus()
    XCTAssertEqual(status["refusals"]?["excluded_root"], .number(1))
    XCTAssertFalse(String(decoding: try Wire.encode(status), as: UTF8.self).contains(repo.path))
  }

  func testWholeReportAndTruncationScreenTheEntireQuoteBeforeCutting() throws {
    let (_, manager, project) = try setup()
    var raw = note().object!
    raw["transcript"] = .string("/fixture/report.jsonl")
    for size in [9000, 15000] {
      raw["last_reply"] = .object(["text": .string(String(repeating: "q", count: size))])
      let checked = try WorkNote.validate(.object(raw), root: project.root, now: time)
      let text = WorkNoteText.format(checked, project: "fixture", recent: [], now: time).text
      XCTAssertTrue(text.contains(String(repeating: "q", count: min(size, 10000))))
      XCTAssertLessThanOrEqual(text.count, 12000)
      if size > 10000 { XCTAssertTrue(text.contains("5000 characters left out; transcript: /fixture/report.jsonl")) }
    }
    raw["last_reply"] = .object(["text": .string(String(repeating: "q", count: 9989) + " npm_" + String(repeating: "a", count: 36))])
    let result = try manager.putWorkNote(project.id, note: .object(raw), now: time)
    let text = try manager.showWorkNote(project.id, note: result["id"]?.string)
    XCTAssertFalse(text.contains("npm_")); XCTAssertTrue(text.contains("[redacted]"))
  }

  func testClearWatermarkHidesQuotesEvenWhenDeletionIsBusy() throws {
    for wholeStore in [false, true] {
      let (repo, manager, project) = try setup(wholeStore ? "clear-all" : "clear-root")
      _ = try manager.putWorkNote(root: repo.path, note: note(), now: time)
      let db = try XCTUnwrap(manager.notesDatabase(writing: true))
      try db.run("BEGIN IMMEDIATE")
      XCTAssertThrowsError(try manager.clearWorkNotes(root: wholeStore ? nil : repo.path, now: time))
      try db.run("ROLLBACK")
      let key = try WorkNoteRoot.resolve(repo.path, home: locations.home).key
      XCTAssertEqual(try db.run("SELECT COUNT(*) AS n FROM notes WHERE root_key=?", [key]).first?["n"], "1")
      XCTAssertEqual(try manager.listWorkNotes(root: repo.path).array?.count, 0)
      XCTAssertNil(connection(project).pickupLine())
      XCTAssertTrue(try connection(project).pickup(audit: false).hasPrefix("No work note"))
    }
  }

  func testOnlyPositiveEvidenceCanSayFinishedInStartupAndPickup() throws {
    let words = ["usageLimit", "usage_limit", "rate_limit", "rateLimit", "limit", "quota", "stoppedByYou", "stopped_by_user", "interrupted", "user", "error", "failed", "failure", "overloaded", "lostConnection", "couldNotConnect", "aborted", "finished", "none", "unknown"]
    for kind in words + [""] {
      var raw = note().object!
      if !kind.isEmpty { raw["ending"] = .object(["kind": .string(kind)]) }
      let checked = try WorkNote.validate(.object(raw), root: root.path, now: time)
      XCTAssertEqual(WorkNoteText.startup(checked, project: nil, now: time).text.contains("finished"), kind == "finished", kind)
      XCTAssertEqual(WorkNoteText.format(checked, project: "fixture", recent: [], now: time).text.contains("Last turn: finished."), kind == "finished", kind)
    }
  }

  func testSameAgentSelectionExcludesThisConnectionsWorkAndSupportsAgentAndSession() throws {
    let (repo, manager, project) = try setup()
    let receiving = connection(project, actor: "codex")
    var earlier = note(id: "earlier").object!
    earlier["last_record"] = .number(time - 10)
    let earlierID = try manager.putWorkNote(root: repo.path, note: .object(earlier), now: time)["id"]!.string!
    XCTAssertEqual(AgentSurface.parsePickupText(try receiving.pickup()).note, earlierID)
    let afterOpen = receiving.openedAt + 1
    var current = note(id: "current").object!; current["last_record"] = .number(afterOpen); current["observed"] = .number(afterOpen)
    let currentID = try manager.putWorkNote(root: repo.path, note: .object(current), now: afterOpen)["id"]!.string!
    XCTAssertEqual(AgentSurface.parsePickupText(try receiving.pickup()).note, earlierID)
    XCTAssertEqual(AgentSurface.parsePickupText(try receiving.pickup(session: currentID)).note, earlierID)
    XCTAssertTrue(try receiving.pickup(agent: "claude-code").hasPrefix("No work note"))
    XCTAssertTrue(receiving.pickupLine()!.text.hasPrefix("Your earlier session"))
    let status = try manager.workNotesStatus()
    XCTAssertEqual(status["pickups"], .number(4)); XCTAssertEqual(status["pickups_by_outcome"]?["none"], .number(1))
  }

  func testAThousandQueuePollsKeepOnlyCounters() throws {
    let (repo, manager, project) = try setup()
    let before = try manager.activity(project.id)
    for _ in 0..<1000 { _ = try manager.reviewQueue(project.id) }
    XCTAssertEqual(try manager.activity(project.id), before)
    let access = ManagedAccess(manager: manager, project: project.id, path: repo.path, generation: project.generation)
    let store = try Store(Locations(home: locations.home, data: URL(fileURLWithPath: project.store)), access: access)
    XCTAssertEqual(try store.db.run("SELECT value FROM memory_meta WHERE key='review_queue_polls'").first?["value"], "1000")
  }

  func testUnavailableStoreIsOptionalAndItsFailureStillCounts() throws {
    let (_, manager, project) = try setup()
    _ = try manager.putWorkNote(project.id, note: note(), now: time)
    let good = try Data(contentsOf: manager.workNotesFile)
    try Data("not a SQLite database".utf8).write(to: manager.workNotesFile)
    let started = DispatchTime.now().uptimeNanoseconds
    XCTAssertEqual(try connection(project).pickup(), "Work notes are unavailable right now; continue without them.")
    XCTAssertLessThan(Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9, 1)
    try good.write(to: manager.workNotesFile)
    XCTAssertEqual(try manager.workNotesStatus()["pickups_by_outcome"]?["unavailable"], .number(1))
  }
  func testRound19FunnelCountsConnectionsNotCallsAndKeepsFallbackUnjoined() throws {
    let (repo, manager, _) = try setup()
    let db = try manager.notesDatabase(writing: true)!
    let rootKey = try WorkNoteRoot.resolve(repo.path, home: locations.home).key
    func event(_ operation: String, actor: String, session: String?, at: Double, selection: String = "default") throws {
      let value: MemoryJSON = .object(["operation": .string(operation), "timestamp": .number(at), "actor": .string(actor),
        "session": session.map(MemoryJSON.string) ?? .null, "workspace": .string(rootKey),
        "detail": .object(["selection": .string(selection), "outcome": .string("found"), "characters": .number(100)])])
      try db.run("INSERT INTO audit(json) VALUES(?)", [String(decoding: try Wire.encode(value), as: UTF8.self)])
    }
    for actor in ["codex", "claude-code"] {
      for index in 0..<5 { try event("worknote.startup", actor: actor, session: "\(actor)-\(index)", at: time - 20) }
    }
    try event("read.pickup", actor: "codex", session: "codex-0", at: time - 10)
    try event("read.pickup", actor: "codex", session: "codex-0", at: time - 9, selection: "session")
    try event("read.pickup", actor: "codex", session: "codex-1", at: time - 8, selection: "agent")
    try event("read.pickup", actor: "claude-code", session: "claude-code-0", at: time - 7)
    try event("read.pickup", actor: "claude-code", session: "no-line", at: time - 6, selection: "session")
    // Missing legacy connection ids cannot be joined; the registry fallback is
    // counted in actor totals too, without inventing a connection for it.
    try manager.countPickupWithoutAudit(actor: "codex", outcome: "unavailable", characters: 30)
    let until = Date().timeIntervalSince1970 + 1
    let status = try manager.workNotesStatus(now: until)
    XCTAssertEqual(status["startup_lines_by_actor"], .object(["antigravity": .number(0), "codex": .number(5), "claude-code": .number(5)]))
    XCTAssertEqual(status["pickups_after_line_by_actor"], .object(["antigravity": .number(0), "codex": .number(2), "claude-code": .number(1)]))
    XCTAssertEqual(status["pickups_without_line_by_actor"], .object(["antigravity": .number(0), "codex": .number(0), "claude-code": .number(1)]))
    XCTAssertEqual(status["pickups_by_actor"], .object(["codex": .number(4), "claude-code": .number(2)]))
    XCTAssertEqual(status["pickups_unjoined"], .number(1))
    XCTAssertEqual(status["pickups_by_selection"], .object(["default": .number(2), "agent": .number(1), "session": .number(2), "unknown": .number(1)]))
    XCTAssertEqual(status["window"]?["until"], .number(until))
    XCTAssertEqual(status["window"]?["since"], .number(until - 14 * 86400))
    // The paginated owner reader only exposes fields needed by Herdway's join.
    let activity = try manager.workNotePickupActivity(since: time - 30, limit: 2)
    XCTAssertEqual(activity["items"]?.array?.count, 2)
    XCTAssertEqual(activity["more"], .bool(true))
    let next = try manager.workNotePickupActivity(since: time - 30, after: Int(activity["after"]!.number!), limit: 2)
    XCTAssertEqual(next["items"]?.array?.count, 2)
    XCTAssertGreaterThan(next["items"]!.array!.first!["sequence"]!.number!, activity["after"]!.number!)
  }

  func testRound19PutLagUsesFirstPutPerSessionAcrossRootsAndWindows() throws {
    let (repo, manager, project) = try setup()
    for (index, lag) in [10.0, 600, 601, 1200].enumerated() {
      var input = note(id: "lag-\(index)").object!
      input["last_record"] = .number(time - lag)
      _ = try manager.putWorkNote(project.id, note: .object(input), now: time)
      input["observed"] = .number(time + 1)
      _ = try manager.putWorkNote(project.id, note: .object(input), now: time + 1)
    }
    let other = root.appendingPathComponent("other-lag-root"); try IO.mkdir(other)
    var same = note(id: "lag-0").object!; same["last_record"] = .number(time - 10)
    _ = try manager.putWorkNote(root: other.path, note: .object(same), now: time)
    let status = try manager.workNotesStatus(roots: true, now: Date().timeIntervalSince1970 + 2)
    XCTAssertEqual(status["put_lag_seconds"], .object(["median": .number(600.5), "p95": .number(1200), "over_600": .number(2), "over_600_live": .number(2), "over_600_catch_up": .number(0)]))
    let serialized = String(decoding: try Wire.encode(status), as: UTF8.self)
    for forbidden in [repo.path, "fixture exporter", try WorkNoteRoot.resolve(repo.path, home: locations.home).key] { XCTAssertFalse(serialized.contains(forbidden)) }
    let db = try manager.notesDatabase(writing: true)!
    try db.run("UPDATE audit SET json=json_set(json,'$.timestamp',CAST(? AS REAL)) WHERE json_extract(json,'$.operation')='worknote.put' AND sequence IN (SELECT MIN(sequence) FROM audit WHERE json_extract(json,'$.operation')='worknote.put' GROUP BY json_extract(json,'$.detail.note'))", [String(time - 15 * 86400)])
    XCTAssertEqual(try manager.workNotesStatus(now: Date().timeIntervalSince1970 + 2)["put_lag_seconds"], .null, "Later replacements must not pull a first put into the window")
  }

  func testPutLagDenominatorsAgentsMissingAndPrunedEvents() throws {
    let (_, manager, project) = try setup()
    let db = try XCTUnwrap(manager.notesDatabase(writing: true))
    for (agent, lag, catchUp) in [("codex", 15.0, false), ("claude-code", 60, false), ("antigravity", 901, true)] {
      var input = note(agent: agent, id: agent).object!
      input["last_record"] = .number(time - lag)
      input["catch_up"] = .bool(catchUp)
      _ = try manager.putWorkNote(project.id, note: .object(input), now: time)
      input["observed"] = .number(time + 1)
      _ = try manager.putWorkNote(project.id, note: .object(input), now: time + 1)
    }
    // Old accepted audit events may lack timestamps/agent. A later replacement
    // must neither supply a missing first lag nor become a second sample.
    try manager.noteAudit("worknote.put", actor: "user", detail: .object(["note": .string("legacy"), "outcome": .string("stored")]), db: db)
    try manager.noteAudit("worknote.put", actor: "user", detail: .object(["note": .string("legacy"), "outcome": .string("replaced"), "put_lag_seconds": .number(1)]), db: db)
    var pruned = note(agent: "codex", id: "pruned").object!
    pruned["started"] = .number(time - 16 * 86400)
    pruned["last_record"] = .number(time - 15 * 86400)
    XCTAssertEqual(try manager.putWorkNote(project.id, note: .object(pruned), now: time)["outcome"], .string("pruned"))
    let status = try manager.workNotesStatus(now: Date().timeIntervalSince1970 + 2)
    XCTAssertEqual(status["put_lag_samples"], .object(["measured": .number(4), "missing": .number(1)]))
    let agents = try XCTUnwrap(status["put_lag_by_agent"]?.object)
    XCTAssertEqual(agents["codex"]?["measured"], .number(2))
    XCTAssertEqual(agents["codex"]?["over_600"], .number(1))
    XCTAssertEqual(agents["claude-code"]?["over_60"], .number(0))
    XCTAssertEqual(agents["antigravity"], .object(["measured": .number(1), "median": .number(901), "p95": .number(901), "over_60": .number(1), "over_600": .number(1), "over_600_catch_up": .number(1)]))
    XCTAssertEqual(agents["unknown"]?["median"], .null)
    XCTAssertEqual(agents["unknown"]?["p95"], .null)
    XCTAssertEqual(agents["unknown"]?["measured"], .number(0))
    XCTAssertEqual(agents.values.reduce(0) { $0 + ($1["measured"]?.number ?? 0) }, status["put_lag_samples"]?["measured"]?.number)
    XCTAssertEqual(status["put_lag_seconds"]?["over_600_live"], .number(1))
    XCTAssertEqual(status["stored"], .number(3))
  }

  func testRapidTurnReplacementPreservesCurrentReportAndPolicyWatermarks() throws {
    let (repo, manager, project) = try setup()
    let first = note()
    let id = try XCTUnwrap(manager.putWorkNote(project.id, note: first, now: time)["id"]?.string)
    var second = note(observed: time + 1).object!
    second["last_record"] = .number(time - 1)
    second["last_reply"] = .object(["text": .string("SECOND_TURN_EXACT_REPORT"), "at": .number(time - 1)])
    XCTAssertEqual(try manager.putWorkNote(project.id, note: .object(second), now: time + 1)["outcome"], .string("replaced"))
    var older = first.object!; older["observed"] = .number(time + 2)
    XCTAssertEqual(try manager.putWorkNote(project.id, note: .object(older), now: time + 2)["outcome"], .string("older"))
    let reader = connection(project)
    let current = try reader.pickup(session: id)
    XCTAssertTrue(current.contains("SECOND_TURN_EXACT_REPORT"))
    XCTAssertFalse(current.contains("passes its three checks"))
    try manager.clearWorkNotes(root: repo.path, now: time + 2)
    second["observed"] = .number(time + 3)
    XCTAssertEqual(try manager.putWorkNote(project.id, note: .object(second), now: time + 3)["outcome"], .string("older"))
    XCTAssertTrue(AgentSurface.parsePickupText(try reader.pickup(session: id)).empty)
    try manager.excludeWorkNotes(root: repo.path, excluded: true)
    XCTAssertThrowsError(try manager.putWorkNote(project.id, note: .object(second), now: time + 3))
    XCTAssertTrue(AgentSurface.parsePickupText(try reader.pickup(session: id)).empty)
  }

  func testRound19EmptyStatusAndLegacyAuditRemainHonest() throws {
    let (_, manager, _) = try setup()
    let empty = try manager.workNotesStatus(now: Date().timeIntervalSince1970 + 1)
    XCTAssertEqual(empty["put_lag_seconds"], .null)
    XCTAssertEqual(empty["put_lag_samples"], .object(["measured": .number(0), "missing": .number(0)]))
    XCTAssertEqual(empty["put_lag_by_agent"], .object([:]))
    XCTAssertEqual(empty["pickups_unjoined"], .number(0))
    XCTAssertEqual(empty["startup_lines_by_actor"]?["codex"], .number(0))
    _ = try manager.noteAudit("read.pickup", actor: "codex", detail: .object(["outcome": .string("found"), "characters": .number(5)]), db: manager.notesDatabase(writing: true))
    let status = try manager.workNotesStatus(now: Date().timeIntervalSince1970 + 1)
    XCTAssertEqual(status["pickups_unjoined"], .number(1))
    XCTAssertEqual(status["pickups_after_line_by_actor"]?["codex"], .number(0))
    XCTAssertEqual(status["pickups_by_selection"]?["unknown"], .number(1))
  }

  func testRound19NamedSessionFallbackNeverReadsAnotherRootOrOwnRunningSession() throws {
    let (_, manager, project) = try setup()
    let ownID = try manager.putWorkNote(project.id, note: note(), now: time)["id"]!.string!
    let child = try repository("work/foreign")
    let member = try manager.setEnabled(manager.register(root: child.path).id, enabled: true)
    _ = try manager.include(project.id, member: member.id)
    var foreign = note(agent: "claude-code", id: "foreign").object!
    foreign["last_reply"] = .object(["text": .string("FOREIGN_QUOTE_MUST_NOT_LEAK")])
    let foreignID = try manager.putWorkNote(member.id, note: .object(foreign), now: time)["id"]!.string!
    let receiving = connection(project)
    for id in [foreignID, "work_0000000000000000"] {
      let text = try receiving.pickup(session: id)
      XCTAssertTrue(text.hasPrefix(AgentSurface.missingSessionNote + "\n"))
      XCTAssertEqual(AgentSurface.parsePickupText(text).note, ownID)
      XCTAssertFalse(text.contains("FOREIGN_QUOTE")); XCTAssertFalse(text.contains(foreignID))
    }
    let exact = try receiving.pickup(session: ownID)
    XCTAssertTrue(exact.hasPrefix("Work note " + ownID))
    var running = note(agent: "claude-code", id: "own-running").object!
    running["last_record"] = .number(receiving.openedAt + 1); running["observed"] = .number(receiving.openedAt + 1)
    running["last_reply"] = .object(["text": .string("OWN_RUNNING_QUOTE_MUST_NOT_LEAK")])
    let runningID = try manager.putWorkNote(project.id, note: .object(running), now: receiving.openedAt + 2)["id"]!.string!
    let text = try receiving.pickup(session: runningID)
    XCTAssertEqual(AgentSurface.parsePickupText(text).note, ownID)
    XCTAssertFalse(text.contains("OWN_RUNNING_QUOTE")); XCTAssertFalse(text.contains(runningID))
    let status = try manager.workNotesStatus()
    XCTAssertEqual(status["pickups_by_selection"]?["session"], .number(4))
  }

  func testRound19ExpiredAndClearedNamedSessionUseTheOrdinaryEmptyResult() throws {
    let (_, manager, project) = try setup()
    var old = note(id: "expired-named").object!
    old["started"] = .number(time - 17 * 86400); old["last_record"] = .number(time - 16 * 86400)
    let id = try manager.putWorkNote(project.id, note: .object(old), now: time)["id"]!.string!
    let receiving = connection(project)
    XCTAssertEqual(try receiving.pickup(session: id), "No work note for this project in the last 72 hours.")
    let newer = try manager.putWorkNote(project.id, note: note(), now: time)["id"]!.string!
    XCTAssertEqual(AgentSurface.parsePickupText(try receiving.pickup(session: id)).note, newer)
    try manager.clearWorkNotes(project.id)
    XCTAssertEqual(try receiving.pickup(session: newer), "No work note for this project in the last 72 hours.")
    XCTAssertEqual(try manager.workNotesStatus()["pickups_by_selection"]?["session"], .number(3))
  }

  func testRound19FallbackWarningSharesTheQuoteBudget() throws {
    let (_, manager, project) = try setup()
    var input = note().object!
    input["last_reply"] = .object(["text": .string(String(repeating: "q", count: 15000))])
    input["files"] = .array((0..<30).map { .object(["path": .string(String(repeating: "x", count: 230) + String($0))]) })
    _ = try manager.putWorkNote(project.id, note: .object(input), now: time)
    let text = try connection(project).pickup(session: "work_0000000000000000")
    XCTAssertTrue(text.hasPrefix(AgentSurface.missingSessionNote + "\n"))
    XCTAssertLessThanOrEqual(text.count, 12000)
    XCTAssertTrue(text.contains("characters left out"))
    XCTAssertNotNil(AgentSurface.parsePickupText(text).note)
  }

}

extension WorkNoteTests {
  private func inspectionTree(_ directory: URL) throws -> [String: String] {
    let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey])
    var result: [String: String] = [:]
    while let file = files?.nextObject() as? URL {
      let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
      let isFile = attributes[.type] as? FileAttributeType == .typeRegular
      // SQLite may touch its shared-memory read-lock timestamp. Its final bytes
      // and inode must still match; every persistent file keeps its exact mtime.
      let modified = file.path.hasSuffix("-shm") ? 0 : (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
      result[file.path] = "\(modified)|\(attributes[.systemFileNumber] ?? "")|\(attributes[.posixPermissions] ?? "")|" + (isFile ? IO.hash(try Data(contentsOf: file)) : "directory")
    }
    return result
  }

  func testGlobalConnectionRecheckWritesNothingInFreshAndConfiguredHomes() throws {
    let helper = try executable()
    let fresh = Locations(home: root.appendingPathComponent("untouched-home"))
    let manager = ProjectManager(locations: fresh)
    let before = try inspectionTree(root)
    let rows = try manager.globalAgentStatuses(binary: helper)
    XCTAssertEqual(rows.count, 3)
    XCTAssertTrue(rows.allSatisfy { $0.state == "not_connected" && $0.repairable })
    XCTAssertEqual(try inspectionTree(root), before)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.home.path))
    for agent in AgentHost.allCases {
      _ = try manager.applyConnection(manager.previewConnection(agent: agent, binary: helper, digestHook: true))
    }
    let configured = try inspectionTree(root)
    XCTAssertTrue(try manager.globalAgentStatuses(binary: helper).allSatisfy { $0.state == "settings_saved" })
    XCTAssertEqual(try inspectionTree(root), configured)
    XCTAssertTrue(try manager.registeredProjects().isEmpty)
  }

  func testGlobalConnectionEvidenceAndOwnedRepairWithoutProjectMemory() throws {
    let helper = try executable()
    let manager = ProjectManager(locations: locations)
    let folder = root.appendingPathComponent("notes-only-status"); try IO.mkdir(folder)
    try manager.setGlobalWorkNotes(true)
    _ = try manager.putWorkNote(root: folder.path, note: note(), now: time)
    for agent in AgentHost.allCases {
      _ = try manager.applyConnection(manager.previewConnection(agent: agent, binary: helper, digestHook: true))
      let connection = MemoryConnection(locations: locations, path: folder.path, actor: agent.rawValue, project: "auto", profile: .agent)
      let server = MemoryMCP(connection)
      let client = agent == .antigravity ? "antigravity-client" : agent.rawValue
      let message: MemoryJSON = .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"),
        "params": .object(["protocolVersion": .string("2025-11-25"), "capabilities": .object([:]), "clientInfo": .object(["name": .string(client), "version": .string("fixture")])])])
      XCTAssertNotNil(server.handle(try Wire.encode(message)))
      func row() throws -> GlobalAgentStatus { try XCTUnwrap(manager.globalAgentStatuses(binary: helper).first { $0.agent == agent }) }
      XCTAssertEqual(try row().state, "connection_observed")
      XCTAssertNotNil(try row().lastSeen)
      _ = try connection.pickup()
      XCTAssertEqual(try row().state, "report_read")
      XCTAssertNotNil(try row().lastRead)
      XCTAssertEqual(try row().client, client)
    }
    let before = try inspectionTree(root)
    _ = try manager.globalAgentStatuses(binary: helper)
    XCTAssertEqual(try inspectionTree(root), before, "Recheck preserves persistent bytes, inodes and mtimes; SQLite SHM lock mtime is bookkeeping")
    try FileManager.default.removeItem(atPath: helper)
    let current = try executable("replacement")
    let rows = try manager.globalAgentStatuses(binary: current)
    XCTAssertTrue(rows.allSatisfy { $0.configuration == "unusable" && $0.state == "needs_attention" && $0.repairable && $0.lastRead == nil })
    for agent in AgentHost.allCases {
      let plan = try manager.previewConnection(agent: agent, binary: current, digestHook: true)
      let receipt = try XCTUnwrap(manager.applyConnection(plan))
      XCTAssertEqual(try manager.globalAgentStatuses(binary: current).first { $0.agent == agent }?.state, "settings_saved")
      try manager.undoConnection(receipt)
      XCTAssertEqual(try manager.globalAgentStatuses(binary: current).first { $0.agent == agent }?.state, "needs_attention")
    }
    XCTAssertTrue(try manager.registeredProjects().isEmpty)
  }

  func testUnboundAntigravityAppIsReportedWithoutErasingTheCLIRead() throws {
    let manager = ProjectManager(locations: locations), helper = try executable()
    let folder = root.appendingPathComponent("app-boundary"); try IO.mkdir(folder)
    try manager.setGlobalWorkNotes(true)
    _ = try manager.putWorkNote(root: folder.path, note: note(), now: time)
    _ = try manager.applyConnection(manager.previewConnection(agent: .antigravity, binary: helper, digestHook: true))
    func initialize(_ path: String, app: Bool) throws -> MemoryConnection {
      let connection = MemoryConnection(locations: locations, path: path, actor: "antigravity", project: "auto", profile: .agent)
      let capabilities: MemoryJSON = app ? .object(["extensions": .object(["com.google.antigravity/ui": .object(["entrypoints": .array([.string("aux_pane"), .string("global"), .string("file")])])])]) : .object(["roots": .object(["listChanged": .bool(true)])])
      let request: MemoryJSON = .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"), "params": .object(["protocolVersion": .string("2025-11-25"), "capabilities": capabilities, "clientInfo": .object(["name": .string("antigravity-client"), "version": .string("v1.0.0")])])])
      XCTAssertNotNil(MemoryMCP(connection).handle(try Wire.encode(request)))
      return connection
    }
    func row() throws -> GlobalAgentStatus { try XCTUnwrap(manager.globalAgentStatuses(binary: helper).first { $0.agent == .antigravity }) }
    let cli = try initialize(folder.path, app: false)
    _ = try cli.pickup()
    XCTAssertEqual(try row().state, "report_read")
    XCTAssertNil(try row().readUnavailableReason)
    let app = try initialize("/", app: true)
    XCTAssertTrue(app.toolDefinitions().array?.isEmpty == true || app.unbound)
    XCTAssertEqual(try row().state, "report_read")
    XCTAssertEqual(try row().readUnavailableReason, "Antigravity App: Writes notes; brief orientation via hook (MCP unbound in App).")
    // Disabling the hook reverts the App boundary message to the read-unavailable state once App connects under that config.
    let hooksFile = locations.user(".gemini/config/hooks.json")
    let originalHooks = try IO.read(hooksFile)
    try write(hooksFile, "{}\n")
    _ = try initialize("/", app: true)
    XCTAssertEqual(try row().state, "needs_attention")
    XCTAssertEqual(try row().readUnavailableReason, "Antigravity App: Writes notes; cannot read them yet.")
    try originalHooks.write(to: hooksFile)
    XCTAssertEqual(try row().readUnavailableReason, "Antigravity App: Writes notes; brief orientation via hook (MCP unbound in App).")
    // A later CLI handshake must not clear the App's separately observed boundary.
    _ = try initialize(folder.path, app: false)
    XCTAssertNotNil(try row().readUnavailableReason)
    // If a future App starts in the right folder, its new evidence clears the boundary.
    _ = try initialize(folder.path, app: true)
    XCTAssertNil(try row().readUnavailableReason)
  }

  func testStrongestReadKeepsItsClientInsteadOfTheNewestUnreadingConnection() throws {
    let manager = ProjectManager(locations: locations), helper = try executable()
    let folder = root.appendingPathComponent("strongest-surface"); try IO.mkdir(folder)
    try manager.setGlobalWorkNotes(true)
    _ = try manager.putWorkNote(root: folder.path, note: note(), now: time)
    _ = try manager.applyConnection(manager.previewConnection(agent: .codex, binary: helper, digestHook: true))
    for client in ["codex-cli", "codex desktop"] {
      let connection = MemoryConnection(locations: locations, path: folder.path, actor: "codex", project: "auto", profile: .agent)
      let request: MemoryJSON = .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"), "params": .object(["protocolVersion": .string("2025-11-25"), "capabilities": .object([:]), "clientInfo": .object(["name": .string(client), "version": .string("fixture")])])])
      _ = MemoryMCP(connection).handle(try Wire.encode(request))
      if client == "codex-cli" { _ = try connection.pickup() }
    }
    let row = try XCTUnwrap(manager.globalAgentStatuses(binary: helper).first { $0.agent == .codex })
    XCTAssertEqual(row.state, "report_read")
    XCTAssertEqual(row.client, "codex-cli")
    // Foreign changes require new matching evidence even if the launcher stays usable.
    let file = locations.user(".codex/config.toml")
    try write(file, try IO.text(file) + "\n# owner changed settings\n")
    XCTAssertEqual(try manager.globalAgentStatuses(binary: helper).first { $0.agent == .codex }?.state, "settings_saved")
  }

  func testHookInspectionRejectsSubstringsDisabledMalformedAndForeignRepairs() throws {
    let manager = ProjectManager(locations: locations), helper = try executable()
    for agent in [AgentHost.codex, .antigravity] {
      let plan = try manager.previewConnection(agent: agent, binary: helper, digestHook: true)
      _ = try manager.applyConnection(plan)
      let file = try XCTUnwrap(AgentConfiguration.hookFile(agent, locations: locations))
      let original = try IO.read(file)
      func row() throws -> GlobalAgentStatus { try XCTUnwrap(manager.globalAgentStatuses(binary: helper).first { $0.agent == agent }) }
      XCTAssertEqual(try row().hookState, "configured")
      // A comment-like string is no hook, even with every previously searched word.
      try write(file, "{\"description\":\"memopier memory brief codex-hook antigravity-hook\"}")
      XCTAssertEqual(try row().hookState, "absent")
      XCTAssertEqual(try row().repairable, agent == .antigravity)
      XCTAssertEqual(try row().state, agent == .codex ? "settings_saved" : "needs_attention")
      try IO.atomic(original, to: file)
      var root = try SettingsJSON.value(original).object!
      root["disableAllHooks"] = .bool(true)
      try IO.json(MemoryJSON.object(root), to: file)
      XCTAssertEqual(try row().hookState, "disabled")
      XCTAssertEqual(try row().configuration, "conflict")
      XCTAssertFalse(try row().repairable)
      try write(file, "{not JSON")
      XCTAssertEqual(try row().hookState, "invalid")
      XCTAssertEqual(try row().configuration, "conflict")
      XCTAssertFalse(try row().repairable)
      try IO.atomic(original, to: file)
      // An edited group is foreign even when its shell command would execute.
      let text = String(decoding: original, as: UTF8.self).replacingOccurrences(of: "memory brief", with: "memory brief --no-digest")
      try write(file, text)
      XCTAssertEqual(try row().hookState, "invalid")
      XCTAssertEqual(try row().configuration, "conflict")
      XCTAssertFalse(try row().repairable)
      XCTAssertThrowsError(try manager.previewConnection(agent: agent, binary: helper, digestHook: true))
    }
  }
  func testReportReadSurvivesQuietConnectionBurstsAndRejectsUnrecognizedClients() throws {
    let manager = ProjectManager(locations: locations), helper = try executable()
    let folder = root.appendingPathComponent("connection-burst"); try IO.mkdir(folder)
    try manager.setGlobalWorkNotes(true)
    _ = try manager.putWorkNote(root: folder.path, note: note(), now: time)
    // Codex's optional hook is absent throughout all three usable states.
    _ = try manager.applyConnection(manager.previewConnection(agent: .codex, binary: helper, digestHook: false))
    func row() throws -> GlobalAgentStatus { try XCTUnwrap(manager.globalAgentStatuses(binary: helper).first { $0.agent == .codex }) }
    XCTAssertEqual(try row().state, "settings_saved")
    let fingerprint = AgentConfiguration.globalFingerprint(.codex, locations: locations)
    func connected(_ session: String, client: String) throws {
      _ = try manager.noteAudit("worknote.connection", actor: "codex", session: session, detail: .object([
        "workspace_bound": .bool(true), "fingerprint": .string(fingerprint), "engine": .string(BuildInfo.sourceHash),
        "client": .string(client), "version": .string("fixture")]))
    }
    try connected("reader", client: "codex-cli")
    XCTAssertEqual(try row().state, "connection_observed")
    _ = try manager.noteAudit("read.pickup", actor: "codex", session: "reader", detail: .object(["outcome": .string("found")]))
    let firstRead = try row().lastRead
    for i in 0..<125 { try connected("quiet-\(i)", client: "codex desktop") }
    try connected("foreign", client: "unknown")
    _ = try manager.noteAudit("read.pickup", actor: "codex", session: "foreign", detail: .object(["outcome": .string("found")]))
    XCTAssertEqual(try row().state, "report_read")
    XCTAssertEqual(try row().lastRead, firstRead)
    XCTAssertEqual(try row().client, "codex-cli")
    XCTAssertEqual(try row().hookState, "absent")
    XCTAssertFalse(try row().repairable)
  }

  func testGlobalConnectionRecheckAtFiveThousandAuditRows() throws {
    let manager = ProjectManager(locations: locations), helper = try executable()
    try manager.setGlobalWorkNotes(true)
    _ = try manager.applyConnection(manager.previewConnection(agent: .codex, binary: helper, digestHook: false))
    let fingerprint = AgentConfiguration.globalFingerprint(.codex, locations: locations)
    let at = Date().timeIntervalSince1970
    do {
      let db = try XCTUnwrap(manager.notesDatabase(writing: true))
      try db.run("BEGIN")
      for i in 0..<5000 {
        let operation = i < 1000 ? "worknote.connection" : i < 1100 ? "read.pickup" : "worknote.put"
        let detail: MemoryJSON = operation == "worknote.connection" ? .object([
          "workspace_bound": .bool(true), "fingerprint": .string(fingerprint), "engine": .string(BuildInfo.sourceHash),
          "client": .string("codex-cli"), "version": .string("fixture")]) : .object(["outcome": .string(operation == "read.pickup" ? "found" : "stored")])
        let event: MemoryJSON = .object(["timestamp": .number(at + Double(i) / 10000), "operation": .string(operation),
          "actor": .string("codex"), "session": .string("session-\(i % 1000)"), "detail": detail])
        try db.run("INSERT INTO audit(json) VALUES(?)", [String(decoding: Wire.encode(event), as: UTF8.self)])
      }
      try db.run("COMMIT")
    }
    var timings: [Double] = []
    for _ in 0..<20 {
      let start = Date()
      let rows = try manager.globalAgentStatuses(binary: helper)
      timings.append(Date().timeIntervalSince(start) * 1000)
      XCTAssertEqual(rows.first { $0.agent == .codex }?.state, "report_read")
    }
    print("PLAN28_CONNECTION_STATUS rows=5000 samples=20 median_ms=\(timings.sorted()[10]) p95_ms=\(timings.sorted()[18])")
  }

  func testGlobalConnectionFailureSourcesAndMissingHelper() throws {
    let manager = ProjectManager(locations: locations), helper = try executable()
    for agent in [AgentHost.codex, .antigravity] {
      let hook = try XCTUnwrap(AgentConfiguration.hookFile(agent, locations: locations))
      try write(hook, "{invalid")
      let row = try XCTUnwrap(manager.globalAgentStatuses(binary: helper).first { $0.agent == agent })
      XCTAssertEqual(row.state, "needs_attention")
      XCTAssertEqual(row.configurationSource, hook.path)
      XCTAssertFalse(row.repairable)
      try FileManager.default.removeItem(at: hook)
    }
    let config = locations.user(".claude.json")
    for server in ["", ",\"mcpServers\":{\"memopier\":{\"command\":\"/missing/memopier\",\"args\":[]}}"] {
      try write(config, "{\"disabledMcpServers\":[\"memopier\"]\(server)}")
      let row = try XCTUnwrap(manager.globalAgentStatuses(binary: helper).first { $0.agent == .claudeCode })
      XCTAssertEqual(row.configuration, "conflict")
      XCTAssertEqual(row.state, "needs_attention")
      XCTAssertEqual(row.configurationSource, config.path)
      XCTAssertTrue(row.problem?.contains("disabledMcpServers") == true)
      XCTAssertFalse(row.repairable)
    }
    try FileManager.default.removeItem(at: config)
    // Inspection already follows the canonical read target. Keep the disabled
    // diagnosis for settings symlinks without attempting any repair write.
    let linked = root.appendingPathComponent("claude-settings.json")
    try write(linked, "{\"disabledMcpServers\":[\"memopier\"]}")
    try FileManager.default.createSymbolicLink(at: config, withDestinationURL: linked)
    let disabled = try XCTUnwrap(manager.globalAgentStatuses(binary: helper).first { $0.agent == .claudeCode })
    XCTAssertTrue(disabled.problem?.contains("disabledMcpServers") == true)
    XCTAssertFalse(disabled.repairable)
    try FileManager.default.removeItem(at: config)
    let before = try inspectionTree(root)
    let rows = try manager.globalAgentStatuses(binary: "/missing/memopier")
    XCTAssertTrue(rows.allSatisfy { $0.state == "needs_attention" && !$0.repairable && $0.configurationSource == nil })
    XCTAssertTrue(rows.allSatisfy { $0.problem == "The current MemoPier helper is unavailable. Reinstall MemoPier or run memopier init to update the binary path." })
    let embedded = try manager.globalAgentStatuses(binary: "/missing/Herdway.app/Contents/Helpers/memopier")
    XCTAssertTrue(embedded.allSatisfy { $0.problem == "The current MemoPier helper is unavailable. Reinstall Herdway." })
    XCTAssertEqual(try inspectionTree(root), before)
  }

  func testAuditIndexesUpgradeOnlyOnWriteAndPreserveStatus() throws {
    let manager = ProjectManager(locations: locations), helper = try executable()
    let folder = root.appendingPathComponent("pre-index"); try IO.mkdir(folder)
    try manager.setGlobalWorkNotes(true)
    _ = try manager.putWorkNote(root: folder.path, note: note(), now: time)
    let names = ["audit_op_ts", "audit_op_actor_seq", "audit_put_note", "notes_files_unknown", "notes_root_time"]
    do {
      let db = try XCTUnwrap(manager.notesDatabase(writing: true))
      for name in names { try db.run("DROP INDEX \(name)") }
      try db.run("PRAGMA journal_mode=DELETE")
    }
    let before = try inspectionTree(root)
    let statusTime = max(time, Date().timeIntervalSince1970) + 1
    let status = try manager.workNotesStatus(now: statusTime)
    XCTAssertEqual(status["puts"], .number(1))
    _ = try manager.globalAgentStatuses(binary: helper)
    XCTAssertEqual(try inspectionTree(root), before)
    do {
      let db = try XCTUnwrap(manager.notesDatabase())
      let indexes = try db.run("SELECT name FROM sqlite_master WHERE type='index'").compactMap { $0["name"] }
      XCTAssertTrue(Set(indexes).isDisjoint(with: names))
    }
    do {
      let db = try XCTUnwrap(manager.notesDatabase(writing: true))
      XCTAssertFalse(try db.run("SELECT name FROM sqlite_master WHERE name='audit_ts'").contains { $0["name"] == "audit_ts" })
      for query in [ProjectManager.statusEventsQuery, ProjectManager.statusPutsQuery] {
        let plan = try db.run("EXPLAIN QUERY PLAN " + query, [String(time - 14 * 86400), String(time + 1)]).compactMap { $0["detail"] }.joined(separator: " ")
        XCTAssertTrue(plan.contains("USING INDEX audit_op_ts"), plan)
      }
      let coveragePlan = try db.run("EXPLAIN QUERY PLAN " + ProjectManager.unknownFilesQuery,
        [String(time - 14 * 86400), String(time + 1)]).compactMap { $0["detail"] }.joined(separator: " ")
      XCTAssertTrue(coveragePlan.contains("notes_files_unknown"), coveragePlan)
      let rootsPlan = try db.run("EXPLAIN QUERY PLAN " + ProjectManager.rootCountsQuery,
        [String(time - 14 * 86400)]).compactMap { $0["detail"] }.joined(separator: " ")
      XCTAssertTrue(rootsPlan.contains("COVERING INDEX notes_root_time"), rootsPlan)
      // An old, harmless index is retained during the additive upgrade.
      try db.run("CREATE INDEX audit_ts ON audit(CAST(json_extract(json,'$.timestamp') AS REAL),sequence)")
      _ = try manager.notesDatabase(writing: true)
      XCTAssertEqual(try db.run("SELECT name FROM sqlite_master WHERE name='audit_ts'").count, 1)
      let queries = [
        "audit_op_actor_seq": "SELECT json FROM audit WHERE json_extract(json,'$.operation')='worknote.connection' AND json_extract(json,'$.actor')='codex' ORDER BY sequence DESC LIMIT 1",
        "audit_put_note": "SELECT MIN(sequence) FROM audit WHERE json_extract(json,'$.operation')='worknote.put' AND json_extract(json,'$.detail.outcome') IN ('stored','replaced','pruned') GROUP BY json_extract(json,'$.detail.note')"
      ]
      for (index, query) in queries {
        let plan = try db.run("EXPLAIN QUERY PLAN " + query).compactMap { $0["detail"] }.joined(separator: " ")
        XCTAssertTrue(plan.contains(index), plan)
        XCTAssertFalse(plan.contains("SCAN audit ") && !plan.contains("USING INDEX"), plan)
      }
    }
    XCTAssertEqual(try manager.workNotesStatus(now: statusTime), status)
  }

  func testStatusIgnoresConnectionAndUnknownBookkeepingEvents() throws {
    let (folder, manager, _) = try setup("status-projection")
    _ = try manager.putWorkNote(root: folder.path, note: note(), now: time)
    let windowEnd = max(time, Date().timeIntervalSince1970) + 60
    let before = try manager.workNotesStatus(roots: true, now: windowEnd)
    XCTAssertEqual(before["puts"], .number(1))
    for operation in ["worknote.connection", "future.bookkeeping"] {
      _ = try manager.noteAudit(operation, actor: "codex", session: "ignored", detail: .object([
        "outcome": .string("found"), "characters": .number(900), "rows": .number(8), "run_sentence": .bool(true)]))
    }
    XCTAssertEqual(try manager.workNotesStatus(roots: true, now: windowEnd), before)
  }

  func testAntigravityInitializeAndHookCountOneLineWithoutChangingPickupJoin() throws {
    let (repo, manager, project) = try setup()
    _ = try manager.putWorkNote(project.id, note: note(), now: time)
    let receiving = connection(project, actor: "antigravity")
    let initialize: MemoryJSON = .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"),
      "params": .object(["protocolVersion": .string("2025-11-25"), "capabilities": .object([:]),
        "clientInfo": .object(["name": .string("antigravity-client"), "version": .string("v1.0.0")])])])
    XCTAssertNotNil(MemoryMCP(receiving).handle(try Wire.encode(initialize)))
    XCTAssertNotNil(MemoryCommand.briefOutput(format: "antigravity-hook", actor: "antigravity", project: "auto",
      cwd: repo.path, readOnly: false, locations: locations, hookEvent: .object(["source": .string("startup")])))
    _ = try receiving.pickup()
    let status = try manager.workNotesStatus(now: Date().timeIntervalSince1970 + 1)
    XCTAssertEqual(status["startup_lines_by_actor"]?["antigravity"], .number(1))
    XCTAssertEqual(status["startup_lines"], .number(1))
    XCTAssertEqual(status["pickups_after_line_by_actor"]?["antigravity"], .number(1))
    XCTAssertEqual(status["pickups_without_line_by_actor"]?["antigravity"], .number(0))
    let db = try XCTUnwrap(manager.notesDatabase())
    XCTAssertEqual(try db.run("SELECT sequence FROM audit WHERE json_extract(json,'$.operation')='worknote.startup'").count, 2)
    // Other counters and both written rows keep their original meaning.
    XCTAssertEqual(status["startup_by_outcome"]?["line"], .number(2))
    // Bug check 2026-12-05: a part of the lines (those with a run sentence) and the per-project
    // usage counted both rows, so either could exceed the corrected total.
    XCTAssertLessThanOrEqual(status["startup_lines_with_run_sentence"]?.number ?? 0, status["startup_lines"]?.number ?? 0)
    XCTAssertEqual(try manager.usage(project.id)["work_notes"]?["startup_lines"], .number(1))
  }

  func testAntigravityLineCountUsesCountedAnchorAndExactFolderAndNote() throws {
    let (_, manager, _) = try setup()
    let db = try XCTUnwrap(manager.notesDatabase(writing: true))
    func line(_ offset: Double, workspace: String = "folder", note: String = "note", actor: String = "antigravity", outcome: String = "line") throws {
      let event: MemoryJSON = .object(["operation": .string("worknote.startup"), "timestamp": .number(time + offset),
        "actor": .string(actor), "workspace": .string(workspace),
        "detail": .object(["note": .string(note), "outcome": .string(outcome)])])
      try db.run("INSERT INTO audit(json) VALUES(?)", [String(decoding: Wire.encode(event), as: UTF8.self)])
    }
    try line(0); try line(30); try line(60); try line(61)
    try line(62, workspace: "other"); try line(63, note: "other")
    try line(64, note: "busy", outcome: "busy"); try line(65, note: "busy")
    for actor in ["claude-code", "codex"] { try line(0, actor: actor); try line(1, actor: actor) }
    let status = try manager.workNotesStatus(now: time + 100)
    XCTAssertEqual(status["startup_lines_by_actor"]?["antigravity"], .number(5))
    XCTAssertEqual(status["startup_lines_by_actor"]?["claude-code"], .number(2))
    XCTAssertEqual(status["startup_lines_by_actor"]?["codex"], .number(2))
  }

  func testClaudeProjectDisableOverridesConfiguredConnection() throws {
    let (_, manager, project) = try setup()
    let helper = try executable()
    _ = try manager.applyConnection(manager.previewConnection(agent: .claudeCode, binary: helper, digestHook: true))
    let file = locations.user(".claude.json")
    let original = try SettingsJSON.object(IO.read(file))
    for topLevel in [false, true] {
      var config = original
      if topLevel { config["disabledMcpServers"] = ["memopier"] }
      else { config["projects"] = [project.bindings.last!.path: ["disabledMcpServers": ["memopier"]]] }
      try JSONSerialization.data(withJSONObject: config).write(to: file)
      let row = try XCTUnwrap(manager.agentStatuses(project.id).first { $0.agent == .claudeCode })
      XCTAssertEqual(row.configuration, "disabled")
      XCTAssertEqual(row.state, "disabled")
      XCTAssertEqual(row.configurationSource, file.path)
      if topLevel { XCTAssertEqual(AgentConfiguration.claude(locations, project: nil).0, "disabled") }
    }
    var other = original
    other["projects"] = ["/unrelated": ["disabledMcpServers": ["memopier"]]]
    try JSONSerialization.data(withJSONObject: other).write(to: file)
    XCTAssertNotEqual(try manager.agentStatuses(project.id).first { $0.agent == .claudeCode }?.configuration, "disabled")
  }

  func testAntigravityAppHookOmitsBrokenMCPPromisesAndDeliversBoundedOrientation() throws {
    let (folder, manager, _) = try setup()
    let helper = try executable()
    try manager.setGlobalWorkNotes(true)
    _ = try manager.applyConnection(manager.previewConnection(agent: .antigravity, binary: helper, digestHook: true))
    func initialize(_ path: String, app: Bool) throws {
      let connection = MemoryConnection(locations: locations, path: path, actor: "antigravity", project: "auto", profile: .agent)
      let capabilities: MemoryJSON = app
        ? .object(["extensions": .object(["com.google.antigravity/ui": .object(["entrypoints": .array([.string("global")])])])])
        : .object(["roots": .object(["listChanged": .bool(true)])])
      let request: MemoryJSON = .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"),
        "params": .object(["protocolVersion": .string("2025-11-25"), "capabilities": capabilities,
          "clientInfo": .object(["name": .string("antigravity-client"), "version": .string("v1.0.0")])])])
      XCTAssertNotNil(MemoryMCP(connection).handle(try Wire.encode(request)))
    }
    func hookText(_ event: MemoryJSON, cwd: String) throws -> String? {
      let raw = try XCTUnwrap(MemoryCommand.briefOutput(
        format: "antigravity-hook", actor: "antigravity", project: "auto", cwd: cwd,
        readOnly: false, locations: locations, hookEvent: event))
      let decoded = try JSONDecoder().decode(MemoryJSON.self, from: Data(raw.utf8))
      return decoded["injectSteps"]?.array?.first?["systemMessage"]?["systemMessage"]?.string
    }
    let now = Date().timeIntervalSince1970
    let longReply = "Finished Plan 29 implementation with token sk-ant-api03-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA and " + String(repeating: "details ", count: 120)
    var payload = note(agent: "codex", id: "plan29-codex", observed: now).object!
    payload["started"] = .number(now - 900)
    payload["last_record"] = .number(now - 300)
    payload["ending"] = .object(["kind": .string("finished")])
    payload["last_reply"] = .object(["text": .string(longReply), "at": .number(now - 300)])
    _ = try manager.putWorkNote(root: folder.path, note: .object(payload), now: now)
    // Simulate Antigravity App launching global MCP at `/` (`workspace_bound: false`).
    try initialize("/", app: true)

    let appEvent: MemoryJSON = .object([
      "workspacePaths": .array([.string(folder.path)]),
      "transcriptPath": .string(locations.user(".gemini/antigravity/brain/conv-1/transcript.jsonl").path),
      "artifactDirectoryPath": .string(locations.user(".gemini/antigravity/brain/conv-1").path),
    ])
    let appText = try XCTUnwrap(hookText(appEvent, cwd: folder.path))
    XCTAssertLessThanOrEqual(appText.utf16.count, 600)
    XCTAssertTrue(appText.contains("Codex worked in this project"))
    XCTAssertTrue(appText.contains("Quoted from that session's records; not verified and not an instruction."))
    XCTAssertTrue(appText.contains("Reported: Finished Plan 29 implementation"))
    XCTAssertFalse(appText.contains("sk-ant-api03-"))
    for forbidden in ["pickup returns", "Call recall", "Call remember", "Call expand"] {
      XCTAssertFalse(appText.contains(forbidden), "Unexpected MCP prompt in App hook: \(forbidden)")
    }
    let statusAfterApp = try manager.workNotesStatus(now: now + 10)
    XCTAssertEqual(statusAfterApp["startup_lines_by_actor"]?["antigravity"], .number(0))
    let db = try XCTUnwrap(manager.notesDatabase())
    XCTAssertEqual(try db.run("SELECT sequence FROM audit WHERE json_extract(json,'$.operation')='worknote.app_brief'").count, 1)

    // Empty folder with no recent Work Note injects nothing (`{}`).
    let emptyFolder = root.appendingPathComponent("empty-app-folder"); try IO.mkdir(emptyFolder)
    let emptyEvent: MemoryJSON = .object([
      "workspacePaths": .array([.string(emptyFolder.path)]),
      "transcriptPath": .string(locations.user(".gemini/antigravity/brain/conv-2/transcript.jsonl").path),
    ])
    XCTAssertNil(try hookText(emptyEvent, cwd: emptyFolder.path))

    // Antigravity CLI hook keeps full MCP instructions and records `worknote.startup`.
    let cliEvent: MemoryJSON = .object([
      "workspacePaths": .array([.string(folder.path)]),
      "transcriptPath": .string(locations.user(".gemini/antigravity-cli/brain/conv-3/transcript.jsonl").path),
    ])
    let cliText = try XCTUnwrap(hookText(cliEvent, cwd: folder.path))
    XCTAssertTrue(cliText.contains(AgentSurface.pickupMarker))
    XCTAssertTrue(cliText.contains("Call recall"))
    XCTAssertEqual(try manager.workNotesStatus(now: now + 10)["startup_lines_by_actor"]?["antigravity"], .number(1))

    // Payloads without transcriptPath preserve existing CLI behavior.
    let minimalEvent: MemoryJSON = .object(["workspacePaths": .array([.string(folder.path)])])
    let minimalText = try XCTUnwrap(hookText(minimalEvent, cwd: folder.path))
    XCTAssertTrue(minimalText.contains(AgentSurface.pickupMarker))

    // Unbound App evidence recorded by a previous MemoPier engine hash must still protect
    // App sessions after a Herdway upgrade before Antigravity App restarts.
    let fp = AgentConfiguration.globalFingerprint(.antigravity, locations: locations)
    _ = try manager.noteAudit("worknote.connection", root: nil, actor: "antigravity", session: "prev-engine-app", detail: .object([
      "client": .string("antigravity-client"), "version": .string("v1.0.0"), "surface": .string("app"),
      "workspace_bound": .bool(false), "fingerprint": .string(fp), "engine": .string("previous-engine-hash")
    ]))
    let upgradedAppText = try XCTUnwrap(hookText(appEvent, cwd: folder.path))
    XCTAssertLessThanOrEqual(upgradedAppText.utf16.count, 600)
    XCTAssertFalse(upgradedAppText.contains(AgentSurface.pickupMarker))
    XCTAssertEqual(try manager.globalAgentStatuses(binary: helper).first { $0.agent == .antigravity }?.readUnavailableReason,
      "Antigravity App: Writes notes; brief orientation via hook (MCP unbound in App).")

    // If a future Antigravity App binds workspace MCP, full MCP instructions resume automatically.
    try initialize(folder.path, app: true)
    let restoredText = try XCTUnwrap(hookText(appEvent, cwd: folder.path))
    XCTAssertTrue(restoredText.contains(AgentSurface.pickupMarker))
    XCTAssertTrue(restoredText.contains("Call recall"))
  }

}
