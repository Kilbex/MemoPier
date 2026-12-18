import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class NextStageReachTests: FixtureTest {
  func enable(_ path: String, manager: ProjectManager) throws -> ManagedProject {
    try manager.setEnabled(manager.register(root: path).id, enabled: true)
  }
  func connection(_ project: ManagedProject, actor: String = "codex") -> MemoryConnection {
    MemoryConnection(locations: locations, path: project.root, actor: actor, project: project.id, profile: .agent)
  }
  func save(_ project: ManagedProject, _ summary: String, actor: String = "codex") throws -> String {
    let response = connection(project, actor: actor).execute(MemoryRequest(operation: "remember", parameters: [
      "summary": .string(summary), "kind": .string("fact"), "evidence": .string("Verified fixture output")]))
    XCTAssertTrue(response.ok, "\(response)")
    return try XCTUnwrap(response.result?["text"]?.string.flatMap { AgentSurface.references(in: $0).first })
  }
  func recall(_ c: MemoryConnection, _ query: String) throws -> String {
    let response = c.execute(MemoryRequest(operation: "recall", parameters: ["query": .string(query)]))
    XCTAssertTrue(response.ok, "\(response)")
    return try XCTUnwrap(response.result?["text"]?.string)
  }
  func testUmbrellaReadsLabelsRoutesSavesAndRevokesMembers() throws {
    let umbrella = try repository("umbrella")
    let manager = ProjectManager(locations: locations)
    let a = try enable(repository("umbrella/alpha").path, manager: manager)
    let b = try enable(repository("umbrella/beta").path, manager: manager)
    let unregistered = MemoryConnection(locations: locations, path: umbrella.path, actor: "codex", project: "auto", profile: .agent)
    try unregistered.bind(); XCTAssertTrue(unregistered.unbound)
    let parent = try enable(umbrella.path, manager: manager)
    _ = try save(a, "Atlas artifact manifests")
    _ = try save(b, "Birch encrypted snapshots")
    _ = try manager.include(parent.id, member: a.id)
    _ = try manager.include(parent.id, member: b.id)
    let c = connection(parent)
    let text = try recall(c, "Atlas manifests")
    XCTAssertTrue(text.contains(" · alpha · "), text)
    XCTAssertTrue(c.includeInstructions().contains("alpha, beta"))
    let tools = c.toolDefinitions().array ?? []
    XCTAssertEqual(tools.count, 3)
    XCTAssertEqual(tools.last?["inputSchema"]?["properties"]?["project"]?["enum"]?.array?.count, 3)
    let saved = c.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("Cedar database migrations"),
      "kind": .string("procedure"), "evidence": .string("Fixture verified"), "project": .string("alpha")]))
    XCTAssertTrue(saved.ok, "\(saved)")
    let ref = try XCTUnwrap(saved.result?["text"]?.string.flatMap { AgentSurface.references(in: $0).first })
    XCTAssertTrue(try recall(connection(a), "Cedar migrations").contains(ref))
    let expanded = c.execute(MemoryRequest(operation: "expand", parameters: ["refs": .array([.string(ref)])]))
    XCTAssertTrue(expanded.result?["text"]?.string?.contains(" · alpha · ") == true)
    let conflict = c.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("Changed migrations"), "kind": .string("procedure"),
      "evidence": .string("Fixture"), "project": .string("beta"), "replaces": .string(ref)]))
    XCTAssertEqual(conflict.error?.code, "invalid_request")
    _ = try manager.setEnabled(a.id, enabled: false)
    XCTAssertFalse(try recall(c, "Atlas manifests").contains("Atlas artifact"))
    _ = try manager.setEnabled(a.id, enabled: true)
    XCTAssertTrue(try recall(c, "Atlas manifests").contains("Atlas artifact"))
    let audit = try manager.activity(parent.id)["items"]?.array ?? []
    XCTAssertTrue(audit.contains { $0["operation"] == .string("read.recall") && $0["detail"]?["stores"] == .number(3) })
    XCTAssertGreaterThan(try manager.usage(a.id)["memories"]?["returned_distinct"]?.number ?? 0, 0)
  }
  func testIncludesAreDirectAndMissingMemberDoesNotBreakOwnRecall() throws {
    let manager = ProjectManager(locations: locations)
    let a = try enable(repository("a").path, manager: manager)
    let b = try enable(repository("b").path, manager: manager)
    let c = try enable(repository("c").path, manager: manager)
    _ = try save(a, "Atlas artifact manifests")
    _ = try save(c, "Cedar database migrations")
    _ = try manager.include(a.id, member: b.id)
    _ = try manager.include(b.id, member: c.id)
    XCTAssertFalse(try recall(connection(a), "Cedar migrations").contains("Cedar database"))
    try FileManager.default.moveItem(atPath: b.root, toPath: b.root + "-moved")
    XCTAssertTrue(try recall(connection(a), "Atlas manifests").contains("Atlas artifact"))
    XCTAssertThrowsError(try manager.include(a.id, member: a.id))
    XCTAssertThrowsError(try manager.include(a.id, member: "unknown"))
  }
  func testIncludedDigestContainsOnlyOwnerApprovedHighlights() throws {
    let manager = ProjectManager(locations: locations)
    let a = try enable(repository("digest-a").path, manager: manager)
    let b = try enable(repository("digest-b").path, manager: manager)
    _ = try save(a, "Atlas artifact manifests", actor: "user")
    _ = try save(b, "Birch encrypted snapshots", actor: "user")
    _ = try save(b, "Unapproved private lesson")
    _ = try manager.include(a.id, member: b.id)
    let digest = try XCTUnwrap(connection(a).digest())
    XCTAssertTrue(digest.contains("Atlas artifact")); XCTAssertTrue(digest.contains("Birch encrypted"))
    XCTAssertTrue(digest.contains("digest-b")); XCTAssertFalse(digest.contains("Unapproved"))
  }
  func note(_ folder: URL, _ filename: String, _ summary: String, modified: Double) throws {
    let file = folder.appendingPathComponent(filename)
    try write(file, "---\ndescription: \(summary)\ntype: project\n---\nVerified note evidence")
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: file.path)
  }
  func testRecallOnlyImportFollowSyncAndIdempotence() throws {
    let manager = ProjectManager(locations: locations)
    let p = try enable(repository("following").path, manager: manager)
    let folder = memory(URL(fileURLWithPath: p.root))
    try write(folder.appendingPathComponent("MEMORY.md"), "Index")
    let now = Date().timeIntervalSince1970
    try note(folder, "a.md", "Atlas artifact manifests", modified: now)
    try note(folder, "b.md", "Birch encrypted snapshots", modified: now)
    _ = try manager.importClaudeMemory(p.id, folders: [folder.path], mode: .recallOnly)
    XCTAssertTrue(try recall(connection(p), "Atlas manifests").contains("claude-code"))
    XCTAssertNil(connection(p).digest())
    _ = try manager.followClaude(p.id, folders: [folder.path])
    try note(folder, "a.md", "Atlas revised manifests", modified: now + 2)
    try note(folder, "c.md", "Cedar database migrations", modified: now + 2)
    try FileManager.default.removeItem(at: folder.appendingPathComponent("b.md"))
    let sync = try manager.syncClaude(p.id)
    XCTAssertEqual(sync["counts"]?["new"], .number(1)); XCTAssertEqual(sync["counts"]?["revised"], .number(1))
    XCTAssertEqual(sync["counts"]?["source_missing"], .number(1))
    let before = try manager.activity(p.id, limit: 500)["items"]?.array?.count
    let db = try Database(URL(fileURLWithPath: p.store + "/memopier.sqlite"), readOnly: true, managementInspection: true)
    let records = try db.run("SELECT json FROM records ORDER BY id")
    _ = try manager.syncClaude(p.id)
    XCTAssertEqual(try manager.activity(p.id, limit: 500)["items"]?.array?.count, before)
    XCTAssertEqual(try db.run("SELECT json FROM records ORDER BY id"), records)
    XCTAssertNil(connection(p).digest())
    XCTAssertEqual(try manager.usage(p.id)["claude_notes"]?["synced_new"], .number(1))
    try note(folder, "d.md", "Delta release signatures", modified: now + 3)
    let dry = try manager.syncClaude(p.id, dryRun: true)
    XCTAssertEqual(dry["counts"]?["new"], .number(1))
    XCTAssertEqual(try db.run("SELECT json FROM records ORDER BY id"), records)
    XCTAssertEqual(try manager.activity(p.id, limit: 500)["items"]?.array?.count, before)
  }
  // Bug check 2026-12-05: the project's Claude notes were imported from its current folder and
  // two pre-move ones. Following all three, once the owner approved a note, every sync took a
  // differing older copy in another followed folder for a change to it (`kept_local`).
  func testAnOlderCopyInAnotherFollowedFolderIsNotAChangeToAnApprovedNote() throws {
    let manager = ProjectManager(locations: locations)
    let p = try enable(repository("moved-follow").path, manager: manager)
    let current = memory(URL(fileURLWithPath: p.root)), now = Date().timeIntervalSince1970
    let before = memory(root.appendingPathComponent("moved-follow-before-the-move"))
    for folder in [current, before] { try write(folder.appendingPathComponent("MEMORY.md"), "Index") }
    try note(current, "a.md", "Atlas artifact manifests are signed", modified: now)
    try note(before, "a.md", "Atlas artifact manifests", modified: now - 86_400)
    _ = try manager.importClaudeMemory(p.id, folders: [current.path, before.path], mode: .approveStartup)
    _ = try manager.followClaude(p.id, folders: [current.path, before.path])
    let sync = try manager.syncClaude(p.id)
    XCTAssertEqual(sync["counts"]?["kept_local"]?.number ?? 0, 0, "\(sync)")
    XCTAssertEqual(sync["counts"]?["skipped_older_copy"], .number(1), "\(sync)")
    // A change to the followed file itself is still kept local.
    try note(current, "a.md", "Atlas artifact manifests are signed twice", modified: now + 2)
    XCTAssertEqual(try manager.syncClaude(p.id)["counts"]?["kept_local"], .number(1))
  }
  func testFollowingKeepsOwnerEditsAndReportsRejectedAndMissingSources() throws {
    let manager = ProjectManager(locations: locations)
    let p = try enable(repository("protected-follow").path, manager: manager)
    let folder = memory(URL(fileURLWithPath: p.root)), now = Date().timeIntervalSince1970
    try write(folder.appendingPathComponent("MEMORY.md"), "Index")
    try note(folder, "a.md", "Atlas artifact manifests", modified: now)
    _ = try manager.importClaudeMemory(p.id, folders: [folder.path], mode: .approveStartup)
    _ = try manager.followClaude(p.id, folders: [folder.path])
    let before = connection(p).digest()
    try note(folder, "a.md", "Atlas changed by source", modified: now + 2)
    try write(folder.appendingPathComponent("bad.md"), "password=do-not-import-this-secret")
    let sync = try manager.syncClaude(p.id)
    XCTAssertEqual(sync["counts"]?["kept_local"], .number(1))
    XCTAssertEqual(sync["counts"]?["rejected"], .number(1))
    XCTAssertEqual(connection(p).digest(), before)
    try FileManager.default.removeItem(at: folder)
    XCTAssertEqual(try manager.syncClaude(p.id)["counts"]?["source_missing"], .number(1))
    _ = try manager.setEnabled(p.id, enabled: false)
    XCTAssertThrowsError(try manager.syncClaude(p.id))
  }
  func testBusyMemberIsSkippedWithinOneBudgetAndNamesCannotCollide() throws {
    let manager = ProjectManager(locations: locations)
    let own = try enable(repository("own/foo").path, manager: manager)
    let first = try enable(repository("first/foo").path, manager: manager)
    let literal = try enable(repository("second/foo (2)").path, manager: manager)
    _ = try save(own, "Atlas artifact manifests")
    _ = try manager.include(own.id, member: first.id)
    _ = try manager.include(own.id, member: literal.id)
    let c = connection(own)
    let names = c.toolDefinitions().array?.last?["inputSchema"]?["properties"]?["project"]?["enum"]?.array?.compactMap(\.string) ?? []
    XCTAssertEqual(names.count, Set(names).count)
    // Stage three's allowed alphabet and numeric suffix replace parenthesized labels.
    XCTAssertEqual(names, ["foo", "foo-2", "foo2"])
    let saved = c.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("Literal suffix target"), "kind": .string("fact"),
      "evidence": .string("Fixture"), "project": .string("foo2")]))
    XCTAssertTrue(saved.ok)
    XCTAssertTrue(try recall(connection(literal), "Literal suffix").contains("Literal suffix target"))
    let lock = try FileLock(URL(fileURLWithPath: first.store + "/store.lock"))
    c.manager.lockWait = 0.12
    let text = try recall(c, "Atlas manifests")
    XCTAssertTrue(text.contains("Atlas artifact")); XCTAssertTrue(text.contains("foo-2 was busy and is not included"), text)
    let empty = try recall(c, "unheardword")
    let parsed = AgentSurface.parseRecallText(empty)
    XCTAssertEqual(parsed.strong, 0, empty)
    XCTAssertEqual(parsed.weak, 0, empty)
    XCTAssertTrue(parsed.refs.isEmpty)
    withExtendedLifetime(lock) {}
  }
  func testSameSourceHashChangeDoesNotRequireANewerMtimeAndScopesAreReadOnly() throws {
    let manager = ProjectManager(locations: locations)
    let p = try enable(repository("same-time").path, manager: manager)
    let folder = memory(URL(fileURLWithPath: p.root)), modified = Date().timeIntervalSince1970
    try write(folder.appendingPathComponent("MEMORY.md"), "Index")
    try note(folder, "a.md", "Atlas artifact manifests", modified: modified)
    _ = try manager.followClaude(p.id, folders: [folder.path])
    _ = try manager.syncClaude(p.id)
    try note(folder, "a.md", "Atlas new manifests", modified: modified)
    XCTAssertEqual(try manager.syncClaude(p.id)["counts"]?["revised"], .number(1))
    XCTAssertTrue(try recall(connection(p), "Atlas new").contains("Atlas new manifests"))
    let sub = p.root + "/Sources"; try IO.mkdir(URL(fileURLWithPath: sub))
    let scopes = try manager.sessionScopes(paths: [p.root, sub, root.path])
    XCTAssertEqual(scopes[sub]?.projectID, p.id); XCTAssertEqual(scopes[sub]?.readable, true)
    XCTAssertNil(scopes[root.path]?.projectID)
  }

  func testSyncStartWatermarkRetainsAChangeMadeAfterEnumeration() throws {
    #if DEBUG
    let manager = ProjectManager(locations: locations)
    let p = try enable(repository("sync-watermark").path, manager: manager)
    let folder = memory(URL(fileURLWithPath: p.root))
    try write(folder.appendingPathComponent("MEMORY.md"), "Index")
    try note(folder, "a.md", "Atlas artifact manifests", modified: Date().timeIntervalSince1970)
    _ = try manager.followClaude(p.id, folders: [folder.path])
    let sync = MemoryConnection(locations: locations, path: p.root, actor: "user", project: p.id)
    var writtenAt = 0.0
    sync.claudeFilesEnumerated = {
      try self.note(folder, "late.md", "Late arriving knowledge", modified: Date().timeIntervalSince1970 + 2)
      writtenAt = try folder.appendingPathComponent("late.md").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!.timeIntervalSince1970
    }
    let first = try sync.syncClaude(dryRun: false)
    XCTAssertEqual(first["counts"]?["new"], .number(1))
    let watermark = try XCTUnwrap(manager.project(at: p.root)?.claudeFollow?.lastSync)
    XCTAssertGreaterThan(writtenAt, watermark)
    let next = try manager.syncClaude(p.id)
    XCTAssertEqual(next["counts"]?["new"], .number(1))
    XCTAssertTrue(try recall(connection(p), "Late arriving").contains("Late arriving knowledge"))
    #else
    throw XCTSkip("Requires DEBUG claudeFilesEnumerated instrumentation hook")
    #endif
  }

}
