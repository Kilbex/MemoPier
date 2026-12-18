import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

/// Plan 31 MP-99: unknown coverage is never presented as an exact zero.
extension WorkNoteTests {
  func testFileCountConfidenceAcrossEveryDeliverySurface() throws {
    let cases: [(files: Int?, total: Int?, incomplete: Bool, phrase: String)] = [
      (3, 3, false, "3 files changed"), (0, 0, false, "0 files changed"),
      (3, nil, false, "3 files changed"), (0, nil, false, "0 files changed"),
      (nil, 3, false, "3 files changed"), (nil, 0, false, "0 files changed"),
      (3, 8, true, "8 or more files changed"), (3, nil, true, "3 or more files changed"),
      (0, 0, true, "changed files not read"), (nil, nil, false, "changed files not read"),
      (nil, nil, true, "changed files not read")
    ]
    for (index, item) in cases.enumerated() {
      var raw = ended("coverage-\(index)", agent: "antigravity", minutesAgo: 5, reply: "Completed fixture.", files: item.files ?? 0).object!
      raw["files_incomplete"] = .bool(item.incomplete)
      raw["branch"] = .string("master")
      var note = try WorkNote.validate(.object(raw), root: "/fixture", now: time)
      // Simulate retained notes that lack a total: current validation adds one for lists.
      var fields = note.fields.object!
      fields["files_total"] = item.total.map { .number(Double($0)) }
      if item.files == nil { fields["files"] = nil }
      note.fields = .object(fields)
      for actor in ["codex", "antigravity"] {
        let startup = WorkNoteText.startup(note, project: nil, now: time, actor: actor).text
        XCTAssertTrue(startup.contains(item.phrase), startup)
        XCTAssertTrue(startup.hasSuffix(AgentSurface.pickupMarker))
        let orientation = WorkNoteText.appOrientation(note, project: nil, now: time, actor: actor)
        XCTAssertTrue(orientation.contains(item.phrase), orientation)
        XCTAssertLessThanOrEqual(orientation.utf16.count, 600)
      }
      let list = WorkNoteText.list([note], after: [], now: time)
      XCTAssertTrue(list.text.contains(" · " + item.phrase + " · "), list.text)
      XCTAssertEqual(list.rowsFilesUnknown, item.incomplete || (item.files == nil && item.total == nil) ? 1 : 0)
      let full = WorkNoteText.format(note, project: "fixture", recent: [], now: time).text
      let parsed = AgentSurface.parsePickupText(full)
      XCTAssertEqual(parsed.note, note.id)
      XCTAssertFalse(parsed.stale)
      XCTAssertFalse(parsed.empty)
      if item.phrase == "changed files not read" {
        XCTAssertTrue(full.contains("Files it changed: not read from that session's records."), full)
        XCTAssertFalse(full.contains("0 files changed"))
      } else if item.incomplete {
        XCTAssertTrue(full.contains("File coverage is incomplete; these are a minimum."))
      }
    }
  }

  func testCrossFiledMinimumAndLongStartupBounds() throws {
    var raw = ended("nested", agent: "antigravity", minutesAgo: 5, files: 3).object!
    raw["files_incomplete"] = .bool(true)
    raw["filed_as"] = .string("changed_files_here")
    raw["folder"] = .string("/fixture/" + String(repeating: "source", count: 30))
    raw["branch"] = .string(String(repeating: "branch", count: 15))
    let nested = try WorkNote.validate(.object(raw), root: "/fixture", now: time)
    for actor in ["codex", "antigravity"] {
      for suffix in ["", " Notes stopped 80 min ago; Herdway is not running."] {
        let startup = WorkNoteText.startup(nested, project: String(repeating: "project", count: 40), now: time, actor: actor, suffix: suffix).text
        XCTAssertTrue(startup.contains("changed 3 or more files here"), startup)
        XCTAssertLessThanOrEqual(startup.utf16.count, suffix.isEmpty ? 200 : 250)
        XCTAssertTrue(startup.hasSuffix(AgentSurface.pickupMarker + suffix))
        let orientation = WorkNoteText.appOrientation(nested, project: nil, now: time, actor: actor, suffix: suffix)
        XCTAssertTrue(orientation.contains("changed 3 or more files here"), orientation)
        XCTAssertLessThanOrEqual(orientation.utf16.count, 600)
      }
    }
    let full = WorkNoteText.format(nested, project: "fixture", recent: [], now: time).text
    XCTAssertTrue(full.contains("changed 3 or more files in this folder."))
    XCTAssertEqual(AgentSurface.parsePickupText(full).note, nested.id)
    raw["filed_as"] = .string("started_here")
    raw["files"] = .array([]); raw["files_total"] = .number(0)
    let unknown = try WorkNote.validate(.object(raw), root: "/fixture", now: time)
    for actor in ["codex", "antigravity"] {
      let line = WorkNoteText.startup(unknown, project: String(repeating: "project", count: 40), now: time, actor: actor).text
      XCTAssertLessThanOrEqual(line.utf16.count, 200)
      XCTAssertTrue(line.contains("changed files not read"), line)
    }
  }

  func testExpiredNotesStayOutOfLongWindowFileCountsBetweenPuts() throws {
    let (repo, manager, _) = try setup()
    var raw = ended("unread", minutesAgo: 5, files: 0).object!
    raw["files_incomplete"] = .bool(true)
    _ = try put(manager, repo, .object(raw))
    let status = try manager.workNotesStatus(days: 90, now: time + 15 * 86400)
    XCTAssertEqual(status["stored"], .number(0))
    XCTAssertEqual(status["notes_files_unknown_by_agent"]?["codex"], .number(0))
    XCTAssertEqual(status["puts"], .number(1), "audit events still cover the requested 90 days")
  }

  func testUnreadFourMinuteSessionIsChosenListedAndCounted() throws {
    let (repo, manager, project) = try setup()
    let finished = try put(manager, repo, ended("finished", minutesAgo: 30))
    var raw = ended("unread", agent: "antigravity", minutesAgo: 5, kind: "usageLimit", lasted: 240, files: 0).object!
    raw["files_incomplete"] = .bool(true)
    let unread = try put(manager, repo, .object(raw))
    let receiver = connection(project, actor: "codex")
    let startup = try XCTUnwrap(receiver.pickupLine())
    XCTAssertEqual(startup.note, unread)
    XCTAssertTrue(startup.text.contains("changed files not read"), startup.text)
    receiver.recordNoteStartup(startup)
    XCTAssertEqual(AgentSurface.parsePickupText(try receiver.pickup()).note, unread)
    let text = try receiver.pickup(session: finished)
    XCTAssertEqual(rows(text).map(\.id), [unread])
    XCTAssertTrue(text.contains(" · changed files not read · stopped on a usage limit"))
    let db = try XCTUnwrap(manager.notesDatabase())
    XCTAssertEqual(try db.run("SELECT json_extract(json,'$.detail.files_known') n FROM audit WHERE json_extract(json,'$.operation')='worknote.startup' ORDER BY sequence DESC LIMIT 1").first?["n"], "0")
    XCTAssertEqual(try db.run("SELECT json_extract(json,'$.detail.rows_files_unknown') n FROM audit WHERE json_extract(json,'$.operation')='read.pickup' ORDER BY sequence DESC LIMIT 1").first?["n"], "1")
    // Missing fields, a minimum, known zero, and an old unknown in the retained window.
    var absent = ended("absent", minutesAgo: 10).object!
    absent["files"] = nil; absent["files_total"] = nil
    _ = try put(manager, repo, .object(absent))
    var minimum = ended("minimum", minutesAgo: 15, files: 3).object!
    minimum["files_incomplete"] = .bool(true)
    _ = try put(manager, repo, .object(minimum))
    _ = try put(manager, repo, ended("zero", minutesAgo: 20, files: 0))
    absent["session"] = .object(["agent": .string("claude-code"), "id": .string("old-unknown")])
    absent["started"] = .number(time - 3 * 86400 - 300)
    absent["last_record"] = .number(time - 3 * 86400)
    _ = try put(manager, repo, .object(absent))
    let status = try manager.workNotesStatus(days: 1, now: Date().timeIntervalSince1970 + 1)
    XCTAssertEqual(status["notes_files_unknown_by_agent"], .object(["codex": .number(2), "antigravity": .number(1), "claude-code": .number(0)]))
    XCTAssertEqual(status["rows_files_unknown"], .number(1))
  }
}
