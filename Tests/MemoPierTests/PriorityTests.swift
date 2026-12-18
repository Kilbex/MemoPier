import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class PayloadTests: FixtureTest {
  func testDuplicateNotesPreferReadableCopyWhenOriginalDisappears() throws {
    let repo = try repository("restored-copy")
    let original = locations.user(".claude/projects/earlier/memory/lesson.md")
    let restored = memory(repo).appendingPathComponent("restored.md")
    let note = "---\ntype: feedback\ndescription: Keep evidence\n---\nAlways keep the evidence.\n"
    let store = try Store(locations)
    let identity = try Identity(store).resolve(repo.path)
    for (index, file) in [restored, original].enumerated() {
      try write(file, note)
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: Double(index - 2) * 60)],
        ofItemAtPath: file.path)
      _ = try Importer(store).run([
        MemoryFolder(
          folder: file.deletingLastPathComponent().path, oldPath: repo.path,
          classification: "live",
          candidates: [.init(path: repo.path, score: 1000, evidence: [])], entries: 1)
      ])
    }
    try FileManager.default.removeItem(at: original)
    try Builder(store, counter: TokenCounter()).render()
    let payload = try IO.decode(
      Payload.self, locations.file("payloads/\(identity.workspace)/codex.json"))
    let records = payload.sections.filter { $0.kind == "record" }
    XCTAssertEqual(records.count, 1)
    XCTAssertEqual(records.first?.source, restored.path)
    XCTAssertEqual(records.first?.text, "- Always keep the evidence. (restored.md)")
  }

  func testFirstDiscoveryBuildImportsTheRegisteredCheckoutsEffectiveMemory() throws {
    let store = try Store(locations)
    for pinned in [false, true] {
      let repo = try repository(pinned ? "external-pin" : "default-memory")
      let folder = pinned ? root.appendingPathComponent("external-memory") : memory(repo)
      try write(
        folder.appendingPathComponent("rule.md"),
        "---\ntype: feedback\ndescription: First-build rule\n---\nAlways retain evidence.\n")
      try write(folder.appendingPathComponent("MEMORY.md"), "- [Rule](rule.md)\n")
      if pinned {
        try IO.json(
          ["autoMemoryDirectory": folder.path],
          to: repo.appendingPathComponent(".claude/settings.local.json"))
      }
      _ = try Builder(store, counter: TokenCounter()).build(resolve: repo.path)
      let identity = try Identity(store).resolve(repo.path)
      let payload = try IO.decode(
        Payload.self, locations.file("payloads/\(identity.workspace)/codex.json"))
      XCTAssertEqual(payload.sections.filter { $0.kind == "record" }.count, 1)
      let native = try IO.decode(
        Payload.self, locations.file("payloads/\(identity.workspace)/claude.json"))
      XCTAssertTrue(native.sections.allSatisfy { $0.nativeCheckouts.contains(identity.checkout) })
    }
  }

  func testShortIDsResolveAndCollisionsRequireMoreCharacters() throws {
    let store = try Store(locations)
    let repo = try repository("ids")
    let identity = try Identity(store).resolve(repo.path)
    let ids = [
      "mem_12345678aaaaaaaa", "mem_12345678bbbbbbbb", "mem_abcdef01-1234-4321-a123-123456789012",
    ]
    for id in ids {
      try store.save(
        MemoryRecord(id: id, workspace: identity.workspace, statement: "Keep evidence", detail: ""),
        expected: nil)
    }
    let short = RecordID.abbreviations(ids)
    XCTAssertEqual(short[ids[0]], "mem_12345678a")
    XCTAssertEqual(short[ids[2]], "mem_abcdef01")
    for id in ids { XCTAssertEqual(try store.record(XCTUnwrap(short[id]))?.id, id) }
    XCTAssertThrowsError(try store.record("mem_12345678"))
  }

  func testImportedShortRulesAndCapturesNameReadableSources() throws {
    let repo = try repository("payload")
    let folder = memory(repo)
    try write(
      folder.appendingPathComponent("rule.md"),
      "---\ntype: feedback\ndescription: Testing rule\n---\nAlways keep the test output.\n")
    try write(
      folder.appendingPathComponent("fact.md"),
      "---\ntype: project\ndescription: Project overview\n---\nA private body that must not be delivered.\n"
    )
    let store = try Store(locations)
    let identity = try Identity(store).resolve(repo.path)
    _ = try Importer(store).run([
      MemoryFolder(
        folder: folder.path, oldPath: repo.path, classification: "live",
        candidates: [.init(path: repo.path, score: 1000, evidence: [])], entries: 2)
    ])
    var record = MemoryRecord(
      workspace: identity.workspace, statement: "Keep the human constraint",
      detail: "Never remove evidence.")
    record.authority = "human"
    record.kind = "rule"
    try store.save(record, expected: nil)
    try Builder(store, counter: TokenCounter()).render()
    let payload = try IO.decode(
      Payload.self, locations.file("payloads/\(identity.workspace)/codex.json"))
    XCTAssertTrue(
      payload.sections.contains { $0.text == "- Always keep the test output. (rule.md)" })
    XCTAssertTrue(payload.sections.contains { $0.text == "- Project overview (fact.md)" })
    XCTAssertFalse(payload.sections.contains { $0.text.contains("private body") })
    for section in payload.sections where section.kind == "record" {
      if let source = section.sourceFolder {
        XCTAssertTrue(FileManager.default.fileExists(atPath: section.source))
        XCTAssertEqual(
          URL(fileURLWithPath: section.source).deletingLastPathComponent().path, source)
      } else {
        let expression = try NSRegularExpression(pattern: #"memopier show (mem_[a-f0-9]+)"#)
        let match = try XCTUnwrap(
          expression.firstMatch(
            in: section.text, range: NSRange(section.text.startIndex..., in: section.text)))
        let range = try XCTUnwrap(Range(match.range(at: 1), in: section.text))
        XCTAssertNotNil(try store.record(String(section.text[range])))
      }
    }
  }

  func testPinnedNativeFolderSuppressesIndirectIndexEntriesAndRestoredCopies() throws {
    let repo = try repository("native")
    let folder = memory(repo)
    let old = locations.user(".claude/projects/earlier/memory")
    let note = "---\ntype: feedback\ndescription: Keep evidence\n---\nNever remove evidence.\n"
    try write(folder.appendingPathComponent("restored.md"), note)
    try write(folder.appendingPathComponent("MEMORY.md"), "- [Restored](restored-index.md)\n")
    try write(old.appendingPathComponent("earlier.md"), note)
    _ = try Rescue(locations).apply(Rescue(locations).plan(workspace: repo.path, sources: []))
    let store = try Store(locations)
    let identity = try Identity(store).resolve(repo.path)
    for source in [folder, old] {
      _ = try Importer(store).run([
        MemoryFolder(
          folder: source.path, oldPath: repo.path, classification: "live",
          candidates: [.init(path: repo.path, score: 1000, evidence: [])], entries: 1)
      ])
    }
    try Builder(store, counter: TokenCounter()).render()
    let payload = try IO.decode(
      Payload.self, locations.file("payloads/\(identity.workspace)/claude.json"))
    XCTAssertTrue(
      payload.sections.filter { $0.kind == "record" }.allSatisfy {
        $0.nativeCheckouts.contains(identity.checkout)
      })
  }
}

final class RepeatLabelTests: FixtureTest {
  func testSharedBilingualRulesAndWordBoundaries() throws {
    for request in [
      "Please fix the failing tests", "Can you check this output?", "帮我分析日志", "继续实现功能",
      "Please check whether there are bugs", "- Please review the patch",
      "If bugs are found, fix them",
      "Do not write code for now; help me plan the change",
      "Extend the existing parser with JSON support",
    ] {
      XCTAssertEqual(try Repeats.label(request), .request)
    }
    for standing in [
      "Always preserve the source files", "You must keep the log", "请不要删除证据", "最多运行三次",
    ] {
      XCTAssertEqual(try Repeats.label(standing), .standing)
    }
    XCTAssertEqual(try Repeats.label("This manual describes the workflow"), .workflow)
  }
  func testLegacyRequestCannotBeAcceptedAsMemory() throws {
    let repo = try repository("repeat")
    let store = try Store(locations)
    let id = try Identity(store).resolve(repo.path)
    let item = ReviewItem(
      kind: "repeat", text: "Please implement the pending feature and run its tests",
      workspace: id.workspace)
    try store.queue(item)
    XCTAssertThrowsError(try ReviewQueue(store).decide(item.id, action: "accept"))
    XCTAssertTrue(try store.records().isEmpty)
  }
}

final class LedgerTests: FixtureTest {
  func testSwitchCoverageIncludesOverlappingSessionsWithoutMemoryNotes() {
    let sessions = [
      LedgerSession(
        vendor: "claude", id: "a", path: "/project", workspace: "w", start: 100, end: 180,
        client: "terminal", version: "1.0.0", expected: false),
      LedgerSession(
        vendor: "codex", id: "b", path: "/project", workspace: "w", start: 120, end: 130,
        client: "terminal", version: "2.0.0", expected: false),
    ]
    var start = HookEvent(vendor: "codex", event: "SessionStart", session: "b", cwd: "/project")
    start.timestamp = 120
    start.source = "startup"
    start.delivered = ["handoff_a"]
    let report = Ledger.measure(sessions, events: [start], since: 90, until: 200)
    XCTAssertTrue(report.sessions.isEmpty)
    XCTAssertEqual(report.switches.total, 1)
    XCTAssertEqual(report.switches.received, 1)
  }

  func testAcceptedReentryMeasureUsesCompleteWindowsDistinctSessionsAndScope() throws {
    let text = "Always preserve the original source evidence during repository maintenance"
    let accepted = AcceptedSentence(text: text, acceptedAt: 2_000_000, paths: ["/project"])
    let prompts =
      (0..<3).map {
        ReentryPrompt(session: "codex:\($0)", path: "/project", time: 1_999_999, text: text)
      }
      + [
        ReentryPrompt(session: "claude:later", path: "/project", time: 2_000_001, text: text),
        ReentryPrompt(session: "claude:later", path: "/project", time: 2_000_002, text: text),
        ReentryPrompt(session: "codex:other", path: "/other", time: 2_000_003, text: text),
        ReentryPrompt(session: "codex:probe", path: "/tmp/probe", time: 2_000_003, text: text),
      ]
    let pending = Reentries.measure([accepted], prompts: prompts, now: 2_000_004)
    XCTAssertEqual(pending.pendingSentences, 1)
    XCTAssertNil(pending.reduction)
    let measured = Reentries.measure([accepted, accepted], prompts: prompts, now: 4_000_000)
    XCTAssertEqual(measured.matureSentences, 1)
    XCTAssertEqual(measured.beforeReentries, 2)
    XCTAssertEqual(measured.afterReentries, 1)
    XCTAssertEqual(measured.reduction, 0.5)
    XCTAssertFalse(String(decoding: try Wire.encode(measured), as: UTF8.self).contains(text))
  }
  func testMissesProbesVersionsAndCompactionCycles() throws {
    let sessions = [
      LedgerSession(
        vendor: "claude", id: "a", path: "/project", workspace: "w", start: 100, end: 110,
        client: "terminal", version: "1.0.0", expected: true),
      LedgerSession(
        vendor: "codex", id: "b", path: "/project", workspace: "w", start: 120, end: 130,
        client: "terminal", version: "2.0.0", expected: true, compactions: 2),
      LedgerSession(
        vendor: "codex", id: "miss", path: "/project", workspace: "w", start: 140, end: 145,
        client: "desktop", version: "2.0.1", expected: true),
      LedgerSession(
        vendor: "codex", id: "probe", path: "/private/tmp/probe", workspace: "p", start: 150,
        end: 160, client: "terminal", version: "2.0.0", expected: true),
      LedgerSession(
        vendor: "codex", id: "child", path: "/project", workspace: "w", start: 160, end: 170,
        client: "terminal", version: "2.0.0", expected: true, subagent: true),
    ]
    var start = HookEvent(vendor: "codex", event: "SessionStart", session: "b", cwd: "/project")
    start.timestamp = 120
    start.source = "startup"
    start.delivered = ["mem_note", "handoff_a"]
    var pre = HookEvent(vendor: "codex", event: "PreCompact", session: "b", cwd: "/project")
    pre.timestamp = 125
    var post = HookEvent(vendor: "codex", event: "SessionStart", session: "b", cwd: "/project")
    post.timestamp = 126
    post.source = "compact"
    post.delivered = ["checkpoint_b"]
    var duplicate = post
    duplicate.id = UUID().uuidString
    duplicate.timestamp = 127
    let report = Ledger.measure(
      sessions, events: [start, pre, post, post, duplicate], since: 90, until: 200)
    XCTAssertEqual(report.sessions["codex/terminal/2.0.0"]?.received, 1)
    XCTAssertEqual(report.sessions["codex/desktop/2.0.1"]?.received, 0)
    XCTAssertEqual(report.sessions["codex/desktop/2.0.1"]?.total, 1)
    XCTAssertEqual(report.switches.received, 1)
    XCTAssertEqual(report.compactions.total, 2)
    XCTAssertEqual(report.compactions.received, 1)
    XCTAssertEqual(report.excludedTemporarySessions, 1)
    XCTAssertEqual(report.excludedSubagents, 1)
    let json = String(decoding: try Wire.encode(report), as: UTF8.self)
    XCTAssertFalse(json.contains("/project"))
    XCTAssertFalse(json.contains("mem_note"))
  }
}

final class VendorQualificationTests: FixtureTest {
  func testOnlyExactVersionAndHookHashQualify() throws {
    let current = VendorSnapshot(
      checkedAt: 1, versions: ["codex": "0.165.0"],
      features: ["hooks": .init(stage: "stable", enabled: true)])
    try write(
      locations.file("qualification/codex.json"),
      """
      {"vendor":"codex","version":"codex-cli 0.165.0","passed":true,"failed":[],"hook_sha256":"verified","runtime_source_hash":"\(BuildInfo.sourceHash)"}
      """)
    XCTAssertNil(
      VendorQualification.failure(
        "codex", current: current, locations: locations, hookHash: "verified"))
    XCTAssertNotNil(
      VendorQualification.failure(
        "codex", current: current, locations: locations, hookHash: "changed"))
    var updated = current
    updated.versions["codex"] = "0.166.0"
    XCTAssertNotNil(
      VendorQualification.failure(
        "codex", current: updated, locations: locations, hookHash: "verified"))
    try write(
      locations.file("qualification/codex.json"),
      """
      {"vendor":"codex","version":"codex-cli 0.165.0","passed":true,"failed":[],"hook_sha256":"verified","runtime_source_hash":"earlier-runtime"}
      """)
    XCTAssertNotNil(
      VendorQualification.failure(
        "codex", current: current, locations: locations, hookHash: "verified"))
  }
}

final class MovedDeliveryTests: FixtureTest {
  func testNewCheckoutGetsEarlierNotesByCommitWithoutWritingClaudeMemory() throws {
    let old = try repository("original")
    let folder = memory(root.appendingPathComponent("original"))
    let commit = try XCTUnwrap(Run.git(old.path, ["rev-parse", "HEAD"]))
    let note =
      "---\ntype: project\ndescription: Moved-project evidence\n---\nRecorded commit \(commit)\n"
    try write(folder.appendingPathComponent("lesson.md"), note)
    try IO.json(["projects": [old.path: [String: String]()]], to: locations.user(".claude.json"))
    let moved = root.appendingPathComponent("renamed")
    try FileManager.default.moveItem(at: old, to: moved)
    let store = try Store(locations)
    let imported = try Builder(store, counter: TokenCounter()).build(resolve: moved.path)
    XCTAssertEqual(imported.imported, 1)
    let identity = try Identity(store).resolve(moved.path)
    for vendor in ["claude", "codex"] {
      let payload = try IO.decode(
        Payload.self, locations.file("payloads/\(identity.workspace)/\(vendor).json"))
      XCTAssertTrue(
        payload.sections.contains {
          $0.text.contains("lesson.md")
        })
      XCTAssertTrue(payload.heading.contains("earlier location"))
    }
    XCTAssertEqual(try IO.text(folder.appendingPathComponent("lesson.md")), note)
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: moved.appendingPathComponent(".claude/settings.local.json").path))
    XCTAssertTrue(try store.reviewItems().contains { $0.kind == "rescue_mapping" })
  }

  func testSameNameWithDifferentRootDoesNotImportAndCachedVolumeStaysUnknown() throws {
    let old = try repository("old/project")
    let folder = memory(old)
    let commit = try XCTUnwrap(Run.git(old.path, ["rev-parse", "HEAD"]))
    try write(folder.appendingPathComponent("lesson.md"), "Recorded commit \(commit)")
    try FileManager.default.removeItem(at: old)
    let unrelated = try repository("new/project")
    let offline = "/Volumes/memopier-unmounted-fixture/project"
    try write(
      memory(URL(fileURLWithPath: offline)).appendingPathComponent("note.md"),
      "Unavailable volume evidence")
    try IO.json(
      ["projects": [old.path: [String: String](), offline: [:]]], to: locations.user(".claude.json")
    )
    try IO.json(
      DiscoveryCache(volumes: ["/Volumes/memopier-unmounted-fixture": "recorded-uuid"]),
      to: locations.file("discovery/candidates.json"))
    let store = try Store(locations)
    let result = try Builder(store, counter: TokenCounter()).build(resolve: unrelated.path)
    XCTAssertEqual(result.imported, 0)
    let found = Discovery(locations).scan(extraPaths: [unrelated.path])
    XCTAssertFalse(
      found.first { $0.folder == folder.path }!.candidates.contains { $0.score >= 100 })
    let absent = try XCTUnwrap(found.first { $0.oldPath == offline })
    XCTAssertEqual(absent.classification, "unknown")
    XCTAssertEqual(absent.volumeUUID, "recorded-uuid")
    XCTAssertFalse(
      ProjectDiscovery.sameVolume(
        offline, remembered: ["/Volumes/memopier-unmounted-fixture": "recorded-uuid"]))
  }
}
