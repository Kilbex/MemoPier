import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class WriterSetupTests: FixtureTest {
  private func launcher() throws -> String {
    let binary = try executable("test path's bin")
    let writer = URL(fileURLWithPath: binary).deletingLastPathComponent().appendingPathComponent("memopier-writer")
    try IO.atomic(Data("#!/bin/sh\nexit 0\n".utf8), to: writer, mode: 0o755)
    return binary
  }

  func testWriterReviewUndoAndModeTransitions() throws {
    let manager = ProjectManager(locations: locations)
    let reader = ProjectManager(locations: locations, inspectionOnly: true)
    let binary = try launcher()
    let claude = locations.user(".claude/settings.json")
    let codex = locations.user(".codex/hooks.json")
    let app = locations.user(".gemini/config/hooks.json")
    let plist = locations.user("Library/LaunchAgents/io.memopier.writer.plist")
    let original = #"{"hooks": {"Stop": [{"hooks": [{"type":"command", "command":"keep me"}]}]}, "keep": true}"#
    try write(claude, original)
    try write(app, #"{"memopier-brief":{"SessionStart":[]}}"#)
    let appBefore = try IO.read(app)
    func preview(_ mode: String?) throws -> WriterPlan {
      try reader.previewWriter(mode: mode, agents: AgentHost.allCases, binary: binary)
    }
    let hooks = try preview("hooks")
    XCTAssertTrue(hooks.preview.contains("SessionEnd"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.directory.path))
    let first = try XCTUnwrap(manager.applyWriter(hooks))
    XCTAssertEqual(manager.standaloneWriterHosts(), Set(AgentHost.allCases))
    XCTAssertEqual(manager.standaloneWriterMode(), "hooks")
    XCTAssertEqual(try SettingsJSON.value(IO.read(claude))["hooks"]?["Stop"]?.array?.count, 2)
    XCTAssertTrue(try IO.text(app).contains("memopier-brief"))
    XCTAssertFalse(try preview("hooks").hasChanges)
    XCTAssertNil(try IO.existing(plist))
    let second = try XCTUnwrap(manager.applyWriter(preview("daemon")))
    let job = try XCTUnwrap(PropertyListSerialization.propertyList(from: IO.read(plist), format: nil) as? [String: Any])
    XCTAssertEqual((job["ProgramArguments"] as? [String])?.last, "watch")
    let third = try XCTUnwrap(manager.applyWriter(preview(nil)))
    XCTAssertNil(manager.standaloneWriterMode())
    XCTAssertNil(try IO.existing(plist))
    XCTAssertTrue(try IO.text(claude).contains("keep me"))
    XCTAssertFalse(try IO.text(claude).contains("memopier-writer"))
    try manager.undoWriter(third)
    XCTAssertEqual(manager.standaloneWriterMode(), "daemon")
    try manager.undoWriter(second)
    XCTAssertNil(try IO.existing(plist))
    try manager.undoWriter(first)
    XCTAssertNil(try IO.existing(codex))
    XCTAssertEqual(try IO.text(claude), original)
    XCTAssertEqual(try IO.read(app), appBefore)
    XCTAssertNil(try IO.existing(manager.writerSettingsFile))
  }

  func testForeignOrChangedWriterCannotBeOverwritten() throws {
    let manager = ProjectManager(locations: locations)
    let binary = try launcher()
    let file = locations.user(".gemini/config/hooks.json")
    func preview(_ mode: String?) throws -> WriterPlan {
      try manager.previewWriter(mode: mode, agents: [.antigravity], binary: binary)
    }
    let stale = try preview("hooks")
    try write(file, "{}\n")
    XCTAssertThrowsError(try manager.applyWriter(stale))
    let receipt = try XCTUnwrap(manager.applyWriter(preview("hooks")))
    let foreign = #"{"memopier-writer":{"Stop":[{"command":"user edit"}]}}"#
    try write(file, foreign)
    XCTAssertThrowsError(try preview("hooks"))
    XCTAssertThrowsError(try preview(nil))
    XCTAssertThrowsError(try manager.undoWriter(receipt))
    XCTAssertEqual(try IO.text(file), foreign)
  }

  func testInterruptedSetupReportsRecoverableReceipt() throws {
    let manager = ProjectManager(locations: locations)
    // The first write makes the second path's parent a regular file.
    let first = locations.user("first")
    let second = first.appendingPathComponent("second")
    let changes = try [first, second].map { try FileChange($0, after: Data("sample".utf8)) }
    do {
      _ = try manager.applySetup(changes, reason: "MemoPier automatic Work Notes",
        command: ["writer", "enable"], undo: "writer undo")
      XCTFail("Expected partial setup to fail")
    } catch let failure as MemoryAPIError {
      let receipt = try XCTUnwrap(failure.details?["receipt"]?.string)
      XCTAssertTrue(failure.message.contains("memopier writer undo --undo " + receipt))
      try manager.undoWriter(receipt)
    }
    XCTAssertNil(try IO.existing(first))
  }
}
