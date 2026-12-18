import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit
@testable import MemoPierWriterKit

final class WriterCoexistenceTests: FixtureTest {
  override func setUpWithError() throws {
    WorkNoteRoot.temporaryFoldersForTesting = ["/private/tmp", "/tmp"]
    try super.setUpWithError()
  }
  override func tearDownWithError() throws {
    WorkNoteRoot.temporaryFoldersForTesting = nil
    try super.tearDownWithError()
  }

  func testLegacyLiveHerdwayYieldsThenResumesWithoutRestart() throws {
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    try IO.json(WriterSettings(mode: "daemon", agents: [.codex], binary: "/fixture"), to: manager.writerSettingsFile)
    let file = manager.directory.appendingPathComponent("note-writer.json")
    let time = Date().timeIntervalSince1970
    let legacy: MemoryJSON = .object(["writer": .string("Herdway"), "version": .string("previous"),
      "pid": .number(Double(getpid())), "started_at": .number(time), "alive_at": .number(time)])
    try IO.json(legacy, to: file)
    let engine = WriterEngine(manager: manager)
    XCTAssertTrue(manager.herdwayWriterActive)
    XCTAssertEqual(manager.standaloneWriterStatus()["priority"], .number(100))
    XCTAssertEqual(manager.standaloneWriterStatus()["mode"], .string("daemon"))
    XCTAssertFalse(try manager.noteWriterStarted(writer: "memopier-writer", version: "lower", mode: "daemon"))
    XCTAssertEqual(try engine.scan(watch: true).status, "yielded")
    XCTAssertEqual(try engine.capture(host: .codex, event: .object([:])).status, "yielded")
    XCTAssertEqual(try IO.decode(MemoryJSON.self, file), legacy)
    XCTAssertNil(try IO.existing(manager.workNotesFile))

    let herdway = ProjectManager(locations: locations)
    try herdway.noteWriterStopped(reason: .ownerQuit)
    XCTAssertEqual(try engine.scan(watch: true).status, "scanned")
    XCTAssertEqual(manager.standaloneWriterStatus()["priority"], .number(50))
    XCTAssertEqual(manager.standaloneWriterStatus()["writer"], .string("memopier-writer"))
    XCTAssertTrue(try herdway.noteWriterStarted(writer: "Herdway", version: "upgraded"))
    XCTAssertFalse(try manager.noteWriterAlive())
    try manager.noteWriterStopped(reason: .other)
    XCTAssertTrue(herdway.herdwayWriterActive)
    XCTAssertEqual(try engine.scan(watch: true).status, "yielded")
    try herdway.noteWriterStopped(reason: .ownerQuit)
    XCTAssertTrue(try manager.noteWriterAlive())
  }

  func testPreemptedOrRevokedInFlightResultCannotOpenDatabase() throws {
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    try IO.json(WriterSettings(mode: "hooks", agents: [.codex], binary: "/fixture"), to: manager.writerSettingsFile)
    let root = try WorkNoteRoot.resolve(self.root.path, home: locations.home)
    XCTAssertTrue(try manager.beginStandaloneWriterPass(mode: "hooks", watch: false))
    let herdway = ProjectManager(locations: locations)
    XCTAssertTrue(try herdway.noteWriterStarted(writer: "Herdway", version: "fixture"))
    let now = Date().timeIntervalSince1970
    func put() throws -> MemoryJSON? {
      try manager.putStandaloneWorkNote(.object(["last_record": .number(now)]), host: .codex,
                                       mode: "hooks", launch: root, root: root, now: now)
    }
    XCTAssertNil(try put())
    XCTAssertNil(try IO.existing(manager.workNotesFile))
    try herdway.noteWriterStopped(reason: .other)
    XCTAssertTrue(try manager.beginStandaloneWriterPass(mode: "hooks", watch: false))
    try FileManager.default.removeItem(at: manager.writerSettingsFile)
    XCTAssertNil(try put())
    XCTAssertNil(try IO.existing(manager.workNotesFile))
  }

  func testConfiguredHooksRemainActiveAfterExitAndStandaloneWarningPreservesPickup() throws {
    let manager = ProjectManager(locations: locations)
    try manager.setGlobalWorkNotes(true)
    try IO.json(WriterSettings(mode: "hooks", agents: [.codex], binary: "/fixture"), to: manager.writerSettingsFile)
    XCTAssertEqual(manager.noteWriterStatus().state, "hooks_active")
    try manager.noteWriterStarted(writer: "memopier-writer", version: "fixture", mode: "hooks", pid: .max)
    XCTAssertEqual(manager.noteWriterStatus().state, "hooks_active")
    XCTAssertFalse(manager.noteWriterStatus().down)
    try FileManager.default.removeItem(at: manager.writerSettingsFile)
    let now = Date().timeIntervalSince1970
    let result = try manager.putWorkNote(root: root.path, note: .object([
      "started": .number(now - 400), "last_record": .number(now - 30), "observed": .number(now),
      "folder": .string(root.path), "filed_as": .string("started_here"), "state": .string("ended"),
      "session": .object(["agent": .string("codex"), "id": .string("r1")]),
      "writer": .string("memopier-writer"), "ending": .object(["kind": .string("finished")])]))
    let connection = MemoryConnection(locations: locations, path: root.path, actor: "claude-code",
                                      project: "auto", profile: .agent)
    let text = try connection.pickup()
    XCTAssertEqual(manager.noteWriterStatus().state, "gone")
    XCTAssertTrue(text.contains("MemoPier's note writer, which writes these notes, has not been running since "))
    XCTAssertTrue(text.contains("Run `memopier writer enable` to resume."))
    XCTAssertEqual(AgentSurface.parsePickupText(text).note, result["id"]?.string)
    XCTAssertFalse(text.contains("Herdway"))
    let line = try XCTUnwrap(connection.pickupLine())
    XCTAssertLessThanOrEqual(line.text.utf16.count, 250)
    XCTAssertTrue(line.text.contains("memopier writer enable"))
  }
}
