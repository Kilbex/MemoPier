import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

class FixtureTest: XCTestCase {
  var root: URL!
  var locations: Locations!
  var fixtureDirectory: URL { FileManager.default.temporaryDirectory }
  override func setUpWithError() throws {
    root = fixtureDirectory.appendingPathComponent(
      "memopier-tests-" + UUID().uuidString
    ).resolvingSymlinksInPath()
    try IO.mkdir(root)
    root = root.resolvingSymlinksInPath()
    locations = Locations(
      home: root.appendingPathComponent("home"), data: root.appendingPathComponent("data"))
    try IO.mkdir(locations.home)
    try Command.prepare(locations)
  }
  override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
  func write(_ file: URL, _ text: String) throws { try IO.atomic(Data(text.utf8), to: file) }
  func executable(_ directory: String = "helper") throws -> String {
    let file = root.appendingPathComponent(directory).appendingPathComponent("memopier")
    if !FileManager.default.fileExists(atPath: file.path) {
      try IO.atomic(Data("#!/bin/sh\nexit 0\n".utf8), to: file, mode: 0o755)
    }
    return file.path
  }
  static let isolatedGitEnv: [String: String] = [
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_CONFIG_NOSYSTEM": "1",
  ]
  func repository(_ name: String) throws -> URL {
    let path = root.appendingPathComponent(name)
    try IO.mkdir(path)
    XCTAssertEqual(
      try Run.command("/usr/bin/git", ["init", "-q", path.path], environment: Self.isolatedGitEnv).status, 0)
    XCTAssertEqual(
      try Run.command(
        "/usr/bin/git",
        [
          "-C", path.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
          "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", "-c", "core.hooksPath=/dev/null",
          "commit", "--allow-empty", "-qm", name,
        ],
        environment: Self.isolatedGitEnv
      ).status, 0)
    return path
  }
  func memory(_ path: URL) -> URL {
    locations.user(".claude/projects/\(Discovery.encoded(path.path))/memory")
  }
}
final class JournalTests: FixtureTest {
  /// Root keys, note ids and memory ids already stored are these strings: FIPS 180-2's vectors.
  func testHashIsLowerCaseHexSHA256() {
    XCTAssertEqual(IO.hash(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    XCTAssertEqual(IO.hash("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    XCTAssertEqual(IO.hash("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
      "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    XCTAssertEqual(IO.id("abc"), "ba7816bf8f01cfea414140de")
  }
  func testLargeUpgradeJournalRoundTripAndOriginalMode() throws {
    let file = root.appendingPathComponent("binary")
    let old = Data(repeating: 97, count: 5 << 20)
    let new = Data(repeating: 98, count: 5 << 20)
    try IO.atomic(old, to: file, mode: 0o640)
    let id = try XCTUnwrap(
      Journal(locations).apply(
        [FileChange(file, after: new, mode: 0o755)],
        reason: "Install MemoPier binaries and tokenizer resources"))
    XCTAssertEqual(try Journal.load(locations.file("journal/\(id).json")).state, "applied")
    try Journal(locations).undo(id)
    XCTAssertEqual(try IO.read(file), old)
    XCTAssertEqual(
      (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?
        .intValue, 0o640)
  }
  func testRoundTripAndMissingFileRemoval() throws {
    let file = root.appendingPathComponent("existing")
    let new = root.appendingPathComponent("new")
    try write(file, "before\n")
    let changes = try [
      FileChange(file, after: Data("after\n".utf8)), FileChange(new, after: Data("new".utf8)),
    ]
    let id = try XCTUnwrap(Journal(locations).apply(changes, reason: "fixture"))
    let journal = try IO.decode(JournalEntry.self, locations.file("journal/\(id).json"))
    XCTAssertEqual(journal.state, "applied")
    XCTAssertEqual(journal.hashesBefore[0], IO.hash("before\n"))
    try Journal(locations).undo(id)
    XCTAssertEqual(try IO.text(file), "before\n")
    XCTAssertFalse(FileManager.default.fileExists(atPath: new.path))
    try Journal(locations).undo(id)
  }
  func testConcurrentWriteAndUndoRefusedWithoutPartialUndo() throws {
    let a = root.appendingPathComponent("a")
    let b = root.appendingPathComponent("b")
    try write(a, "a")
    try write(b, "b")
    let changes = try [
      FileChange(a, after: Data("newa".utf8)), FileChange(b, after: Data("newb".utf8)),
    ]
    let id = try XCTUnwrap(Journal(locations).apply(changes, reason: "fixture"))
    try write(b, "third party")
    XCTAssertThrowsError(try Journal(locations).undo(id))
    XCTAssertEqual(try IO.text(a), "newa")
    let stale = try FileChange(a, after: Data("next".utf8))
    try write(a, "concurrent")
    XCTAssertThrowsError(try Journal(locations).apply([stale], reason: "fixture"))
    XCTAssertEqual(try IO.text(a), "concurrent")
  }
  func testSymlinkPreservedAndAtomicCompare() throws {
    let target = root.appendingPathComponent("target")
    let link = root.appendingPathComponent("link")
    try write(target, "old")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    let id = try XCTUnwrap(
      Journal(locations).apply([FileChange(link, after: Data("new".utf8))], reason: "fixture"))
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
    try Journal(locations).undo(id)
    XCTAssertEqual(try IO.text(target), "old")
    XCTAssertThrowsError(try IO.atomic(Data("bad".utf8), to: target, expected: .some("wrong")))
    XCTAssertEqual(try IO.text(target), "old")
    XCTAssertFalse(IO.files(root).contains { $0.lastPathComponent.hasPrefix(".memopier-") })
  }
}
final class ConfigurationTests: FixtureTest {
  func testReinstallRestoresNewBaselineAndMacTierUninstallPreservesImport() throws {
    let installer = Installer(locations)
    let journal = Journal(locations)
    let hooks = installer.config("codex")
    try write(hooks, "{\"description\":\"old\"}\n")
    _ = try installer.install("codex")
    _ = try journal.apply(installer.uninstallPlan("codex"), reason: "Uninstall MemoPier")
    try write(hooks, "{\"description\":\"new user baseline\"}\n")
    _ = try installer.install("codex")
    _ = try journal.apply(installer.uninstallPlan("codex"), reason: "Uninstall MemoPier")
    XCTAssertEqual(try IO.text(hooks), "{\"description\":\"new user baseline\"}\n")
    let tier = MacTier(locations, counter: try TokenCounter())
    let agents = locations.user(".codex/AGENTS.md")
    let claude = locations.user(".claude/CLAUDE.md")
    try write(claude, "@~/.codex/AGENTS.md\nExisting import\n")
    _ = try journal.apply(tier.plan("Keep evidence"), reason: "Install Mac tier")
    _ = try journal.apply(tier.uninstallPlan(), reason: "Uninstall MemoPier")
    XCTAssertFalse(FileManager.default.fileExists(atPath: agents.path))
    XCTAssertEqual(try IO.text(claude), "@~/.codex/AGENTS.md\nExisting import\n")
    try write(agents, "New instructions after uninstall\n")
    _ = try journal.apply(tier.plan("Keep precision"), reason: "Install Mac tier")
    _ = try journal.apply(tier.uninstallPlan(), reason: "Uninstall MemoPier")
    XCTAssertEqual(try IO.text(agents), "New instructions after uninstall\n")
  }
  func testMacTierPreservesOutsideAndDetectsManualEdits() throws {
    let file = locations.user(".codex/AGENTS.md")
    try write(file, "Existing instructions\n")
    let tier = MacTier(locations, counter: try TokenCounter())
    let changes = try tier.plan("- Keep changes uncommitted.\n")
    let id = try XCTUnwrap(Journal(locations).apply(changes, reason: "tier"))
    XCTAssertTrue(try IO.text(file).hasPrefix("Existing instructions\n"))
    XCTAssertTrue(
      try tier.plan("- Keep changes uncommitted.\n").allSatisfy { $0.before == $0.after })
    let edited = try IO.text(file).replacingOccurrences(
      of: "Keep changes", with: "Keep all changes")
    try write(file, edited)
    XCTAssertThrowsError(try tier.plan("different"))
    XCTAssertNoThrow(try tier.plan("different", adopt: true))
    try write(file, String(decoding: changes[0].after!, as: UTF8.self))
    try Journal(locations).undo(id)
    XCTAssertEqual(try IO.text(file), "Existing instructions\n")
    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.user(".claude/CLAUDE.md").path))
    XCTAssertThrowsError(try tier.plan("password=super-secret"))
    XCTAssertThrowsError(try tier.plan("hidden\u{202e}text"))
    XCTAssertThrowsError(try tier.plan(String(repeating: "line\n", count: 41)))
  }
  func testInstallerPreservesUnrelatedBytesAndExactUninstall() throws {
    let installer = Installer(locations)
    let file = installer.config("codex")
    let original =
      "{\n    \"description\": \"keep formatting\",\n    \"hooks\": {\"PreToolUse\": [{\"hooks\": [{\"type\": \"command\", \"command\": \"apex guard\"}]}]}\n}\n"
    try write(file, original)
    _ = try installer.install("codex")
    let first = try IO.read(file)
    XCTAssertTrue(
      String(decoding: first, as: UTF8.self).contains(
        "[{\"hooks\": [{\"type\": \"command\", \"command\": \"apex guard\"}]}]"))
    _ = try installer.install("codex")
    _ = try installer.install("codex")
    XCTAssertEqual(try IO.read(file), first)
    _ = try Journal(locations).apply(installer.uninstallPlan("codex"), reason: "uninstall")
    XCTAssertEqual(try IO.text(file), original)
  }
  func testUninstallPreservesInterveningConfigurationChange() throws {
    let installer = Installer(locations)
    let file = installer.config("claude")
    try write(file, "{\"model\":\"original\"}\n")
    _ = try installer.install("claude")
    try IO.atomic(
      JSONEdit.change(IO.read(file), [.set(path: ["model"], value: "changed")]), to: file)
    _ = try Journal(locations).apply(installer.uninstallPlan("claude"), reason: "uninstall")
    let text = try IO.text(file)
    XCTAssertTrue(text.contains("changed"))
    XCTAssertFalse(text.contains("memopier-hook"))
  }
}
final class IdentityTests: FixtureTest {
  func testRenameMoveCloneWorktreeAndNested() throws {
    let store = try Store(locations)
    let resolver = Identity(store)
    let repo = try repository("repo")
    let original = try resolver.resolve(repo.path)
    let renamed = root.appendingPathComponent("different-parent/renamed")
    try IO.mkdir(renamed.deletingLastPathComponent())
    try FileManager.default.moveItem(at: repo, to: renamed)
    XCTAssertEqual(try resolver.resolve(renamed.path).workspace, original.workspace)
    let worktree = root.appendingPathComponent("worktree")
    XCTAssertNotNil(Run.git(renamed.path, ["worktree", "add", "--detach", worktree.path]))
    XCTAssertEqual(try resolver.resolve(worktree.path).workspace, original.workspace)
    let clone = root.appendingPathComponent("clone")
    XCTAssertEqual(
      try Run.command("/usr/bin/git", ["clone", "-q", renamed.path, clone.path]).status, 0)
    XCTAssertEqual(try resolver.resolve(clone.path).workspace, original.workspace)
    let nested = try repository("different-parent/renamed/nested")
    let inside = try resolver.resolve(nested.path)
    XCTAssertNotEqual(inside.workspace, original.workspace)
    XCTAssertEqual(
      try resolver.pathMap().resolve(nested.appendingPathComponent("deep/file").path)?.workspace,
      inside.workspace)
  }
  func testForkAndReusedPathNeverSilentlyAttach() throws {
    let store = try Store(locations)
    let resolver = Identity(store)
    let repo = try repository("repo")
    _ = Run.git(repo.path, ["remote", "add", "origin", "https://example.invalid/original.git"])
    _ = try resolver.resolve(repo.path)
    let fork = root.appendingPathComponent("fork")
    _ = try Run.command("/usr/bin/git", ["clone", "-q", repo.path, fork.path], environment: Self.isolatedGitEnv)
    _ = Run.git(fork.path, ["remote", "set-url", "origin", "https://example.invalid/fork.git"])
    XCTAssertThrowsError(try resolver.resolve(fork.path))
    XCTAssertEqual(try store.reviewItems().count, 1)
    try FileManager.default.removeItem(at: repo)
    _ = try repository("repo")
    // Commit name/time may coincide; force different content in the replacement.
    try write(repo.appendingPathComponent("new"), "unrelated")
    _ = Run.git(repo.path, ["add", "new"])
    _ = try Run.command(
      "/usr/bin/git",
      [
        "-C", repo.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
        "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", "-c", "core.hooksPath=/dev/null",
        "commit", "-qm", "unrelated",
      ],
      environment: Self.isolatedGitEnv)
    // A replacement rooted at the exact original empty commit is related by
    // content, so use an orphan root to exercise path reuse.
    _ = Run.git(repo.path, ["checkout", "--orphan", "unrelated-root"])
    _ = try Run.command(
      "/usr/bin/git",
      [
        "-C", repo.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
        "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", "-c", "core.hooksPath=/dev/null",
        "commit", "--allow-empty", "-qm", "different root",
      ],
      environment: Self.isolatedGitEnv)
    XCTAssertThrowsError(try resolver.resolve(repo.path))
  }
  func testFolderMoveRequiresReviewAndAbsentOriginMatches() throws {
    let store = try Store(locations)
    let resolver = Identity(store)
    let a = root.appendingPathComponent("a/folder")
    let b = root.appendingPathComponent("b/folder")
    try IO.mkdir(a)
    let first = try resolver.resolve(a.path)
    try IO.mkdir(b.deletingLastPathComponent())
    try FileManager.default.moveItem(at: a, to: b)
    XCTAssertNotEqual(try resolver.resolve(b.path).workspace, first.workspace)
    XCTAssertEqual(try store.reviewItems().count, 1)
  }
}
final class StoreTests: FixtureTest {
  func testSQLiteTextKeepsBytesOnBothSidesOfANul() throws {
    let db = try Store(locations).db
    let row = try XCTUnwrap(db.run("SELECT hex(?) AS bytes, 'a' || char(0) || 'β' AS stored", ["a\0β"]).first)
    XCTAssertEqual(row["bytes"], "6100CEB2")
    XCTAssertEqual(row["stored"], "a\0β")
  }
  func testLockVersionsTransactionAndAppendOnlyEvents() throws {
    let store = try Store(locations)
    XCTAssertThrowsError(try Store(locations))
    let id = try Identity(store).resolve(repository("workspace").path)
    var r = MemoryRecord(workspace: id.workspace, statement: "one")
    try store.save(r, expected: nil)
    XCTAssertThrowsError(try store.save(r, expected: nil))
    r.version = 2
    r.statement = "two"
    try store.save(r, expected: 1)
    XCTAssertEqual(try store.record(r.id)?.statement, "two")
    XCTAssertThrowsError(
      try store.db.transaction {
        try store.db.run("INSERT INTO hosts VALUES('test','mac','test')")
        throw MPError.invalid("crash")
      })
    XCTAssertTrue(try store.db.run("SELECT * FROM hosts").isEmpty)
    let e = HookEvent(vendor: "codex", event: "SessionStart", session: "fixture", cwd: root.path)
    try write(
      locations.file("events/2026-10-26.jsonl"),
      String(decoding: Wire.encode(e), as: UTF8.self) + "\n")
    XCTAssertEqual(try store.ingest(), 1)
    XCTAssertEqual(try store.ingest(), 0)
    XCTAssertThrowsError(try store.db.run("UPDATE events SET vendor='claude'"))
    XCTAssertThrowsError(try store.db.run("DELETE FROM events"))
  }
  func testTenThousandEvents() throws {
    let store = try Store(locations)
    var lines = Data()
    for n in 0..<10_000 {
      var event = HookEvent(vendor: "codex", event: "Stop", session: "s\(n)", cwd: root.path)
      event.id = "event-\(n)"
      lines.append(try Wire.encode(event))
      lines.append(10)
    }
    try IO.atomic(lines, to: locations.file("events/2026-10-26.jsonl"))
    let start = Date()
    XCTAssertEqual(try store.ingest(), 10_000)
    XCTAssertLessThan(Date().timeIntervalSince(start), 3.0)
  }
  func testPrivateSearchBoundaryAndSecretIndexExclusion() throws {
    let store = try Store(locations)
    let a = try Identity(store).resolve(repository("workspace").path)
    let b = try repository("second")
    let other = try Identity(store).resolve(b.path)
    var r = MemoryRecord(workspace: a.workspace, statement: "special fixture rule")
    try store.save(r, expected: nil)
    XCTAssertEqual(try store.search("fixture", workspace: a.workspace).count, 1)
    XCTAssertTrue(try store.search("fixture", workspace: other.workspace).isEmpty)
    r.version += 1
    r.status = "withheld_secret"
    try store.save(r, expected: 1)
    XCTAssertTrue(try store.search("fixture", workspace: a.workspace).isEmpty)
  }
}
