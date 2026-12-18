import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit
@testable import MemoPierWriterKit

final class WriterRuntimeTests: FixtureTest {
  override var fixtureDirectory: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches") }
  private var now: Double = 0
  override func setUpWithError() throws {
    try super.setUpWithError()
    now = Date().timeIntervalSince1970
  }
  private var binary: URL { Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("memopier-writer") }
  private func setup(_ mode: String = "hooks", hosts: [AgentHost] = AgentHost.allCases) throws -> WriterEngine {
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    try IO.json(WriterSettings(mode: mode, agents: hosts, binary: binary.path), to: manager.writerSettingsFile)
    return WriterEngine(manager: manager)
  }

  private func transcript(_ rows: [MemoryJSON], at path: URL, modified: Double? = nil) throws {
    var data = Data()
    for row in rows { data.append(try Wire.encode(row)); data.append(10) }
    try IO.atomic(data, to: path)
    if let modified {
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: path.path)
    }
  }

  private func claude(_ folder: URL, id: String = "sample", files: [String] = [],
                      last: Double? = nil, modified: Double? = nil) throws -> URL {
    let file = locations.user(".claude/projects/fixture/\(id).jsonl")
    var edits: [MemoryJSON] = files.map { .object(["type": .string("tool_use"), "name": .string("Edit"),
      "input": .object(["file_path": .string($0)])]) }
    edits.append(.object(["type": .string("text"), "text": .string("Verified the Claude fixture.")]))
    try transcript([
      .object(["type": .string("user"), "cwd": .string(folder.path), "sessionId": .string(id),
        "timestamp": .number((last ?? now) - 600), "message": .object(["content": .string("Review this fixture")])]),
      .object(["type": .string("assistant"), "timestamp": .number(last ?? now - 100),
        "message": .object(["content": .array(edits), "stop_reason": .string("end_turn")])])
    ], at: file, modified: modified)
    return file
  }

  private func hook(_ host: AgentHost, _ file: URL, _ folder: URL, _ id: String = "sample") -> MemoryJSON {
    let ag = host == .antigravity
    return .object(["cwd": .string(folder.path), ag ? "hookEventName" : "hook_event_name": .string("Stop"),
      ag ? "conversationId" : "session_id": .string(id), ag ? "transcriptPath" : "transcript_path": .string(file.path),
      "terminationReason": .string("NO_TOOL_CALL")])
  }

  func testExecutableDetachesAndDeliversAllSixPickupDirections() throws {
    let manager = try setup().manager
    let folder = root.appendingPathComponent("project")
    try IO.mkdir(folder)
    let rollout = locations.user(".codex/sessions/2026/11/27/rollout-sample.jsonl")
    let gravity = locations.user(".gemini/antigravity/brain/sample/.system_generated/logs/transcript.jsonl")
    try transcript([
      .object(["type": .string("session_meta"), "timestamp": .number(now - 300),
               "payload": .object(["id": .string("sample"), "cwd": .string(folder.path)])]),
      .object(["type": .string("event_msg"), "timestamp": .number(now - 30),
               "payload": .object(["type": .string("task_complete"), "last_agent_message": .string("Verified the Codex fixture.")])])
    ], at: rollout)
    try transcript([.object(["type": .string("PLANNER_RESPONSE"), "created_at": .number(now - 60),
      "content": .string("Verified the Antigravity fixture.")])], at: gravity)
    let environment = ["MEMOPIER_HOME": locations.home.path, "PATH": "/usr/bin:/bin"]
    let files: [AgentHost: URL] = [.claudeCode: try claude(folder), .codex: rollout, .antigravity: gravity]
    for host in AgentHost.allCases {
      let result = try Run.command(binary.path, ["capture", "--agent", host.rawValue],
        input: Wire.encode(hook(host, files[host]!, folder)), environment: environment)
      XCTAssertEqual(result.status, 0)
      XCTAssertEqual(result.output, "{}")
    }
    let end = Date().addingTimeInterval(5)
    while Date() < end {
      if (try? manager.listWorkNotes(root: folder.path).array?.count) == 3 { break }
      usleep(20_000)
    }
    XCTAssertEqual(try manager.listWorkNotes(root: folder.path).array?.count, 3)
    for host in AgentHost.allCases {
      for target in AgentHost.allCases where host != target {
        let connection = MemoryConnection(locations: locations, path: folder.path, actor: target.rawValue,
                                          project: "auto", profile: .agent)
        let text = try connection.pickup(agent: host.rawValue)
        XCTAssertEqual(AgentSurface.parsePickupText(text).note, WorkNote.identifier(agent: host.rawValue, session: "sample"))
        XCTAssertTrue(text.contains("Verified the "))
        XCTAssertTrue(text.contains(AgentSurface.workNoteTrustHeader))
        XCTAssertTrue(text.contains("memopier-writer"))
      }
    }
    XCTAssertEqual(try manager.workNotesStatus()["puts"], .number(3))
    let invalid = try Run.command(binary.path, ["capture", "--agent", "codex"], input: Data("{".utf8), environment: environment)
    XCTAssertEqual(invalid.output, "{}")
    XCTAssertEqual(invalid.status, 0)
    // Wait briefly for detached writer helpers to release session locks before tearDown deletes root.
    let lockDir = manager.directory.appendingPathComponent("writer-locks")
    let settleEnd = Date().addingTimeInterval(2)
    while Date() < settleEnd {
      let locks = (try? FileManager.default.contentsOfDirectory(at: lockDir, includingPropertiesForKeys: nil)) ?? []
      let busy = locks.contains { (try? FileLock($0, wait: 0, existingOnly: true)) == nil }
      if !busy { break }
      usleep(20_000)
    }
  }

  func testOptInPolicyClearsAndReadOnlyPreview() throws {
    let manager = ProjectManager(locations: locations)
    let disabled = WriterEngine(manager: manager)
    let file = try claude(root)
    let event = hook(.claudeCode, file, root)
    XCTAssertEqual(try disabled.capture(host: .claudeCode, event: event).status, "disabled")
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.directory.path))
    let other = try setup(hosts: [.codex])
    XCTAssertEqual(try other.capture(host: .claudeCode, event: event).status, "disabled")
    let engine = try setup()
    let before = try FileManager.default.contentsOfDirectory(atPath: manager.directory.path).sorted()
    let preview = try engine.scan(dryRun: true)
    XCTAssertEqual(preview.planned, 1)
    XCTAssertEqual(preview.written, 0)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: manager.directory.path).sorted(), before)
    try manager.setGlobalWorkNotes(false)
    XCTAssertEqual(try engine.scan().status, "off")
    try manager.setGlobalWorkNotes(true)
    try manager.excludeWorkNotes(root: root.path, excluded: true)
    XCTAssertEqual(try engine.capture(host: .claudeCode, event: event).inspected, 0)
    try manager.excludeWorkNotes(root: root.path, excluded: false)
    try manager.clearWorkNotes(root: root.path)
    XCTAssertEqual(try engine.scan().inspected, 0)
    _ = try claude(root, last: now - 300)
    XCTAssertEqual(try engine.scan().written, 0, "touching old records cannot resurrect a cleared session")
    XCTAssertNil(try IO.existing(manager.workNotesFile))
  }

  func testHookRejectsWrongPathsAndUnboundOrConflictingIdentities() throws {
    let engine = try setup()
    let file = try claude(root)
    let outside = root.appendingPathComponent("elsewhere.jsonl")
    try FileManager.default.copyItem(at: file, to: outside)
    let linked = locations.user(".claude/projects/fixture/linked.jsonl")
    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)
    let other = root.appendingPathComponent("other")
    try IO.mkdir(other)
    for bad in [hook(.claudeCode, outside, root), hook(.claudeCode, linked, root),
                hook(.claudeCode, file, other), hook(.claudeCode, file, root, "mismatch")] {
      XCTAssertEqual(try engine.capture(host: .claudeCode, event: bad).written, 0)
    }
    XCTAssertNil(try IO.existing(engine.manager.workNotesFile))
  }

  func testReviewedSourceDirectoryAndMissingRulesFailClosed() throws {
    let manager = try setup().manager
    let reviewed = locations.user("reviewed-claude")
    let file = try claude(root)
    try IO.json(WriterSettings(mode: "hooks", agents: [.claudeCode], binary: binary.path,
      environment: ["CLAUDE_CONFIG_DIR": reviewed.path]), to: manager.writerSettingsFile)
    let engine = WriterEngine(manager: manager)
    XCTAssertEqual(try engine.scan(dryRun: true).candidates, 0)
    let moved = reviewed.appendingPathComponent("projects/fixture/sample.jsonl")
    try IO.mkdir(moved.deletingLastPathComponent())
    try FileManager.default.moveItem(at: file, to: moved)
    XCTAssertEqual(try engine.scan(dryRun: true).planned, 1)
    let isolated = root.appendingPathComponent("memopier-writer")
    try FileManager.default.copyItem(at: binary, to: isolated)
    let result = try Run.command(isolated.path, ["scan", "--json"],
      environment: ["MEMOPIER_HOME": locations.home.path, "PATH": "/usr/bin:/bin"])
    XCTAssertNotEqual(result.status, 0)
    XCTAssertTrue(result.output.contains("missing_rules"))
    XCTAssertNil(try IO.existing(manager.workNotesFile))
  }

  func testDaemonQuietPollingAndRewriteInterval() throws {
    let engine = try setup("daemon")
    let file = try claude(root, last: now - 200, modified: now - 5)
    XCTAssertEqual(try engine.scan(watch: true, now: now).deferred, 1)
    XCTAssertEqual(try engine.scan(watch: true, now: now + 20).written, 1)
    XCTAssertEqual(try engine.scan(watch: true, now: now + 21).inspected, 0)
    _ = try claude(root, last: now - 100, modified: now - 10)
    XCTAssertEqual(try engine.capture(host: .claudeCode, event: hook(.claudeCode, file, root), now: now + 25).deferred, 1)
    XCTAssertEqual(try engine.scan(watch: true, now: now + 35).written, 0)
    XCTAssertEqual(try engine.scan(watch: true, now: now + 81).written, 1)
    XCTAssertEqual(try engine.scan(watch: true, now: now + 120).inspected, 0)
    XCTAssertEqual(try engine.manager.listWorkNotes(root: root.path).array?.count, 1)
    let file2 = try claude(root, id: "now")
    XCTAssertEqual(try engine.capture(host: .claudeCode, event: hook(.claudeCode, file2, root, "now")).written, 1)
  }

  func testOneHookWorkerCoalescesLatestTranscriptAndStopOutcome() throws {
    let manager = try setup().manager
    let file = locations.user(".gemini/antigravity/brain/sample/.system_generated/logs/transcript.jsonl")
    let event = hook(.antigravity, file, root)
    func turn(_ offset: Double, _ text: String) throws {
      try transcript([.object(["type": .string("PLANNER_RESPONSE"), "created_at": .number(now + offset),
        "content": .string(text)])], at: file)
    }
    let initial = WriterEngine(manager: manager)
    try turn(-1, "First")
    XCTAssertEqual(try initial.capture(host: .antigravity, event: event, now: now).written, 1)
    try turn(9, "Second")
    var waits = 0
    let worker = WriterEngine(manager: manager) { [self] deadline in
      waits += 1
      XCTAssertEqual(deadline, now + 60, accuracy: 0.001)
      try turn(19, "Latest")
      var last = event.object!
      last["terminationReason"] = .string("USER_CANCELED")
      last["error"] = .string("private hook detail")
      for _ in 0..<3 {
        let peer = try initial.capture(host: .antigravity, event: .object(last), now: now + 20)
        XCTAssertEqual(peer.deferred, 1)
        XCTAssertEqual(peer.inspected, 0)
      }
      return deadline
    }
    XCTAssertEqual(try worker.capture(host: .antigravity, event: event, now: now + 10).written, 1)
    XCTAssertEqual(waits, 1)
    let stored = try XCTUnwrap(manager.rootNotes(WorkNoteRoot.resolve(root.path, home: locations.home)).first)
    XCTAssertEqual(stored.fields["last_reply"]?["text"], .string("Latest"))
    XCTAssertEqual(stored.fields["ending"]?["kind"], .string("stopped_by_user"))
    XCTAssertEqual(stored.observed, now + 60, accuracy: 0.001)
    let locks = IO.files(manager.directory.appendingPathComponent("writer-state"))
    XCTAssertEqual(locks.count, 1)
    XCTAssertEqual(try IO.read(XCTUnwrap(locks.first)).count, 1)
  }

  func testDelayedHookRechecksConsentAndHerdwayBeforeRereading() throws {
    let manager = try setup().manager
    let file = try claude(root, last: now - 100)
    let event = hook(.claudeCode, file, root)
    let initial = WriterEngine(manager: manager)
    XCTAssertEqual(try initial.capture(host: .claudeCode, event: event, now: now).written, 1)
    _ = try claude(root, last: now - 10)
    let herdway = ProjectManager(locations: locations)
    let preempted = WriterEngine(manager: manager) { deadline in
      XCTAssertTrue(try herdway.noteWriterStarted(writer: "Herdway", version: "fixture"))
      return deadline
    }
    XCTAssertEqual(try preempted.capture(host: .claudeCode, event: event, now: now + 10).written, 0)
    try herdway.noteWriterStopped(reason: .other)
    let revoked = WriterEngine(manager: manager) { deadline in
      try FileManager.default.removeItem(at: manager.writerSettingsFile)
      return deadline
    }
    XCTAssertEqual(try revoked.capture(host: .claudeCode, event: event, now: now + 20).written, 0)
    XCTAssertNil(manager.standaloneWriterMode())
    XCTAssertEqual(try manager.workNotesStatus()["puts"], .number(1))
  }

  func testBoundedScanAndPerSessionLock() throws {
    let engine = try setup()
    _ = try claude(root, id: "old", last: now - 73 * 3600)
    for n in 0..<7 { _ = try claude(root, id: "fresh-\(n)") }
    let id = WorkNote.identifier(agent: "claude-code", session: "fresh-0")
    let lock = try FileLock(engine.manager.directory.appendingPathComponent("writer-state/" + id + ".lock"))
    try withExtendedLifetime(lock) {
      let first = try engine.scan()
      XCTAssertEqual(first.written, 5)
      XCTAssertEqual(first.deferred, 2)
      let second = try engine.scan()
      XCTAssertEqual(second.written, 1)
      XCTAssertEqual(second.deferred, 1)
    }
    XCTAssertEqual(try engine.manager.listWorkNotes(root: root.path).array?.count, 6)
  }

  func testCrossFilingUsesOnlyAllowedRepoPathsAndThreeSecondaries() throws {
    let engine = try setup()
    let primary = try repository("primary")
    let secondary = (0..<5).map { root.appendingPathComponent("other-\($0)") }
    let config = locations.user(".gemini")
    for repo in secondary + [config] { try IO.mkdir(repo.appendingPathComponent(".git")) }
    try engine.manager.excludeWorkNotes(root: secondary[0].path, excluded: true)
    var files = (0..<35).map { primary.appendingPathComponent("file-\($0)").path }
    try write(primary.appendingPathComponent("file-0"), "fixture")
    files.append(contentsOf: (secondary + [config]).map { $0.appendingPathComponent("external.swift").path })
    let source = try claude(primary, files: files)
    let result = try engine.capture(host: .claudeCode, event: hook(.claudeCode, source, primary))
    XCTAssertEqual(result.written, 4)
    let first = try XCTUnwrap(engine.manager.rootNotes(WorkNoteRoot.resolve(primary.path, home: locations.home)).first)
    XCTAssertEqual(first.fields["files_total"], .number(35))
    XCTAssertEqual(first.fields["files"]?.array?.count, 30)
    XCTAssertEqual(first.fields["files"]?.array?.first?["git"], .string("untracked"))
    for repo in secondary[1...3] {
      let note = try XCTUnwrap(engine.manager.rootNotes(WorkNoteRoot.resolve(repo.path, home: locations.home)).first)
      XCTAssertEqual(note.fields["filed_as"], .string("changed_files_here"))
      XCTAssertEqual(note.fields["files"]?.array?.first?["path"], .string("external.swift"))
      XCTAssertEqual(note.fields["files_total"], .number(1))
    }
    for repo in [secondary[0], secondary[4], config] {
      XCTAssertEqual(try engine.manager.listWorkNotes(root: repo.path).array?.count, 0)
    }
  }
}
