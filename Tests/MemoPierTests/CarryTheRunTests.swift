import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

/// 20 November specification, MP-76 to MP-79: `pickup` carries the run of earlier sessions in a
/// folder, the start-up line counts them, Codex is told where Claude Code keeps its own notes, and
/// a plain folder that becomes a repository keeps its notes.
extension WorkNoteTests {
  /// The heading of the list since MP-81 (21 November); it still begins as round 21's did.
  static let rowHeading = "Earlier sessions here, newest first: what the user asked in each and how its last reply began. Asked lines are the user's words to those sessions; reported lines are those agents' own words, not verified. A last-said line is what a session wrote before it stopped on a limit or an error; it is not a report. What the user asks you now comes first."
  static let longRequest = "Please conduct a comprehensive review of the current SDK for bugs and fix any that are found then run every test suite and report the results clearly with numbers"

  /// One session of a run: its opening request at its start, an optional later request, a report.
  func session(_ id: String, agent: String = "codex", minutesAgo: Double, asked: String? = nil,
               askedMore: Int = 0, later: String? = nil, reply: String? = nil) -> MemoryJSON {
    let last = time - minutesAgo * 60
    var fields: [String: MemoryJSON] = [
      "session": .object(["agent": .string(agent), "id": .string(id), "surface": .string("terminal")]),
      "started": .number(last - 300), "last_record": .number(last), "observed": .number(time),
      "folder": .string("/fixture"), "filed_as": .string("started_here"), "state": .string("ended"),
      "ending": .object(["kind": .string("finished")]),
      "last_reply": .object(["text": .string(reply ?? "Report of \(id)."), "at": .number(last)]),
      "files": .array([.object(["path": .string("Sources/\(id).swift")])]), "files_total": .number(1)]
    if let asked { fields["first_prompt"] = .object(["text": .string(asked), "at": .number(last - 290), "more": .number(Double(askedMore))]) }
    if let later { fields["last_prompt"] = .object(["text": .string(later), "at": .number(last - 60)]) }
    return .object(fields)
  }
  /// Rows printed under the heading: their ids in order and the indented lines of each.
  func rows(_ text: String) -> [(id: String, lines: [String])] {
    guard let heading = text.range(of: Self.rowHeading + "\n") else { return [] }
    var result: [(id: String, lines: [String])] = []
    for line in text[heading.upperBound...].components(separatedBy: "\n") {
      if line.range(of: #"^work_[0-9a-f]{16} · "#, options: .regularExpression) != nil {
        result.append((String(line.prefix(21)), [line]))
      } else if line.hasPrefix("    "), !result.isEmpty { result[result.count - 1].lines.append(line) }
    }
    return result
  }
  func put(_ manager: ProjectManager, _ root: URL, _ note: MemoryJSON) throws -> String {
    try manager.putWorkNote(root: root.path, note: note, now: time)["id"]!.string!
  }

  // MARK: MP-76

  func testPickupListsUpToEightEarlierSessionsWithWhatTheUserAskedNewestFirst() throws {
    let (repo, manager, project) = try setup()
    let main = try put(manager, repo, session("main", minutesAgo: 5, asked: "Write the release notes for the exporter."))
    let topics = ["parser", "lexer", "renderer", "scheduler", "importer", "archiver", "indexer", "uploader", "watcher"]
    var ids: [String] = []
    for (index, topic) in topics.enumerated() {
      ids.append(try put(manager, repo, session("run-\(index)", agent: index.isMultiple(of: 2) ? "codex" : "claude-code",
        minutesAgo: Double(10 * (index + 1)), asked: "Please inspect the \(topic) module and repair what fails in \(topic) tests.",
        later: index == 1 ? "Keep the public \(topic) interface unchanged." : nil)))
    }
    let text = try connection(project).pickup()
    XCTAssertEqual(AgentSurface.parsePickupText(text).note, main)
    XCTAssertTrue(text.contains("\n" + Self.rowHeading + "\n"), text)
    let listed = rows(text)
    XCTAssertEqual(listed.map(\.id), Array(ids.prefix(8)), "eight rows, in order of last record")
    XCTAssertFalse(text.contains(ids[8]))
    for (index, row) in listed.enumerated() {
      XCTAssertNotNil(row.lines[1].range(of: #"^    asked \(\d\d:\d\d\): Please inspect the "# + topics[index] + " module", options: .regularExpression), row.lines[1])
      XCTAssertEqual(row.lines.count, index == 1 ? 4 : 3, "\(row.lines)")
      XCTAssertNotNil(row.lines.last?.range(of: #"^    reported \(\d\d:\d\d\): Report of run-\#(index)\.$"#, options: .regularExpression), "\(row.lines)")
    }
    XCTAssertNotNil(listed[1].lines[2].range(of: #"^    later asked \(\d\d:\d\d\): Keep the public lexer interface unchanged\.$"#, options: .regularExpression))
    // Ages are measured from the reader's clock; the fixture's `time` is set when XCTest builds the suite.
    XCTAssertNotNil(listed[0].lines[0].range(of: #" · Codex · \d+ min ago · 1 files changed · last turn finished$"#, options: .regularExpression), listed[0].lines[0])
    XCTAssertFalse(text.contains("Other recent sessions here:"))
  }

  func testARepeatedRequestIsPrintedOnce() throws {
    let (repo, manager, project) = try setup()
    let variant = "PLEASE conduct a   comprehensive review of the current SDK for bugs and fix any that are found then run every test suite and report the results clearly with figures"
    _ = try put(manager, repo, session("main", minutesAgo: 5, asked: "Draft the migration guide."))
    let first = try put(manager, repo, session("first", minutesAgo: 10, asked: Self.longRequest, later: "Do not add an extra model file."))
    let again = try put(manager, repo, session("again", agent: "claude-code", minutesAgo: 20, asked: variant, later: "Run the suites twice."))
    let distinct = try put(manager, repo, session("distinct", minutesAgo: 30, asked: "Please conduct a short review of the exporter."))
    let text = try connection(project).pickup()
    let listed = rows(text)
    XCTAssertEqual(listed.map(\.id), [first, again, distinct])
    XCTAssertEqual(text.components(separatedBy: "comprehensive review").count - 1, 1, text)
    XCTAssertEqual(listed[1].lines.dropLast(), [listed[1].lines[0], "    asked: same request as \(first)"], "no later asked line for a repeat")
    XCTAssertTrue(listed[1].lines.last?.hasPrefix("    reported (") == true, "a repeat keeps its report")
    XCTAssertTrue(listed[0].lines.contains { $0.hasPrefix("    later asked (") })
    XCTAssertTrue(listed[2].lines[1].hasPrefix("    asked ("))

    // A request repeating the note shown in full refers to it.
    let (repo2, manager2, project2) = try setup("same-as-main")
    _ = try put(manager2, repo2, session("main", minutesAgo: 5, asked: Self.longRequest))
    let repeated = try put(manager2, repo2, session("repeat", minutesAgo: 10, asked: variant.lowercased()))
    let other = rows(try connection(project2).pickup())
    XCTAssertEqual(other.map(\.id), [repeated])
    XCTAssertEqual(other[0].lines.dropFirst().dropLast(), ["    asked: same request as the note above"])
    XCTAssertEqual(WorkNoteText.words("Prüfe 修复bug2 now; 修复 NOW"), ["prüfe", "修", "复", "bug2", "now"])
    XCTAssertEqual(WorkNoteText.words("バグ・修正、コーヒー"), WorkNoteText.words("バグ修正 コーヒー"), "punctuation inside the kana block is not a word")
    XCTAssertFalse(WorkNoteText.sameRequest(WorkNoteText.words("…"), WorkNoteText.words("!!")), "empty requests never match")
  }

  func testARequestRepeatingARepeatedRowNamesThatRow() throws {
    // The overlap is not transitive: the second row is 0.9 from the first, which repeats the
    // note above, but 9/11 from that note.
    let (repo, manager, project) = try setup()
    let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet", "kilo"]
    _ = try put(manager, repo, session("main", minutesAgo: 5, asked: words.joined(separator: " ")))
    let first = try put(manager, repo, session("first", minutesAgo: 10, asked: words.prefix(10).joined(separator: " ")))
    let second = try put(manager, repo, session("second", minutesAgo: 20, asked: words.prefix(9).joined(separator: " ")))
    let listed = rows(try connection(project).pickup())
    XCTAssertEqual(listed.map(\.id), [first, second])
    XCTAssertEqual(listed[0].lines.dropFirst().dropLast(), ["    asked: same request as the note above"])
    XCTAssertEqual(listed[1].lines.dropFirst().dropLast(), ["    asked: same request as \(first)"], "every row printed above is compared, a repeat too")
  }

  func testAQuotedRequestIsCutWithEveryLeftOutCharacterCounted() throws {
    let (repo, manager, project) = try setup()
    _ = try put(manager, repo, session("main", minutesAgo: 5, asked: "Summarize the run."))
    // 600 stored characters and 300 the writer already left out: 200 shown, 700 counted.
    let stored = (0..<150).map { String(format: "w%03d", $0) }.joined().prefix(600)
    let long = try put(manager, repo, session("long", minutesAgo: 10, asked: String(stored), askedMore: 300))
    // Line breaks become spaces and nothing else changes; the blank space around a request is not quoted.
    let broken = try put(manager, repo, session("broken", minutesAgo: 20, asked: "\n\n  First line\n\n    second line  \n"))
    // So a cut counts the stored characters it leaves out, indentation included.
    let letters = String(repeating: "a", count: 199)
    let indented = try put(manager, repo, session("indented", minutesAgo: 30, asked: letters + "\n    " + String(repeating: "b", count: 10)))
    let listed = rows(try connection(project).pickup())
    let line = try XCTUnwrap(listed.first { $0.id == long }).lines[1]
    XCTAssertTrue(line.hasSuffix("): " + stored.prefix(200) + "… (700 characters left out)"), line)
    XCTAssertFalse(line.contains("transcript"))
    XCTAssertTrue(try XCTUnwrap(listed.first { $0.id == broken }).lines[1].hasSuffix("): First line      second line"))
    let cut = try XCTUnwrap(listed.first { $0.id == indented }).lines[1]
    XCTAssertTrue(cut.hasSuffix("): " + letters + " … (14 characters left out)"), cut)
  }

  func testAScreenedSecretNeverReachesARow() throws {
    let (repo, manager, project) = try setup()
    _ = try put(manager, repo, session("main", minutesAgo: 5, asked: "Rotate the token."))
    _ = try put(manager, repo, session("secret", minutesAgo: 10, asked: "Use npm_" + String(repeating: "a", count: 36) + " to publish the package."))
    let text = try connection(project).pickup()
    XCTAssertFalse(text.contains("npm_"))
    XCTAssertTrue(rows(text).first?.lines[1].contains("[redacted]") == true, text)
  }

  func testEveryKindOfCallListsTheSameOwnRowsAndEachIsServedByItsId() throws {
    let (repo, manager, project) = try setup("run")
    let child = try repository("run/member")
    let member = try manager.setEnabled(manager.register(root: child.path).id, enabled: true)
    _ = try manager.include(project.id, member: member.id)
    let foreign = try put(manager, child, session("member", agent: "claude-code", minutesAgo: 1, asked: "Member request."))
    var own: [String] = []
    for (index, agent) in ["codex", "claude-code", "codex", "claude-code"].enumerated() {
      own.append(try put(manager, repo, session("own-\(index)", agent: agent, minutesAgo: Double(10 * (index + 1)), asked: "Own request \(index) about module \(index).")))
    }
    let receiving = connection(project)
    let byDefault = try receiving.pickup(), byAgent = try receiving.pickup(agent: "codex"), bySession = try receiving.pickup(session: own[2])
    XCTAssertEqual(AgentSurface.parsePickupText(byDefault).note, foreign)
    XCTAssertEqual(AgentSurface.parsePickupText(byAgent).note, own[0])
    XCTAssertEqual(AgentSurface.parsePickupText(bySession).note, own[2])
    XCTAssertEqual(rows(byDefault).map(\.id), own)
    XCTAssertEqual(rows(byAgent).map(\.id), own.filter { $0 != own[0] }, "includes Claude Code sessions")
    XCTAssertEqual(rows(bySession).map(\.id), own.filter { $0 != own[2] })
    for text in [byDefault, byAgent, bySession] { XCTAssertFalse(rows(text).map(\.id).contains(foreign)) }
    for id in own { XCTAssertEqual(AgentSurface.parsePickupText(try receiving.pickup(session: id)).note, id) }
  }

  func testAnAgentCallWithoutThatAgentsNoteStillListsTheRun() throws {
    let (repo, manager, project) = try setup()
    let ids = try (0..<3).map { try put(manager, repo, session("claude-\($0)", agent: "claude-code", minutesAgo: Double(5 + 10 * $0), asked: "Claude request \($0) about part \($0).")) }
    let text = try connection(project, actor: "codex").pickup(agent: "codex")
    XCTAssertTrue(text.hasPrefix("No work note from Codex for this project in the last 72 hours.\n" + Self.rowHeading + "\n"), text)
    XCTAssertEqual(rows(text).map(\.id), ids, "every eligible session; none is shown in full")
    XCTAssertNil(AgentSurface.parsePickupText(text).note)
    XCTAssertTrue(AgentSurface.parsePickupText(text).empty)
    let detail = try lastPickupDetail(manager)
    XCTAssertEqual(detail?["outcome"], .string("none"))
    XCTAssertEqual(detail?["rows"], .number(3))
    XCTAssertEqual(detail?["rows_quoted"], .number(3))
    // With no note at all, the call says whose note it lacks and lists nothing.
    let (_, _, empty) = try setup("no-notes")
    XCTAssertEqual(try connection(empty, actor: "codex").pickup(agent: "claude-code"), "No work note from Claude Code for this project in the last 72 hours.")
  }

  func testThePickupAuditCountsRowsWithoutText() throws {
    let (repo, manager, project) = try setup()
    _ = try put(manager, repo, session("main", minutesAgo: 5, asked: Self.longRequest))
    _ = try put(manager, repo, session("same", minutesAgo: 10, asked: Self.longRequest.uppercased()))
    _ = try put(manager, repo, session("other", minutesAgo: 15, asked: "UNIQUE_ROW_REQUEST about the exporter."))
    _ = try put(manager, repo, session("silent", minutesAgo: 20))
    _ = try connection(project).pickup()
    let db = try XCTUnwrap(manager.notesDatabase())
    let raw = try XCTUnwrap(db.run("SELECT json FROM audit WHERE json_extract(json,'$.operation')='read.pickup'").last?["json"])
    let detail = try JSONDecoder().decode(MemoryJSON.self, from: Data(raw.utf8))["detail"]
    XCTAssertEqual(detail?["rows"], .number(3))
    XCTAssertEqual(detail?["rows_quoted"], .number(1))
    XCTAssertEqual(detail?["rows_same"], .number(1))
    XCTAssertFalse(raw.contains("UNIQUE_ROW_REQUEST"))
    XCTAssertFalse(raw.contains("comprehensive"))
  }

  /// The detail of the newest `read.pickup` audit row.
  func lastPickupDetail(_ manager: ProjectManager) throws -> MemoryJSON? {
    let db = try XCTUnwrap(manager.notesDatabase())
    let raw = try XCTUnwrap(db.run("SELECT json FROM audit WHERE json_extract(json,'$.operation')='read.pickup' ORDER BY sequence DESC LIMIT 1").first?["json"])
    return try JSONDecoder().decode(MemoryJSON.self, from: Data(raw.utf8))["detail"]
  }

  func testARowQuotingOnlyALaterRequestCountsAsQuoted() throws {
    let (repo, manager, project) = try setup()
    _ = try put(manager, repo, session("main", minutesAgo: 5, asked: "Main request."))
    // A session of several prompts whose opening one was not read keeps only its last request.
    _ = try put(manager, repo, session("later-only", minutesAgo: 10, later: "Only the later request is kept."))
    let listed = rows(try connection(project).pickup())
    XCTAssertNotNil(listed.first?.lines[1].range(of: #"^    later asked \(\d\d:\d\d\): Only the later request is kept\.$"#, options: .regularExpression), "\(listed)")
    let detail = try lastPickupDetail(manager)
    XCTAssertEqual(detail?["rows"], .number(1))
    XCTAssertEqual(detail?["rows_quoted"], .number(1))
  }

  // MARK: MP-77

  func testStartupLineCountsEarlierRequestsFromThree() throws {
    for (others, expected) in [(2, nil), (3, 3), (12, 8)] as [(Int, Int?)] {
      let (repo, manager, project) = try setup("startup-\(others)")
      _ = try put(manager, repo, session("main", minutesAgo: 5, asked: "Main request."))
      for index in 0..<others { _ = try put(manager, repo, session("o\(index)", minutesAgo: Double(10 + index), asked: "Request \(index).")) }
      let beforeNow = Date().timeIntervalSince1970
      let line = try XCTUnwrap(connection(project).pickupLine())
      let afterNow = Date().timeIntervalSince1970
      let validated = try WorkNote.validate(session("main", minutesAgo: 5), root: repo.path, now: time)
      let plainBefore = WorkNoteText.startup(validated, project: nil, now: beforeNow, actor: "claude-code").text
      let plainAfter = WorkNoteText.startup(validated, project: nil, now: afterNow, actor: "claude-code").text
      if let expected {
        XCTAssertTrue(line.text.hasSuffix(AgentSurface.pickupMarker + " It also lists \(expected) earlier requests here."), line.text)
        XCTAssertTrue(line.runSentence)
      } else {
        XCTAssertTrue(line.text == plainBefore || line.text == plainAfter, line.text)
        XCTAssertFalse(line.runSentence)
      }
      // The Codex hook carries Codex's line, with the same count; Claude Code's instructions carry its line.
      let codexLine = try XCTUnwrap(connection(project, actor: "codex").pickupLine())
      XCTAssertEqual(codexLine.runSentence, expected != nil)
      XCTAssertEqual(codexLine.text.hasSuffix(" It also lists \(expected ?? 0) earlier requests here."), expected != nil, codexLine.text)
      let hook = try XCTUnwrap(MemoryCommand.briefOutput(format: "codex-hook", actor: "codex", project: project.id, cwd: repo.path, readOnly: false, locations: locations))
      let context = try XCTUnwrap(JSONDecoder().decode(MemoryJSON.self, from: Data(hook.utf8))["hookSpecificOutput"]?["additionalContext"]?.string)
      XCTAssertTrue(context.hasPrefix(codexLine.text + "\n\n"), context)
      XCTAssertTrue(try XCTUnwrap(connection(project).startupText()).hasPrefix(line.text + "\n\n"))
    }
  }

  func testTheRunSentenceNeverCostsTheNameOrBranch() throws {
    var raw = session("main", agent: "claude-code", minutesAgo: 40).object!
    raw["branch"] = .string("release/2.0"); raw["files_total"] = .number(39)
    raw["files"] = .array((0..<30).map { .object(["path": .string("f\($0)")]) })
    let note = try WorkNote.validate(.object(raw), root: "/fixture", now: time)
    let line = WorkNoteText.startup(note, project: nil, now: time, actor: "codex", earlier: 8)
    XCTAssertEqual(line.text, "Claude Code worked in this project 40 min ago (branch release/2.0, 39 files changed, last turn finished). pickup returns its final report, quoted. It also lists 8 earlier requests here.")
    XCTAssertEqual(line.text.utf16.count, 185)
    XCTAssertTrue(line.runSentence)
    raw["branch"] = .string(String(repeating: "b", count: 40))
    let crowded = try WorkNote.validate(.object(raw), root: "/fixture", now: time)
    let long = String(repeating: "n", count: 40)
    let dropped = WorkNoteText.startup(crowded, project: long, now: time, actor: "codex", earlier: 8)
    XCTAssertFalse(dropped.runSentence)
    XCTAssertEqual(dropped.text, WorkNoteText.startup(crowded, project: long, now: time, actor: "codex").text)
    XCTAssertTrue(dropped.text.hasSuffix(AgentSurface.pickupMarker))
    let suffix = " Notes stopped 2 h ago; Herdway is not running."
    for earlier in [0, 3, 8] {
      for project in [nil, long] {
        let withWriter = WorkNoteText.startup(note, project: project, now: time, actor: "codex", suffix: suffix, earlier: earlier)
        XCTAssertLessThanOrEqual(withWriter.text.utf16.count, 250)
        XCTAssertTrue(withWriter.text.hasSuffix(suffix))
        XCTAssertTrue(withWriter.text.contains(AgentSurface.pickupMarker))
      }
    }
  }

  func testTheStartupAuditMarksTheRunSentence() throws {
    let (repo, manager, project) = try setup()
    for index in 0..<4 { _ = try put(manager, repo, session("s\(index)", minutesAgo: Double(5 + index), asked: "Request \(index).")) }
    let receiving = connection(project)
    receiving.recordNoteStartup(receiving.pickupLine())
    let db = try XCTUnwrap(manager.notesDatabase())
    XCTAssertEqual(try db.run("SELECT json_extract(json,'$.detail.run_sentence') r FROM audit WHERE json_extract(json,'$.operation')='worknote.startup'").first?["r"], "1")
  }

  // MARK: MP-78

  func claudeNotes(_ folder: URL, files: Int, index: Bool = true, newestHoursAgo: Double = 2) throws {
    try IO.mkdir(folder)
    if index { try write(folder.appendingPathComponent("MEMORY.md"), "- [Fixture](fixture-0.md)\n") }
    for n in 0..<files {
      let file = folder.appendingPathComponent("fixture-\(n).md")
      try write(file, "---\nname: fixture-\(n)\n---\nUNOPENED_CLAUDE_NOTE \(n)\n")
      let age = newestHoursAgo * 3600 + Double(n) * 86400
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Date().timeIntervalSince1970 - age)], ofItemAtPath: file.path)
    }
  }

  func testCodexIsToldWhereClaudeCodeKeepsItsNotesForTheFolder() throws {
    let (repo, manager, project) = try setup()
    _ = try put(manager, repo, session("main", minutesAgo: 5, asked: "Main request."))
    let folder = memory(repo)
    try claudeNotes(folder, files: 3)
    let display = "~" + folder.path.dropFirst(locations.home.path.count)
    let expected = "Claude Code keeps 3 notes of its own for this folder, newest 2 h ago: \(display)/MEMORY.md. They are its notes, not verified."
    let codex = try connection(project, actor: "codex").pickup()
    let lines = codex.components(separatedBy: "\n")
    let at = try XCTUnwrap(lines.firstIndex(of: expected), codex)
    XCTAssertEqual(lines[at + 1], AgentSurface.workNoteTrustHeader)
    XCTAssertEqual(AgentSurface.parsePickupText(codex).note, AgentSurface.parsePickupText(try connection(project).pickup()).note)
    XCTAssertTrue(try connection(project, actor: "antigravity").pickup().contains(expected))
    XCTAssertFalse(try connection(project).pickup().contains("Claude Code keeps"), "Claude Code loads its own notes")
    XCTAssertFalse(try XCTUnwrap(connection(project, actor: "codex").startupText()).contains("Claude Code keeps"))
    XCTAssertFalse(codex.contains("UNOPENED_CLAUDE_NOTE"))

    try FileManager.default.removeItem(at: folder.appendingPathComponent("MEMORY.md"))
    XCTAssertTrue(try connection(project, actor: "codex").pickup().contains(": \(display). They are its notes, not verified."))
    for n in 0..<3 { try FileManager.default.removeItem(at: folder.appendingPathComponent("fixture-\(n).md")) }
    try write(folder.appendingPathComponent("MEMORY.md"), "- index only\n")
    XCTAssertFalse(try connection(project, actor: "codex").pickup().contains("Claude Code keeps"))
    // An index spelled in lower case is still the index: on a case-insensitive volume it is the same file.
    try FileManager.default.removeItem(at: folder.appendingPathComponent("MEMORY.md"))
    try write(folder.appendingPathComponent("memory.md"), "- index only\n")
    XCTAssertFalse(try connection(project, actor: "codex").pickup().contains("Claude Code keeps"))
  }

  func testClaudeCodeNotesAreListedBeforeThePolicyLockIsTaken() throws {
    #if DEBUG
    let (repo, manager, project) = try setup()
    _ = try put(manager, repo, session("main", agent: "claude-code", minutesAgo: 5, asked: "Main request."))
    try claudeNotes(memory(repo), files: 2)
    let policy = manager.directory.appendingPathComponent("policy.lock")
    let codex = connection(project, actor: "codex")
    var listings = 0
    codex.claudeNotesListed = {
      listings += 1
      // Every agent's pickup on this Mac waits on this lock; a folder on a slow volume must not hold it.
      XCTAssertNotNil(try? FileLock(policy, wait: 0, shared: true, existingOnly: true), "listed under the policy lock")
    }
    // As the MCP and CLI transports deliver a call.
    let text = try codex.withDeliveryPolicy(pickup: true) { try codex.pickup() }
    XCTAssertTrue(text.contains("\nClaude Code keeps 2 notes of its own for this folder"), text)
    XCTAssertEqual(listings, 1)
    #else
    throw XCTSkip("Requires DEBUG claudeNotesListed instrumentation hook")
    #endif
  }

  func testCodexBoundToARegisteredParentIsToldOfItsOwnFoldersNotes() throws {
    // Claude Code keys a plain folder by the folder it was launched in, not by a project registered above it.
    let parent = root.appendingPathComponent("registered-parent"), child = parent.appendingPathComponent("child")
    try IO.mkdir(child)
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    _ = try manager.setEnabled(manager.register(root: parent.path).id, enabled: true)
    try claudeNotes(memory(parent), files: 3)
    try claudeNotes(memory(child), files: 1)
    let codex = MemoryConnection(locations: locations, path: child.path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
    let text = try codex.pickup()
    XCTAssertEqual(codex.path, Wire.canonical(parent.path), "bound to the registered parent")
    let display = "~" + memory(child).path.dropFirst(locations.home.path.count)
    XCTAssertTrue(text.contains("\nClaude Code keeps 1 note of its own for this folder, newest 2 h ago: \(display)/MEMORY.md."), text)
  }

  func testTheClaudeNotesLineFollowsTheOtherOptionalLinesAndTheEmptyResult() throws {
    let folder = root.appendingPathComponent("plain-with-claude-notes")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    try claudeNotes(memory(folder), files: 2)
    let codex = MemoryConnection(locations: locations, path: folder.path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
    let empty = try codex.pickup()
    XCTAssertTrue(empty.hasPrefix("No work note for this project in the last 72 hours.\nClaude Code keeps 2 notes of its own for this folder, newest 2 h ago: "), empty)
    XCTAssertTrue(AgentSurface.parsePickupText(empty).empty)

    let writer = "Herdway, which writes these notes, has not been running since 10:00 (2 h ago). A session that ended after that has no note; opening Herdway writes it."
    let started = "This session started in ~/elsewhere. It is listed here because it changed 1 files in this folder."
    let pointer = "Claude Code keeps 2 notes of its own for this folder, newest 2 h ago: ~/.claude/projects/x/memory/MEMORY.md. They are its notes, not verified."
    let id = "work_0123456789abcdef"
    for stale in [false, true] {
      for mask in 0..<8 {
        let optional = [writer, started, pointer].enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element)
        let second = "Started 2026-11-20 10:00, last record 10:05 (1 h ago). Taken by Herdway from that session's own records at 10:06." + (stale ? " That session has written more since (10:30); this note may be behind." : "")
        let text = (["Work note \(id) · Codex 0.171.0, terminal · fixture", second] + optional + [AgentSurface.workNoteTrustHeader, "Last turn: finished."]).joined(separator: "\n")
        let parsed = AgentSurface.parsePickupText(text)
        XCTAssertEqual(parsed.note, id, "\(mask)")
        XCTAssertEqual(parsed.stale, stale, "\(mask)")
      }
    }
  }

  func testTheClaudeNotesFolderIsFoundTheWayClaudeCodeKeysIt() throws {
    let (repo, manager, _) = try setup()
    _ = try put(manager, repo, session("main", agent: "claude-code", minutesAgo: 5, asked: "Main request."))
    try claudeNotes(memory(repo), files: 1)
    let linked = root.appendingPathComponent("linked-tree")
    XCTAssertEqual(try Run.command("/usr/bin/git", ["-C", repo.path, "worktree", "add", "-q", "--detach", linked.path]).status, 0)
    let fromLinked = MemoryConnection(locations: locations, path: linked.path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
    // One note is "1 note"; a linked worktree shares the main worktree's key.
    XCTAssertTrue(try fromLinked.pickup().contains("\nClaude Code keeps 1 note of its own for this folder, newest 2 h ago: "), "a linked worktree shares the main worktree's key")

    // A project setting moves Claude Code's notes for that folder.
    let pinned = root.appendingPathComponent("pinned-notes")
    try claudeNotes(pinned, files: 4)
    try IO.mkdir(repo.appendingPathComponent(".claude"))
    try write(repo.appendingPathComponent(".claude/settings.local.json"), "{\"autoMemoryDirectory\":\"\(pinned.path)\"}")
    XCTAssertTrue(try connection(try XCTUnwrap(manager.registeredProjects().first), actor: "codex").pickup().contains("Claude Code keeps 4 notes of its own for this folder"))

    // Claude Code hashes keys over 200 characters; they are not guessed. A key stays one path
    // component, so the fixture keeps it under the 255-byte name limit.
    var deep = root!
    while deep.path.count <= 210 { deep.appendPathComponent(String(repeating: "d", count: 30)) }
    try IO.mkdir(deep)
    try claudeNotes(memory(deep), files: 2)
    XCTAssertGreaterThan(Discovery.encoded(deep.path).count, 200)
    let unguessed = MemoryConnection(locations: locations, path: deep.path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
    XCTAssertFalse(try unguessed.pickup().contains("Claude Code keeps"))
  }

  func testCountingClaudeNotesStartsNoProcessAndOpensNoNote() throws {
    // A repository with notes only: no registered project, so no validation starts Git on the way.
    let repo = try repository("notes-only")
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    _ = try put(manager, repo, session("main", agent: "claude-code", minutesAgo: 5, asked: "Main request."))
    let folder = memory(repo)
    try claudeNotes(folder, files: 3)
    // Nothing in the folder can be read, the index included, and opening the pipe for reading
    // waits for a writer: a lookup that opened what it lists would fail its count or never return.
    let sealed = ["MEMORY.md"] + (0..<3).map { "fixture-\($0).md" }
    for name in sealed { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.appendingPathComponent(name).path) }
    defer { for name in sealed { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.appendingPathComponent(name).path) } }
    XCTAssertEqual(mkfifo(folder.appendingPathComponent("waiting.md").path, 0o600), 0)
    /// Written on the lookup's thread, read once it has signalled.
    final class Observed: @unchecked Sendable { var spawns = 0, pointer: ClaudeMemory.FolderNotes?, text = "" }
    let observed = Observed(), finished = DispatchSemaphore(value: 0), home: Locations = locations, path = repo.path
    DispatchQueue.global().async {
      #if DEBUG
      // The observer is per thread: it watches the lookup and the whole `pickup` around it.
      Run.spawnObserver = { observed.spawns += 1 }
      defer { Run.spawnObserver = nil; finished.signal() }
      #else
      defer { finished.signal() }
      #endif
      observed.pointer = ClaudeMemory.notes(for: path, locations: home)
      let codex = MemoryConnection(locations: home, path: path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
      observed.text = (try? codex.pickup()) ?? ""
    }
    XCTAssertEqual(finished.wait(timeout: .now() + 10), .success, "a listed file was opened")
    #if DEBUG
    XCTAssertEqual(observed.spawns, 0)
    #endif
    XCTAssertEqual(observed.pointer?.count, 3, "unreadable notes are counted; the pipe is not a note")
    XCTAssertEqual(observed.pointer?.path, folder.appendingPathComponent("MEMORY.md").path)
    XCTAssertTrue(observed.text.contains("\nClaude Code keeps 3 notes of its own for this folder"), observed.text)
  }

  // MARK: MP-79

  func testStatusCountsRowsRepeatsFollowUpsRunSentencesAndClaudeNotes() throws {
    let (repo, manager, project) = try setup()
    try claudeNotes(memory(repo), files: 1)
    _ = try put(manager, repo, session("main", minutesAgo: 5, asked: Self.longRequest))
    let ids = try (0..<4).map { index in
      try put(manager, repo, session("row-\(index)", agent: "claude-code", minutesAgo: Double(10 + index), asked: index == 0 ? Self.longRequest.uppercased() : "Distinct request \(index) for module \(index)."))
    }
    let codex = connection(project, actor: "codex")
    codex.recordNoteStartup(codex.pickupLine())   // its line counts four earlier requests
    _ = try codex.pickup()                        // four rows, one repeating the note above; names Claude's notes
    _ = try codex.pickup(session: ids[2])         // a follow-up after rows: four rows, one repeat
    let claude = connection(project)
    _ = try claude.pickup(session: ids[1])        // asks by id without having been served rows
    claude.recordNoteStartup(claude.pickupLine()) // its line counts the run too
    _ = try manager.noteAudit("read.pickup", actor: "codex", session: "legacy", detail: .object(["outcome": .string("found"), "selection": .string("session")]), db: manager.notesDatabase(writing: true))
    let status = try manager.workNotesStatus(now: Date().timeIntervalSince1970 + 1)
    XCTAssertEqual(status["pickups_with_rows"], .number(3))
    XCTAssertEqual(status["rows_listed"], .number(4 + 4 + 4))
    XCTAssertEqual(status["rows_same_request"], .number(1 + 1 + 1))
    XCTAssertEqual(status["session_pickups_after_rows"], .number(1))
    XCTAssertEqual(status["startup_lines_with_run_sentence"], .number(2))
    XCTAssertEqual(status["pickups_naming_claude_notes"], .number(2))
  }

  func testAPlainFolderThatBecomesARepositoryKeepsItsNotes() throws {
    let folder = root.appendingPathComponent("becomes-repository")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    let plain = try put(manager, folder, session("before-init", minutesAgo: 30, asked: "Request before git init."))
    let spanning = try put(manager, folder, session("spanning", agent: "claude-code", minutesAgo: 20, asked: "Request across git init."))
    XCTAssertTrue(try WorkNoteRoot.resolve(folder.path, home: locations.home).key.hasPrefix("folder_"))
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    let resolved = try WorkNoteRoot.resolve(folder.path, home: locations.home)
    XCTAssertTrue(resolved.key.hasPrefix("git_"))
    // The writer's later look at the same session, after `git init`.
    var later = session("spanning", agent: "claude-code", minutesAgo: 2, asked: "Request across git init.").object!
    later["last_reply"] = .object(["text": .string("UNIQUE_LATER_REPORT")])
    later["observed"] = .number(time + 1)
    let replaced = try manager.putWorkNote(root: folder.path, note: .object(later), now: time + 1)
    XCTAssertEqual(replaced["id"]?.string, spanning)
    XCTAssertEqual(replaced["outcome"], .string("replaced"))
    let db = try XCTUnwrap(manager.notesDatabase())
    XCTAssertEqual(try db.run("SELECT COUNT(*) n FROM notes WHERE id=?", [spanning]).first?["n"], "2", "nothing is moved or rewritten")

    let codex = MemoryConnection(locations: locations, path: folder.path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
    XCTAssertNotNil(try XCTUnwrap(codex.pickupLine()).text.range(of: #"^Claude Code worked in this project \d+ min ago "#, options: .regularExpression))
    let text = try codex.pickup()
    XCTAssertEqual(AgentSurface.parsePickupText(text).note, spanning)
    XCTAssertTrue(text.contains("UNIQUE_LATER_REPORT"))
    XCTAssertEqual(rows(text).map(\.id), [plain], "served once, with its later note")
    XCTAssertEqual(AgentSurface.parsePickupText(try codex.pickup(session: plain)).note, plain)
    XCTAssertEqual(try manager.listWorkNotes(root: folder.path).array?.map { $0["id"]?.string }, [spanning, plain])
    let snapshot = try manager.workNoteRootStatuses([resolved])[resolved.key]
    XCTAssertEqual(snapshot?["notes"]?.array?.count, 2)
    XCTAssertNotNil(snapshot?["last_written"]?.number)
    XCTAssertEqual(try manager.workNotesStatus(roots: true)["roots"], .number(1), "two keys, one root")
    // Bug check 2026-12-05: the spanning session's two copies were counted as two stored notes.
    XCTAssertEqual(try manager.workNotesStatus()["stored"], .number(2), "two sessions, two notes")

    try manager.clearWorkNotes(root: folder.path, now: time)
    XCTAssertEqual(try db.run("SELECT COUNT(*) n FROM notes").first?["n"], "0", "a clear removes the notes under both keys")
    XCTAssertTrue(try codex.pickup().hasPrefix("No work note"))
  }

  func testAPlainFolderExclusionHoldsAfterGitInitAndNoOtherFolderInherits() throws {
    let folder = root.appendingPathComponent("excluded-plain")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    _ = try put(manager, folder, session("before", minutesAgo: 30, asked: "Request before exclusion."))
    try manager.excludeWorkNotes(root: folder.path, excluded: true)
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    XCTAssertTrue(try manager.workNotesExcluded(root: folder.path))
    XCTAssertThrowsError(try manager.putWorkNote(root: folder.path, note: session("after", minutesAgo: 1))) {
      XCTAssertEqual(MemoryAPIError.wrapping($0).code, "excluded_root")
    }
    let codex = MemoryConnection(locations: locations, path: folder.path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
    XCTAssertFalse(codex.workNotesAvailable())
    XCTAssertEqual(try manager.listWorkNotes(root: folder.path).array?.count, 0)
    try manager.excludeWorkNotes(root: folder.path, excluded: false)
    XCTAssertFalse(try manager.workNotesExcluded(root: folder.path), "including again lifts the plain folder's exclusion too")
    XCTAssertEqual(try manager.listWorkNotes(root: folder.path).array?.count, 1)

    // A different folder later created at the same path inherits nothing.
    try FileManager.default.removeItem(at: folder)
    try IO.mkdir(folder)
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    XCTAssertEqual(try manager.listWorkNotes(root: folder.path).array?.count, 0)
    let fresh = MemoryConnection(locations: locations, path: folder.path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
    XCTAssertTrue(try fresh.pickup().hasPrefix("No work note"))
  }

  func testTwentyNotesAreKeptAcrossBothKeysOfOneRoot() throws {
    let folder = root.appendingPathComponent("limit-across-keys")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    for index in 0..<15 { _ = try put(manager, folder, session("plain-\(index)", minutesAgo: Double(200 - index))) }
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    for index in 0..<10 { _ = try put(manager, folder, session("repo-\(index)", minutesAgo: Double(100 - index))) }
    let db = try XCTUnwrap(manager.notesDatabase())
    XCTAssertEqual(try db.run("SELECT COUNT(*) n FROM notes").first?["n"], "20")
    XCTAssertEqual(try manager.listWorkNotes(root: folder.path).array?.count, 20)
  }

  func testARepositoryExclusionHoldsWhenItsFolderIsPlainAgain() throws {
    let folder = root.appendingPathComponent("excluded-repository")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    _ = try put(manager, folder, session("before", minutesAgo: 30, asked: "Request before git init."))
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    try manager.excludeWorkNotes(root: folder.path, excluded: true)
    // The repository is set aside: the folder is plain again and still holds its earlier note.
    try FileManager.default.moveItem(at: folder.appendingPathComponent(".git"), to: root.appendingPathComponent("set-aside.git"))
    XCTAssertTrue(try WorkNoteRoot.resolve(folder.path, home: locations.home).key.hasPrefix("folder_"))
    XCTAssertTrue(try manager.workNotesExcluded(root: folder.path))
    XCTAssertEqual(try manager.listWorkNotes(root: folder.path).array?.count, 0)
    XCTAssertThrowsError(try manager.putWorkNote(root: folder.path, note: session("after", minutesAgo: 1))) {
      XCTAssertEqual(MemoryAPIError.wrapping($0).code, "excluded_root")
    }
    let codex = MemoryConnection(locations: locations, path: folder.path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
    XCTAssertEqual(try codex.pickup(), "Work notes are off for this project.")
  }

  func testAnOlderCopyReplayedAfterGitInitIsRefusedAndEvictsNoSession() throws {
    let folder = root.appendingPathComponent("replay-after-init")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    let ids = try (0..<20).map { try put(manager, folder, session("plain-\($0)", minutesAgo: Double(100 - $0))) }
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    func kept() throws -> Set<String> { Set(try manager.listWorkNotes(root: folder.path).array?.compactMap { $0["id"]?.string } ?? []) }
    // A writer retries a snapshot of the newest session taken before the one already stored.
    XCTAssertEqual(try manager.putWorkNote(root: folder.path, note: session("plain-19", minutesAgo: 81.5), now: time)["outcome"], .string("older"))
    XCTAssertEqual(try kept(), Set(ids), "a copy pickup would never serve evicts no session")
    // A later note of a session filed before `git init` replaces it and evicts no other session.
    var later = session("plain-0", minutesAgo: 1).object!
    later["observed"] = .number(time + 1)
    XCTAssertEqual(try manager.putWorkNote(root: folder.path, note: .object(later), now: time + 1)["outcome"], .string("replaced"))
    XCTAssertEqual(try kept(), Set(ids))
  }

  func testPruningKeepsTheCopyPickupServes() throws {
    let folder = root.appendingPathComponent("prune-ties")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    // One session recorded at the same moment under both keys: running before `git init`, finished after.
    var running = session("tied", minutesAgo: 200).object!
    running["state"] = .string("working")
    let tied = try put(manager, folder, .object(running))
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    var finished = session("tied", minutesAgo: 200).object!
    finished["observed"] = .number(time + 1)
    XCTAssertEqual(try manager.putWorkNote(root: folder.path, note: .object(finished), now: time + 1)["outcome"], .string("replaced"))
    let codex = MemoryConnection(locations: locations, path: folder.path, actor: "codex", project: MemoryConnection.automatic, profile: .agent)
    func served() throws -> String { try codex.pickup(session: tied) }
    XCTAssertTrue(try served().contains("\nLast turn: finished."))
    // Nineteen newer sessions fill the root; the tied session is its twentieth and keeps both copies.
    for index in 0..<19 { _ = try put(manager, folder, session("newer-\(index)", minutesAgo: Double(100 - index))) }
    XCTAssertTrue(try served().contains("\nLast turn: finished."), "the root's limit keeps the copy pickup serves")
    // The Mac-wide limit of 2,000 notes breaks the same tie the same way.
    let db = try XCTUnwrap(manager.notesDatabase(writing: true))
    let stored = try XCTUnwrap(Int(db.run("SELECT COUNT(*) n FROM notes").first?["n"] ?? ""))
    let raw = try XCTUnwrap(db.run("SELECT json FROM notes LIMIT 1").first?["json"])
    try db.transaction {
      for index in 0..<(2000 - stored) {
        try db.run("INSERT INTO notes VALUES(?,?,?,?,?)", ["fixture-elsewhere-\(index / 20)", String(format: "work_%016x", index), String(time - 3600), raw, "/elsewhere"])
      }
    }
    let elsewhere = root.appendingPathComponent("prune-elsewhere")
    try IO.mkdir(elsewhere)
    _ = try put(manager, elsewhere, session("one-more", minutesAgo: 1))
    XCTAssertEqual(try db.run("SELECT COUNT(*) n FROM notes WHERE id=?", [tied]).first?["n"], "1", "the limit took one copy")
    XCTAssertTrue(try served().contains("\nLast turn: finished."), "the Mac-wide limit keeps the copy pickup serves")
  }

  func testPickupKeepsTheLatestObservationWhenGitMetadataReturns() throws {
    let folder = try repository("restored-git")
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    var note = session("continuing", minutesAgo: 10).object!
    note["state"] = .string("working")
    let id = try put(manager, folder, .object(note))
    let git = folder.appendingPathComponent(".git"), parked = root.appendingPathComponent("parked-git")
    try FileManager.default.moveItem(at: git, to: parked)
    note["state"] = .string("ended")
    note["observed"] = .number(time + 2)
    _ = try manager.putWorkNote(root: folder.path, note: .object(note), now: time + 2)
    try FileManager.default.moveItem(at: parked, to: git)
    let current = try XCTUnwrap(manager.listWorkNotes(root: folder.path).array?.first)
    XCTAssertEqual(current["id"], .string(id))
    XCTAssertEqual(current["state"], .string("ended"))
    note["observed"] = .number(time + 1)
    XCTAssertEqual(try manager.putWorkNote(root: folder.path, note: .object(note), now: time + 3)["outcome"], .string("older"))
  }

  func testStatusCountsAFolderRenamedBeforeGitInitWithItsRepository() throws {
    let before = root.appendingPathComponent("renamed-before"), after = root.appendingPathComponent("renamed-after")
    try IO.mkdir(before)
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    _ = try put(manager, before, session("plain", minutesAgo: 30))
    try FileManager.default.moveItem(at: before, to: after)
    XCTAssertNotNil(Run.git(after.path, ["init", "-q"]))
    _ = try put(manager, after, session("repository", minutesAgo: 5))
    XCTAssertEqual(try manager.listWorkNotes(root: after.path).array?.count, 2, "pickup reads both by the folder's identity")
    XCTAssertEqual(try manager.workNotesStatus()["roots"], .number(1))
  }
}
