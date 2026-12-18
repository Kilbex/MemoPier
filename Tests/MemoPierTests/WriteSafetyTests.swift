import Darwin
import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class WriteSafetyTests: FixtureTest {
  func testDataPathIdentityIsStableAcrossCreation() throws {
    let temporary = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(
      "memopier-new-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let fresh = Locations(
      home: temporary.appendingPathComponent("home"), data: temporary.appendingPathComponent("data")
    )
    let before = fresh.data.path
    try IO.mkdir(fresh.home)
    try Command.prepare(fresh)
    XCTAssertEqual(Wire.canonical(before), before)
    XCTAssertNoThrow(try DataDirectory.prepare(fresh))
  }

  func testReplacementEmptyRepositoryRevokesPublishedIdentity() throws {
    let repo = try repository("repo")
    let store = try Store(locations)
    let identity = Identity(store)
    let original = try identity.resolve(repo.path)
    try IO.json(identity.pathMap(), to: locations.file("payloads/paths.json"))
    try FileManager.default.removeItem(at: repo.appendingPathComponent(".git"))
    XCTAssertEqual(try Run.command("/usr/bin/git", ["init", "-q", repo.path]).status, 0)
    XCTAssertThrowsError(try identity.resolve(repo.path))
    XCTAssertNil(try identity.pathMap().resolve(repo.path))
    XCTAssertNil(
      try IO.decode(PathMap.self, locations.file("payloads/paths.json")).resolve(repo.path))
    XCTAssertThrowsError(try identity.resolve(repo.path))
    XCTAssertTrue(
      try store.db.run("SELECT id FROM workspaces WHERE id=?", [original.workspace]).count == 1)
  }
  func testReplacingAnUnbornRepositoryDoesNotReuseItsWorkspace() throws {
    let repo = root.appendingPathComponent("empty-repo")
    XCTAssertEqual(try Run.command("/usr/bin/git", ["init", "-q", repo.path]).status, 0)
    let store = try Store(locations)
    let identity = Identity(store)
    let initial = try identity.resolve(repo.path)
    XCTAssertEqual(try identity.resolve(repo.path).workspace, initial.workspace)
    try FileManager.default.removeItem(at: repo.appendingPathComponent(".git"))
    XCTAssertEqual(try Run.command("/usr/bin/git", ["init", "-q", repo.path]).status, 0)
    XCTAssertThrowsError(try identity.resolve(repo.path))
  }

  func testLegacyEmptyDirectoryRegistrationMigratesWithoutTrustingGitfiles() throws {
    let store = try Store(locations)
    let identity = Identity(store)
    for separate in [false, true] {
      let repo = root.appendingPathComponent("legacy-\(separate)")
      var args = ["init", "-q"]
      if separate { args += ["--separate-git-dir", root.appendingPathComponent("metadata").path] }
      XCTAssertEqual(try Run.command("/usr/bin/git", args + [repo.path]).status, 0)
      let first = try identity.resolve(repo.path)
      let row = try XCTUnwrap(
        store.db.run(
          "SELECT value FROM aliases WHERE workspace_id=? AND kind='git_directories'",
          [first.workspace]
        ).first)
      var legacy = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(row["value"]!.utf8)) as? [String: Any])
      legacy.removeValue(forKey: "objectsIdentity")
      try store.db.run(
        "UPDATE aliases SET value=? WHERE workspace_id=? AND kind='git_directories'",
        [
          String(decoding: JSONSerialization.data(withJSONObject: legacy), as: UTF8.self),
          first.workspace,
        ])
      XCTAssertEqual(try identity.resolve(repo.path).workspace, first.workspace)
      try store.db.run(
        "DELETE FROM aliases WHERE workspace_id=? AND kind='git_directories'", [first.workspace])
      if separate {
        XCTAssertThrowsError(try identity.resolve(repo.path))
      } else {
        XCTAssertEqual(try identity.resolve(repo.path).workspace, first.workspace)
      }
    }
  }

  func testReplacementBehindGitfileRevokesWorkspaceIdentity() throws {
    let repo = try repository("repo")
    let metadata = root.appendingPathComponent("separate-git")
    XCTAssertNotNil(Run.git(repo.path, ["init", "--separate-git-dir", metadata.path]))
    let pointer = try IO.read(repo.appendingPathComponent(".git"))
    let identity = Identity(try Store(locations))
    _ = try identity.resolve(repo.path)
    try FileManager.default.moveItem(at: metadata, to: root.appendingPathComponent("old-git"))
    let replacement = root.appendingPathComponent("replacement")
    XCTAssertEqual(try Run.command("/usr/bin/git", ["init", "-q", replacement.path]).status, 0)
    try FileManager.default.moveItem(at: replacement.appendingPathComponent(".git"), to: metadata)
    XCTAssertEqual(try IO.read(repo.appendingPathComponent(".git")), pointer)
    XCTAssertThrowsError(try identity.resolve(repo.path))
    XCTAssertNil(try identity.pathMap().resolve(repo.path))
  }

  func testOrphanBranchAndOrphanWorktreeKeepRepositoryIdentity() throws {
    let repo = try repository("repo")
    let worktree = root.appendingPathComponent("worktree")
    let identity = Identity(try Store(locations))
    let initial = try identity.resolve(repo.path)
    XCTAssertNotNil(Run.git(repo.path, ["worktree", "add", "--detach", worktree.path]))
    XCTAssertNotNil(Run.git(repo.path, ["checkout", "--orphan", "scratch"]))
    XCTAssertEqual(try identity.resolve(repo.path).workspace, initial.workspace)
    XCTAssertNotNil(
      Run.git(
        repo.path,
        [
          "-c", "user.name=Fixture", "-c",
          "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "-c",
          "tag.gpgsign=false", "-c", "core.hooksPath=/dev/null",
          "commit", "--allow-empty", "-qm", "new orphan root",
        ]))
    XCTAssertEqual(try identity.resolve(repo.path).workspace, initial.workspace)
    XCTAssertNotNil(Run.git(worktree.path, ["checkout", "--orphan", "worktree-scratch"]))
    XCTAssertNotNil(
      Run.git(
        worktree.path,
        [
          "-c", "user.name=Fixture", "-c",
          "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "-c",
          "tag.gpgsign=false", "-c", "core.hooksPath=/dev/null",
          "commit", "--allow-empty", "-qm",
          "worktree orphan root",
        ]))
    XCTAssertEqual(try identity.resolve(worktree.path).workspace, initial.workspace)
  }

  func testUndoSameWorkspaceLinkRestoresBlockingAndRevokesCachedDelivery() throws {
    let repo = try repository("repo")
    let identity = Identity(try Store(locations))
    let original = try identity.resolve(repo.path)
    try FileManager.default.removeItem(at: repo.appendingPathComponent(".git"))
    _ = try repository("repo")
    XCTAssertNotNil(
      Run.git(
        repo.path,
        [
          "-c", "user.name=Fixture", "-c",
          "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "-c",
          "tag.gpgsign=false", "-c", "core.hooksPath=/dev/null",
          "commit", "--amend", "--allow-empty", "-qm",
          "unrelated root",
        ]))
    XCTAssertThrowsError(try identity.resolve(repo.path))
    let plan = try identity.prepareLink(repo.path, to: original.workspace)
    XCTAssertEqual(plan.before, plan.after)
    XCTAssertEqual(plan.beforeBlocked, true)
    let decision = try identity.applyLink(plan)
    XCTAssertEqual(try identity.resolve(repo.path).workspace, original.workspace)
    try IO.json(identity.pathMap(), to: locations.file("payloads/paths.json"))
    try identity.undoLink(decision)
    XCTAssertNil(try identity.pathMap().resolve(repo.path))
    XCTAssertNil(
      try IO.decode(PathMap.self, locations.file("payloads/paths.json")).resolve(repo.path))
    XCTAssertThrowsError(try identity.resolve(repo.path))
    XCTAssertNoThrow(try identity.undoLink(decision))
  }

  func testGitHomeRootIsRejectedFromChildDirectory() throws {
    XCTAssertEqual(try Run.command("/usr/bin/git", ["init", "-q", locations.home.path]).status, 0)
    let child = locations.user("notes")
    try IO.mkdir(child)
    XCTAssertThrowsError(try Identity(Store(locations)).resolve(child.path))
  }

  func testPartialMacTierRetryRetainsOwnershipOfFirstWrite() throws {
    let tier = MacTier(locations, counter: try TokenCounter())
    let changes = try tier.plan("Keep evidence")
    let entry = JournalEntry(
      id: UUID().uuidString, time: Date().timeIntervalSince1970,
      reason: "Install Mac tier", command: [], state: "partial", changes: changes,
      hashesBefore: changes.map(\.shaBefore), hashesAfter: changes.map(\.shaAfter),
      sizes: changes.map { $0.after?.count ?? 0 })
    try IO.json(entry, to: locations.file("journal/\(entry.id).json"))
    try IO.atomic(
      changes[0].after!, to: URL(fileURLWithPath: changes[0].path), mode: changes[0].mode)
    _ = try Journal(locations).apply(tier.plan("Keep evidence"), reason: "Install Mac tier")
    _ = try Journal(locations).apply(tier.uninstallPlan(), reason: "Uninstall MemoPier")
    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.user(".codex/AGENTS.md").path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.user(".claude/CLAUDE.md").path))
  }

  func testPreservedPartialMacTierStillUninstallsWithoutLosingOwnerEdits() throws {
    let tier = MacTier(locations, counter: try TokenCounter())
    let changes = try tier.plan("Keep evidence")
    let entry = JournalEntry(
      id: UUID().uuidString, time: Date().timeIntervalSince1970,
      reason: "Install Mac tier", command: [], state: "partial", changes: changes,
      hashesBefore: changes.map(\.shaBefore), hashesAfter: changes.map(\.shaAfter),
      sizes: changes.map { $0.after?.count ?? 0 }, appliedPaths: [changes[0].path])
    try IO.json(entry, to: locations.file("journal/\(entry.id).json"))
    let agents = URL(fileURLWithPath: changes[0].path)
    try write(
      agents, String(decoding: changes[0].after!, as: UTF8.self) + "Owner added this line\n")
    try Journal(locations).undo(entry.id, preserveConflicts: true)
    _ = try Journal(locations).apply(tier.uninstallPlan(), reason: "Uninstall MemoPier")
    XCTAssertTrue(try IO.text(agents).contains("Owner added this line"))
    XCTAssertFalse(try IO.text(agents).contains("Keep evidence"))
  }

  func testPartialWriteRecordsSuccessAndIgnoresEditsToUntouchedFiles() throws {
    let directory = locations.user(".claude")
    try IO.mkdir(directory)
    let tier = MacTier(locations, counter: try TokenCounter())
    let changes = try tier.plan("Keep evidence")
    XCTAssertEqual(chmod(directory.path, 0o500), 0)
    defer { chmod(directory.path, 0o700) }
    XCTAssertThrowsError(try Journal(locations).apply(changes, reason: "Install Mac tier"))
    let entries = try IO.files(locations.file("journal"), suffix: ".json").map(Journal.load)
    let partial = try XCTUnwrap(entries.first { $0.state == "partial" })
    XCTAssertEqual(partial.appliedPaths, [changes[0].path])
    XCTAssertEqual(chmod(directory.path, 0o700), 0)
    let untouched = locations.user(".claude/CLAUDE.md")
    try write(untouched, "Owner created this after the failed write\n")
    _ = try Journal(locations).apply(tier.uninstallPlan(), reason: "Uninstall MemoPier")
    XCTAssertEqual(try IO.text(untouched), "Owner created this after the failed write\n")
    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.user(".codex/AGENTS.md").path))
  }

  func testUninstallEndsOwnershipEvenWhenFilesAlreadyRestored() throws {
    let tier = MacTier(locations, counter: try TokenCounter())
    let file = locations.user(".codex/AGENTS.md")
    try write(file, "baseline A\n")
    _ = try Journal(locations).apply(tier.plan("First rule"), reason: "Install Mac tier")
    try write(file, "baseline A\n")
    _ = try Journal(locations).apply(tier.uninstallPlan(), reason: "Uninstall MemoPier")
    try write(file, "baseline B\n")
    _ = try Journal(locations).apply(tier.plan("New rule"), reason: "Install Mac tier")
    _ = try Journal(locations).apply(tier.uninstallPlan(), reason: "Uninstall MemoPier")
    XCTAssertEqual(try IO.text(file), "baseline B\n")
  }

  func testStaleNoOpUninstallCannotEndNewerInstallationOwnership() throws {
    let tier = MacTier(locations, counter: try TokenCounter())
    let agents = locations.user(".codex/AGENTS.md")
    let claude = locations.user(".claude/CLAUDE.md")
    try write(agents, "Original instructions\n")
    try write(claude, "Original Claude instructions\n")
    let journal = Journal(locations)
    _ = try journal.apply(tier.plan("First rule"), reason: "Install Mac tier")
    try write(agents, "Original instructions\n")
    try write(claude, "Original Claude instructions\n")
    let stale = try tier.uninstallPlan()
    XCTAssertTrue(stale.allSatisfy { !$0.hasChanges })
    _ = try journal.apply(tier.plan("New rule"), reason: "Install Mac tier")
    XCTAssertThrowsError(try journal.apply(stale, reason: "Uninstall MemoPier"))
    _ = try journal.apply(tier.uninstallPlan(), reason: "Uninstall MemoPier")
    XCTAssertEqual(try IO.text(agents), "Original instructions\n")
    XCTAssertEqual(try IO.text(claude), "Original Claude instructions\n")
  }

  func testJournalUndoSupportsAcceptedLargeFile() throws {
    let file = root.appendingPathComponent("large-binary")
    let data = Data(repeating: 97, count: 9 << 20)
    let id = try XCTUnwrap(
      Journal(locations).apply([FileChange(file, after: data)], reason: "large file"))
    try Journal(locations).undo(id)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
  }

  func testPartialGroupUndoRestoresAppliedFilesAndKeepsUntouchedFiles() throws {
    let first = root.appendingPathComponent("first")
    let second = root.appendingPathComponent("second")
    try write(first, "original first")
    try write(second, "original second")
    let changes = try [
      FileChange(first, after: Data("updated first".utf8), mode: 0o640),
      FileChange(second, after: Data("updated second".utf8)),
    ]
    let entry = JournalEntry(
      id: UUID().uuidString, time: Date().timeIntervalSince1970,
      reason: "interrupted fixture", command: [], state: "prepared", changes: changes,
      hashesBefore: changes.map(\.shaBefore), hashesAfter: changes.map(\.shaAfter),
      sizes: changes.map { $0.after?.count ?? 0 })
    try IO.json(entry, to: locations.file("journal/\(entry.id).json"))
    try IO.atomic(changes[0].after!, to: first, mode: changes[0].mode)
    try Journal(locations).undo(entry.id)
    XCTAssertEqual(try IO.text(first), "original first")
    XCTAssertEqual(try mode(first), 0o600)
    XCTAssertEqual(try IO.text(second), "original second")
    XCTAssertNoThrow(try Journal(locations).undo(entry.id))
  }

  func testConflictedPartialGroupCanBeRecoveredWithoutDiscardingLaterEdits() throws {
    let files = (0..<3).map { root.appendingPathComponent("file-\($0)") }
    for file in files { try write(file, "before") }
    let changes = try files.map { try FileChange($0, after: Data("after".utf8)) }
    let entry = JournalEntry(
      id: UUID().uuidString, time: Date().timeIntervalSince1970,
      reason: "interrupted fixture", command: [], state: "partial", changes: changes,
      hashesBefore: changes.map(\.shaBefore), hashesAfter: changes.map(\.shaAfter),
      sizes: changes.map { $0.after?.count ?? 0 })
    let journalFile = locations.file("journal/\(entry.id).json")
    try IO.json(entry, to: journalFile)
    try write(files[0], "owner edit after partial write")
    try write(files[1], "after")
    let journal = Journal(locations)
    XCTAssertNoThrow(
      try journal.apply(
        [FileChange(root.appendingPathComponent("independent"), after: Data("unrelated".utf8))],
        reason: "unrelated operation"))
    XCTAssertThrowsError(try journal.undo(entry.id))
    XCTAssertEqual(try IO.text(files[1]), "after")
    try journal.undo(entry.id, preserveConflicts: true)
    XCTAssertEqual(try IO.text(files[0]), "owner edit after partial write")
    XCTAssertEqual(try IO.text(files[1]), "before")
    XCTAssertEqual(try IO.text(files[2]), "before")
    let recovered = try Journal.load(journalFile)
    XCTAssertEqual(recovered.state, "undone_preserving_conflicts")
    XCTAssertEqual(recovered.preservedPaths, [files[0].path])
    XCTAssertNoThrow(
      try journal.apply(
        [FileChange(files[0], after: Data("new explicit edit".utf8))], reason: "retry"))
  }

  func testCommandBoundsOutputAndTerminatesDescendants() throws {
    XCTAssertThrowsError(try Run.command("/usr/bin/yes", [], timeout: 2, outputLimit: 4096))
    let pidFile = root.appendingPathComponent("helper.pid")
    let script = "sleep 30 & echo $! > \"$1\"; wait"
    let start = Date()
    XCTAssertThrowsError(
      try Run.command("/bin/sh", ["-c", script, "fixture", pidFile.path], timeout: 0.4))
    XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    let pid = try XCTUnwrap(Int32(IO.text(pidFile).trimmingCharacters(in: .whitespacesAndNewlines)))
    // A killed orphan can briefly be a zombie until launchd reaps it.
    let status = try Run.command("/bin/ps", ["-o", "stat=", "-p", String(pid)]).output
    XCTAssertTrue(status.isEmpty || status.hasPrefix("Z"), status)
    XCTAssertThrowsError(try Run.command("/bin/echo", ["invalid\0argument"]))
  }

  func testCommandReadinessPreservesChunkedOutputAndBoundsClosedStdout() throws {
    let result = try Run.command("/bin/sh", ["-c", "printf first; sleep 0.02; printf second"], timeout: 2)
    XCTAssertEqual(result.status, 0)
    XCTAssertEqual(result.output, "firstsecond")
    let start = Date()
    XCTAssertThrowsError(try Run.command("/bin/sh", ["-c", "exec 1>&-; sleep 30"], timeout: 0.1))
    XCTAssertLessThan(Date().timeIntervalSince(start), 2)
  }

  func testInheritedGitRoutingDoesNotOverrideRequestedRepository() throws {
    let first = try repository("first")
    let second = try repository("second")
    let key = "GIT_DIR"
    let previous = getenv(key).map { String(cString: $0) }
    setenv(key, first.appendingPathComponent(".git").path, 1)
    defer { if let previous { setenv(key, previous, 1) } else { unsetenv(key) } }
    XCTAssertEqual(
      Run.git(second.path, ["rev-parse", "--show-toplevel"]).map(Wire.canonical),
      Wire.canonical(second.path))
  }

  func testRescueDetectsLiveClaudeWithOldTranscript() throws {
    let repo = try repository("repo")
    let executable = root.appendingPathComponent("claude")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
    let process = Process()
    process.executableURL = executable
    process.arguments = ["30"]
    process.currentDirectoryURL = repo
    try process.run()
    defer {
      if process.isRunning { process.terminate() }
      process.waitUntilExit()
    }
    XCTAssertThrowsError(try Rescue(locations).plan(workspace: repo.path, sources: []))
  }

  func testRescueChecksUnidentifiedLiveProcessDirectories() throws {
    let repo = try repository("unknown-process")
    let executableUnavailable: String? = nil
    let cwd = try Rescue.possibleClaudeDirectory(
      executable: executableUnavailable, liveUserIfUnreadable: true, cwd: { repo.path })
    XCTAssertEqual(cwd, repo.path)
    let candidate = try XCTUnwrap(cwd)
    XCTAssertThrowsError(
      try Rescue(locations, processDirectories: { [candidate] }).requireIdle(repo.path))
    let unrelated = try repository("unrelated-process")
    XCTAssertNoThrow(
      try Rescue(locations, processDirectories: { [unrelated.path] }).requireIdle(repo.path))
    XCTAssertThrowsError(
      try Rescue.possibleClaudeDirectory(
        executable: executableUnavailable, liveUserIfUnreadable: true,
        cwd: { throw MPError.refused("working directory unavailable") }))
    XCTAssertNil(
      try Rescue.possibleClaudeDirectory(
        executable: executableUnavailable, liveUserIfUnreadable: false,
        cwd: {
          XCTFail("Exited processes should not be inspected")
          return repo.path
        }))
    XCTAssertNil(
      try Rescue.possibleClaudeDirectory(
        executable: "/usr/bin/unrelated", liveUserIfUnreadable: false,
        cwd: {
          XCTFail("Unrelated executables should not be inspected")
          return repo.path
        }))
    XCTAssertEqual(
      try Rescue.possibleClaudeDirectory(
        executable: "/usr/local/bin/claude", liveUserIfUnreadable: false, cwd: { repo.path }),
      repo.path)
  }

  func testRescueChecksWorktreesSharingPinnedMemory() throws {
    let repo = try repository("repo")
    let worktree = root.appendingPathComponent("worktree")
    XCTAssertNotNil(Run.git(repo.path, ["worktree", "add", "--detach", worktree.path]))
    let target = memory(repo)
    try write(
      worktree.appendingPathComponent(".claude/settings.local.json"),
      String(
        decoding: JSONSerialization.data(withJSONObject: ["autoMemoryDirectory": target.path]),
        as: UTF8.self))
    try write(
      memory(worktree).deletingLastPathComponent().appendingPathComponent("active.jsonl"), "{}\n")
    XCTAssertThrowsError(try Rescue(locations).plan(workspace: repo.path, sources: []))
  }
  func testPruneNormalizesAliasesBeforeCheckingActivity() throws {
    let repo = try repository("repo")
    try write(
      memory(repo).appendingPathComponent("MEMORY.md"),
      "- [one](report-r1.md)\n- [two](report-r2.md)\n")
    try write(
      memory(repo).deletingLastPathComponent().appendingPathComponent("active.jsonl"), "{}\n")
    XCTAssertThrowsError(try Rescue(locations).prune(repo.path + "/.")) { error in
      XCTAssertTrue(String(describing: error).contains("active"))
    }
  }

  func testReinstallAndUpgradePreserveInterveningUserSettings() throws {
    let installer = Installer(locations)
    let file = installer.config("claude")
    for events in [["SessionStart"], Wire.events] {
      try write(file, "{\"model\":\"original\"}\n")
      _ = try installer.install("claude", events: ["SessionStart"])
      try IO.atomic(
        JSONEdit.change(IO.read(file), [.set(path: ["model"], value: "owner edit")]), to: file)
      _ = try installer.install("claude", events: events)
      _ = try Journal(locations).apply(
        installer.uninstallPlan("claude"), reason: "Uninstall MemoPier")
      let result = try IO.text(file)
      XCTAssertTrue(result.contains("owner edit"))
      XCTAssertFalse(result.contains("memopier-hook"))
    }
  }

  func testMacTierUninstallPreservesEditsBetweenManagedUpdates() throws {
    let tier = MacTier(locations, counter: try TokenCounter())
    let file = locations.user(".codex/AGENTS.md")
    try write(file, "Original instructions\n")
    _ = try Journal(locations).apply(tier.plan("First rule"), reason: "Install Mac tier")
    try write(file, IO.text(file) + "Owner added this line\n")
    _ = try Journal(locations).apply(tier.plan("Updated rule"), reason: "Install Mac tier")
    _ = try Journal(locations).apply(tier.uninstallPlan(), reason: "Uninstall MemoPier")
    let text = try IO.text(file)
    XCTAssertTrue(text.contains("Original instructions"))
    XCTAssertTrue(text.contains("Owner added this line"))
    XCTAssertFalse(text.contains("Updated rule"))
  }

  func testSecretDetectionCoversEnvironmentAndJSONForms() {
    for text in [
      "DB_PASSWORD=hunter22x", "AWS_SECRET_ACCESS_KEY=fixture-value",
      "GEMINI_API_KEY=fixture-value", "{\"password\": \"hunter22x\"}",
      "export SERVICE_ACCESS_TOKEN=fixture-token", "password=\"correct horse battery staple\"",
      "remember: password=abc,defgh", "password=abcd,efgh}",
      "remember: DB_PASSWORD=Xy7\"kL9mQ2", "password=hunt\"er2xyz", "PGPASSWORD=hunter22x",
      "password=\"fixture-secret", "password='fixture-secret", "password=abc\\ defgh",
      "password=\"fixture-secret\\", "password='it''s-a-long-secret'",
      "PASSWORD='ab'\"cd-real-secret\"", "password=\"hunt\"er2xyz", "DBPASSWORD=hunter22x",
      "password: a\"b\"c", "password: a\\b\\c",
    ] {
      XCTAssertTrue(TextSafety.secret(text), text)
      XCTAssertFalse(TextSafety.redact(text).contains("hunter22x"))
      XCTAssertFalse(TextSafety.redact(text).contains("fixture-"))
      XCTAssertFalse(TextSafety.redact(text).contains("battery staple"))
      XCTAssertFalse(TextSafety.redact(text).contains("efgh"))
      XCTAssertFalse(TextSafety.redact(text).contains("kL9mQ2"))
      XCTAssertFalse(TextSafety.redact(text).contains("er2xyz"))
      XCTAssertFalse(TextSafety.redact(text).contains("long-secret"))
      XCTAssertFalse(TextSafety.redact(text).contains("real-secret"))
      XCTAssertFalse(TextSafety.redact(text).contains("a\"b\"c"))
      XCTAssertFalse(TextSafety.redact(text).contains("a\\b\\c"))
    }
    XCTAssertFalse(TextSafety.secret("Use Keychain for the database password"))
  }

  func testJournalPreviewRedactsMultilineJSONBeforeDiffing() throws {
    let file = root.appendingPathComponent("settings.json")
    let change = try FileChange(
      file, after: Data("{\"password\":\n\"correct horse battery staple\"}".utf8))
    let preview = Journal.preview([change])
    XCTAssertFalse(preview.contains("battery staple"))
    XCTAssertTrue(preview.contains("[REDACTED]"))
  }

  func testOriginNormalizationDropsCredentialsAndAllowsTransportChange() throws {
    XCTAssertEqual(
      Identity.origin("https://user:fixture-token@EXAMPLE.invalid/org/repo.git?token=secret"),
      "//example.invalid/org/repo")
    XCTAssertEqual(
      Identity.origin("git@example.invalid:org/repo.git"), "//example.invalid/org/repo")
    let repo = try repository("repo")
    let store = try Store(locations)
    _ = Run.git(repo.path, ["remote", "add", "origin", "https://example.invalid/org/repo.git"])
    let initial = try Identity(store).resolve(repo.path)
    _ = Run.git(repo.path, ["remote", "set-url", "origin", "git@example.invalid:org/repo.git"])
    XCTAssertEqual(try Identity(store).resolve(repo.path).workspace, initial.workspace)
    XCTAssertThrowsError(try Identity(store).resolve(locations.home.path))
    XCTAssertThrowsError(try Identity(store).resolve("/"))
  }

  func testNonstandardPortOriginIsStableAcrossRepeatedResolution() throws {
    for url in [
      "ssh://git@example.invalid:2222/org/repo.git",
      "https://example.invalid:8443/org/repo.git",
    ] {
      let normalized = Identity.origin(url)
      XCTAssertEqual(Identity.origin(normalized), normalized)
      XCTAssertTrue(normalized.hasPrefix("//example.invalid:"))
    }
    XCTAssertEqual(
      Identity.origin("ssh://git@example.invalid:22/org/repo.git"),
      "//example.invalid/org/repo")
    let repo = try repository("repo")
    XCTAssertNotNil(
      Run.git(
        repo.path,
        [
          "remote", "add", "origin",
          "ssh://git@example.invalid:2222/org/repo.git",
        ]))
    let identity = Identity(try Store(locations))
    let original = try identity.resolve(repo.path)
    XCTAssertEqual(try identity.resolve(repo.path).workspace, original.workspace)
  }

  func testOriginNormalizationPreservesIPv6EncodedPathsAndRepositorySuffixes() {
    let cases = [
      "https://example.invalid/": "//example.invalid",
      "https://example.invalid//": "//example.invalid",
      "https://example.invalid:8443/": "//example.invalid:8443",
      "https://example.invalid/.git": "//example.invalid",
      "git@example.invalid:.git": "//example.invalid",
      "ssh://git@[::1]/org/repo.git": "//[::1]/org/repo",
      "git@[::1]:org/repo.git": "//[::1]/org/repo",
      "ssh://git@example.invalid:2222/org/repo%23test.git":
        "//example.invalid:2222/org/repo%23test",
      "git@example.invalid:org/repo#test.git": "//example.invalid/org/repo%23test",
      "https://example.invalid/org/repo.git.git": "//example.invalid/org/repo.git",
      "https://example.invalid/org/caf%c3%a9.git": "//example.invalid/org/caf%C3%A9",
      "https://example.invalid/org/re%2Dpo.git": "//example.invalid/org/re-po",
      "https://example.invalid/org/a%2Fb.git": "//example.invalid/org/a/b",
      "https://example.invalid/org/x%FF.git": "//example.invalid/org/x%FF",
      "https://example.invalid/other/y%FE.git": "//example.invalid/other/y%FE",
      "https://example.invalid/org/cut%C3.git": "//example.invalid/org/cut%C3",
      "https://example.invalid/org/repo%2Egit": "//example.invalid/org/repo.git",
      "https://example.invalid/org/repo%2Egit.git": "//example.invalid/org/repo.git",
      "file:///tmp/repo.git": "/tmp/repo.git",
    ]
    for (input, expected) in cases {
      XCTAssertEqual(Identity.origin(input), expected)
      XCTAssertEqual(Identity.origin(expected), expected)
    }
    XCTAssertEqual(Identity.origin("example.invalid/org/repo"), "//example.invalid/org/repo")
    XCTAssertEqual(
      Identity.origin("example.invalid/org/repo#test"), "//example.invalid/org/repo%23test")
    XCTAssertEqual(Identity.origin("example.invalid/org/café"), "//example.invalid/org/caf%C3%A9")
  }

  func testLegacyOriginWithLiteralFragmentCharacterStillResolves() throws {
    let repo = try repository("repo")
    XCTAssertNotNil(
      Run.git(
        repo.path,
        [
          "remote", "add", "origin",
          "https://example.invalid/org/repo%23test.git",
        ]))
    let store = try Store(locations)
    let identity = Identity(store)
    let first = try identity.resolve(repo.path)
    try store.db.run(
      "UPDATE aliases SET value=? WHERE workspace_id=? AND kind='origin'",
      ["example.invalid/org/repo#test", first.workspace])
    XCTAssertEqual(try identity.resolve(repo.path).workspace, first.workspace)
  }

  func testPreviouslyEncodedOriginSuffixStillResolves() throws {
    let repo = try repository("repo")
    let store = try Store(locations)
    let identity = Identity(store)
    XCTAssertNotNil(
      Run.git(repo.path, ["remote", "add", "origin", "https://example.invalid/org/repo%2Egit"]))
    let first = try identity.resolve(repo.path)
    try store.db.run(
      "UPDATE aliases SET value=? WHERE workspace_id=? AND kind='origin'",
      ["//example.invalid/org/repo%2Egit", first.workspace])
    // Verify both the old alias and the subsequently refreshed aliases.
    for _ in 0..<2 {
      XCTAssertEqual(try identity.resolve(repo.path).workspace, first.workspace)
    }
  }

  func testPruneKeepsNumberedTasksAndUnrelatedDatedNotes() {
    for name in [
      "bug-1-login.md", "bug-2-payment.md", "mp-19-fixes.md", "mp-20-notes.md",
      "2024-01-05-meeting.md", "2024-02-10-retro.md", "chapter-1.md",
      "lesson.restored-20261027.md", "lesson.restored-20261027-2.md",
    ] {
      XCTAssertNil(Snapshot.series(name), name)
    }
    XCTAssertEqual(Snapshot.series("report-rev12.md")?.stem, "report")
    XCTAssertEqual(Snapshot.series("report-r2.md")?.order, "0000000002")
    XCTAssertEqual(Snapshot.series("report-2026-10-27.md")?.order, "0020261027")
  }

  func testPlanningRejectsChangedReadSnapshotAndUnexpectedNewFile() throws {
    let file = root.appendingPathComponent("settings")
    try write(file, "first version")
    let before = try IO.read(file)
    try write(file, "concurrent user edit")
    XCTAssertThrowsError(
      try FileChange(
        file, after: Data("derived from first".utf8),
        expectedBefore: .some(before)))
    XCTAssertThrowsError(
      try FileChange(
        file, after: Data("new file".utf8),
        expectedBefore: .some(nil)))
    XCTAssertEqual(try IO.text(file), "concurrent user edit")
  }

  func testPurgeRejectsHomeAncestorsAndInvalidOwnership() throws {
    XCTAssertThrowsError(
      try DataDirectory.validatePurge(Locations(home: locations.home, data: root)))
    XCTAssertThrowsError(
      try DataDirectory.prepare(Locations(home: locations.home, data: locations.home)))
    let foreign = root.appendingPathComponent("foreign")
    try write(foreign.appendingPathComponent("keep.txt"), "keep")
    let redirected = Locations(home: locations.home, data: foreign)
    XCTAssertThrowsError(try DataDirectory.prepare(redirected))
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: foreign.appendingPathComponent(".memopier").path))
    XCTAssertEqual(try IO.text(foreign.appendingPathComponent("keep.txt")), "keep")
  }

  func testSecretsAreRedactedBeforePacketAndCheckpointTruncation() throws {
    let token = "ghp_" + String(repeating: "a", count: 40)
    let prompt = String(repeating: "x", count: 389) + " " + token
    var summary = TranscriptSummary()
    summary.first = (prompt, "now")
    var event = HookEvent(vendor: "codex", event: "Stop", session: "fixture", cwd: root.path)
    event.workspace = "ws_fixture"
    let packet = try XCTUnwrap(Continuity.packet(event, summary: summary))
    XCTAssertFalse(packet.text.contains("ghp_"))
    let transcript = root.appendingPathComponent("transcript.jsonl")
    let row: [String: Any] = [
      "type": "event_msg", "payload": ["type": "user_message", "message": prompt],
    ]
    try IO.atomic(JSONSerialization.data(withJSONObject: row), to: transcript)
    event.transcript = transcript.path
    try Continuity.checkpoint(event, locations: locations, deadline: Date().addingTimeInterval(1))
    let checkpoint = try IO.decode(
      Section.self,
      locations.file("handoffs/versions/checkpoint_\(event.id).json"))
    XCTAssertFalse(checkpoint.text.contains("ghp_"))
  }

  func testRescueRefusesSourceFolderRedirectingOutsideClaude() throws {
    let repo = try repository("repo")
    let outside = root.appendingPathComponent("unrelated")
    try write(outside.appendingPathComponent("note.md"), "private unrelated contents")
    let source = locations.user(".claude/projects/old/memory")
    try IO.mkdir(source.deletingLastPathComponent())
    try FileManager.default.createSymbolicLink(at: source, withDestinationURL: outside)
    XCTAssertThrowsError(try Rescue(locations).plan(workspace: repo.path, sources: [source.path]))
  }

  func testHookInstallRefusesShellExpansionPaths() throws {
    for name in ["home*", "home[1]", "home(1)", "home{a,b}", "home?"] {
      let other = Locations(home: root.appendingPathComponent(name), data: locations.data)
      XCTAssertThrowsError(try Installer(other).plan("codex"))
    }
  }

  func testPermissionOnlyChangeIsJournaledAndUndoable() throws {
    let file = root.appendingPathComponent("executable")
    try IO.atomic(Data("same bytes".utf8), to: file, mode: 0o600)
    let id = try XCTUnwrap(
      Journal(locations).apply(
        [FileChange(file, after: IO.read(file), mode: 0o755)], reason: "repair mode"))
    XCTAssertEqual(try mode(file), 0o755)
    try Journal(locations).undo(id)
    XCTAssertEqual(try mode(file), 0o600)
  }

  func testAtomicWritePreservesRequestedModeUnderRestrictiveUmask() throws {
    let previous = umask(0o077)
    defer { umask(previous) }
    let file = root.appendingPathComponent("executable")
    try IO.atomic(Data("binary".utf8), to: file, mode: 0o755)
    XCTAssertEqual(try mode(file), 0o755)
  }

  func testWriteAndRemovalRefuseParentReplacedByMatchingDirectory() throws {
    let directory = root.appendingPathComponent("parent")
    let moved = root.appendingPathComponent("moved")
    try write(directory.appendingPathComponent("target"), "before")
    try write(directory.appendingPathComponent("temporary"), "after")
    let pinned = try AnchoredDirectory(directory)
    try FileManager.default.moveItem(at: directory, to: moved)
    try write(directory.appendingPathComponent("target"), "before")
    try write(moved.appendingPathComponent("target"), "unchecked owner edit")
    XCTAssertThrowsError(
      try pinned.replace(
        "temporary", target: "target",
        expected: .some(IO.hash("before")), expectedMode: .some(0o600)))
    XCTAssertThrowsError(
      try pinned.remove("target", expected: IO.hash("before"), expectedMode: 0o600))
    XCTAssertEqual(try IO.text(directory.appendingPathComponent("target")), "before")
    XCTAssertEqual(try IO.text(moved.appendingPathComponent("target")), "unchecked owner edit")
    XCTAssertEqual(try IO.text(moved.appendingPathComponent("temporary")), "after")
  }

  func testUndoRefusesConcurrentPermissionChanges() throws {
    let file = root.appendingPathComponent("settings")
    try IO.atomic(Data("before".utf8), to: file, mode: 0o600)
    let id = try XCTUnwrap(
      Journal(locations).apply(
        [FileChange(file, after: Data("after".utf8))], reason: "fixture"))
    XCTAssertEqual(chmod(file.path, 0o640), 0)
    XCTAssertThrowsError(try Journal(locations).undo(id))
    XCTAssertEqual(try IO.text(file), "after")
    XCTAssertEqual(try mode(file), 0o640)
  }

  func testUndoRefusesRedirectedParentEvenWhenBytesMatch() throws {
    let folder = root.appendingPathComponent("original")
    let other = root.appendingPathComponent("unrelated")
    let file = folder.appendingPathComponent("settings")
    try write(file, "before")
    try write(other.appendingPathComponent("settings"), "after")
    let id = try XCTUnwrap(
      Journal(locations).apply(
        [FileChange(file, after: Data("after".utf8))], reason: "fixture"))
    try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("moved"))
    try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other)
    XCTAssertThrowsError(try Journal(locations).undo(id))
    XCTAssertEqual(try IO.text(other.appendingPathComponent("settings")), "after")
  }

  func testPruneRefusesRedirectedNativeIndex() throws {
    let repo = try repository("repo")
    let folder = memory(repo)
    let target = root.appendingPathComponent("unrelated.md")
    let text = "- [old](report-v1.md)\n- [new](report-v2.md)\n"
    try write(target, text)
    try IO.mkdir(folder)
    try FileManager.default.createSymbolicLink(
      at: folder.appendingPathComponent("MEMORY.md"), withDestinationURL: target)
    XCTAssertThrowsError(try Rescue(locations).prune(repo.path))
    XCTAssertEqual(try IO.text(target), text)
  }

  private func mode(_ file: URL) throws -> Int {
    try XCTUnwrap(
      FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
        as? NSNumber
    ).intValue
  }
}
