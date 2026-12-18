import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

/// Failures in round 20 (MemoPier 4c95f69): found in the installed build's own records,
/// or by review of the round's change and then reproduced here.
extension WorkNoteTests {
  /// 20 November: a folder enabled for Project Memory at 02:58 became a Git repository
  /// at 05:17. From then on every session there was refused (`identity_conflict`): no
  /// start-up line, no recall, and `pickup` answered "unavailable" while Herdway kept
  /// filing notes for the folder. The registered store stays where it was created.
  func testPlainFolderProjectKeepsMemoryAndNotesAfterGitInit() throws {
    let folder = root.appendingPathComponent("plain-project")
    try IO.mkdir(folder)
    let manager = ProjectManager(locations: locations)
    let project = try manager.setEnabled(manager.register(root: folder.path).id, enabled: true)
    try manager.setGlobalWorkNotes(true)
    func session(_ actor: String) -> MemoryConnection {
      MemoryConnection(locations: locations, path: folder.path, actor: actor, project: MemoryConnection.automatic, profile: .agent)
    }
    let before = session("codex")
    XCTAssertTrue(before.execute(MemoryRequest(operation: "remember", requestID: "before", parameters: agentInput())).ok)
    let open = session("claude-code")
    try open.bind()

    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    _ = try manager.putWorkNote(root: folder.path, note: note())

    for connection in [open, session("claude-code")] {
      let recall = connection.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))
      XCTAssertTrue(recall.ok, "\(String(describing: recall.error))")
      XCTAssertEqual(agentRefs(recall).count, 1)
      XCTAssertNotNil(AgentSurface.parsePickupText(try connection.pickup()).note)
    }
    let fresh = session("claude-code")
    XCTAssertTrue(try XCTUnwrap(fresh.startupText()).contains("pickup returns"))
    XCTAssertEqual(try manager.inspect(project.id)["projects"]?.array?.first?["binding_status"], .string("valid"))
    let scope = try XCTUnwrap(manager.sessionScopes(paths: [folder.path])[folder.path])
    XCTAssertEqual(scope.projectID, project.id)
    XCTAssertTrue(scope.readable)
    XCTAssertEqual(try manager.load().projects.first { $0.id == project.id }?.store, folder.path + "/.memopier")
    // The in-folder store stays out of the new repository.
    XCTAssertEqual(Run.git(folder.path, ["status", "--porcelain"]), "")

    // Still refused: a committed store, and a different folder carrying the old store.
    XCTAssertNotNil(Run.git(folder.path, ["add", "-f", ".memopier/project.json"]))
    let tracked = session("claude-code").execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))
    XCTAssertEqual(tracked.error?.message.contains("tracked_artifacts"), true, "\(String(describing: tracked.error))")
    XCTAssertNotNil(Run.git(folder.path, ["rm", "-q", "--cached", ".memopier/project.json"]))
    let moved = root.appendingPathComponent("plain-project-old")
    try FileManager.default.moveItem(at: folder, to: moved)
    try IO.mkdir(folder)
    try FileManager.default.moveItem(at: moved.appendingPathComponent(".memopier"), to: folder.appendingPathComponent(".memopier"))
    XCTAssertNotNil(Run.git(folder.path, ["init", "-q"]))
    let replaced = session("claude-code").execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))
    XCTAssertEqual(replaced.error?.message.contains("identity_conflict"), true, "\(String(describing: replaced.error))")
    // The refused pickup's audit row names why, so a reading need not infer it.
    XCTAssertEqual(try session("codex").pickup(), "Work notes are unavailable right now; continue without them.")
    let db = try XCTUnwrap(manager.notesDatabase())
    XCTAssertEqual(try db.run("SELECT json_extract(json,'$.detail.error') e FROM audit WHERE json_extract(json,'$.operation')='read.pickup' ORDER BY sequence DESC LIMIT 1").first?["e"], "identity_conflict")
  }

  /// Review: Herdway quit without recording it (crash, force quit, power loss) and its pid
  /// now belongs to an unrelated process. The relaunched Herdway must own the writer again,
  /// or no note is written and agents are told notes are running.
  func testWriterRecordWhosePidWasReusedIsGone() throws {
    let (_, manager, _) = try setup()
    let unrelated = Process()
    unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
    unrelated.arguments = ["30"]
    try unrelated.run()
    defer { unrelated.terminate(); unrelated.waitUntilExit() }
    try manager.noteWriterStarted(writer: "Herdway", version: "crashed", pid: unrelated.processIdentifier, now: time - 3600)
    XCTAssertEqual(manager.noteWriterStatus().state, "gone")
    XCTAssertEqual(manager.noteWriterStatus().since, time - 3600)
    let relaunched = ProjectManager(locations: locations)
    XCTAssertTrue(try relaunched.noteWriterStarted(writer: "Herdway", version: "relaunched"))
    XCTAssertTrue(try relaunched.noteWriterAlive())
    XCTAssertEqual(relaunched.noteWriterStatus().state, "running")
    // A writer that is still the process it recorded keeps ownership.
    XCTAssertFalse(try ProjectManager(locations: locations).noteWriterStarted(writer: "Herdway", version: "second", pid: getppid()))
  }

  /// Review: the audit keeps 90 days, so a longer status window would claim days it cannot count.
  func testStatusWindowStaysInsideAuditRetention() throws {
    let (_, manager, _) = try setup()
    XCTAssertEqual(try manager.workNotesStatus(days: 90)["days"], .number(90))
    XCTAssertThrowsError(try manager.workNotesStatus(days: 91))
  }
}
