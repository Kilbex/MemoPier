import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit
@testable import MemoPierWriterKit

final class PreReleaseBugRegressionTests: FixtureTest {
  override func setUpWithError() throws {
    WorkNoteRoot.temporaryFoldersForTesting = ["/private/tmp", "/tmp"]
    try super.setUpWithError()
  }
  override func tearDownWithError() throws {
    WorkNoteRoot.temporaryFoldersForTesting = nil
    try super.tearDownWithError()
  }

  func testMCPToolsListDeniedDoesNotBypassAuthorization() throws {
    let repo = try repository("mcp-denied")
    let manager = ProjectManager(locations: locations)
    let project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    let connection = MemoryConnection(
      locations: locations, path: repo.path, actor: "codex", project: project.id, profile: .agent)
    let server = MemoryMCP(connection)
    let initFrame = try Wire.encode(MemoryJSON.object([
      "jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"),
      "params": .object([
        "protocolVersion": .string("2025-11-25"), "capabilities": .object([:]),
        "clientInfo": .object(["name": .string("codex"), "version": .string("1.0")]),
      ]),
    ]))
    _ = server.handle(initFrame)
    _ = server.handle(try Wire.encode(MemoryJSON.object([
      "jsonrpc": .string("2.0"), "method": .string("notifications/initialized"),
    ])))
    let listFrame = try Wire.encode(MemoryJSON.object([
      "jsonrpc": .string("2.0"), "id": .number(2), "method": .string("tools/list"),
    ]))
    let response = try XCTUnwrap(server.denied(listFrame, error: MemoryAPIError("project_disabled", "Project is disabled")))
    XCTAssertNil(response["result"])
    XCTAssertEqual(response["error"]?["code"], .number(-32000))
    XCTAssertEqual(response["error"]?["message"], .string("Project is disabled"))
  }

  func testSearchTermsMatchFTS5SnakeCaseDiacriticsAndUnderscore() throws {
    XCTAssertEqual(MemorySearchTerms.terms("busy_timeout"), ["busy", "timeout"])
    XCTAssertEqual(MemorySearchTerms.terms("Café naïve"), ["cafe", "naive"])
    XCTAssertEqual(MemorySearchTerms.terms("for _ in items"), ["for", "in", "items"])
    XCTAssertThrowsError(try MemorySearchTerms.query("_")) {
      XCTAssertEqual(MemoryAPIError.wrapping($0).code, "invalid_query")
    }
    let repo = try repository("snake-recall")
    let manager = ProjectManager(locations: locations)
    let project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    let connection = MemoryConnection(
      locations: locations, path: repo.path, actor: "codex", project: project.id, profile: .agent)
    for summary in [
      "Configure busy_timeout to 250ms",
      "Set lock_timeout carefully",
      "Check startup_timeout_sec in café tests",
    ] {
      let saved = connection.execute(MemoryRequest(operation: "remember", parameters: [
        "kind": .string("fact"), "summary": .string(summary), "evidence": .string("Observed in fixture"),
      ]))
      XCTAssertTrue(saved.ok, String(describing: saved.error))
    }
    let res = connection.execute(MemoryRequest(operation: "recall", parameters: [
      "query": .string("timeout"),
    ]))
    let text = res.result?["text"]?.string ?? ""
    XCTAssertTrue(text.contains("3 project memories"), text)
    XCTAssertFalse(text.contains(AgentSurface.weakHeading), text)

    let diacritic = connection.execute(MemoryRequest(operation: "recall", parameters: [
      "query": .string("cafe"),
    ]))
    let diacriticText = diacritic.result?["text"]?.string ?? ""
    XCTAssertTrue(diacriticText.contains("1 project memory"), diacriticText)
    XCTAssertFalse(diacriticText.contains(AgentSurface.weakHeading), diacriticText)
  }

  func testTextSafetyBearerPunctuationCompactJSONTrailingAsiaAndHyphenPerformance() {
    let bearer = "Bearer abcdef+ghijkl/mnopqr=="
    XCTAssertTrue(TextSafety.secret(bearer))
    XCTAssertEqual(TextSafety.redact(bearer), "[REDACTED]")
    let bearerTail = "Bearer abcdefghijklmnop+SECRET_TAIL/123456"
    XCTAssertFalse(TextSafety.redact(bearerTail).contains("SECRET_TAIL"))

    let gcp = "AIza" + String(repeating: "a", count: 35)
    let stripe = "sk_live_" + String(repeating: "b", count: 24)
    let hf = "hf_" + String(repeating: "c", count: 34)
    let npm = "npm_" + String(repeating: "d", count: 36)
    let jwt = "ey" + String(repeating: "e", count: 18) + ".ey" + String(repeating: "f", count: 18) + "." + String(repeating: "g", count: 12)
    for (token, sample) in [
      (gcp, "https://example.invalid/api?key=\(gcp)&callback=init"),
      (stripe, "key is (\(stripe))"),
      (hf, "Used \(hf)."),
      (npm, "token=\(npm),ok"),
      (jwt, "(\(jwt))"),
    ] {
      XCTAssertTrue(TextSafety.secret(sample), sample)
      XCTAssertFalse(TextSafety.redact(sample).contains(token), sample)
    }

    let emptyPw = #"{"password":"","user":"alice"}"#
    XCTAssertFalse(TextSafety.secret(emptyPw))
    XCTAssertEqual(TextSafety.redact(emptyPw), emptyPw)

    let compactJSON = #"{"api_key":"s3cr3tval","public":"hello","other":"world"}"#
    let redactedJSON = TextSafety.redact(compactJSON)
    XCTAssertFalse(redactedJSON.contains("s3cr3tval"))
    XCTAssertTrue(redactedJSON.contains(#","public":"hello","other":"world"}"#), redactedJSON)

    XCTAssertEqual(TextSafety.redactQuoted("Deployed to servers in Asia", truncated: true).text, "Deployed to servers in Asia")
    XCTAssertEqual(TextSafety.redactQuoted("Supports Asian", truncated: true).text, "Supports Asian")
    XCTAssertEqual(TextSafety.redactQuoted("Key AKIAIOSFOD", truncated: true).text, "Key [REDACTED]")

    let hyphenated = String(repeating: "a-", count: 20_000) + ":ok"
    let start = Date()
    XCTAssertFalse(TextSafety.secret(hyphenated))
    XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
  }

  func testAnchoredDirectoryOpensTmpAndPrivateTmp() throws {
    _ = try AnchoredDirectory(URL(fileURLWithPath: "/tmp"))
    _ = try AnchoredDirectory(URL(fileURLWithPath: "/private/tmp"))
  }

  func testSettingsJSONThrowsConfigurationConflictOnMalformedKeyOrOverflow() {
    for raw in [#"{"bad\escape": 1}"#, #"{"a": -1e400}"#] {
      XCTAssertThrowsError(try SettingsJSON.value(Data(raw.utf8))) { error in
        XCTAssertEqual(MemoryAPIError.wrapping(error).code, "configuration_conflict")
      }
    }
  }

  func testLauncherPathIncludesIntelHomebrewOptAndStandardizesDot() throws {
    XCTAssertTrue(LauncherPath.stableDirectories.contains("/usr/local/opt/memopier/bin"))
    let stableDir = root.appendingPathComponent("stable/bin")
    let targetDir = root.appendingPathComponent("cellar/libexec")
    try IO.mkdir(stableDir)
    try IO.mkdir(targetDir)
    let target = targetDir.appendingPathComponent("memopier")
    try write(target, "#!/bin/sh\n")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
    let link = stableDir.appendingPathComponent("memopier")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    let preferred = LauncherPath.preferred(
      argv0: stableDir.path + "/./memopier",
      executableURL: target,
      stableDirectories: [stableDir.path])
    XCTAssertEqual(preferred, link.path)
  }

  func testSymlinkedHooksBinaryBasenameCRLFAndBridgeBinarySync() throws {
    let manager = ProjectManager(locations: locations)
    let binA = root.appendingPathComponent("binA/memopier")
    let binB = root.appendingPathComponent("binB/memopier")
    let badName = root.appendingPathComponent("binA/memopier-0.4.0")
    for file in [binA, binB, badName] {
      try write(file, "#!/bin/sh\n")
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    // Reject non-memopier executable basename.
    XCTAssertThrowsError(try manager.previewConnection(agent: .codex, binary: badName.path)) {
      XCTAssertEqual(MemoryAPIError.wrapping($0).code, "invalid_request")
    }

    // Symlinked Codex hooks.json & CRLF config.toml.
    let dotfiles = root.appendingPathComponent("dotfiles")
    try IO.mkdir(dotfiles)
    let realHooks = dotfiles.appendingPathComponent("hooks.json")
    try write(realHooks, "{}\n")
    let codexDir = locations.user(".codex")
    try IO.mkdir(codexDir)
    try FileManager.default.createSymbolicLink(at: codexDir.appendingPathComponent("hooks.json"), withDestinationURL: realHooks)
    try write(codexDir.appendingPathComponent("config.toml"), "model = \"o3\"\r\n")
    _ = try manager.applyConnection(manager.previewConnection(agent: .codex, binary: binA.path, digestHook: true))
    XCTAssertEqual(AgentConfiguration.hookInspection(.codex, locations: locations).state, "configured")
    let tomlText = try IO.text(codexDir.appendingPathComponent("config.toml"))
    XCTAssertFalse(tomlText.contains("\r\n\r\n\r\n"), tomlText)

    // Updating Antigravity binary without --app-bridge keeps an owned SKILL.md in sync.
    _ = try manager.applyConnection(manager.previewConnection(agent: .antigravity, binary: binA.path, appBridge: true))
    XCTAssertTrue(AgentConfiguration.appBridgeInstalled(locations))
    _ = try manager.applyConnection(manager.previewConnection(agent: .antigravity, binary: binB.path, digestHook: true))
    XCTAssertTrue(AgentConfiguration.appBridgeInstalled(locations))
    let skillText = try IO.text(AgentConfiguration.appBridgeFile(locations))
    XCTAssertTrue(skillText.contains(binB.path))
    XCTAssertFalse(skillText.contains(binA.path))
  }

  func testWorkNotesOffRefusalDoesNotCreateDatabaseAndStatusCountsMatchAcrossGitInit() throws {
    let folder = root.appendingPathComponent("notes-git-init")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    let now = Date().timeIntervalSince1970
    func makeNote(_ id: String, observed: Double, last: Double) -> MemoryJSON {
      .object([
        "session": .object(["agent": .string("codex"), "id": .string(id)]),
        "state": .string("ended"), "started": .number(last - 60), "last_record": .number(last),
        "observed": .number(observed), "folder": .string(folder.path), "filed_as": .string("started_here"),
      ])
    }
    XCTAssertThrowsError(try manager.putWorkNote(root: folder.path, note: makeNote("off", observed: now, last: now - 10), now: now))
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.workNotesFile.path))

    try manager.setGlobalWorkNotes(true)
    _ = try manager.putWorkNote(root: folder.path, note: makeNote("span", observed: now, last: now - 20), now: now)
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    _ = try manager.putWorkNote(root: folder.path, note: makeNote("span", observed: now + 5, last: now - 5), now: now + 5)
    let status = try manager.workNotesStatus(now: now + 6)
    let stored = Int(status["stored"]?.number ?? -1)
    let startedHere = Int(status["notes_by_filed_as"]?["started_here"]?.number ?? -1)
    let changedHere = Int(status["notes_by_filed_as"]?["changed_files_here"]?.number ?? -1)
    XCTAssertEqual(stored, 1)
    XCTAssertEqual(startedHere + changedHere, stored)
  }

  func testStoreSearchIgnoresNulBytesAndDatabaseModeIs0600() throws {
    let store = try Store(locations)
    let dbPath = locations.file("memopier.sqlite").path
    let mode = try FileManager.default.attributesOfItem(atPath: dbPath)[.posixPermissions] as? NSNumber
    XCTAssertEqual(mode?.intValue, 0o600)
    XCTAssertEqual(try store.search("hello\0world", workspace: "ws").count, 0)
    XCTAssertEqual(try store.search("\0", workspace: "ws").count, 0)
  }

  func testWriterDiscoverySubagentSkipReadersAndFiling() throws {
    let manager = ProjectManager(locations: locations)
    let projects = locations.user(".claude/projects")
    try IO.mkdir(projects)
    for idx in 0..<4150 {
      try IO.mkdir(projects.appendingPathComponent("-private-var-folders-xx-temp-\(idx)"))
    }
    let realProject = projects.appendingPathComponent("-Users-example-app")
    let realTranscript = realProject.appendingPathComponent("session.jsonl")
    try write(realTranscript, "{}\n")
    let inventory = WriterInventory(manager: manager)
    let found = inventory.discover(hosts: [.claudeCode], since: Date().timeIntervalSince1970 - 3600)
    XCTAssertTrue(found.contains { $0.path == realTranscript.path })

    // Codex subagent is skipped; PascalCase "Text" in AgentMessage is read.
    let repo = try repository("codex-writer")
    let subagent = root.appendingPathComponent("subagent.jsonl")
    try write(subagent, """
      {"type":"session_meta","timestamp":"2026-12-17T01:00:00Z","payload":{"id":"sub-1","cwd":"\(repo.path)","parent_thread_id":"parent-1","source":{"subagent":{"thread_spawn":{}}}}}
      {"type":"event_msg","timestamp":"2026-12-17T01:00:05Z","payload":{"type":"AgentMessage","content":[{"type":"Text","text":"Subagent reply"}]}}
      """)
    XCTAssertNil(try WriterTranscriptReader.inspect(host: .codex, url: subagent, hook: nil))

    let mainRollout = root.appendingPathComponent("main.jsonl")
    try write(mainRollout, """
      {"type":"session_meta","timestamp":"2026-12-17T01:00:00Z","payload":{"id":"main-1","cwd":"\(repo.path)"}}
      {"type":"event_msg","timestamp":"2026-12-17T01:00:05Z","payload":{"type":"UserMessage","content":[{"type":"Text","text":"Check release"}]}}
      {"type":"event_msg","timestamp":"2026-12-17T01:00:10Z","payload":{"type":"AgentMessage","content":[{"type":"Text","text":"Release looks good."}]}}
      """)
    let codexSession = try XCTUnwrap(WriterTranscriptReader.read(host: .codex, url: mainRollout, hook: nil))
    XCTAssertEqual(codexSession.fields["last_reply"]?["text"], .string("Release looks good."))

    // Claude <command-message> prompt is extracted.
    let claudeFile = root.appendingPathComponent("claude-skill.jsonl")
    try write(claudeFile, """
      {"type":"user","sessionId":"c-1","cwd":"\(repo.path)","timestamp":"2026-12-17T01:00:00Z","message":{"role":"user","content":"<command-message>review</command-message><command-name>/review</command-name><command-args>PR 42</command-args>"}}
      {"type":"assistant","sessionId":"c-1","cwd":"\(repo.path)","timestamp":"2026-12-17T01:00:05Z","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Reviewed PR 42."}]}}
      """)
    let claudeSession = try XCTUnwrap(WriterTranscriptReader.read(host: .claudeCode, url: claudeFile, hook: nil))
    XCTAssertEqual(claudeSession.fields["first_prompt"]?["text"], .string("/review PR 42"))

    // Antigravity unkeyed GENERIC error cancels failed edit & records failed command, and accepts empty cwd fallback.
    let agLogs = locations.user(".gemini/antigravity-cli/brain/ag-1/.system_generated/logs")
    let agFile = agLogs.appendingPathComponent("transcript.jsonl")
    try write(agFile, """
      {"step_index":0,"type":"USER_INPUT","created_at":1797500000,"content":"<USER_REQUEST>Fix build</USER_REQUEST>"}
      {"step_index":1,"type":"PLANNER_RESPONSE","created_at":1797500005,"content":"Trying command and edit","tool_calls":[{"name":"run_command","args":{"CommandLine":"false"}},{"name":"edit_file","args":{"Path":"\(repo.appendingPathComponent("bad.swift").path)"}},{"name":"edit_file","args":{"Path":"\(repo.appendingPathComponent("good.swift").path)"}}]}
      {"step_index":2,"type":"GENERIC","created_at":1797500006,"status":"ERROR","exit_code":1}
      {"step_index":3,"type":"GENERIC","created_at":1797500007,"status":"ERROR"}
      {"step_index":4,"type":"GENERIC","created_at":1797500008,"status":"DONE"}
      """)
    let agHook: MemoryJSON = .object([
      "cwd": .string(""),
      "workspacePaths": .array([.string(repo.path)]),
      "conversationId": .string("ag-1"),
      "transcriptPath": .string(agFile.path),
      "terminationReason": .string("NO_TOOL_CALL"),
    ])
    let agSession = try XCTUnwrap(WriterTranscriptReader.read(host: .antigravity, url: agFile, hook: agHook))
    XCTAssertEqual(agSession.fields["commands"]?["run"], .number(1))
    XCTAssertEqual(agSession.fields["commands"]?["failed"], .number(1))
    XCTAssertEqual(agSession.files, [Wire.canonical(repo.appendingPathComponent("good.swift").path)])

    // WriterFiling isolates nested repo edits under their own policy (MPE-2) AND does not mark files_incomplete for ~/.claude edits.
    let workspace = root.appendingPathComponent("multi-repo")
    let nested = workspace.appendingPathComponent("nested-git")
    try IO.mkdir(nested)
    XCTAssertNotNil(Run.git(nested.path, ["init", "-q"]))
    let launchRoot = try WorkNoteRoot.resolve(workspace.path, home: locations.home)
    let nestedFile = Wire.canonical(nested.appendingPathComponent("a.swift").path)
    let claudeNote = Wire.canonical(locations.user(".claude/projects/foo/memory/MEMORY.md").path)
    let filings = WriterFiling.partition([nestedFile, claudeNote], launch: launchRoot, home: locations.home, inventory: inventory)
    XCTAssertEqual(filings.first?.paths, [])
    XCTAssertEqual(filings.first?.incomplete, false)
    XCTAssertEqual(filings.count, 2)
    XCTAssertEqual(filings[1].paths, ["a.swift"])
  }

  func testHerdwaySharedJSONSpliceAndFrontMatterFixes() {
    let doc = """
      {
        "items": [
          "drop",
          "keep",
          "drop"
        ]
      }
      """
    let spliced = JSONSplice.apply([.removeElement(path: ["items"], value: "drop")], to: doc)
    XCTAssertNotNil(spliced)
    XCTAssertFalse(spliced?.contains("drop") ?? true)
    XCTAssertTrue(spliced?.contains("keep") ?? false)

    let fm = FrontMatter.parse("""
      ---
      "quoted \\"key\\"": value
      block:
        |
          hello
      ---
      body
      """)
    XCTAssertNil(fm.parseError)
    XCTAssertEqual(fm.fields["quoted \"key\""]?.stringValue, "value")
    XCTAssertEqual(fm.fields["block"]?.stringValue, "hello\n")
  }

  func testReadOnlyInspectionSnapshotUsesCoWAndHandlesClosedLiveAndSpecialPathWAL() throws {
    let dir = root.appendingPathComponent("snap #?% db")
    try IO.mkdir(dir)
    let file = dir.appendingPathComponent("notes.sqlite")
    func writeInitial() throws {
      let db = try Database(file)
      try db.run("PRAGMA journal_mode=WAL")
      try db.run("CREATE TABLE items(id INTEGER PRIMARY KEY, body TEXT)")
      try db.run("INSERT INTO items VALUES(1, 'closed-wal-row')")
    }
    try writeInitial()
    // Case 1: Apple libsqlite3 leaves a 0-byte -wal and -shm after close; inspection leaves all source files untouched.
    let beforePersisted = [file.path, file.path + "-wal", file.path + "-shm"].map {
      Wire.fileIdentity($0, trackRegularFileChanges: true)
    }
    func inspectPersisted() throws {
      let snap = try Database(file, readOnly: true, managementInspection: true)
      XCTAssertEqual(try snap.run("SELECT body FROM items").first?["body"], "closed-wal-row")
      XCTAssertEqual(try snap.run("PRAGMA quick_check(1)").first?.values.first, "ok")
    }
    try inspectPersisted()
    let afterPersisted = [file.path, file.path + "-wal", file.path + "-shm"].map {
      Wire.fileIdentity($0, trackRegularFileChanges: true)
    }
    XCTAssertEqual(afterPersisted, beforePersisted)

    // Case 2: Absent -wal/-shm (cleanly unlinked WAL sidecars): inspection and public open leave source sidecar-free.
    try? FileManager.default.removeItem(atPath: file.path + "-wal")
    try? FileManager.default.removeItem(atPath: file.path + "-shm")
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + "-wal"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + "-shm"))
    func inspectClosed() throws {
      let snap = try Database(file, readOnly: true, managementInspection: true)
      XCTAssertEqual(try snap.run("SELECT body FROM items").first?["body"], "closed-wal-row")
      XCTAssertEqual(try snap.run("PRAGMA quick_check(1)").first?.values.first, "ok")
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + "-wal"))
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + "-shm"))
    }
    try inspectClosed()
    // Public read-only open preserves PRAGMA journal_mode == "wal".
    func inspectPublic() throws {
      let pub = try Database(file, readOnly: true)
      XCTAssertEqual(try pub.run("PRAGMA journal_mode").first?["journal_mode"], "wal")
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + "-wal"))
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + "-shm"))
    }
    try inspectPublic()
    // Case 3: Symlink source must be refused.
    let link = dir.appendingPathComponent("link.sqlite")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    XCTAssertThrowsError(try Database(link, readOnly: true, managementInspection: true))

    // Case 4: Live WAL with uncheckpointed frame must be visible through managementInspection.
    let writer = try Database(file)
    try writer.run("PRAGMA wal_autocheckpoint=0")
    try writer.run("INSERT INTO items VALUES(2, 'live-wal-row')")
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + "-wal"))
    let liveSnap = try Database(file, readOnly: true, managementInspection: true)
    let all = try liveSnap.run("SELECT body FROM items ORDER BY id").compactMap { $0["body"] }
    XCTAssertEqual(all, ["closed-wal-row", "live-wal-row"])
  }

  func testReadOnlyInspectionRetriesWhenWALDisappearsMidSnapshot() throws {
    let dir = root.appendingPathComponent("wal-toctou")
    try IO.mkdir(dir)
    let file = dir.appendingPathComponent("notes.sqlite")
    let walPath = file.path + "-wal"
    var writer: Database? = try Database(file)
    try writer?.run("PRAGMA journal_mode=WAL")
    try writer?.run("PRAGMA wal_autocheckpoint=0")
    try writer?.run("CREATE TABLE items(id INTEGER PRIMARY KEY, body TEXT)")
    try writer?.run("INSERT INTO items VALUES(1, 'checkpointed-mid-race')")
    XCTAssertTrue(FileManager.default.fileExists(atPath: walPath))

    #if DEBUG
    // Simulate a concurrent checkpoint + unlink right between lstat(wal) and cloneOrCopy(wal).
    var attempts = 0
    Database.beforeWALClone = {
      attempts += 1
      if attempts == 1 {
        _ = try? writer?.run("PRAGMA wal_checkpoint(TRUNCATE)")
        writer = nil
        try? FileManager.default.removeItem(atPath: walPath)
      }
    }
    defer { Database.beforeWALClone = nil }
    let recovered = try Database(file, readOnly: true, managementInspection: true)
    XCTAssertEqual(attempts, 1)
    XCTAssertEqual(try recovered.run("SELECT body FROM items").first?["body"], "checkpointed-mid-race")

    // If -wal keeps changing on all 3 attempts, fail with MPError.conflict (retryable), never MPError.invalid.
    var races = 0
    try Data(repeating: 0xAB, count: 64).write(to: URL(fileURLWithPath: walPath))
    Database.beforeWALClone = {
      races += 1
      try? Data(repeating: UInt8(races), count: 64 + races).write(to: URL(fileURLWithPath: walPath))
    }
    XCTAssertThrowsError(try Database(file, readOnly: true, managementInspection: true)) { error in
      guard case MPError.conflict = error else {
        return XCTFail("Expected MPError.conflict after 3 concurrent changes, got \(error)")
      }
    }
    XCTAssertEqual(races, 3)
    Database.beforeWALClone = nil
    try? FileManager.default.removeItem(atPath: walPath)
    #else
    _ = writer
    throw XCTSkip("Requires DEBUG Database.beforeWALClone instrumentation hook")
    #endif
  }

  func testMultiProjectInspectUsageAndIncludedPickupShareNotesDatabaseCleanly() throws {
    let manager = ProjectManager(locations: locations)
    let parent = try repository("shared-notes-parent")
    let child = try repository("shared-notes-parent/child")
    let own = try manager.setEnabled(manager.register(root: parent.path).id, enabled: true)
    let member = try manager.setEnabled(manager.register(root: child.path).id, enabled: true)
    _ = try manager.include(own.id, member: member.id)
    try manager.setGlobalWorkNotes(true)
    let now = Date().timeIntervalSince1970
    func makeNote(_ id: String, folder: URL, reply: String) -> MemoryJSON {
      .object([
        "session": .object(["agent": .string("codex"), "id": .string(id)]),
        "state": .string("ended"), "started": .number(now - 120), "last_record": .number(now - 10),
        "observed": .number(now), "folder": .string(folder.path), "filed_as": .string("started_here"),
        "last_reply": .object(["text": .string(reply), "more": .number(0)]),
      ])
    }
    _ = try manager.putWorkNote(root: parent.path, note: makeNote("parent-note", folder: parent, reply: "Parent finished."), now: now)
    _ = try manager.putWorkNote(root: child.path, note: makeNote("child-note", folder: child, reply: "Child finished."), now: now)

    let inspected = try manager.inspect()["projects"]?.array ?? []
    XCTAssertEqual(inspected.count, 2)
    for item in inspected {
      XCTAssertEqual(item["work_notes_on"], .bool(true))
      XCTAssertEqual(item["work_notes_count"], .number(1))
    }
    let usage = try manager.usage(own.id)
    XCTAssertEqual(usage["work_notes"]?["on"], .bool(true))
    XCTAssertEqual(usage["work_notes"]?["stored"], .number(1))
    let reader = MemoryConnection(locations: locations, path: parent.path, actor: "claude-code", project: own.id, profile: .agent)
    let picked = try reader.pickup()
    XCTAssertTrue(picked.contains("Parent finished.") || picked.contains("Child finished."), picked)
  }

  func testReadOnlyConnectionDoesNotWriteLanguageCacheTable() throws {
    let manager = ProjectManager(locations: locations)
    let repo = try repository("readonly-language")
    let project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    let writer = MemoryConnection(locations: locations, path: repo.path, actor: "codex", project: project.id, profile: .agent)
    for i in 0..<5 {
      let summary = "The release exporter must verify every checksum before moving files atomically, fixture \(i)."
      XCTAssertTrue(writer.execute(MemoryRequest(operation: "remember", parameters: [
        "summary": .string(summary), "kind": .string("procedure"), "evidence": .string("Fixture evidence."),
      ])).ok)
    }
    let ro = MemoryConnection(locations: locations, path: repo.path, actor: "claude-code", readOnly: true, project: project.id, profile: .agent)
    _ = try ro.agentToolDefinitions()
    XCTAssertEqual(ro.storeLanguage?.code, "en")
    do {
      let db = try Database(URL(fileURLWithPath: project.store + "/memopier.sqlite"), readOnly: true, managementInspection: true)
      let tables = try db.run("SELECT name FROM sqlite_master WHERE type='table' AND name='memory_language_cache'")
      XCTAssertTrue(tables.isEmpty, "Read-only connection must not create memory_language_cache")
    }
    let rw = MemoryConnection(locations: locations, path: repo.path, actor: "claude-code", readOnly: false, project: project.id, profile: .agent)
    _ = try rw.agentToolDefinitions()
    XCTAssertEqual(rw.storeLanguage?.code, "en")
    do {
      let db = try Database(URL(fileURLWithPath: project.store + "/memopier.sqlite"), readOnly: true, managementInspection: true)
      let tables = try db.run("SELECT name FROM sqlite_master WHERE type='table' AND name='memory_language_cache'")
      XCTAssertEqual(tables.count, 1)
    }
  }

  func testWriterPlanPreservesCustomEnvironmentAcrossApply() throws {
    let manager = ProjectManager(locations: locations)
    let bin = root.appendingPathComponent("writer-bin")
    let cli = bin.appendingPathComponent("memopier")
    let writerBin = bin.appendingPathComponent("memopier-writer")
    for file in [cli, writerBin] {
      try write(file, "#!/bin/sh\n")
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }
    let customClaude = root.appendingPathComponent("custom-claude")
    try IO.mkdir(customClaude)
    let env = ["MEMOPIER_HOME": locations.home.path, "CLAUDE_CONFIG_DIR": customClaude.path]
    let plan = try manager.previewWriter(mode: "hooks", agents: [.claudeCode], binary: cli.path, environment: env)
    XCTAssertTrue(plan.hasChanges)
    let receipt = try manager.applyWriter(plan)
    XCTAssertNotNil(receipt)
    XCTAssertTrue(FileManager.default.fileExists(atPath: customClaude.appendingPathComponent("settings.json").path))
    XCTAssertEqual(try manager.writerSettings()?.environment, env)
  }

  func testLocationsCurrentUserHomeAndLowercaseMemoryIndexImport() throws {
    XCTAssertTrue(Locations(home: URL(fileURLWithPath: NSHomeDirectory())).isCurrentUserHome)
    XCTAssertFalse(locations.isCurrentUserHome)
    XCTAssertTrue(LauncherPath.stableDirectories.contains(Locations.currentUserHome + "/.local/bin"))

    let manager = ProjectManager(locations: locations)
    let repo = try repository("lowercase-memory-md")
    let project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    let memDir = locations.user(".claude/projects/" + Discovery.encoded(repo.path) + "/memory")
    try write(memDir.appendingPathComponent("memory.md"), "# Index\n- [Topic](topic.md)\n")
    try write(memDir.appendingPathComponent("topic.md"), "---\ntype: project\ndescription: Release note\n---\nAlways check SHA256SUMS before publishing.\n")
    let folders = try manager.claudeImportFolders(root: repo.path)
    XCTAssertEqual(folders.first?.entries, 1)
    let imported = try manager.importClaudeMemory(project.id, folders: [memDir.path], mode: .recallOnly)
    XCTAssertEqual(imported["counts"]?["created"], .number(1))
    let items = imported["items"]?.array ?? []
    XCTAssertEqual(items.count, 1)
    XCTAssertTrue(items.first?["file"]?.string?.hasSuffix("/topic.md") == true)
  }
}
