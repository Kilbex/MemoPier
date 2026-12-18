import Darwin
import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit
@testable import MemoPierWriterKit

final class Phase2BugRegressionTests: FixtureTest {
  override func setUpWithError() throws {
    WorkNoteRoot.temporaryFoldersForTesting = ["/private/tmp", "/tmp"]
    try super.setUpWithError()
  }
  override func tearDownWithError() throws {
    WorkNoteRoot.temporaryFoldersForTesting = nil
    try super.tearDownWithError()
  }

  // MARK: - MP-1 & MP-27d: Run.command /dev/null stdin & FileLock wait clamping

  func testRunCommandWithoutInputProvidesDevNullStdinAndFileLockClampsHugeWait() throws {
    // Verify FD 0 is open and readable (EOF from /dev/null), not closed EBADF.
    let result = try Run.command(
      "/bin/sh", ["-c", "dd if=/dev/stdin bs=1 count=1 >/dev/null 2>&1 && echo ok"])
    XCTAssertEqual(result.status, 0)
    XCTAssertEqual(result.output, "ok")

    let lockFile = root.appendingPathComponent("clamp.lock")
    do {
      let held = try FileLock(lockFile, wait: .infinity)
      XCTAssertThrowsError(try FileLock(lockFile, wait: .nan))
      XCTAssertThrowsError(try FileLock(lockFile, wait: -.infinity))
      withExtendedLifetime(held) {}
    }
    let acquired = try FileLock(lockFile, wait: .nan)
    withExtendedLifetime(acquired) {}
  }

  // MARK: - MP-11: Run.git preserves trailing spaces in paths

  func testRunGitPreservesSpacesInRepositoryPaths() throws {
    let spaced = root.appendingPathComponent("repo with trailing space ")
    try IO.mkdir(spaced)
    XCTAssertEqual(
      try Run.command("/usr/bin/git", ["init", "-q", spaced.path], environment: Self.isolatedGitEnv)
        .status, 0)
    let top = try XCTUnwrap(Run.git(spaced.path, ["rev-parse", "--show-toplevel"]))
    XCTAssertEqual(Wire.canonical(top), Wire.canonical(spaced.path))
  }

  // MARK: - MP-3: Journal partial retry tracks newly applied files for undo

  func testJournalPartialRetryUpdatesAppliedPathsForCompleteUndo() throws {
    let f1 = root.appendingPathComponent("a.txt")
    let f2 = root.appendingPathComponent("b.txt")
    let lockedDir = root.appendingPathComponent("locked")
    try IO.mkdir(lockedDir)
    let f3 = lockedDir.appendingPathComponent("c.txt")
    try write(f1, "before-1")
    try write(f2, "before-2")
    try write(f3, "before-3")
    let changes = try [
      FileChange(f1, after: Data("after-1".utf8)),
      FileChange(f2, after: Data("after-2".utf8)),
      FileChange(f3, after: Data("after-3".utf8)),
    ]
    let opID = UUID().uuidString
    let journal = Journal(locations)
    // Seed an interrupted partial journal where f1 succeeded, then fail retry on f3 after f2 writes.
    try write(f1, "after-1")
    let partial = JournalEntry(
      id: opID, time: Date().timeIntervalSince1970, reason: "multi", command: [],
      state: "partial", changes: changes, hashesBefore: changes.map(\.shaBefore),
      hashesAfter: changes.map(\.shaAfter), sizes: changes.map { $0.after?.count ?? 0 },
      appliedPaths: [changes[0].path])
    try IO.json(partial, to: locations.file("journal/\(opID).json"))

    XCTAssertEqual(chmod(lockedDir.path, 0o500), 0)
    defer { _ = chmod(lockedDir.path, 0o700) }
    XCTAssertThrowsError(try journal.apply(changes, reason: "multi", operationID: opID))
    XCTAssertEqual(try IO.text(f2), "after-2")
    let updated = try Journal.load(locations.file("journal/\(opID).json"))
    XCTAssertEqual(updated.state, "partial")
    XCTAssertEqual(Set(updated.appliedPaths ?? []), Set([changes[0].path, changes[1].path]))

    // Restore permissions and undo; both f1 AND f2 must be reverted cleanly.
    XCTAssertEqual(chmod(lockedDir.path, 0o700), 0)
    try journal.undo(opID)
    XCTAssertEqual(try IO.text(f1), "before-1")
    XCTAssertEqual(try IO.text(f2), "before-2")
    XCTAssertEqual(try IO.text(f3), "before-3")
  }

  // MARK: - MP-4: Symlinked AGENTS.md preserves existing Mac-tier block

  func testSymlinkedGlobalAgentsMdPreservesMacTierInReviewAndDoctor() throws {
    let realAgents = root.appendingPathComponent("dotfiles/AGENTS.md")
    try write(realAgents, "# Dotfiles\n")
    try IO.mkdir(locations.user(".codex"))
    let linkAgents = locations.user(".codex/AGENTS.md")
    try FileManager.default.createSymbolicLink(at: linkAgents, withDestinationURL: realAgents)

    let counter = try TokenCounter()
    let tier = MacTier(locations, counter: counter)
    let firstPlan = try tier.plan("- Existing rule one\n")
    _ = try Journal(locations).apply(firstPlan, reason: "Install Mac tier")

    let doctor = Inspection.doctor(locations)
    XCTAssertEqual(doctor["mac_tier"] as? String, "intact")

    let store = try Store(locations)
    let repo = try repository("public-ws")
    let id = try Identity(store).resolve(repo.path)
    try store.db.run("UPDATE workspaces SET private=0 WHERE id=?", [id.workspace])
    let item = ReviewItem(kind: "mac_tier", text: "Added rule two", workspace: id.workspace)
    try store.queue(item)
    _ = try ReviewQueue(store).decide(item.id, action: "accept", apply: true)

    let finalContent = try IO.text(realAgents)
    XCTAssertTrue(finalContent.contains("Existing rule one"), finalContent)
    XCTAssertTrue(finalContent.contains("Added rule two"), finalContent)
  }

  // MARK: - MP-5: rebind enforces root boundaries & drops colliding includeNames

  func testRebindRefusesHomeAndDropsCollidingIncludeName() throws {
    let alpha = try repository("alpha")
    let beta = try repository("beta")
    let manager = ProjectManager(locations: locations)
    let pA = try manager.setEnabled(manager.register(root: alpha.path).id, enabled: true)
    let pB = try manager.setEnabled(manager.register(root: beta.path).id, enabled: true)
    _ = try manager.include(pA.id, member: pB.id, name: "gamma")

    // Rebinding to home or "/" must be refused.
    XCTAssertThrowsError(try manager.rebind(pA.id, root: locations.home.path, adoptCopy: true))
    XCTAssertThrowsError(try manager.rebind(pA.id, root: "/", adoptCopy: true))

    // Move alpha to a folder named "gamma" (colliding with explicit member short name "gamma").
    let gamma = root.appendingPathComponent("gamma")
    try FileManager.default.moveItem(at: alpha, to: gamma)
    let rebound = try manager.rebind(pA.id, root: gamma.path)
    XCTAssertEqual(rebound.root, Wire.canonical(gamma.path))
    // inspect() and namedProjects must not be bricked by the collision.
    let inspected = try manager.inspect()
    XCTAssertNotNil(inspected["projects"]?.array)
    let names = try ProjectIncludeNames.resolve(rebound, projects: try manager.registeredProjects())
    XCTAssertEqual(names[pA.id], "gamma")
    XCTAssertNotEqual(names[pB.id], "gamma")
  }

  // MARK: - MP-6 & MP-16: putWorkNote refusal when off & clearWorkNotes root_key scoping

  func testPutWorkNoteLockBusyWhenOffDoesNotCreateDatabaseAndClearRespectsRootKey() throws {
    let manager = ProjectManager(locations: locations)
    let repoA = try repository("repo-reuse")
    // Lock policy.lock while Work Notes are disabled; putWorkNote must fail without creating worknotes.sqlite.
    try IO.mkdir(manager.directory)
    do {
      let lock = try FileLock(manager.directory.appendingPathComponent("policy.lock"))
      manager.lockWait = 0.05
      XCTAssertThrowsError(
        try manager.putWorkNote(root: repoA.path, note: .object(["state": .string("ended")])))
      withExtendedLifetime(lock) {}
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.workNotesFile.path))

    // Now enable Work Notes, file a note for repoA, move repoA away, create unrelated repoB at the old path,
    // and clear repoB: repoA's note must survive.
    manager.lockWait = 5
    try manager.setGlobalWorkNotes(true)
    let now = Date().timeIntervalSince1970
    func makeNote(_ id: String) -> MemoryJSON {
      .object([
        "session": .object(["agent": .string("codex"), "id": .string(id)]),
        "started": .number(now - 300), "last_record": .number(now - 60), "observed": .number(now),
        "folder": .string("/fixture"), "filed_as": .string("started_here"),
        "state": .string("ended"),
        "last_reply": .object(["text": .string("Finished task \(id)."), "at": .number(now - 60)]),
      ])
    }
    _ = try manager.putWorkNote(root: repoA.path, note: makeNote("sess-a"), now: now)
    let movedA = root.appendingPathComponent("repo-a-moved")
    try FileManager.default.moveItem(at: repoA, to: movedA)
    let repoB = try repository("repo-reuse")
    _ = try manager.putWorkNote(root: repoB.path, note: makeNote("sess-b"), now: now)
    try manager.clearWorkNotes(root: repoB.path, now: now + 1)

    let remainingA = try manager.listWorkNotes(root: movedA.path)
    XCTAssertEqual(remainingA.array?.count, 1)
    let remainingB = try manager.listWorkNotes(root: repoB.path)
    XCTAssertEqual(remainingB.array?.count, 0)
  }

  // MARK: - MP-12 & MP-13: Store.ingest FIFO/oversized resilience & Identity.origin normalization

  func testStoreIngestSkipsFIFOAndChunkStraddlingOversizedLine() throws {
    let store = try Store(locations)
    let eventsDir = locations.file("events")
    try IO.mkdir(eventsDir)
    // Create a FIFO and a directory ending in .jsonl — ingest must not hang or fail.
    XCTAssertEqual(mkfifo(eventsDir.appendingPathComponent("pipe.jsonl").path, 0o600), 0)
    try IO.mkdir(eventsDir.appendingPathComponent("dir.jsonl"))

    // Build an event file with a valid event, a >16 KiB line straddling a 64 KiB boundary, and a trailing valid event.
    let e1 = HookEvent(vendor: "codex", event: "Stop", session: "s1", cwd: root.path)
    let e2 = HookEvent(vendor: "codex", event: "Stop", session: "s2", cwd: root.path)
    var data = Data()
    data.append(try Wire.encode(e1)); data.append(10)
    // Pad valid filler lines near 60 KiB so the oversized line straddles the 64 KiB read chunk.
    for i in 0..<240 {
      var filler = HookEvent(vendor: "codex", event: "Stop", session: "f\(i)", cwd: root.path)
      filler.id = "filler-\(i)"
      data.append(try Wire.encode(filler)); data.append(10)
    }
    data.append(Data(("{\"huge\":\"" + String(repeating: "x", count: 24_000) + "\"}\n").utf8))
    data.append(try Wire.encode(e2)); data.append(10)
    try IO.atomic(data, to: eventsDir.appendingPathComponent("2026-12-18.jsonl"))

    let count = try store.ingest()
    XCTAssertEqual(count, 242)
  }

  func testIdentityOriginStripsMalformedCredentialsAndNormalizesSCPLeadingSlash() {
    let withWeirdPassword = Identity.origin("https://user:p@ss#1^x@github.com/Org/Repo.git")
    XCTAssertEqual(withWeirdPassword, "//github.com/Org/Repo")
    XCTAssertFalse(withWeirdPassword.contains("p@ss"))

    let scpPlain = Identity.origin("git@github.com:org/repo.git")
    let scpSlash = Identity.origin("git@github.com:/org/repo.git")
    let sshURL = Identity.origin("ssh://git@github.com/org/repo.git")
    XCTAssertEqual(scpPlain, "//github.com/org/repo")
    XCTAssertEqual(scpSlash, sshURL)
  }

  // MARK: - MP-14: Installer non-array hook sibling & empty settings

  func testInstallerHandlesNonArrayHooksSiblingAndEmptySettings() throws {
    let installer = Installer(locations)
    let file = installer.config("claude")
    try IO.atomic(Data("   \n".utf8), to: file)
    let emptyPlan = try installer.plan("claude")
    XCTAssertEqual(emptyPlan.count, 1)

    let mixed = #"{"hooks":{"_comment":"keep me","SessionStart":[{"hooks":[{"type":"command","command":"\#(installer.command("claude"))"}]}]}}"#
    try IO.atomic(Data(mixed.utf8), to: file)
    XCTAssertTrue(try installer.hasOwnedHooks("claude"))
  }

  // MARK: - MP-15: Japanese store with Kanji query does not emit false language hint

  func testJapaneseStoreLanguageHintDoesNotMisfireOnKanjiQueries() {
    let ja = MemoryLanguageSummary(codes: ["ja"], sampled: 10)
    XCTAssertNil(ja.replyHint(query: "データベース移行手順"))
    XCTAssertNotNil(ja.replyHint(query: "database migration"))
    let en = MemoryLanguageSummary(codes: ["en"], sampled: 10)
    XCTAssertNotNil(en.replyHint(query: "数据库迁移"))
    XCTAssertNil(en.replyHint(query: "database migration"))
  }

  // MARK: - MP-19, MP-20, MP-21, MP-22: TranscriptProjection null, Importer retired v2, Builder traversal, Rescue APFS case

  func testTranscriptProjectionIgnoresNullForkedFromAndError() throws {
    let line = #"{"type":"user","forkedFrom":null,"error":null,"toolUseResult":{"filePath":"/tmp/a.swift","error":false}}"#
    let projected = try JSONDecoder().decode(TranscriptProjection.self, from: Data(line.utf8))
    XCTAssertNil(projected.fields["forkedFrom"])
    XCTAssertNil(projected.fields["error"])
    let toolResult = try XCTUnwrap(projected.fields["toolUseResult"] as? [String: Any])
    XCTAssertNil(toolResult["error"])
  }

  func testImporterRetiredSnapshotDoesNotSupersedeCleanEarlierSnapshot() throws {
    let store = try Store(locations)
    let repo = try repository("snap")
    let id = try Identity(store).resolve(repo.path)
    var v1 = MemoryRecord(workspace: id.workspace, statement: "Clean v1")
    v1.authority = "imported"
    v1.status = "active"
    v1.provenance = ["file": "/tmp/plan-v1.md", "folder": "/tmp"]
    try store.save(v1, expected: nil)

    var v2 = MemoryRecord(workspace: id.workspace, statement: "Retired v2")
    v2.authority = "imported"
    v2.status = "retired"
    v2.provenance = ["file": "/tmp/plan-v2.md", "folder": "/tmp"]
    try store.save(v2, expected: nil)

    let folder = MemoryFolder(
      folder: root.path, oldPath: repo.path, classification: "live",
      candidates: [MappingCandidate(path: repo.path, score: 1000, evidence: [])], entries: 0)
    _ = try Importer(store).run([folder])
    XCTAssertEqual(try store.record(v1.id)?.status, "active")
  }

  func testBuilderRejectsTraversalWorkspaceInProcessEvents() throws {
    let store = try Store(locations)
    let transcript = root.appendingPathComponent("t.jsonl")
    try write(transcript, #"{"type":"user","timestamp":"2026-12-18T00:00:00Z","message":{"content":"Hi"}}"# + "\n")
    var bad = HookEvent(vendor: "claude", event: "Stop", session: "s1", cwd: root.path)
    bad.workspace = "../../escape"
    bad.transcript = transcript.path
    try IO.atomic(try Wire.encode(bad) + Data([10]), to: locations.file("events/2026-12-18.jsonl"))
    _ = try store.ingest()
    try Builder(store, counter: try TokenCounter()).processEvents()
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape").path))
  }

  func testRescueHandlesCaseInsensitiveFilenameCollision() throws {
    let repo = try repository("rescue-case")
    let target = memory(repo)
    let source = locations.user(".claude/projects/old-project/memory")
    try IO.mkdir(target); try IO.mkdir(source)
    try write(target.appendingPathComponent("MEMORY.md"), "- [Notes](Notes.md)\n")
    try write(target.appendingPathComponent("Notes.md"), "Existing target note\n")
    try write(source.appendingPathComponent("MEMORY.md"), "- [notes](notes.md)\n")
    try write(source.appendingPathComponent("notes.md"), "Different source note\n")
    let plan = try Rescue(locations, processDirectories: { [] }).plan(
      workspace: repo.path, sources: [source.path], pin: false)
    let writtenNames = plan.changes.map { URL(fileURLWithPath: $0.path).lastPathComponent }
    XCTAssertTrue(writtenNames.contains { $0.hasPrefix("notes.restored-") }, "\(writtenNames)")
  }

  // MARK: - MP-25, MP-26, MP-27, MP-30: Claude dangling symlink, Full-profile budget, Expired draft, MCP denied/CRLF, Included empty expand

  func testClaudeDanglingSymlinkReportsConflict() throws {
    let dangling = locations.user(".claude.json")
    try FileManager.default.createSymbolicLink(
      at: dangling, withDestinationURL: root.appendingPathComponent("does-not-exist.json"))
    XCTAssertEqual(AgentConfiguration.claude(locations, project: nil).0, "conflict")
  }

  func testFullProfileRecallRespectsBudgetAndRejectsExpiredDraftPromotionAndDuplicateReview() throws {
    let repo = try repository("budget-lifecycle")
    let manager = ProjectManager(locations: locations)
    let p = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    let conn = MemoryConnection(locations: locations, path: repo.path, actor: "user", project: p.id, profile: .full)

    // Save one fact and verify full-profile recall fits strictly within max_bytes.
    let saved = conn.execute(MemoryRequest(
      operation: "remember", requestID: "req-1",
      parameters: [
        "summary": .string("Full profile delivery budget test"),
        "kind": .string("fact"),
        "applicability": .object(["scope": .string("project")]),
        "sources": .array([.object(["content": .string("Observed in fixture")])]),
        "publish": .bool(true), "reason": .string("Verified"),
      ]))
    XCTAssertTrue(saved.ok, String(describing: saved.error))
    let recalled = conn.execute(MemoryRequest(
      operation: "recall",
      parameters: ["query": .string("budget"), "max_bytes": .number(2048), "max_tokens": .number(512)]))
    XCTAssertTrue(recalled.ok, String(describing: recalled.error))
    let encoded = try Wire.encode(MemoryMCP.toolResult(recalled, profile: .full))
    XCTAssertLessThanOrEqual(encoded.count, 2048)

    // Duplicate review refs must be rejected.
    let refStr = AgentSurface.format(saved.result?["ref"])
    let dup = conn.execute(MemoryRequest(
      operation: "review.apply", requestID: "req-dup",
      parameters: [
        "items": .array([
          .object(["ref": .string(refStr), "action": .string("approve_startup")]),
          .object(["ref": .string(refStr), "action": .string("disable")]),
        ])
      ]))
    XCTAssertFalse(dup.ok)
    XCTAssertEqual(dup.error?.code, "invalid_request")

    // Expired draft must not be promoted by edit or applyReview(keep_recall_only).
    let draft = conn.execute(MemoryRequest(
      operation: "remember", requestID: "req-draft",
      parameters: [
        "summary": .string("Short lived draft"),
        "kind": .string("fact"),
        "applicability": .object(["scope": .string("project")]),
        "sources": .array([.object(["content": .string("Observed in fixture")])]),
        "publish": .bool(false),
        "expires_at": .number(Date().timeIntervalSince1970 + 1.0),
      ]))
    XCTAssertTrue(draft.ok, String(describing: draft.error))
    let draftID = try XCTUnwrap(draft.result?["ref"]?["id"]?.string)
    let draftVersion = try XCTUnwrap(draft.result?["ref"]?["version"]?.number)
    let draftRef = "\(draftID)@\(Int(draftVersion))"
    Thread.sleep(forTimeInterval: 1.1)

    let edited = conn.execute(MemoryRequest(
      operation: "edit", requestID: "req-edit-exp",
      parameters: [
        "id": .string(draftID), "expected_version": .number(draftVersion),
        "summary": .string("Attempt publish expired draft"),
      ]))
    XCTAssertFalse(edited.ok)
    XCTAssertEqual(edited.error?.code, "expired")

    let kept = conn.execute(MemoryRequest(
      operation: "review.apply", requestID: "req-keep-exp",
      parameters: [
        "items": .array([.object(["ref": .string(draftRef), "action": .string("keep_recall_only")])])
      ]))
    XCTAssertTrue(kept.ok)
    XCTAssertEqual(kept.result?["items"]?.array?.first?["ok"], .bool(false))
    XCTAssertEqual(kept.result?["items"]?.array?.first?["error"]?["code"], .string("expired"))
  }

  func testMCPDeniedValidatesReadyAndIDAndIncludedEmptyExpandRefuses() throws {
    let repoA = try repository("inc-a")
    let repoB = try repository("inc-b")
    let manager = ProjectManager(locations: locations)
    let pA = try manager.setEnabled(manager.register(root: repoA.path).id, enabled: true)
    let pB = try manager.setEnabled(manager.register(root: repoB.path).id, enabled: true)
    _ = try manager.include(pA.id, member: pB.id)

    let conn = MemoryConnection(locations: locations, path: repoA.path, actor: "codex", project: pA.id, profile: .agent)
    let mcp = MemoryMCP(conn)
    // Uninitialized tools/call through denied() must return -32002, not a tool result.
    let uninit = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"recall","arguments":{"query":"x"}}}"#.utf8)
    let deniedUninit = try XCTUnwrap(mcp.denied(uninit, error: MPError.lockBusy))
    XCTAssertEqual(deniedUninit["error"]?["code"], .number(-32002))

    // Invalid JSON-RPC id (array) through denied() must return -32600 with null id.
    let badID = Data(#"{"jsonrpc":"2.0","id":[1],"method":"tools/call","params":{"name":"recall","arguments":{"query":"x"}}}"#.utf8)
    let deniedBadID = try XCTUnwrap(mcp.denied(badID, error: MPError.lockBusy))
    XCTAssertEqual(deniedBadID["id"], .null)
    XCTAssertEqual(deniedBadID["error"]?["code"], .number(-32600))

    // Included empty expand(refs: []) must throw invalid_request.
    let emptyExpand = conn.execute(MemoryRequest(operation: "expand", parameters: ["refs": .array([])]))
    XCTAssertFalse(emptyExpand.ok)
    XCTAssertEqual(emptyExpand.error?.code, "invalid_request")
  }

  // MARK: - MPE-2, MPE-4, MPE-8, MPE-12, MPE-14 & Hook/Writer CLI Coverage

  func testNestedRepoEditsStayOutOfParentWorkNoteAndWireCaptureAcceptsAsciiColon() throws {
    let parent = try repository("outer-repo")
    let nested = parent.appendingPathComponent("sub-repo")
    try IO.mkdir(nested)
    XCTAssertEqual(
      try Run.command("/usr/bin/git", ["init", "-q", nested.path], environment: Self.isolatedGitEnv)
        .status, 0)
    let parentFile = parent.appendingPathComponent("top.swift")
    let nestedFile = nested.appendingPathComponent("inner.swift")
    try write(parentFile, "// top\n")
    try write(nestedFile, "// inner\n")

    let launch = try WorkNoteRoot.resolve(parent.path, home: locations.home)
    let inventory = WriterInventory(manager: ProjectManager(locations: locations))
    let filings = WriterFiling.partition([parentFile.path, nestedFile.path], launch: launch, home: locations.home, inventory: inventory)
    XCTAssertEqual(filings.count, 2)
    XCTAssertEqual(filings[0].root.key, launch.key)
    XCTAssertEqual(filings[0].paths, ["top.swift"])
    XCTAssertEqual(filings[1].paths, ["inner.swift"])

    // MPE-12: ASCII-colon global remember prefix.
    let captured = TextSafety.capture("全局记住: always run tests")
    XCTAssertEqual(captured?.scope, "user")
    XCTAssertEqual(captured?.text, "always run tests")
  }

  func testHerdwaySharedJSONSpliceMultiLevelIndentAndFrontMatterBareDash() throws {
    // MPE-4: 4-space indented JSON should re-indent all nesting levels.
    let json = "{\n    \"a\": 1\n}\n"
    let nested: [String: Any] = ["outer": ["inner": "value"]]
    let edited = try XCTUnwrap(JSONSplice.apply([.set(path: ["b"], value: nested)], to: json))
    XCTAssertTrue(edited.contains("            \"inner\": \"value\""), edited)

    // HW-8 / OSS-16: Bare `-` nested list item in YAML frontmatter.
    let md = "---\nmatrix:\n  -\n    - alpha\n    - beta\n---\nbody\n"
    let fm = FrontMatter.parse(md)
    XCTAssertNil(fm.parseError)
    XCTAssertEqual(fm.fields["matrix"], .list([.list([.string("alpha"), .string("beta")])]))
  }

  func testLargeCodexRolloutPreservesFirstPromptWhenUserMessageOnlyInTail() throws {
    let repo = try repository("large-rollout")
    let rollout = locations.user(".codex/sessions/2026/12/18/rollout-large.jsonl")
    try IO.mkdir(rollout.deletingLastPathComponent())
    let now = Date().timeIntervalSince1970
    var data = Data()
    let headLines: [MemoryJSON] = [
      .object(["type": .string("session_meta"), "timestamp": .number(now - 600),
               "payload": .object(["id": .string("large-1"), "cwd": .string(repo.path)])]),
      .object(["type": .string("response_item"), "timestamp": .number(now - 590),
               "payload": .object(["type": .string("message"), "role": .string("user"),
                 "content": .array([.object(["type": .string("input_text"), "text": .string("First real request from head.")])])])]),
    ]
    for row in headLines { data.append(try Wire.encode(row)); data.append(10) }
    // Pad >3.1 MB so WriterTranscriptReader enters head+gap+tail mode.
    let padRow: MemoryJSON = .object([
      "type": .string("event_msg"), "timestamp": .number(now - 300),
      "payload": .object(["type": .string("agent_reasoning"), "text": .string(String(repeating: "a", count: 4000))]),
    ])
    let pad = try Wire.encode(padRow) + Data([10])
    while data.count < 3_150_000 { data.append(pad) }
    let tailLines: [MemoryJSON] = [
      .object(["type": .string("event_msg"), "timestamp": .number(now - 60),
               "payload": .object(["type": .string("user_message"), "message": .string("Final follow-up in tail.")])]),
      .object(["type": .string("event_msg"), "timestamp": .number(now - 30),
               "payload": .object(["type": .string("task_complete"), "last_agent_message": .string("Completed large rollout.")])]),
    ]
    for row in tailLines { data.append(try Wire.encode(row)); data.append(10) }
    try IO.atomic(data, to: rollout)

    let session = try XCTUnwrap(WriterTranscriptReader.read(host: .codex, url: rollout, hook: nil))
    XCTAssertEqual(session.fields["first_prompt"]?["text"], .string("First real request from head."))
    XCTAssertEqual(session.fields["last_prompt"]?["text"], .string("Final follow-up in tail."))
  }

  func testMemoPierHookUserPromptCaptureManagedRefusalAndWriterCLIValidation() throws {
    let bin = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let hookDir = root.appendingPathComponent("hook-bin")
    try IO.mkdir(hookDir)
    let hook = hookDir.appendingPathComponent("memopier-hook")
    try FileManager.default.copyItem(at: bin.appendingPathComponent("memopier-hook"), to: hook)
    try FileManager.default.createSymbolicLink(
      at: hookDir.appendingPathComponent(Wire.bundleName),
      withDestinationURL: bin.appendingPathComponent(Wire.bundleName))
    let marker = root.appendingPathComponent("hook-spawned.txt")
    let stub = "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"\(marker.path)\"\n"
    try IO.atomic(Data(stub.utf8), to: hookDir.appendingPathComponent("memopier"), mode: 0o755)

    let writer = bin.appendingPathComponent("memopier-writer")
    let env = [
      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
      "HOME": locations.home.path,
      "MEMOPIER_HOME": locations.home.path,
      "MEMOPIER_DATA": locations.data.path,
      "TMPDIR": root.path,
    ]

    // MemoPierHook UserPromptSubmit capture (MPE-12 user scope + workspace scope + MPE-6 sibling spawn).
    let repo = try repository("hook-capture")
    let store = try Store(locations)
    _ = try Identity(store).resolve(repo.path)
    try IO.json(Identity(store).pathMap(), to: locations.file("payloads/paths.json"))
    let globalPrompt = MemoryJSON.object([
      "hook_event_name": .string("UserPromptSubmit"),
      "session_id": .string("hook-s1"),
      "cwd": .string(repo.path),
      "prompt": .string("全局记住: prefer deterministic tests"),
    ])
    let globalOut = try Run.command(hook.path, ["claude"], input: Wire.encode(globalPrompt), environment: env)
    XCTAssertEqual(globalOut.status, 0)
    XCTAssertTrue(globalOut.output.contains("queued this broader-scope memory for review"), globalOut.output)

    let wsPrompt = MemoryJSON.object([
      "hook_event_name": .string("UserPromptSubmit"),
      "session_id": .string("hook-s2"),
      "cwd": .string(repo.path),
      "prompt": .string("记住: always keep fixtures isolated"),
    ])
    let wsOut = try Run.command(hook.path, ["claude"], input: Wire.encode(wsPrompt), environment: env)
    XCTAssertEqual(wsOut.status, 0)
    XCTAssertTrue(wsOut.output.contains("queued this durably"), wsOut.output)

    // MPE-6: Verify sibling memopier was spawned even though locations.bin/memopier does not exist.
    let deadline = Date().addingTimeInterval(2.0)
    var lines: [String] = []
    while Date() < deadline {
      if let text = try? IO.text(marker) {
        lines = text.split(separator: "\n").map(String.init)
        if lines.count >= 2 { break }
      }
      Thread.sleep(forTimeInterval: 0.02)
    }
    XCTAssertGreaterThanOrEqual(lines.count, 2, "Expected sibling memopier to be spawned for both captures")
    XCTAssertTrue(lines.allSatisfy { $0.contains("build --background --resolve") }, "\(lines)")

    // MPE-14: memopier-writer rejects trailing args on --version and includes api_version on scan --json error.
    let badVersion = try Run.command(writer.path, ["--version", "extra"], environment: env)
    XCTAssertNotEqual(badVersion.status, 0)
    let badScan = try Run.command(writer.path, ["scan", "--since", "999h", "--json"], environment: env)
    XCTAssertNotEqual(badScan.status, 0)
    let scanErr = try JSONDecoder().decode(MemoryJSON.self, from: Data(badScan.output.utf8))
    XCTAssertEqual(scanErr["api_version"], .number(1))
    XCTAssertEqual(scanErr["ok"], .bool(false))
  }

  func testBackupRecoveryOfInFolderProjectIntoGitRepoAndSyncClaudeRetiredRecord() throws {
    // MP-17: Backup recovery of an already-registered in-folder project into a Git repo with stale .memopier.
    let plain = root.appendingPathComponent("plain-orig")
    try IO.mkdir(plain)
    let manager = ProjectManager(locations: locations)
    let p = try manager.setEnabled(manager.register(root: plain.path).id, enabled: true)
    let backup = root.appendingPathComponent("plain-backup.memopier")
    _ = try manager.exportMemory(p.id, to: backup.path)

    let destGit = try repository("dest-git")
    // Create a stale unrelated .memopier inside destGit; backup restore must bind .git/memopier/root, not destGit/.memopier.
    try IO.mkdir(destGit.appendingPathComponent(".memopier"))
    try IO.json(ProjectManifest(project: "project_other"), to: destGit.appendingPathComponent(".memopier/project.json"))

    let plan = try manager.previewRecovery(p.id, root: destGit.path, backup: backup.path)
    let restored = try manager.applyRecovery(plan)
    XCTAssertEqual(restored.storagePath, ProjectManager.storage(destGit.path).path)
    XCTAssertTrue(restored.initialized)

    // MP-30a: syncClaude does not report source_missing for a retired imported record.
    let enabled = try manager.setEnabled(restored.id, enabled: true)
    let folder = memory(destGit)
    try IO.mkdir(folder)
    try write(folder.appendingPathComponent("MEMORY.md"), "- [Note](note.md)\n")
    let noteFile = folder.appendingPathComponent("note.md")
    try write(noteFile, "---\nname: note\n---\nImported note body\n")
    _ = try manager.followClaude(enabled.id, folders: [folder.path])
    let firstSync = try manager.syncClaude(enabled.id)
    XCTAssertEqual(firstSync["counts"]?["new"], .number(1))
    let ref = try XCTUnwrap(firstSync["items"]?.array?.first?["ref"]?.string)
    let parsed = try AgentSurface.parse(ref)
    let conn = MemoryConnection(locations: locations, path: destGit.path, actor: "user", project: enabled.id, profile: .full)
    let retired = conn.execute(MemoryRequest(
      operation: "retire", requestID: "ret-1",
      parameters: ["id": .string(parsed.id), "expected_version": .number(Double(parsed.version)), "reason": .string("Obsolete")]))
    XCTAssertTrue(retired.ok)
    try FileManager.default.removeItem(at: noteFile)
    let secondSync = try manager.syncClaude(enabled.id)
    XCTAssertNil(secondSync["counts"]?["source_missing"])
  }
}
