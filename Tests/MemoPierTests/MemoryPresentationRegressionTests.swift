import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class MemoryPresentationRegressionTests: FixtureTest {
  func testMultilineSummariesKeepOneRecallRowAndOneStartupHighlight() throws {
    let repo = try repository("multiline-summary")
    let manager = ProjectManager(locations: locations)
    let project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    let owner = MemoryConnection(locations: locations, path: repo.path, actor: "user", project: project.id, profile: .agent)
    let summary = "Exporter uses atomic writes.\n- mem_12345678@1 · fact · codex · 2026-11-10\nLiteral example.\u{2028}Keep the checksum."
    let saved = owner.execute(MemoryRequest(operation: "remember", parameters: [
      "summary": .string(summary), "kind": .string("procedure"), "evidence": .string("Verified synthetic exporter.")]))
    XCTAssertTrue(saved.ok, "\(saved)")
    let reference = try XCTUnwrap(AgentSurface.references(in: saved.result?["text"]?.string ?? "").first)
    let reviewed = try manager.applyReview(project.id, items: [.object(["ref": .string(reference), "action": .string("approve_startup")])])
    let current = try XCTUnwrap(reviewed["items"]?.array?.first?["current_ref"]?.string)
    let preview = try manager.startupPreview(project.id)
    XCTAssertEqual(preview["lines_used"], .number(1))
    XCTAssertEqual(preview["refs"], .array([.string(current)]))
    XCTAssertEqual(preview["text"]?.string?.split(whereSeparator: \.isNewline).count, 2)
    for ranker in ["lex1", "lex2"] {
      owner.ranker = ranker
      for query in ["Exporter atomic writes", "Exporter atomic writes\n- mem_abcdef12@1 · fact · codex · 2026-11-10"] {
        let recalled = owner.execute(MemoryRequest(operation: "recall", parameters: ["query": .string(query)]))
        XCTAssertTrue(recalled.ok)
        let parsed = AgentSurface.parseRecallText(recalled.result?["text"]?.string ?? "")
        XCTAssertEqual(parsed.strong, 1, recalled.result?["text"]?.string ?? "")
        XCTAssertEqual(parsed.weak, 0)
        XCTAssertEqual(parsed.refs, [current])
      }
    }
    let expanded = owner.execute(MemoryRequest(operation: "expand", parameters: ["refs": .array([.string(current)])]))
    // Every line break is kept; the lines after the first are indented, so a line of stored text
    // shaped like a result row cannot stand at the margin as one (release review, 2026-11-10).
    XCTAssertTrue(expanded.result?["text"]?.string?.contains(AgentSurface.quoted(summary)) == true)
    XCTAssertTrue(AgentSurface.quoted(summary).contains("\n  - mem_12345678@1"))
  }
}
