import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class WorkNoteTests: FixtureTest {
  var time: Double = 0
  override func setUpWithError() throws {
    WorkNoteRoot.temporaryFoldersForTesting = ["/private/tmp", "/tmp"]
    try super.setUpWithError()
    time = Date().timeIntervalSince1970
  }
  override func tearDownWithError() throws {
    WorkNoteRoot.temporaryFoldersForTesting = nil
    try super.tearDownWithError()
  }
  func setup(_ name: String = "work", on: Bool = true) throws -> (URL, ProjectManager, ManagedProject) {
    let repo = try repository(name)
    let manager = ProjectManager(locations: locations)
    let project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    if on { try manager.setGlobalWorkNotes(true) }
    return (repo, manager, project)
  }
  func note(agent: String = "codex", id: String = "fixture", observed: Double? = nil) -> MemoryJSON {
    .object(["session": .object(["agent": .string(agent), "id": .string(id), "surface": .string("terminal"), "agent_version": .string("fixture")]),
      "started": .number(time - 3600), "last_record": .number(time - 600), "observed": .number(observed ?? time),
      "folder": .string("/fixture"), "filed_as": .string("started_here"), "state": .string("ended"),
      "first_prompt": .object(["text": .string("Please repair the fixture exporter."), "at": .number(time - 3600)]),
      "last_prompt": .object(["text": .string("Please verify the repaired exporter."), "at": .number(time - 900)]),
      "last_reply": .object(["text": .string("The fixture exporter passes its three checks."), "at": .number(time - 600)]),
      "files": .array([.object(["path": .string("Sources/Export.swift"), "git": .string("modified")])]),
      "files_total": .number(1), "branch": .string("release/2.0"), "writer": .string("Herdway")])
  }
  func connection(_ project: ManagedProject, actor: String = "claude-code", readOnly: Bool = false) -> MemoryConnection {
    MemoryConnection(locations: locations, path: project.root, actor: actor, readOnly: readOnly, project: project.id, profile: .agent)
  }
  func testFileRevisionSurvivesValidationAndExcludesQuotesAndGitObservations() throws {
    var raw = note().object!
    raw["files"] = .array((0..<35).map { .object(["path": .string(String(repeating: "p", count: 250) + "/\($0)")]) })
    raw["files_total"] = .number(40)
    let validated = try WorkNote.validate(.object(raw), root: "/fixture", now: time)
    let revision = WorkNote.filesRevision(.object(raw))
    XCTAssertEqual(validated.summary["files_revision"], .string(revision))
    XCTAssertEqual(revision.count, 64)
    raw["last_reply"] = .object(["text": .string("Changed quote")])
    raw["git_read_at"] = .number(time)
    raw["files"] = .array(raw["files"]!.array!.map { value in
      var row = value.object!; row["git"] = .string("modified"); return .object(row)
    })
    XCTAssertEqual(WorkNote.filesRevision(.object(raw)), revision)
    raw["files_incomplete"] = .bool(true)
    XCTAssertNotEqual(WorkNote.filesRevision(.object(raw)), revision)
    XCTAssertNotEqual(WorkNote.filesRevision(.object([:])), WorkNote.filesRevision(.object(["files": .array([])])))
    let serialized = String(decoding: try Wire.encode(validated.summary), as: UTF8.self)
    XCTAssertFalse(serialized.contains("Sources/") || serialized.contains("fixture exporter"))
  }
  /// A start-up line ends with the marker, alone or followed by the count of earlier requests.
  func endsWithMarker(_ line: String) -> Bool {
    line.range(of: NSRegularExpression.escapedPattern(for: AgentSurface.pickupMarker) + #"( It also lists [3-8] earlier requests here\.)?$"#, options: .regularExpression) != nil
  }
  func testAllSixPickupDirectionsKeepStrictMetadataAndExactID() throws {
    let (_, manager, project) = try setup()
    for source in AgentHost.allCases {
      let id = try XCTUnwrap(manager.putWorkNote(project.id, note: note(agent: source.rawValue, id: source.rawValue), now: time)["id"]?.string)
      for target in AgentHost.allCases where target != source {
        let text = try connection(project, actor: target.rawValue).pickup(agent: source.rawValue)
        XCTAssertEqual(AgentSurface.parsePickupText(text).note, id)
        for prefix in [AgentSurface.missingSessionNote, AgentSurface.newerSession + id + "."] {
          XCTAssertEqual(AgentSurface.parsePickupText(prefix + "\n" + text).note, id)
        }
        var lines = text.components(separatedBy: "\n")
        lines[1] += " this note may be behind."
        lines.insert(contentsOf: ["Herdway, which writes these notes, has not been running since yesterday.", "This session started in another folder.", "Claude Code keeps 2 notes of its own for this folder."], at: 2)
        let decorated = lines.joined(separator: "\n")
        XCTAssertEqual(AgentSurface.parsePickupText(decorated).note, id)
        XCTAssertTrue(AgentSurface.parsePickupText(decorated).stale)
        XCTAssertNil(AgentSurface.parsePickupText("    quoted report:\n" + decorated).note)
        XCTAssertNil(AgentSurface.parsePickupText(text.replacingOccurrences(of: " · " + source.displayName, with: " · Unrecognized Agent")).note)
        XCTAssertNil(AgentSurface.parsePickupText(text.replacingOccurrences(of: AgentSurface.workNoteTrustHeader, with: "Untrusted metadata")).note)
        lines.swapAt(2, 4)
        XCTAssertNil(AgentSurface.parsePickupText(lines.joined(separator: "\n")).note)
      }
    }
  }

  func testOffPutAndAgentPutAreRefusedAndOffSurfaceIsIdentical() throws {
    let (_, manager, project) = try setup(on: false)
    let agent = connection(project)
    try agent.bind()
    XCTAssertEqual(agent.toolDefinitions(), AgentSurface.definitions(readOnly: false))
    XCTAssertEqual(try agent.startupText(), AgentSurface.instructions(readOnly: false))
    XCTAssertThrowsError(try manager.putWorkNote(project.id, note: note())) { XCTAssertEqual(($0 as? MemoryAPIError)?.code, "worknotes_off") }
    let result = agent.execute(MemoryRequest(operation: "worknote.put", parameters: note().object!))
    XCTAssertFalse(result.ok)
    XCTAssertEqual(try manager.listWorkNotes(project.id).array?.count, 0)
  }
  func testPutReplaceOlderAndRetention() throws {
    let (_, manager, project) = try setup()
    XCTAssertEqual(try manager.putWorkNote(project.id, note: note(), now: time)["outcome"], .string("stored"))
    XCTAssertEqual(try manager.putWorkNote(project.id, note: note(), now: time)["outcome"], .string("older"))
    XCTAssertEqual(try manager.putWorkNote(project.id, note: note(observed: time + 1), now: time + 1)["outcome"], .string("replaced"))
    for i in 0..<21 { _ = try manager.putWorkNote(project.id, note: note(id: "session-\(i)", observed: time + Double(i)), now: time + Double(i)) }
    XCTAssertEqual(try manager.listWorkNotes(project.id).array?.count, 20)
    var old = note(id: "expired").object!
    old["started"] = .number(time - 16 * 86400); old["last_record"] = .number(time - 15 * 86400)
    _ = try manager.putWorkNote(project.id, note: .object(old), now: time)
    XCTAssertEqual(try manager.listWorkNotes(project.id).array?.count, 20)
    try manager.clearWorkNotes(project.id)
    XCTAssertEqual(try manager.listWorkNotes(project.id).array?.count, 0)
  }
  func testEveryQuoteIsRedactedCleanedAndCutAndNoTextInAudit() throws {
    let (_, manager, project) = try setup()
    var raw = note().object!
    raw["last_reply"] = .object(["text": .string("UNIQUE_QUOTED_REPORT\u{200B}\n" + "npm_" + String(repeating: "a", count: 36) + String(repeating: " x", count: 900)), "more": .number(10)])
    let put = try manager.putWorkNote(project.id, note: .object(raw), now: time)
    XCTAssertGreaterThan(put["redactions"]?.number ?? 0, 0)
    let text = try manager.showWorkNote(project.id, note: put["id"]?.string, actor: "claude-code")
    XCTAssertTrue(text.contains("[redacted]"), text)
    XCTAssertFalse(text.contains("npm_"))
    XCTAssertFalse(text.contains("\u{200B}"))
    XCTAssertTrue(text.contains("characters left out"))
    XCTAssertLessThanOrEqual(text.count, 12000)
    XCTAssertFalse(String(decoding: try Wire.encode(manager.activity(project.id)), as: UTF8.self).contains("UNIQUE_QUOTED_REPORT"))
    XCTAssertFalse(try connection(project).startupText()!.contains("UNIQUE_QUOTED_REPORT"))
  }
  func testValidationRejectsWrongTypesTraversalSymlinksAndFutureTimestamps() throws {
    let (repo, manager, project) = try setup()
    let cases: [(String, MemoryJSON)] = [("state", .number(2)), ("observed", .number(time + 61)),
      ("session", .object(["agent": .string("other"), "id": .string("a")])),
      ("files", .array([.object(["path": .string("../outside")])])),
      ("commands", .object(["run": .bool(true)])), ("writer", .array([])), ("unknown", .string("no"))]
    for (key, value) in cases {
      var raw = note().object!; raw[key] = value
      XCTAssertThrowsError(try manager.putWorkNote(project.id, note: .object(raw), now: time), key)
    }
    try FileManager.default.createSymbolicLink(atPath: repo.path + "/escape", withDestinationPath: repo.deletingLastPathComponent().path)
    var raw = note().object!; raw["files"] = .array([.object(["path": .string("escape/outside")])])
    XCTAssertThrowsError(try manager.putWorkNote(project.id, note: .object(raw), now: time))
  }
  func testBothActorsSelectionReadOnlyProfileStaleAndParser() throws {
    let (_, manager, project) = try setup()
    let codex = try manager.putWorkNote(project.id, note: note(), now: time)["id"]!.string!
    _ = try manager.putWorkNote(project.id, note: note(agent: "claude-code", id: "claude"), now: time)
    let claude = connection(project, readOnly: true)
    try claude.bind()
    XCTAssertEqual(claude.toolDefinitions().array?.count, 3)
    let result = claude.execute(MemoryRequest(operation: "pickup"))
    XCTAssertTrue(result.ok, "\(result)")
    XCTAssertEqual(AgentSurface.parsePickupText(result.result?["text"]?.string ?? "").note, codex)
    XCTAssertFalse(try manager.showWorkNote(project.id, actor: "codex").contains("No work note"))
    let file = root.appendingPathComponent("transcript.jsonl")
    try Data("not opened by the engine".utf8).write(to: file)
    var raw = note(id: "stale").object!; raw["transcript"] = .string(file.path)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time + 10)], ofItemAtPath: file.path)
    let staleID = try manager.putWorkNote(project.id, note: .object(raw), now: time)["id"]!.string!
    let text = try manager.showWorkNote(project.id, note: staleID, actor: "claude-code")
    XCTAssertTrue(AgentSurface.parsePickupText(text).stale)
    XCTAssertTrue(AgentSurface.parsePickupText("No work note for this project in the last 72 hours.").empty)
    XCTAssertNil(AgentSurface.parsePickupText("arbitrary malformed result").note)
    XCTAssertFalse(AgentSurface.parsePickupText("Work note \(codex) · Codex\nmetadata\n    this note may be behind.").stale)
  }
  func testStartupLineHasOnlyValidatedMetadataAndWholeLineInNamespacePrefix() throws {
    let (_, manager, project) = try setup()
    _ = try manager.putWorkNote(project.id, note: note(), now: time)
    let agent = connection(project)
    try agent.bind()
    let text = try XCTUnwrap(agent.startupText())
    XCTAssertTrue(text.hasPrefix("Codex worked in this project"), text)
    XCTAssertTrue(String(text.prefix(250)).contains(AgentSurface.pickupMarker), text)
    XCTAssertLessThan(text.utf16.count, 2048)
    XCTAssertFalse(text.contains("fixture exporter"))
    XCTAssertNotNil(connection(project, actor: "codex").pickupLine())
    let usage = try manager.usage(project.id)
    XCTAssertEqual(usage["work_notes"]?["stored"], .number(1))
  }
  func testDefaultOffNoOpAndClearedNotesDoNotReturnOnBackfill() throws {
    let (_, manager, original) = try setup(on: false)
    XCTAssertThrowsError(try manager.setWorkNotes(original.id, enabled: false))
    try manager.setGlobalWorkNotes(true)
    let project = original
    _ = try manager.putWorkNote(project.id, note: note(), now: time)
    try manager.clearWorkNotes(project.id, now: time)
    XCTAssertEqual(try manager.putWorkNote(project.id, note: note(observed: time + 1), now: time + 1)["outcome"], .string("older"))
    XCTAssertEqual(try manager.listWorkNotes(project.id).array?.count, 0)
    var newer = note(observed: time + 3).object!
    newer["last_record"] = .number(time + 2)
    XCTAssertEqual(try manager.putWorkNote(project.id, note: .object(newer), now: time + 3)["outcome"], .string("stored"))
  }
  func testPrecutProviderTokensAndWriterCountsAreScreened() throws {
    let (_, manager, project) = try setup()
    for key in ["first_prompt", "last_prompt", "last_reply", "recap"] {
      var raw = note(id: key).object!
      raw[key] = .object(["text": .string("Quoted npm_" + String(repeating: "a", count: 17)), "more": .number(19)])
      raw["writer_redactions"] = .number(2)
      let result = try manager.putWorkNote(project.id, note: .object(raw), now: time)
      let text = try manager.showWorkNote(project.id, note: result["id"]?.string, actor: "claude-code")
      XCTAssertFalse(text.contains("npm_"), key)
      XCTAssertGreaterThanOrEqual(result["redactions"]?.number ?? 0, 3)
    }
    var empty = note().object!
    empty["filed_as"] = .string("changed_files_here"); empty["files"] = .array([])
    XCTAssertThrowsError(try manager.putWorkNote(project.id, note: .object(empty), now: time))
  }
  func testStartupPreviewDoesNotCountReferencesQuotedByAnAssertion() throws {
    let (repo, manager, project) = try setup()
    let owner = MemoryConnection(locations: locations, path: repo.path, actor: "user", project: project.id, profile: .agent)
    let saved = owner.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("The fixture mentions mem_12345678@1 as quoted evidence."), "kind": .string("fact"), "evidence": .string("Synthetic verified fixture.")]))
    XCTAssertTrue(saved.ok)
    let reference = AgentSurface.references(in: saved.result?["text"]?.string ?? "").first!
    _ = try manager.applyReview(project.id, items: [.object(["ref": .string(reference), "action": .string("approve_startup")])])
    let preview = try manager.startupPreview(project.id)
    XCTAssertEqual(preview["lines_used"], .number(1))
    XCTAssertEqual(preview["refs"]?.array?.count, 1)
  }
  func testIncludedNotesSelectTheOtherActorAndDisableRevokesTheirReadability() throws {
    let (parent, manager, project) = try setup("umbrella")
    let child = try repository("umbrella/member")
    let member = try manager.setEnabled(manager.register(root: child.path).id, enabled: true)
    _ = try manager.include(project.id, member: member.id)
    var childNote = note().object!; childNote["last_record"] = .number(time - 500)
    let codex = try manager.putWorkNote(member.id, note: .object(childNote), now: time)["id"]!.string!
    let claude = try manager.putWorkNote(project.id, note: note(agent: "claude-code", id: "umbrella-claude"), now: time)["id"]!.string!
    let receivingClaude = connection(project)
    let startup = try receivingClaude.startupText()!
    XCTAssertTrue(startup.hasPrefix("Codex worked in member"), startup)
    XCTAssertEqual(AgentSurface.parsePickupText(receivingClaude.execute(MemoryRequest(operation: "pickup")).result?["text"]?.string ?? "").note, codex)
    let receivingCodex = MemoryConnection(locations: locations, path: parent.path, actor: "codex", project: project.id, profile: .agent)
    XCTAssertEqual(AgentSurface.parsePickupText(receivingCodex.execute(MemoryRequest(operation: "pickup")).result?["text"]?.string ?? "").note, codex)
    _ = try manager.setEnabled(member.id, enabled: false)
    XCTAssertEqual(AgentSurface.parsePickupText(receivingClaude.execute(MemoryRequest(operation: "pickup")).result?["text"]?.string ?? "").note, claude)
  }
  // Release review, 2026-11-10: a session filed where it started and in the parent whose files it
  // changed was listed twice ("work_a Codex, 10 min ago · work_a Codex, 10 min ago").
  func testASessionFiledInTwoVisibleStoresIsListedOnce() throws {
    let (_, manager, project) = try setup("umbrella-twice")
    let child = try repository("umbrella-twice/member")
    let member = try manager.setEnabled(manager.register(root: child.path).id, enabled: true)
    _ = try manager.include(project.id, member: member.id)
    let id = try manager.putWorkNote(member.id, note: note(), now: time)["id"]!.string!
    var copy = note().object!
    copy["filed_as"] = .string("changed_files_here")
    XCTAssertEqual(try manager.putWorkNote(project.id, note: .object(copy), now: time)["id"]?.string, id)
    let entries = try connection(project).workNoteEntries()
    XCTAssertEqual(entries.map(\.note.id), [id])
    XCTAssertEqual(entries.first?.own, true)
  }
  // Bug check 2026-12-05: a note whose last reply was near its 12,000-character store limit went
  // over the delivery limit by a few hundred characters once its metadata was added. The final
  // trimming pass cut the user's own requests to nothing first (each replaced by a longer
  // "characters left out" stub) while the 10,000-character reply kept every character.
  func testALongReplyGivesWayBeforeTheUsersRequests() throws {
    var raw = note().object!
    let first = "Please check the MemoPier and Herdway projects for bugs and fix any that are found. Start from the installed app's own records, then the code, and say whether the installed app contains the change."
    let last = "Also re-run the focused tests and reinstall."
    raw["first_prompt"] = .object(["text": .string(first), "at": .number(time - 3600)])
    raw["last_prompt"] = .object(["text": .string(last), "at": .number(time - 900)])
    raw["last_reply"] = .object(["text": .string(String(repeating: "The reply keeps going with findings. ", count: 400)), "at": .number(time - 600)])
    raw["recap"] = .object(["text": .string(String(repeating: "Recap line. ", count: 40))])
    raw["files"] = .array((0..<30).map { .object(["path": .string("Sources/MemoPierKit/SomeRatherLongFileName\($0).swift"), "git": .string("modified")]) })
    raw["files_total"] = .number(45)
    raw["transcript"] = .string("/Users/example/.claude/projects/-Users-example-Projects-Workspace-Services-Application/00000000-0000-4000-8000-000000000001.jsonl")
    raw["resume"] = .string("cd /Users/example/Projects/Workspace/Services/Application && claude --resume 00000000-0000-4000-8000-000000000001")
    raw["ending"] = .object(["kind": .string("none"), "words": .string(String(repeating: "w", count: 300))])
    raw["commands"] = .object(["run": .number(78), "failed": .number(1)])
    let stored = try WorkNote.validate(.object(raw), root: "/fixture", now: time)
    XCTAssertEqual(stored.fields["last_reply"]?["text"]?.string?.count, 12000)
    let text = WorkNoteText.format(stored, project: "fixture", recent: [], now: time,
                                   writerMessage: String(repeating: "m", count: 400),
                                   claudeNotes: String(repeating: "c", count: 700)).text
    XCTAssertLessThanOrEqual(text.count, 12000)
    XCTAssertTrue(text.contains(String(first.prefix(200))), "the user's first request was cut")
    XCTAssertTrue(text.contains(last), "the user's last request was cut")
    XCTAssertTrue(text.contains("The reply keeps going with findings."))
    XCTAssertTrue(text.contains("Files it changed (6 of 45 shown"), "the six file rows went before the reply")
    XCTAssertFalse(text.contains("Its own recap"), "a recap cut to nothing is left out, not stubbed")
  }
  func testAllInputLimitsAreEnforcedAfterScreening() throws {
    let (_, _, project) = try setup()
    var raw = note().object!
    raw["session"] = .object(["agent": .string("codex"), "id": .string(String(repeating: "i", count: 200)), "agent_version": .string(String(repeating: "v", count: 60)), "surface": .string("terminal")])
    for (key, prefix, count) in [("folder", "/", 1400), ("branch", "", 200), ("head", "", 80), ("resume", "", 300), ("writer", "", 80), ("transcript", "/", 1400)] {
      raw[key] = .string(prefix + String(repeating: "a", count: count))
    }
    raw["ending"] = .object(["kind": .string(String(repeating: "k", count: 50)), "words": .string(String(repeating: "w", count: 500))])
    for key in ["first_prompt", "last_prompt", "last_reply", "recap"] { raw[key] = .object(["text": .string(String(repeating: "q", count: 2500)), "more": .number(7)]) }
    raw["files"] = .array((0..<45).map { .object(["path": .string(String(repeating: "p", count: 300) + String($0))]) })
    let stored = try WorkNote.validate(.object(raw), root: project.root, now: time)
    XCTAssertEqual(stored.fields["session"]?["id"]?.string?.count, 128)
    XCTAssertEqual(stored.fields["session"]?["agent_version"]?.string?.count, 32)
    for (key, limit) in [("folder", 1024), ("branch", 100), ("head", 40), ("resume", 200), ("writer", 32), ("transcript", 1024)] { XCTAssertEqual(stored.fields[key]?.string?.count, limit, key) }
    for (key, limit) in [("first_prompt", 600), ("last_prompt", 600), ("last_reply", 2500), ("recap", 600)] {
      XCTAssertEqual(stored.fields[key]?["text"]?.string?.count, limit, key)
      XCTAssertEqual(stored.fields[key]?["more"]?.number, Double(2500 - limit + 7), key)
    }
    XCTAssertEqual(stored.fields["files"]?.array?.count, 30)
    XCTAssertEqual(stored.fields["files"]?.array?.first?["path"]?.string?.count, 240)
    XCTAssertLessThanOrEqual(WorkNoteText.format(stored, project: "fixture", recent: [], now: time).text.count, 12000)
  }
  func testQuotedDeliveryMatchesFiveCommittedGoldenFiles() throws {
    let time = 1_794_316_800.0
    let (_, _, project) = try setup()
    let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("qualification/fixtures/work-notes")
    let staleFile = root.appendingPathComponent("stale.jsonl")
    try Data("SYNTHETIC RECORD NOT READ BY MEMOPIER".utf8).write(to: staleFile)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time + 10)], ofItemAtPath: staleFile.path)
    for kind in ["full", "single-prompt", "recap", "over-budget", "stale"] {
      var raw = note(id: kind).object!
      raw["started"] = .number(time - 3600); raw["last_record"] = .number(time - 600); raw["observed"] = .number(time)
      for (key, offset) in [("first_prompt", 3600.0), ("last_prompt", 900.0), ("last_reply", 600.0)] {
        var q = raw[key]!.object!; q["at"] = .number(time - offset); raw[key] = .object(q)
      }
      raw["commands"] = .object(["run": .number(3), "failed": .number(1)])
      raw["resume"] = .string("codex resume synthetic-session")
      if kind == "single-prompt" { raw["last_prompt"] = raw["first_prompt"] }
      if kind == "recap" { raw["recap"] = .object(["text": .string("The exporter works; the next check is the fixture importer.")]) }
      if kind == "stale" { raw["transcript"] = .string(staleFile.path) }
      if kind == "over-budget" {
        for key in ["first_prompt", "last_prompt", "last_reply", "recap"] { raw[key] = .object(["text": .string(String(repeating: key + " quoted content. ", count: 100).trimmingCharacters(in: .whitespaces))]) }
        raw["files"] = .array((0..<30).map { .object(["path": .string("Sources/Fixture\($0).swift"), "git": .string("modified")]) })
        raw["files_total"] = .number(45); raw["files_incomplete"] = .bool(true)
      }
      let stored = try WorkNote.validate(.object(raw), root: project.root, now: time)
      let text = WorkNoteText.format(stored, project: "fixture", recent: [], now: time, timeZone: TimeZone(secondsFromGMT: 0)!).text + "\n"
      let expected = directory.appendingPathComponent(kind + ".txt")
      if ProcessInfo.processInfo.environment["MP_UPDATE_WORK_NOTE_GOLDENS"] == "1" {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try text.write(to: expected, atomically: true, encoding: .utf8)
      }
      XCTAssertEqual(text, try String(contentsOf: expected, encoding: .utf8), kind)
      XCTAssertLessThanOrEqual(text.count - 1, 12000)
      XCTAssertNotNil(AgentSurface.parsePickupText(text).note, kind)
      XCTAssertEqual(AgentSurface.parsePickupText(text).stale, kind == "stale")
    }
  }
  func testStartupMetadataStateAndAgeFormsAreBoundedForBothAgents() throws {
    for actor in ["codex", "claude-code"] {
      for (state, ending, phrase) in [("working", "none", "still running"), ("ended", "none", "end not recorded"), ("ended", "usageLimit", "stopped on a usage limit"), ("ended", "stoppedByYou", "stopped by the user"), ("ended", "error", "stopped on an error")] {
        for (seconds, age) in [(60.0, "1 min ago"), (5400.0, "1 h ago")] {
          var raw = note(agent: actor).object!
          raw["state"] = .string(state); raw["ending"] = .object(["kind": .string(ending)])
          raw["started"] = .number(time - 7200)
          raw["last_record"] = .number(time - seconds)
          let value = try WorkNote.validate(.object(raw), root: "/fixture", now: time)
          let line = WorkNoteText.startup(value, project: String(repeating: "界", count: 16), now: time).text
          XCTAssertTrue(line.contains(phrase)); XCTAssertTrue(line.contains(age))
          XCTAssertLessThanOrEqual(line.utf16.count, 200)
          XCTAssertTrue(endsWithMarker(line), line)
          XCTAssertFalse(line.contains("exporter"))
          let marked = WorkNoteText.startup(value, project: "a" + String(repeating: "\u{0301}", count: 300), now: time).text
          XCTAssertLessThanOrEqual(marked.utf16.count, 200)
          XCTAssertTrue(endsWithMarker(String(marked.prefix(250))), marked)
          for label in [".", ".."] { XCTAssertTrue(WorkNoteText.startup(value, project: label, now: time).text.contains("worked in \(label) ")) }
        }
      }
    }
  }
  func testFirstPromptIsQuotedOnceWhenTheLastPromptIsUnavailable() throws {
    for last in [nil, MemoryJSON.object(["text": .string("")])] {
      var raw = note().object!
      raw["last_prompt"] = last
      let value = try WorkNote.validate(.object(raw), root: "/fixture", now: time)
      let text = WorkNoteText.format(value, project: "fixture", recent: [], now: time).text
      XCTAssertEqual(text.components(separatedBy: "The user first asked").count - 1, 1, text)
      XCTAssertEqual(text.components(separatedBy: "Please repair the fixture exporter.").count - 1, 1, text)
      XCTAssertTrue(text.contains("The fixture exporter passes its three checks."))
    }
  }
  func testProjectExportNeverIncludesGlobalNotes() throws {
    let (_, manager, project) = try setup()
    _ = try manager.putWorkNote(project.id, note: note(), now: time)
    let backup = root.appendingPathComponent("without-notes.sqlite")
    _ = try manager.exportMemory(project.id, to: backup.path)
    let db = try Database(backup)
    XCTAssertTrue(try db.run("SELECT name FROM sqlite_master WHERE type='table' AND name='notes'").isEmpty)
    XCTAssertEqual(try manager.listWorkNotes(project.id).array?.count, 1)
  }
  func testHookSourcesAndIncludedFullDigestHaveExactPreviewCapacity() throws {
    let (repo, manager, project) = try setup("capacity")
    for name in ["alpha", "beta"] {
      let child = try repository("capacity/" + name)
      let member = try manager.setEnabled(manager.register(root: child.path).id, enabled: true)
      _ = try manager.include(project.id, member: member.id)
    }
    let owner = MemoryConnection(locations: locations, path: repo.path, actor: "user", project: project.id, profile: .agent)
    var refs: [String] = []
    for i in 0..<5 {
      let result = owner.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("Synthetic durable fixture \(i): " + String(repeating: "verified procedure ", count: 7)), "kind": .string("procedure"), "evidence": .string("Observed in synthetic checks.")]))
      XCTAssertTrue(result.ok, "\(result)")
      refs.append(try XCTUnwrap(AgentSurface.references(in: result.result?["text"]?.string ?? "").first))
    }
    _ = try manager.applyReview(project.id, items: refs.map { .object(["ref": .string($0), "action": .string("approve_startup")]) })
    let before = try manager.startupPreview(project.id, actor: "claude-code")
    _ = try manager.putWorkNote(project.id, note: note(), now: time)
    let preview = try manager.startupPreview(project.id, actor: "claude-code")
    XCTAssertNotNil(preview["pickup_line"]?.string)
    XCTAssertLessThan(preview["instructions"]!.string!.utf16.count, 2048)
    XCTAssertEqual(preview["instructions"]?.string, try connection(project).startupText())
    XCTAssertLessThan(preview["lines_used"]!.number!, before["lines_used"]!.number!)
    XCTAssertTrue(preview["omitted"]?.array?.contains { $0["reason"] == .string("capacity") } == true)
    for actor in ["codex", "claude-code"] {
      for source in ["startup", "clear", "compact", "resume"] {
        let text = MemoryCommand.briefOutput(format: "text", actor: actor, project: project.id, cwd: repo.path, readOnly: false, locations: locations, hookEvent: .object(["source": .string(source)])) ?? ""
        XCTAssertTrue(text.contains(AgentSurface.guidanceMarker))
        XCTAssertEqual(text.contains(AgentSurface.pickupMarker), ["startup", "clear"].contains(source))
        XCTAssertLessThan(text.utf16.count, 2048)
      }
    }
  }
  func testCodexFreshStartupHasOneLineAndPreservesApprovedDigest() throws {
    let (repo, manager, project) = try setup("codex-startup")
    _ = try manager.putWorkNote(project.id, note: note(agent: "claude-code"), now: time)
    let owner = connection(project, actor: "user")
    let saved = owner.execute(MemoryRequest(operation: "remember", parameters: [
      "summary": .string("Approved fixture startup procedure."), "kind": .string("procedure"),
      "evidence": .string("Verified in the fixture.")]))
    let reference = try XCTUnwrap(AgentSurface.references(in: saved.result?["text"]?.string ?? "").first)
    _ = try manager.applyReview(project.id, items: [.object(["ref": .string(reference), "action": .string("approve_startup")])])
    _ = try manager.applyConnection(manager.previewConnection(agent: .codex, binary: executable(), digestHook: true))
    func hook(_ source: String, format: String = "codex-hook") throws -> String {
      let output = try XCTUnwrap(MemoryCommand.briefOutput(format: format, actor: "codex", project: "auto",
        cwd: repo.path, readOnly: false, locations: locations, hookEvent: .object(["source": .string(source)])))
      return format == "text" ? output : try JSONDecoder().decode(MemoryJSON.self, from: Data(output.utf8))["hookSpecificOutput"]!["additionalContext"]!.string!
    }
    let mcp = try XCTUnwrap(connection(project, actor: "codex").startupText())
    let fresh = try hook("startup")
    XCTAssertEqual((mcp + fresh).components(separatedBy: AgentSurface.pickupMarker).count - 1, 1)
    XCTAssertTrue(fresh.contains(AgentSurface.guidanceMarker))
    XCTAssertTrue(fresh.contains("Approved fixture startup procedure."))
    XCTAssertFalse(fresh.contains("The fixture exporter passes its three checks."))
    for source in ["clear", "compact", "resume"] {
      let text = try hook(source)
      XCTAssertEqual(text.contains(AgentSurface.pickupMarker), source == "clear", source)
      XCTAssertTrue(text.contains("Approved fixture startup procedure."), source)
    }
    XCTAssertTrue(try hook("startup", format: "text").contains(AgentSurface.pickupMarker))
    let config = locations.user(".codex/config.toml")
    let pinned = try IO.text(config).replacingOccurrences(of: "\"auto\"", with: "\"\(project.id)\"")
      .replacingOccurrences(of: "\"--profile\"", with: "\"--workspace\", \"\(repo.path)\", \"--profile\"")
    try write(config, pinned)
    XCTAssertFalse(try hook("startup").contains(AgentSurface.pickupMarker))
  }
  func testCodexRegisteredRepoSubdirectoryDeduplicatesUnlessOverridesExist() throws {
    let (repo, manager, project) = try setup("codex-subdirectory")
    _ = try manager.putWorkNote(project.id, note: note(agent: "claude-code"), now: time)
    let helper = try executable()
    _ = try manager.applyConnection(manager.previewConnection(agent: .codex, binary: helper, digestHook: true))
    let nested = repo.appendingPathComponent("Sources/Feature"); try IO.mkdir(nested)
    func startup() throws -> String {
      let output = try XCTUnwrap(MemoryCommand.briefOutput(format: "codex-hook", actor: "codex", project: "auto",
        cwd: nested.path, readOnly: false, locations: locations, hookEvent: .object(["source": .string("startup")])))
      return try JSONDecoder().decode(MemoryJSON.self, from: Data(output.utf8))["hookSpecificOutput"]!["additionalContext"]!.string!
    }
    XCTAssertFalse(try startup().contains(AgentSurface.pickupMarker))
    for directory in [nested, nested.deletingLastPathComponent(), repo] {
      let config = directory.appendingPathComponent(".codex/config.toml")
      try write(config, "# unknown effective override\n")
      XCTAssertTrue(try startup().contains(AgentSurface.pickupMarker), directory.path)
      try FileManager.default.removeItem(at: config)
    }
    XCTAssertFalse(try startup().contains(AgentSurface.pickupMarker))
  }
  func testCodexNotesOnlyHookKeepsFallbackForUnusableOrDifferentScopeMCP() throws {
    let repo = try repository("codex-notes-only")
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    _ = try manager.putWorkNote(root: repo.path, note: note(agent: "claude-code"), now: time)
    let helper = try executable()
    _ = try manager.applyConnection(manager.previewConnection(agent: .codex, binary: helper, digestHook: true))
    let file = locations.user(".codex/config.toml")
    let configured = try IO.text(file)
    func text(_ source: String = "startup", actor: String = "codex") throws -> String {
      let output = try XCTUnwrap(MemoryCommand.briefOutput(format: "\(actor)-hook", actor: actor, project: "auto",
        cwd: repo.path, readOnly: false, locations: locations, hookEvent: .object(["source": .string(source)])))
      let json = try JSONDecoder().decode(MemoryJSON.self, from: Data(output.utf8))
      return actor == "antigravity" ? json["injectSteps"]!.array!.first!["systemMessage"]!["systemMessage"]!.string!
        : json["hookSpecificOutput"]!["additionalContext"]!.string!
    }
    XCTAssertEqual(try text(), "")
    XCTAssertTrue(try text("clear").contains(AgentSurface.pickupMarker))
    XCTAssertEqual(try text("resume"), "")
    XCTAssertTrue(try text(actor: "antigravity").contains(AgentSurface.pickupMarker))
    let alternatives = [
      "", "[mcp_servers.memopier\n",
      configured.replacingOccurrences(of: helper, with: root.appendingPathComponent("missing/memopier").path),
      configured.replacingOccurrences(of: "required = false", with: "required = false\nenabled = false"),
      configured.replacingOccurrences(of: "\"auto\"", with: "\"unrelated-project\""),
      configured.replacingOccurrences(of: "\"--profile\"", with: "\"--workspace\", \"/other-workspace\", \"--profile\""),
      configured.replacingOccurrences(of: locations.home.path, with: root.appendingPathComponent("other-home").path),
      configured.replacingOccurrences(of: "required = false", with: "required = false\ncwd = \"/other-workspace\""),
      configured.replacingOccurrences(of: "required = false", with: "required = 4"),
      configured.replacingOccurrences(of: "startup_timeout_sec = 10", with: "startup_timeout_sec = \"bad\""),
      configured.replacingOccurrences(of: "tool_timeout_sec = 30", with: "tool_timeout_sec = \"bad\""),
      configured.replacingOccurrences(of: "required = false", with: "required = false\nenv_vars = [7]"),
      configured + "\nINVALID_ENV = 42\n"
    ]
    for (index, alternative) in alternatives.enumerated() {
      try write(file, alternative)
      XCTAssertTrue(try text().contains(AgentSurface.pickupMarker), "fallback \(index)")
    }
    try FileManager.default.removeItem(at: file)
    XCTAssertTrue(try text().contains(AgentSurface.pickupMarker))
    try write(file, configured)
    let local = repo.appendingPathComponent(".codex/config.toml")
    try write(local, "[mcp_servers.memopier]\nenabled = false\n")
    XCTAssertTrue(try text().contains(AgentSurface.pickupMarker))
    try FileManager.default.removeItem(at: local)
    XCTAssertEqual(try text(), "")
    let ancestor = repo.deletingLastPathComponent().appendingPathComponent(".codex/config.toml")
    try write(ancestor, "[mcp_servers.memopier]\nenabled = false\n")
    XCTAssertTrue(try text().contains(AgentSurface.pickupMarker))
    try FileManager.default.removeItem(at: ancestor)
    XCTAssertEqual(try text(), "")
    try write(file, configured.replacingOccurrences(of: "required = false", with: "required = true\nenv_vars = [\"FIXTURE_VARIABLE\"]")
      .replacingOccurrences(of: "startup_timeout_sec = 10", with: "startup_timeout_sec = 3.5"))
    XCTAssertEqual(try text(), "")
    XCTAssertTrue(try manager.registeredProjects().isEmpty)
  }
  func testNotesOnlyMemberReadsRetainReceivingProjectAuthorization() throws {
    let (_, manager, own) = try setup("receiving", on: false)
    let child = try repository("receiving/member")
    let member = try manager.setEnabled(manager.register(root: child.path).id, enabled: true)
    try manager.setGlobalWorkNotes(true)
    _ = try manager.include(own.id, member: member.id)
    _ = try manager.putWorkNote(member.id, note: note(), now: time)
    let agent = connection(own)
    try agent.bind()
    XCTAssertTrue(agent.workNotesAvailable())
    _ = try manager.setEnabled(own.id, enabled: false)
    XCTAssertThrowsError(try agent.workNoteEntries()) { XCTAssertEqual(($0 as? MemoryAPIError)?.code, "project_disabled") }
    XCTAssertNil(agent.pickupLine())
    _ = try manager.setEnabled(own.id, enabled: true)
    let changed = connection(own); try changed.bind()
    XCTAssertTrue(changed.workNotesAvailable())
    _ = try manager.include(own.id, member: member.id, name: "Renamed")
    XCTAssertThrowsError(try changed.workNoteEntries()) { XCTAssertEqual(($0 as? MemoryAPIError)?.code, "authorization_changed") }
    XCTAssertNil(changed.pickupLine())
  }
}
