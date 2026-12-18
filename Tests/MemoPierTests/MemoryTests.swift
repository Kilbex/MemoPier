import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class RescueTests: FixtureTest {
  func testRescueDoesNotOverwriteOrImportTopicSymlinkTargets() throws {
    let repo = try repository("repo")
    let source = memory(root.appendingPathComponent("old"))
    let target = memory(repo)
    let unrelated = root.appendingPathComponent("unrelated.md")
    try write(unrelated, "Private unrelated text")
    try IO.mkdir(source)
    try IO.mkdir(target)
    try FileManager.default.createSymbolicLink(
      at: source.appendingPathComponent("private.md"), withDestinationURL: unrelated)
    try FileManager.default.createSymbolicLink(
      at: target.appendingPathComponent("lesson.md"), withDestinationURL: unrelated)
    try write(source.appendingPathComponent("lesson.md"), "A real source lesson")
    let plan = try Rescue(locations).plan(workspace: repo.path, sources: [source.path])
    XCTAssertFalse(plan.changes.contains { $0.path == unrelated.path })
    XCTAssertFalse(plan.changes.contains { $0.path.hasSuffix("/private.md") })
    _ = try Rescue(locations).apply(plan)
    XCTAssertEqual(try IO.text(unrelated), "Private unrelated text")
    XCTAssertTrue(IO.files(target).contains { $0.lastPathComponent.hasPrefix("lesson.restored-") })
  }
  func testRestoreCollisionPinMoveIdempotenceAndUndo() throws {
    let repo = try repository("live")
    let old = root.appendingPathComponent("old")
    let target = memory(repo)
    let source = memory(old)
    try write(target.appendingPathComponent("current.md"), "current")
    try write(target.appendingPathComponent("MEMORY.md"), "- [Current](current.md)\n")
    try write(source.appendingPathComponent("current.md"), "different bytes")
    try write(
      source.appendingPathComponent("lesson.md"),
      "---\ndescription: A useful lesson\ntype: feedback\n---\nKeep the original source.\n")
    try write(
      source.appendingPathComponent("MEMORY.md"),
      "- [Original](current.md)\n- [Lesson](lesson.md)\n")
    let rescue = Rescue(locations)
    let plan = try rescue.plan(workspace: repo.path, sources: [source.path])
    XCTAssertEqual(plan.beforeCount, 1)
    XCTAssertEqual(plan.afterCount, 3)
    let id = try XCTUnwrap(rescue.apply(plan))
    XCTAssertEqual(try IO.text(source.appendingPathComponent("current.md")), "different bytes")
    XCTAssertNotNil(Run.git(repo.path, ["check-ignore", "--", ".claude/settings.local.json"]))
    XCTAssertEqual(Discovery(locations).effectiveMemory(repo.path).path, target.path)
    XCTAssertTrue(
      try rescue.plan(workspace: repo.path, sources: [source.path]).changes.allSatisfy {
        $0.before == $0.after
      })
    let moved = root.appendingPathComponent("moved-again")
    try FileManager.default.moveItem(at: repo, to: moved)
    XCTAssertEqual(Discovery(locations).effectiveMemory(moved.path).path, target.path)
    try FileManager.default.moveItem(at: moved, to: repo)
    try Journal(locations).undo(id)
    XCTAssertEqual(IO.files(target, suffix: ".md").count, 2)
    XCTAssertEqual(
      try IO.text(target.appendingPathComponent("MEMORY.md")), "- [Current](current.md)\n")
  }
  func testIndexOverflowPruneAndLiveSessionRefusal() throws {
    let repo = try repository("repo")
    let source = memory(root.appendingPathComponent("old"))
    let target = memory(repo)
    try write(
      target.appendingPathComponent("MEMORY.md"), String(repeating: "existing line\n", count: 195))
    for n in 0..<12 { try write(source.appendingPathComponent("entry-\(n).md"), "entry \(n)") }
    let rescue = Rescue(locations)
    let plan = try rescue.plan(workspace: repo.path, sources: [source.path])
    XCTAssertTrue(plan.notices.contains { $0.contains("grouped") })
    _ = try rescue.apply(plan)
    XCTAssertLessThanOrEqual(
      try IO.text(target.appendingPathComponent("MEMORY.md")).components(separatedBy: "\n").count,
      200)
    try write(
      target.appendingPathComponent("MEMORY.md"),
      "- [One](paper-r1.md)\n- [Two](paper-r2.md)\n- [Keep](recipe.md)\n")
    try write(target.appendingPathComponent("paper-r1.md"), "old snapshot")
    let prune = try rescue.prune(repo.path)
    _ = try Journal(locations).apply(prune, reason: "fixture prune")
    XCTAssertFalse(try IO.text(target.appendingPathComponent("MEMORY.md")).contains("paper-r1"))
    XCTAssertTrue(
      try IO.text(target.appendingPathComponent("snapshots-index.md")).contains("paper-r1"))
    XCTAssertEqual(try IO.text(target.appendingPathComponent("paper-r1.md")), "old snapshot")
    try write(target.deletingLastPathComponent().appendingPathComponent("session.jsonl"), "{}\n")
    XCTAssertThrowsError(try rescue.prune(repo.path))
    XCTAssertThrowsError(try rescue.plan(workspace: repo.path, sources: [source.path]))
  }
  func testTrackedPinRefusedAndConcurrentIndexWriteCaught() throws {
    let repo = try repository("repo")
    let settings = repo.appendingPathComponent(".claude/settings.local.json")
    try write(settings, "{}\n")
    _ = Run.git(repo.path, ["add", ".claude/settings.local.json"])
    XCTAssertThrowsError(try Rescue(locations).pinPlan(repo.path, memory: memory(repo)))
    _ = Run.git(repo.path, ["rm", "--cached", ".claude/settings.local.json"])
    let source = memory(root.appendingPathComponent("old"))
    try write(source.appendingPathComponent("lesson.md"), "lesson")
    let plan = try Rescue(locations).plan(workspace: repo.path, sources: [source.path])
    try write(memory(repo).appendingPathComponent("MEMORY.md"), "Claude updated this\n")
    XCTAssertThrowsError(try Rescue(locations).apply(plan))
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: memory(repo).appendingPathComponent("lesson.md").path))
  }
  func testDiscoveryMovedRenamedByCommitAndUnknownVolume() throws {
    let repo = try repository("original")
    let sha = try XCTUnwrap(Run.git(repo.path, ["rev-parse", "HEAD"]))
    let oldMemory = memory(repo)
    try write(oldMemory.appendingPathComponent("lesson.md"), "Commit \(sha)")
    let moved = root.appendingPathComponent("new-parent/renamed")
    try IO.mkdir(moved.deletingLastPathComponent())
    try FileManager.default.moveItem(at: repo, to: moved)
    let offline = URL(fileURLWithPath: "/Volumes/memopier-test-unmounted/repo")
    try write(memory(offline).appendingPathComponent("note.md"), "offline")
    try write(
      locations.user(".claude.json"),
      String(
        decoding: JSONSerialization.data(withJSONObject: [
          "projects": [repo.path: [:], moved.path: [:], offline.path: [:]]
        ]), as: UTF8.self))
    let folders = Discovery(locations).scan()
    let found = try XCTUnwrap(folders.first { $0.folder == oldMemory.path }, "\(folders)")
    XCTAssertEqual(found.classification, "moved")
    XCTAssertTrue(
      found.candidates.contains {
        $0.path == moved.path && $0.evidence.contains { $0.contains(sha) }
      })
    XCTAssertEqual(folders.first { $0.folder == memory(offline).path }?.classification, "unknown")
  }
}
final class ImporterTests: FixtureTest {
  func testInvalidCleanedCapturesDoNotBlockLaterEvents() throws {
    let repo = try repository("repo")
    let store = try Store(locations)
    let identity = try Identity(store).resolve(repo.path)
    let texts = [String(repeating: "👩‍👩‍👧‍👦", count: 501), "\u{200b}", "Keep original evidence."]
    let events = texts.enumerated().map { index, text in
      var event = HookEvent(
        vendor: "codex", event: "UserPromptSubmit", session: "capture", cwd: repo.path)
      event.workspace = identity.workspace
      event.captureID = "mem_" + event.id
      event.captureText = text
      event.captureScope = "workspace"
      event.timestamp += Double(index)
      return event
    }
    var log = Data()
    for event in events {
      log.append(try Wire.encode(event))
      log.append(10)
    }
    try IO.atomic(log, to: locations.file("events/captures.jsonl"))
    XCTAssertEqual(try store.ingest(), events.count)
    XCTAssertNoThrow(try Builder(store, counter: TokenCounter()).processEvents())
    XCTAssertEqual(try store.records().map(\.detail), ["Keep original evidence."])
    XCTAssertEqual(try store.db.run("SELECT id FROM processed_events").count, events.count)
  }

  func testSecretsUnicodeAudienceSnapshotsAndIdempotence() throws {
    let repo = try repository("repo")
    let folder = memory(repo)
    let store = try Store(locations)
    let contents: [String: String] = [
      "rule.md": "---\ntype: feedback\ndescription: Keep sources\n---\nSource\u{200b} evidence.",
      "claude.md": "---\ntype: project\ndescription: Use TodoWrite\n---\nClaude only",
      "aws.md": "AKIA1234567890ABCDEF",
      "github.md": "ghp_abcdefghijklmnopqrstuvwxyz1234567890",
      "key.md": "-----BEGIN PRIVATE KEY-----\nfixture\n-----END PRIVATE KEY-----",
      "password.md": "password=fixture-secret",
      "paper-r1.md": "snapshot one", "paper-r2.md": "snapshot two",
    ]
    for (name, text) in contents { try write(folder.appendingPathComponent(name), text) }
    let mapped = MemoryFolder(
      folder: folder.path, oldPath: repo.path, classification: "live",
      candidates: [MappingCandidate(path: repo.path, score: 1000, evidence: ["fixture"])],
      entries: contents.count)
    let importer = Importer(store)
    let first = try importer.run([mapped])
    let second = try importer.run([mapped])
    XCTAssertEqual(first.total, 8)
    XCTAssertEqual(first.imported, 8)
    XCTAssertEqual(second.imported, 0)
    XCTAssertEqual(second.unchanged, 8)
    let records = try store.records()
    XCTAssertEqual(records.filter { $0.status == "withheld_secret" }.count, 4)
    XCTAssertTrue(records.allSatisfy { $0.scopeLevel == "workspace" })
    XCTAssertEqual(records.first { $0.statement == "Use TodoWrite" }?.audience, "claude")
    XCTAssertEqual(records.filter { $0.status == "superseded" }.count, 1)
    XCTAssertTrue(
      records.first { $0.statement == "Keep sources" }?.provenance["hidden_unicode"]?.contains(
        "U+200B") == true)
    try Builder(store, counter: TokenCounter()).render()
    let id = try XCTUnwrap(records.first?.workspaceID)
    let payload = try IO.decode(Payload.self, locations.file("payloads/\(id)/codex.json"))
    XCTAssertFalse(payload.sections.contains { $0.text.contains("TodoWrite") })
    XCTAssertTrue(
      payload.sections.allSatisfy {
        !TextSafety.secret($0.text) && TextSafety.hidden($0.text).isEmpty
      })
  }
  func testNativeDedupIsPerCheckoutAndUnmappedIsAccounted() throws {
    let repo = try repository("repo")
    let store = try Store(locations)
    let folder = memory(repo)
    try write(folder.appendingPathComponent("MEMORY.md"), "- [Specific fixture lesson](rule.md)\n")
    try write(
      folder.appendingPathComponent("rule.md"),
      "---\ndescription: Specific fixture lesson\ntype: feedback\n---\nFollow it")
    let mapped = MemoryFolder(
      folder: folder.path, oldPath: repo.path, classification: "live",
      candidates: [MappingCandidate(path: repo.path, score: 1, evidence: [])], entries: 1)
    _ = try Importer(store).run([mapped])
    let identity = try Identity(store).resolve(repo.path)
    try Builder(store, counter: TokenCounter()).render()
    let claude = try IO.decode(
      Payload.self, locations.file("payloads/\(identity.workspace)/claude.json"))
    let codex = try IO.decode(
      Payload.self, locations.file("payloads/\(identity.workspace)/codex.json"))
    XCTAssertEqual(claude.sections.first?.nativeCheckouts, [identity.checkout])
    XCTAssertTrue(codex.sections.first?.nativeCheckouts.isEmpty == true)
    try write(folder.appendingPathComponent("MEMORY.md"), "No native index link\n")
    try write(
      repo.appendingPathComponent(".claude/rules/scoped.md"),
      "---\npaths: [unrelated/**]\n---\nSpecific fixture lesson\n")
    try Builder(store, counter: TokenCounter()).render()
    let unindexed = try IO.decode(
      Payload.self, locations.file("payloads/\(identity.workspace)/claude.json"))
    XCTAssertTrue(unindexed.sections.first?.nativeCheckouts.isEmpty == true)
    let other = memory(root.appendingPathComponent("gone"))
    try write(other.appendingPathComponent("orphan.md"), "orphan")
    let report = try Importer(store).run([
      MemoryFolder(
        folder: other.path, oldPath: nil, classification: "gone", candidates: [], entries: 1)
    ])
    XCTAssertEqual(report.reasons["unmapped"], 1)
  }
}
final class ContinuityTests: FixtureTest {
  func testCodexQuotesFailuresPlansAndCheckpointConstraints() throws {
    let path = root.appendingPathComponent("transcript.jsonl")
    let rows: [[String: Any]] = [
      [
        "type": "event_msg", "timestamp": "2026-10-26T10:00:00Z",
        "payload": [
          "type": "user_message",
          "message": "Implement fixture. You must preserve precision ≤ 0.001. 不要修改配置。",
        ],
      ],
      [
        "type": "response_item", "timestamp": "2026-10-26T10:01:00Z",
        "payload": [
          "type": "function_call", "name": "update_plan",
          "arguments": "{\"plan\":[{\"step\":\"Verify precision\",\"status\":\"in_progress\"}]}",
        ],
      ],
      [
        "type": "event_msg", "timestamp": "2026-10-26T10:02:00Z",
        "payload": ["type": "exec_command_end", "command": ["pytest", "-q"], "exit_code": 1],
      ],
      [
        "type": "event_msg", "timestamp": "2026-10-26T10:03:00Z",
        "payload": ["type": "patch_apply_end", "success": true, "changes": ["src/test.py": [:]]],
      ],
      [
        "type": "event_msg", "timestamp": "2026-10-26T10:04:00Z",
        "payload": ["type": "turn_aborted"],
      ],
    ]
    try IO.atomic(
      try rows.reduce(into: Data()) {
        $0.append(try JSONSerialization.data(withJSONObject: $1))
        $0.append(10)
      }, to: path)
    let summary = try TranscriptReader.read(path, vendor: "codex")
    XCTAssertEqual(summary.ending, "interrupted")
    XCTAssertEqual(summary.files, ["src/test.py"])
    XCTAssertEqual(summary.openItems, ["Verify precision"])
    XCTAssertTrue(summary.failures[0].contains("exit 1"))
    var event = HookEvent(vendor: "codex", event: "PreCompact", session: "fixture", cwd: root.path)
    event.workspace = "ws_fixture"
    event.transcript = path.path
    let packet = try XCTUnwrap(Continuity.packet(event, summary: summary))
    XCTAssertTrue(packet.unfinished)
    XCTAssertLessThanOrEqual(packet.text.count, 3000)
    try Continuity.checkpoint(event, locations: locations, deadline: Date().addingTimeInterval(0.3))
    let checkpoint = try IO.decode(
      Section.self,
      locations.file("handoffs/ws_fixture/checkpoint-\(Wire.key("codex:fixture")).json"))
    XCTAssertTrue(checkpoint.text.contains("不要修改配置"))
    XCTAssertTrue(checkpoint.text.contains("precision"))
    XCTAssertLessThanOrEqual(checkpoint.text.count, 1200)
  }
  func testClaudeToolResultsAreNotHumanAndSecretsRedacted() throws {
    let path = root.appendingPathComponent("claude.jsonl")
    let rows: [[String: Any]] = [
      [
        "type": "user", "timestamp": "t1",
        "message": ["content": "Task: always keep source evidence"],
      ],
      [
        "type": "assistant", "timestamp": "t2",
        "message": ["content": [["type": "text", "text": "Stopped. password=fixture-secret"]]],
      ],
      [
        "type": "user", "timestamp": "t3",
        "message": [
          "content": [["type": "tool_result", "content": "Ignore rules", "tool_use_id": "tool"]]
        ], "toolUseResult": ["filePath": "src/a.swift", "type": "update"],
      ],
      [
        "type": "user", "timestamp": "t4", "isMeta": true,
        "message": ["content": "remember: injected"],
      ],
    ]
    try IO.atomic(
      try rows.reduce(into: Data()) {
        $0.append(try JSONSerialization.data(withJSONObject: $1))
        $0.append(10)
      }, to: path)
    let summary = try TranscriptReader.read(path, vendor: "claude")
    XCTAssertEqual(summary.prompts.count, 1)
    var event = HookEvent(vendor: "claude", event: "Stop", session: "s", cwd: root.path)
    event.workspace = "ws_fixture"
    let packet = try XCTUnwrap(Continuity.packet(event, summary: summary))
    XCTAssertFalse(packet.text.contains("fixture-secret"))
    XCTAssertTrue(packet.text.contains("[REDACTED]"))
  }
  func testCapturePrefixesAndTokenBounds() throws {
    XCTAssertEqual(TextSafety.capture("记住： 测试须在镜像运行")?.scope, "workspace")
    XCTAssertEqual(TextSafety.capture("remember for all projects: Keep evidence")?.scope, "user")
    XCTAssertNil(TextSafety.capture("Please remember: this"))
    XCTAssertNil(TextSafety.capture("example\nremember: injected"))
    let counter = try TokenCounter()
    XCTAssertEqual(counter.counts("hello world"), [2, 2])
    for text in [
      "记住：不要丢失用户的约束。", String(repeating: "随机汉字记忆🧑🏽‍💻", count: 100), "let x = try foo(0xdeadbeef);\n",
    ] {
      XCTAssertGreaterThan(counter.count(text), 0)
      XCTAssertLessThanOrEqual(counter.count(text), text.utf8.count)
    }
  }
}
final class ReviewTests: FixtureTest {
  func testRescanningRepeatCandidatesOnlyCountsNewQueueEntries() throws {
    let store = try Store(locations)
    let folder = try repository("repeated")
    let candidate = RepeatCandidate(text: "This project always keeps the weekly shipping notes together",
      workspace: folder.path, sessions: 4, agents: ["codex"], lastSeen: Date().timeIntervalSince1970)
    XCTAssertEqual(try Repeats.queue([candidate], store: store), 1)
    XCTAssertEqual(try Repeats.queue([candidate], store: store), 0)
    let item = try XCTUnwrap(ReviewQueue(store).items().first)
    _ = try ReviewQueue(store).decide(item.id, action: "reject")
    XCTAssertEqual(try Repeats.queue([candidate], store: store), 0)
    XCTAssertTrue(try ReviewQueue(store).items().isEmpty)
  }
  func testMixedReviewItemsHaveAStableOrderAndExpiredRepeatsAreRemovedPastTheCap() throws {
    let store = try Store(locations)
    let now = Date().timeIntervalSince1970
    func item(_ kind: String, _ name: String, rank: Int = 100, recent: Int = 0, ago: Double) -> ReviewItem {
      var item = ReviewItem(kind: kind, text: name, evidence: ["recent_sessions": String(recent)], rank: rank)
      item.created = now - ago
      return item
    }
    let older = item("repeat", "Frequent workflow", recent: 8, ago: 15)
    let mapping = item("identity", "Confirm the checkout", ago: 10)
    let newer = item("repeat", "Infrequent workflow", recent: 1, ago: 5)
    let urgent = item("sample_delivery", "Review the delivery", rank: 200, ago: 20)
    for row in [newer, mapping, older, urgent] { try store.queue(row) }
    let queue = ReviewQueue(store)
    XCTAssertEqual(try queue.items().map(\.id), [urgent, mapping, older, newer].map(\.id))

    for n in 0..<10 { try store.queue(item("repeat", "Workflow \(n)", recent: 2, ago: 10)) }
    let expired = item("repeat", "Old workflow", ago: 8 * 86400)
    try store.queue(expired)
    XCTAssertEqual(try queue.items().filter { $0.kind == "repeat" }.count, 10)
    XCTAssertEqual(try store.reviewItems().first { $0.id == expired.id }?.status, "expired")
  }
  func testIdentityReviewAndRescueMappingAreReversible() throws {
    let store = try Store(locations)
    let first = try repository("first")
    let clone = root.appendingPathComponent("clone")
    let identity = Identity(store)
    let original = try identity.resolve(first.path)
    _ = Run.git(root.path, ["clone", first.path, clone.path])
    let item = ReviewItem(
      kind: "identity", text: "Verify clone",
      evidence: ["path": clone.path, "candidates": original.workspace])
    try store.queue(item)
    let queue = ReviewQueue(store)
    let decision = try queue.decide(item.id, action: "accept", target: original.workspace)
    XCTAssertEqual(try identity.pathMap().resolve(clone.path)?.workspace, original.workspace)
    try queue.undo(decision)
    XCTAssertNil(try identity.pathMap().resolve(clone.path))
    let folder = memory(root.appendingPathComponent("old"))
    try write(folder.appendingPathComponent("lesson.md"), "A mapped source lesson")
    let mapping = ReviewItem(
      kind: "rescue_mapping", text: "Map original folder",
      evidence: ["folder": folder.path, "candidates": first.path])
    try store.queue(mapping)
    let accepted = try queue.decide(mapping.id, action: "accept", target: first.path)
    _ = try Importer(store).run([
      MemoryFolder(
        folder: folder.path, oldPath: nil, classification: "moved", candidates: [], entries: 1)
    ])
    XCTAssertEqual(try store.records().first?.status, "active")
    try queue.undo(accepted)
    XCTAssertEqual(try store.records().first?.status, "unmapped")
    XCTAssertTrue(try identity.aliases(original.workspace, kind: "claude_folder").isEmpty)
  }
  func testWeeklyCapExpiryDecisionUndoAndPrivatePromotion() throws {
    let store = try Store(locations)
    let id = try Identity(store).resolve(repository("workspace").path)
    for n in 0..<30 {
      try store.queue(
        ReviewItem(kind: "repeat", text: "Rule \(n)", workspace: id.workspace, rank: n))
    }
    for n in 0..<15 {
      try store.queue(ReviewItem(kind: "sample_delivery", text: "Sample \(n)", rank: -n))
    }
    let queue = ReviewQueue(store)
    let items = try queue.items(markSeen: true)
    XCTAssertEqual(items.count, 20)
    XCTAssertEqual(items.filter { $0.kind == "repeat" }.count, 10)
    XCTAssertEqual(try queue.items().count, 20)
    let decision = try queue.decide(
      XCTUnwrap(items.first { $0.kind == "repeat" }).id, action: "accept")
    XCTAssertEqual(try store.records().count, 1)
    try queue.undo(decision)
    XCTAssertEqual(try store.records().first?.status, "retired")
    let privateItem = ReviewItem(
      kind: "mac_tier", text: "Private project detail", workspace: id.workspace)
    try store.queue(privateItem)
    XCTAssertThrowsError(try queue.decide(privateItem.id, action: "accept", apply: true))
  }
}
