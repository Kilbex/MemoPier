import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class ProjectIncludeNameTests: FixtureTest {
  func testValidationDefaultCutCollisionAndExplicitOwnerRoundTrip() throws {
    let manager = ProjectManager(locations: locations)
    let root = try repository("names")
    let own = try manager.setEnabled(manager.register(root: root.path).id, enabled: true)
    let a = try repository("names/abcdefghijklmnop-alpha"), b = try repository("names/abcdefghijklmnop-beta")
    let first = try manager.setEnabled(manager.register(root: a.path).id, enabled: true)
    let second = try manager.setEnabled(manager.register(root: b.path).id, enabled: true)
    let configured = try manager.setIncludes(own.id, members: [first.id, second.id])
    var names = try ProjectIncludeNames.resolve(configured, projects: manager.registeredProjects())
    XCTAssertEqual(names[first.id], "abcdefghijklmnop")
    XCTAssertEqual(names[second.id], "abcdefghijklmn-2")
    let renamed = try manager.include(own.id, member: first.id, name: "Engine-甲")
    XCTAssertGreaterThan(renamed.generation, configured.generation)
    XCTAssertEqual(try manager.include(own.id, member: first.id, name: "Engine-甲").generation, renamed.generation)
    names = try ProjectIncludeNames.resolve(renamed, projects: manager.registeredProjects())
    XCTAssertEqual(names[first.id], "Engine-甲")
    let inspect = try manager.inspect(own.id)
    let included = inspect["projects"]?.array?.first?["included"]?.array ?? []
    XCTAssertEqual(included.first?["name"], .string("Engine-甲"))
    XCTAssertEqual(included.first?["root"], .string(first.root))
    let agent = MemoryConnection(locations: locations, path: root.path, actor: "codex", project: own.id, profile: .agent)
    let tools = try agent.agentToolDefinitions()
    let remember = tools.array!.first { $0["name"] == .string("remember") }!
    XCTAssertTrue(remember["inputSchema"]?["properties"]?["project"]?["enum"]?.array?.contains(.string("Engine-甲")) == true)
    XCTAssertTrue(try agent.startupText()!.contains("Engine-甲"))
    let result = agent.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("The fixture exporter uses atomic replacement."), "kind": .string("procedure"), "evidence": .string("Verified synthetic fixture."), "project": .string("Engine-甲")]))
    XCTAssertTrue(result.ok)
    XCTAssertTrue(agent.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("exporter atomic replacement")])).result?["text"]?.string?.contains("Engine-甲") == true)
    for invalid in ["", String(repeating: "a", count: 17), "two words", "escape/part", "secret\nline", "hidden\u{200b}", "a\u{200d}", "a\u{200c}", "a\u{fe0f}", "a\u{034f}"] {
      XCTAssertFalse(ProjectIncludeNames.valid(invalid))
      XCTAssertThrowsError(try manager.include(own.id, member: second.id, name: invalid))
    }
    XCTAssertEqual(ProjectIncludeNames.base("/fixture/a\u{200d}b\u{fe0f}"), "ab")
    let marked = "a" + String(repeating: "\u{0301}", count: 300)
    XCTAssertFalse(ProjectIncludeNames.valid(marked))
    XCTAssertFalse(ProjectIncludeNames.valid(String(repeating: "\u{1100}", count: 300)))
    XCTAssertTrue(ProjectIncludeNames.valid("Mémoires-甲"))
    XCTAssertEqual(ProjectIncludeNames.base("/fixture/" + marked), "á")
    XCTAssertLessThanOrEqual(ProjectIncludeNames.base("/fixture/" + String(repeating: "\u{1100}", count: 300)).utf16.count, 32)
    XCTAssertThrowsError(try manager.include(own.id, member: second.id, name: "engine-甲"))
    XCTAssertThrowsError(try manager.include(own.id, member: second.id, name: "names"))
    for label in [".", ".."] {
      XCTAssertTrue(ProjectIncludeNames.valid(label))
      XCTAssertEqual(ProjectIncludeNames.label(label), label)
      let changed = try manager.include(own.id, member: first.id, name: label)
      XCTAssertEqual(try ProjectIncludeNames.resolve(changed, projects: manager.registeredProjects())[first.id], label)
    }
    let removed = try manager.include(own.id, member: first.id, remove: true)
    XCTAssertNil(removed.includeNames?[first.id])
  }
}
