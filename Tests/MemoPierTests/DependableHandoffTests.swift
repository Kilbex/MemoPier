import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

extension WorkNoteTests {
  func testClassificationCostAndConcurrentReaders() throws {
    let (repo, manager, project) = try setup()
    _ = try manager.putWorkNote(root: repo.path, note: note())
    // The concurrent readers are Codex connections, so the lookup of Claude Code's notes is on their path.
    try claudeNotes(memory(repo), files: 2)
    var expected: [String: SessionMemoryScope] = [:]
    for index in 0..<100 {
      let top = index == 0 ? repo : root.appendingPathComponent("repo-\(index)")
      if index != 0 { try IO.mkdir(top); XCTAssertNotNil(Run.git(top.path, ["init", "-q"])) }
      let id = index == 0 ? project.id : index < 3 ? try manager.setEnabled(manager.register(root: top.path).id, enabled: true).id : nil
      for sub in ["one", "one/two", "one/two/three"] {
        let sub = top.appendingPathComponent(sub)
        try IO.mkdir(sub)
        expected[sub.path] = SessionMemoryScope(path: top.path, projectRoot: id == nil ? nil : top.path,
          groupIdentity: id == nil ? Wire.persistentIdentity(top.appendingPathComponent(".git").path) : nil,
          projectID: id, enabled: id != nil, readable: id != nil)
      }
      for kind in ["plain", "missing"] {
        let folder = root.appendingPathComponent("\(kind)-\(index)")
        if kind == "plain" { try IO.mkdir(folder) }
        expected[folder.path] = .init(path: folder.path, enabled: false, readable: false)
      }
    }
    #if DEBUG
    var holds: [Double] = [], spawns = 0
    FileLock.holdObserver = { holds.append($0) }
    Run.spawnObserver = { spawns += 1 }
    defer { FileLock.holdObserver = nil; Run.spawnObserver = nil }
    #endif
    let paths = Array(expected.keys)
    let start = Date()
    let actual = try manager.sessionScopes(paths: paths)
    let duration = Date().timeIntervalSince(start)
    XCTAssertEqual(actual, expected)
    XCTAssertLessThan(duration, 2.0)
    #if DEBUG
    XCTAssertLessThan(try XCTUnwrap(holds.max()), 0.100)
    XCTAssertLessThan(holds.reduce(0, +), 0.250)
    XCTAssertLessThanOrEqual(spawns, 3)
    print("SCOPE_FIXTURE folders=\(paths.count) elapsed_ms=\(duration * 1000) holds_ms=\(holds.map { $0 * 1000 }) subprocesses=\(spawns)")
    #endif
    let done = DispatchSemaphore(value: 0), began = DispatchSemaphore(value: 0)
    let home = manager.locations
    DispatchQueue.global().async {
      let connection = MemoryConnection(locations: home, path: repo.path, actor: "codex", project: project.id, profile: .agent)
      began.signal()
      for _ in 0..<20 {
        let text = (try? connection.pickup()) ?? ""
        XCTAssertNotNil(AgentSurface.parsePickupText(text).note)
        XCTAssertTrue(text.contains("\nClaude Code keeps 2 notes of its own for this folder"))
      }
      done.signal()
    }
    began.wait()
    defer { _ = done.wait(timeout: .now() + 10) }
    for _ in 0..<20 { _ = try manager.sessionScopes(paths: paths) }
    XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
  }

  func testOwnerInspectionReleasesPolicyBeforeGitAndAdmissionExpires() throws {
    let (repo, manager, project) = try setup()
    let member = root.appendingPathComponent("included")
    try IO.mkdir(member)
    XCTAssertNotNil(Run.git(member.path, ["init", "-q"]))
    let included = try manager.setEnabled(manager.register(root: member.path).id, enabled: true)
    let parent = try manager.setIncludes(project.id, members: [included.id])
    let policy = manager.directory.appendingPathComponent("policy.lock")
    #if DEBUG
    var spawns = 0
    Run.spawnObserver = {
      spawns += 1
      XCTAssertNotNil(try? FileLock(policy, wait: 0, shared: true, existingOnly: true))
    }
    defer { Run.spawnObserver = nil }
    #endif
    XCTAssertEqual(try manager.inspect(parent.id)["projects"]?.array?.first?["binding_status"], .string("valid"))
    _ = try manager.agentStatuses(parent.id)
    #if DEBUG
    XCTAssertGreaterThan(spawns, 0)
    spawns = 0
    Run.spawnObserver = { spawns += 1 }
    #endif
    try manager.locked {
      try manager.validateForAccess(parent, path: repo.path)
      #if DEBUG
      let first = spawns
      #endif
      try manager.validateForAccess(parent, path: repo.path)
      #if DEBUG
      XCTAssertEqual(spawns, first)
      XCTAssertGreaterThan(first, 0)
      #endif
    }
    #if DEBUG
    Run.spawnObserver = nil
    #endif
    let artifact = repo.appendingPathComponent("Herdway/.memopier-managed")
    try IO.mkdir(artifact.deletingLastPathComponent())
    try Data().write(to: artifact)
    XCTAssertNotNil(Run.git(repo.path, ["add", "-f", "--", "Herdway/.memopier-managed"]))
    XCTAssertThrowsError(try manager.validateForAccess(parent, path: repo.path)) { error in
      XCTAssertEqual(MemoryAPIError.wrapping(error).code, "tracked_artifacts")
    }
  }

  func testBareRepositoryRetainsItsLegacyCommonDirectoryIdentity() throws {
    let outer = root.appendingPathComponent("checkout")
    try IO.mkdir(outer)
    XCTAssertNotNil(Run.git(outer.path, ["init", "-q"]))
    let bare = outer.appendingPathComponent("archive.git")
    let manager = ProjectManager(locations: locations)
    try IO.mkdir(bare)
    XCTAssertNotNil(Run.git(bare.path, ["init", "--bare", "-q"]))
    let registered = try manager.register(root: bare.path)
    let old = try XCTUnwrap(Wire.fileIdentity(bare.path))
    try manager.locked {
      var registry = try manager.load()
      registry.format = 1
      registry.projects[0].bindings[0].identity = old
      registry.projects[0].bindings[0].gitIdentity = old
      try IO.json(registry, to: manager.directory.appendingPathComponent("projects.json"))
    }
    let upgraded = try XCTUnwrap(manager.registeredProjects().first)
    XCTAssertEqual(upgraded.id, registered.id)
    XCTAssertEqual(upgraded.bindings.first?.gitIdentity, Wire.persistentIdentity(bare.path))
    XCTAssertNil(upgraded.bindings.first?.gitRelativePath)
  }

  func testForecastMatchesAgentSizingAndDiscardsAChangedPolicy() throws {
    let (repo, manager, project) = try setup()
    _ = try manager.putWorkNote(root: repo.path, note: note())
    let ordinary = ["codex", "claude-code"].map {
      MemoryConnection(locations: manager.locations, path: repo.path, actor: $0, project: project.id, profile: .agent)
    }
    let tools = try ordinary[0].agentToolDefinitions().array
    let longest = try XCTUnwrap(ordinary.compactMap { try $0.startupText() }.max { $0.utf16.count < $1.utf16.count })
    let policy = manager.directory.appendingPathComponent("policy.lock")
    #if DEBUG
    var change = false, spawns = 0
    Run.spawnObserver = {
      spawns += 1
      XCTAssertNotNil(try? FileLock(policy, wait: 0, shared: true, existingOnly: true))
      if change { change = false; try? manager.setGlobalWorkNotes(false) }
    }
    defer { Run.spawnObserver = nil }
    #endif
    let result = try XCTUnwrap(manager.contextForecast(project: project.id, path: repo.path, countTokens: { $0.count }))
    XCTAssertEqual(result.units, longest.utf16.count)
    XCTAssertEqual(result.bytes, longest.utf8.count)
    XCTAssertEqual(result.tokens, longest.count)
    XCTAssertEqual(result.tools, tools)
    #if DEBUG
    XCTAssertGreaterThan(spawns, 0)
    change = true
    XCTAssertNil(try manager.contextForecast(project: project.id, path: repo.path, countTokens: { _ in
      XCTFail("An obsolete estimate reached its consumer"); return 0
    }))
    #else
    _ = policy
    #endif
  }

  func testIndexedRootStatusAcrossAYearOfAudit() throws {
    let (_, manager, _) = try setup()
    var roots: [WorkNoteRoot] = []
    let db = try XCTUnwrap(manager.notesDatabase(writing: true))
    try db.run("CREATE TEMP TABLE fixture_roots(k TEXT)")
    for n in 0..<48 {
      let folder = root.appendingPathComponent("notes-\(n)")
      try IO.mkdir(folder)
      let binding = try WorkNoteRoot.resolve(folder.path, home: locations.home)
      try db.run("INSERT INTO fixture_roots VALUES(?)", [binding.key])
      _ = try manager.putWorkNote(root: folder.path, note: note())
      roots.append(binding)
    }
    try db.run("""
      WITH RECURSIVE n(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM n WHERE i<135999)
      INSERT INTO audit(json)
      SELECT json_object('workspace',k,'operation',CASE WHEN (i/48)%2=0 THEN 'read.pickup' ELSE 'worknote.put' END,
        'timestamp',1,'detail',json_object('outcome',CASE WHEN (i/48)%2=0 THEN 'found' ELSE 'stored' END))
      FROM n JOIN fixture_roots ON fixture_roots.rowid=(i%48)+1
      """)
    let start = Date()
    let result = try manager.workNoteRootStatuses(roots)
    let elapsed = Date().timeIntervalSince(start)
    XCTAssertEqual(result.count, 48)
    XCTAssertTrue(result.values.allSatisfy { $0["last_read"] == .number(1) && $0["notes"]?.array?.count == 1 })
    print("ROOT_STATUS_FIXTURE folders=48 audit_rows=136048 ms=\(elapsed * 1000)")
    XCTAssertLessThan(elapsed, 0.150)
  }

  func testForecastUpgradesAnOlderStoreOnlyInItsPrivateCopy() throws {
    let (repo, manager, project) = try setup()
    let storeLocation = Locations(home: locations.home, data: URL(fileURLWithPath: project.store))
    let stored = try Database(storeLocation.file("memopier.sqlite"), managementInspection: true)
    try stored.run("PRAGMA user_version=2")
    try stored.run("UPDATE memory_meta SET value='previous-rules' WHERE key='secret_rules'")
    let snapshot = ProjectManager(locations: locations, forecast: try manager.locked { try manager.load() })
    let gate = ManagedAccess(manager: snapshot, project: project.id, path: repo.path, generation: project.generation)
    let projection = try Store(storeLocation, access: gate)
    XCTAssertEqual(try projection.db.run("PRAGMA user_version").first?["user_version"], String(Store.currentSchema))
    XCTAssertEqual(try projection.db.run("SELECT value FROM memory_meta WHERE key='secret_rules'").first?["value"], IO.hash(TextSafety.rulesDescription))
    XCTAssertEqual(try stored.run("PRAGMA user_version").first?["user_version"], "2")
    XCTAssertEqual(try stored.run("SELECT value FROM memory_meta WHERE key='secret_rules'").first?["value"], "previous-rules")
  }

  func testCrossFiledOriginBothStartupFormsAndPromptIdentity() throws {
    var fields = note().object!
    fields["folder"] = .string(locations.home.path + "/" + String(repeating: "wide😀-", count: 80))
    fields["filed_as"] = .string("changed_files_here")
    fields["last_prompt"] = .object(["text": .string("Different truncation"), "at": fields["first_prompt"]!["at"]!])
    func checked() throws -> WorkNote { try WorkNote.validate(.object(fields), root: root.path, now: time) }
    let cross = try checked()
    let report = WorkNoteText.format(cross, project: "receiving", recent: [], now: time, home: locations.home.path).text
    XCTAssertTrue(report.contains("This session started in ~/wide"))
    XCTAssertTrue(report.contains("It is listed here because it changed 1 files in this folder."))
    XCTAssertNotNil(AgentSurface.parsePickupText(report).note)
    XCTAssertFalse(report.contains("The user last asked"))
    for actor in ["codex", "claude-code"] {
      let line = WorkNoteText.startup(cross, project: "receiving", now: time, actor: actor).text
      XCTAssertTrue(line.hasPrefix(actor == "codex" ? "Your earlier session in wide" : "Codex worked in wide"))
      XCTAssertTrue(line.contains("changed 1 files here"))
      XCTAssertFalse(line.contains("😀"))
      XCTAssertLessThanOrEqual(line.utf16.count, 200)
    }
    fields["last_prompt"] = .object(["text": .string(" Please repair ")])
    XCTAssertFalse(WorkNoteText.format(try checked(), project: "p", recent: [], now: time).text.contains("The user last asked"))
    fields["last_prompt"] = .object(["text": .string("Another request.")])
    XCTAssertTrue(WorkNoteText.format(try checked(), project: "p", recent: [], now: time).text.contains("The user last asked"))
  }

  /// Bug check of 21 November: a note filed where it changed files was counted from its rows, and a note lists at most 30.
  func testCrossFiledCountsUseTheFileTotalNotTheListedRows() throws {
    var fields = note().object!
    fields["filed_as"] = .string("changed_files_here")
    fields["files"] = .array((0..<30).map { .object(["path": .string("Sources/File\($0).swift")]) })
    fields["files_total"] = .number(45)
    let cross = try WorkNote.validate(.object(fields), root: root.path, now: time)
    let report = WorkNoteText.format(cross, project: "receiving", recent: [], now: time, home: locations.home.path).text
    XCTAssertTrue(report.contains("It is listed here because it changed 45 files in this folder."))
    XCTAssertTrue(report.contains(" of 45 shown"))
    for actor in ["codex", "claude-code"] {
      XCTAssertTrue(WorkNoteText.startup(cross, project: "receiving", now: time, actor: actor).text.contains("changed 45 files here"))
    }
  }

  func testWriterLivenessAndAtomicReplacement() throws {
    let (repo, manager, project) = try setup()
    _ = try manager.putWorkNote(root: repo.path, note: note())
    let reader = connection(project)
    XCTAssertFalse(try reader.pickup().contains("has not been running"))
    try manager.noteWriterStarted(writer: "Herdway", version: "fixture")
    XCTAssertFalse(try reader.pickup().contains("has not been running"))
    let file = manager.directory.appendingPathComponent("note-writer.json")
    let finished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      do {
        for _ in 0..<1000 {
          let record = try IO.decode(MemoryJSON.self, file)
          XCTAssertEqual(record["writer"]?.string, "Herdway")
        }
      } catch { XCTFail("Atomic writer snapshot failed to decode: \(error)") }
      finished.signal()
    }
    defer { _ = finished.wait(timeout: .now() + 10) }
    for _ in 0..<1000 { try manager.noteWriterAlive() }
    XCTAssertEqual(finished.wait(timeout: .now() + 10), .success)
    XCTAssertEqual(try IO.mode(file), 0o600)
    try manager.noteWriterStopped(reason: .ownerQuit, now: time - 60)
    XCTAssertTrue(try reader.pickup().contains("A session that ended after that has no note; opening Herdway writes it."))
    let line = try XCTUnwrap(reader.pickupLine())
    reader.recordNoteStartup(line)
    XCTAssertTrue(line.text.hasSuffix("Herdway is not running."))
    XCTAssertLessThanOrEqual(line.text.utf16.count, 250)
    XCTAssertEqual(try manager.workNotesStatus()["pickups_while_writer_down"], .number(1))
    let db = try XCTUnwrap(manager.notesDatabase())
    XCTAssertEqual(try db.run("SELECT count(*) n FROM audit WHERE json_extract(json,'$.detail.reason')='owner_quit'").first?["n"], "2")
    try manager.noteWriterStarted(writer: "Herdway", version: "fixture", pid: .max, now: time - 300)
    XCTAssertEqual(manager.noteWriterStatus().state, "gone")
    XCTAssertEqual(manager.noteWriterStatus().since, time - 300)
    try manager.clearWorkNotes(root: repo.path)
    XCTAssertNil(reader.pickupLine())
    XCTAssertTrue(try reader.pickup().contains("has not been running"))
    // A different live instance keeps ownership until it stops. An ordinary
    // Herdway waiting behind it takes over on heartbeat without restarting.
    let waiting = ProjectManager(locations: locations)
    XCTAssertTrue(try manager.noteWriterStarted(writer: "Herdway", version: "older", pid: getppid()))
    XCTAssertFalse(try waiting.noteWriterStarted(writer: "Herdway", version: "new"))
    XCTAssertFalse(try waiting.noteWriterAlive())
    var record = try XCTUnwrap(IO.decode(MemoryJSON.self, file).object)
    record["pid"] = .number(Double(Int32.max))
    try IO.json(MemoryJSON.object(record), to: file)
    XCTAssertTrue(try waiting.noteWriterAlive())
    XCTAssertEqual(try IO.decode(MemoryJSON.self, file)["version"], .string("new"))
    XCTAssertEqual(waiting.noteWriterStatus().state, "running")
  }

  func testRootUsageOutcomesConnectionsAndDailyAuditRetention() throws {
    let (repo, manager, project) = try setup()
    let key = try WorkNoteRoot.resolve(repo.path, home: locations.home).key
    let db = try XCTUnwrap(manager.notesDatabase(writing: true))
    func aged(_ days: Int) throws {
      let event: MemoryJSON = .object(["operation": .string("fixture"), "timestamp": .number(time - Double(days) * 86400)])
      try db.run("INSERT INTO audit(json) VALUES(?)", [String(decoding: try Wire.encode(event), as: UTF8.self)])
    }
    try aged(91); try aged(89)
    var input = note().object!
    input["catch_up"] = .bool(true); input["last_record"] = .number(time - 1800)
    _ = try manager.putWorkNote(root: repo.path, note: .object(input), now: time)
    XCTAssertEqual(try db.run("SELECT count(*) n FROM audit WHERE json_extract(json,'$.operation')='fixture'").first?["n"], "1")
    try aged(91)
    input["observed"] = .number(time + 1)
    _ = try manager.putWorkNote(root: repo.path, note: .object(input), now: time + 1)
    XCTAssertEqual(try db.run("SELECT count(*) n FROM audit WHERE json_extract(json,'$.operation')='fixture'").first?["n"], "2")
    XCTAssertNil(try manager.rootNotes(WorkNoteRoot.resolve(repo.path, home: locations.home)).first?.fields["catch_up"])
    for (connection, outcome) in [("one","busy"), ("two","unavailable"), ("one","found"), ("three","none")] {
      try manager.noteAudit("read.pickup", root: key, actor: "codex", session: connection, detail: .object(["outcome": .string(outcome)]))
    }
    try manager.noteAudit("worknote.startup", root: key, actor: "codex", session: "two", detail: .object(["outcome": .string("busy")]))
    let status = try manager.workNotesStatus(), usage = try manager.usage(project.id)["work_notes"]
    XCTAssertEqual(usage?["puts"], status["puts"])
    XCTAssertEqual(usage?["last_put"], try manager.workNoteRootStatus(repo.path)["last_written"])
    XCTAssertEqual(usage?["pickups"], .number(4))
    XCTAssertEqual(status["connections_called"], .number(3)); XCTAssertEqual(status["connections_served"], .number(1))
    XCTAssertEqual(status["connections_never_served"], .number(1))
    XCTAssertEqual(status["startup_lines"], .number(0)); XCTAssertEqual(status["startup_by_outcome"]?["busy"], .number(1))
    XCTAssertEqual(status["put_lag_seconds"]?["over_600_catch_up"], .number(1))
    XCTAssertEqual(status["puts_by_outcome"], .object(["stored": .number(1), "replaced": .number(1)]))
    XCTAssertEqual(status["notes_by_filed_as"]?["started_here"], .number(1))
    XCTAssertEqual(try manager.workNoteRootStatus(repo.path)["notes"]?.array?.first?["observed"], .number(time + 1))
  }
}

extension WorkNoteTests {
  func testScopeReadGuardKeepsHealthyProjectsWhenAnotherStoreIsUnavailable() throws {
    let (blocked, manager, project) = try setup("pending-project")
    let healthy = try repository("healthy-project")
    let good = try manager.setEnabled(manager.register(root: healthy.path).id, enabled: true)
    let scopes = try manager.sessionScopes(paths: [blocked.path, healthy.path]) { !Wire.under($0, blocked.path) }
    XCTAssertFalse(try XCTUnwrap(scopes[blocked.path]).readable)
    XCTAssertEqual(scopes[healthy.path]?.projectID, good.id)
    XCTAssertEqual(scopes[healthy.path]?.readable, true)

    let store = try XCTUnwrap(project.storagePath)
    var checked: [String] = []
    let restricted = try manager.sessionScopes(paths: [blocked.path, healthy.path]) { path in
      checked.append(path)
      return !Wire.under(path, store)
    }
    XCTAssertTrue(checked.contains(store), "the persisted store is checked before it is opened")
    XCTAssertEqual(restricted[blocked.path]?.projectID, project.id)
    XCTAssertEqual(restricted[blocked.path]?.enabled, true)
    XCTAssertEqual(restricted[blocked.path]?.readable, false)
    XCTAssertEqual(restricted[healthy.path]?.readable, true)
    XCTAssertEqual(try manager.sessionScopes(paths: [blocked.path])[blocked.path]?.readable, true)

    // Admission never substitutes for the original manifest/identity checks.
    try write(URL(fileURLWithPath: store).appendingPathComponent("project.json"), "{\"format\":1,\"project\":\"wrong-project\"}")
    XCTAssertEqual(try manager.sessionScopes(paths: [blocked.path], canRead: { _ in true })[blocked.path]?.readable, false)
  }

  func testGuardedLinkedWorktreeNeverFallsBackWhenItsCommonDirectoryIsBlocked() throws {
    let (repo, manager, project) = try setup("protected-main")
    let linked = root.appendingPathComponent("allowed-linked")
    XCTAssertNotNil(Run.git(repo.path, ["worktree", "add", "--detach", linked.path]))
    let healthy = try repository("allowed-healthy")
    let good = try manager.setEnabled(manager.register(root: healthy.path).id, enabled: true)
    let allowed = try WorkNoteRoot.resolve(linked.path, home: locations.home)
    XCTAssertEqual(allowed.key, try WorkNoteRoot.resolve(repo.path, home: locations.home).key)
    let before = try manager.sessionScopes(paths: [linked.path])
    XCTAssertEqual(before[linked.path]?.path, linked.path)
    XCTAssertEqual(before[linked.path]?.projectID, project.id)
    XCTAssertEqual(before[linked.path]?.readable, true)

    let permits: (String) -> Bool = { !Wire.under($0, repo.path) }
    let blocked = try manager.sessionScopes(paths: [linked.path, healthy.path], canRead: permits)
    XCTAssertEqual(blocked[linked.path]?.path, linked.path)
    XCTAssertEqual(blocked[linked.path]?.readable, false)
    XCTAssertEqual(blocked[healthy.path]?.projectID, good.id)
    XCTAssertEqual(blocked[healthy.path]?.readable, true)
    XCTAssertNil(Wire.gitCommonDirectory(linked, canRead: permits))
    XCTAssertThrowsError(try WorkNoteRoot.resolve(linked.path, home: locations.home, canRead: permits)) {
      XCTAssertEqual(MemoryAPIError.wrapping($0).code, "invalid_root")
    }
    // A blocked memory store alone leaves the worktree boundary intact and unread;
    // independent work notes still use its real repository identity.
    let store = try XCTUnwrap(project.storagePath)
    let withoutStore: (String) -> Bool = { !Wire.under($0, store) }
    let stored = try manager.sessionScopes(paths: [linked.path], canRead: withoutStore)
    XCTAssertEqual(stored[linked.path]?.path, linked.path)
    XCTAssertEqual(stored[linked.path]?.projectRoot, repo.path)
    XCTAssertEqual(stored[linked.path]?.projectID, project.id)
    XCTAssertEqual(stored[linked.path]?.enabled, true)
    XCTAssertEqual(stored[linked.path]?.readable, false)
    XCTAssertEqual(try WorkNoteRoot.resolve(linked.path, home: locations.home, canRead: withoutStore).key, allowed.key)
    XCTAssertEqual(try manager.sessionScopes(paths: [linked.path])[linked.path]?.readable, true)
  }
}
