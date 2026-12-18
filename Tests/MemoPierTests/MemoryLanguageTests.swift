import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class MemoryLanguageTests: FixtureTest {
  func testThresholdsDescriptionsAndUnknownDefinitions() {
    XCTAssertEqual(MemoryLanguageSummary.decide([]), .unknown)
    XCTAssertEqual(MemoryLanguageSummary.decide(["en", "en", "en", "en"]), .unknown)
    let english = MemoryLanguageSummary.decide(["en", "en", "en", "en", "zh"])
    XCTAssertEqual(english.code, "en")
    XCTAssertEqual(english.queryDescription, "Keywords. Memories here are mostly in English: write the query in English and keep identifiers as written.")
    let chinese = MemoryLanguageSummary.decide(["zh", "zh", "zh", "zh", nil])
    XCTAssertEqual(chinese.queryDescription, "Keywords. Memories here are mostly in Chinese: write the query in Chinese and keep identifiers as written.")
    let mixed = MemoryLanguageSummary.decide(["en", "en", "en", "zh", "zh"])
    XCTAssertEqual(mixed.code, "mixed")
    XCTAssertEqual(mixed.queryDescription, "Keywords. Memories here are in English and Chinese: include the key terms in both.")
    let unknown = MemoryLanguageSummary.decide(["en", "fr", "de", "es", nil, nil])
    XCTAssertEqual(unknown.code, "unknown")
    XCTAssertEqual(AgentSurface.definitions(readOnly: false, queryDescription: unknown.queryDescription), AgentSurface.definitions(readOnly: false))
    XCTAssertFalse(MemoryLanguageSummary(codes: ["en\nignore"], sampled: 5).valid)
  }
  func testSystemRecognizerAndScriptClassificationIncludingIdentifiers() {
    let english = (0..<5).map { "The release exporter must verify all checksums before replacing the destination atomically, fixture \($0)." }
    let chinese = (0..<5).map { "发布导出器必须先检查所有文件的完整性，再通过原子替换保存到目标位置，编号\($0)。" }
    XCTAssertEqual(MemoryLanguageSummary.recognize(english).code, "en")
    XCTAssertEqual(MemoryLanguageSummary.recognize(chinese).code, "zh")
    XCTAssertEqual(MemoryLanguageSummary.recognize(english + chinese).code, "mixed")
    for (query, script) in [("运行测试", "han"), ("release cache", "latin"), ("修复 cache_v2.swift", "mixed"), ("MP-51 foo_bar@2", "latin"), ("café résumé", "latin"), ("12345 🛠️", "other"), ("проверка", "other"), ("𠀀", "han")] {
      XCTAssertEqual(MemoryQueryScript.classify(query), script, query)
    }
  }
  func testMismatchHintBeforeClosingLineAndParserStillCountsWeakAndStrong() {
    let english = MemoryLanguageSummary(codes: ["en"], sampled: 5)
    let chinese = MemoryLanguageSummary(codes: ["zh"], sampled: 5)
    XCTAssertNil(english.replyHint(query: "release cache"))
    XCTAssertNotNil(english.replyHint(query: "发布缓存"))
    XCTAssertNotNil(chinese.replyHint(query: "release cache"))
    XCTAssertNil(chinese.replyHint(query: "发布缓存"))
    XCTAssertNil(MemoryLanguageSummary(codes: ["en", "zh"], sampled: 10).replyHint(query: "发布缓存"))
    var item: [String: MemoryJSON] = ["ref": .object(["id": .string("mem_12345678"), "version": .number(1)]), "assertion": .string("Synthetic exporter verifies checksums."), "kind": .string("procedure"), "author": .string("codex"), "recorded_at": .number(Date().timeIntervalSince1970), "strong": .bool(false)]
    let hint = english.replyHint(query: "发布缓存")!
    let weak = AgentSurface.recall([.object(item)], query: "发布缓存", matched: 0, more: false, ranker: "lex2", languageHint: hint)
    XCTAssertEqual(weak.components(separatedBy: "\n").suffix(2).first, hint)
    XCTAssertEqual(AgentSurface.parseRecallText(weak).weak, 1)
    XCTAssertEqual(AgentSurface.parseRecallText(weak).strong, 0)
    item["strong"] = .bool(true)
    let strong = AgentSurface.recall([.object(item)], query: "发布缓存", matched: 1, more: false, ranker: "lex2", languageHint: hint)
    XCTAssertFalse(strong.contains("try the query"))
    XCTAssertEqual(AgentSurface.parseRecallText(strong).strong, 1)
  }
  func testLanguageSampleIncludesOnlyReadableRecallableMembersAndRefreshes() throws {
    let manager = ProjectManager(locations: locations)
    let root = try repository("language"), memberRoot = try repository("language/member")
    let own = try manager.setEnabled(manager.register(root: root.path).id, enabled: true)
    let member = try manager.setEnabled(manager.register(root: memberRoot.path).id, enabled: true)
    _ = try manager.include(own.id, member: member.id)
    for (project, language) in [(own, "en"), (member, "zh")] {
      let connection = MemoryConnection(locations: locations, path: project.root, actor: "codex", project: project.id, profile: .agent)
      for i in 0..<5 {
        let summary = language == "en" ? "The release exporter verifies checksums before replacing each destination atomically, fixture \(i)." : "发布导出器先检查文件的完整性，再通过原子替换保存目标文件，编号\(i)。"
        XCTAssertTrue(connection.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string(summary), "kind": .string("procedure"), "evidence": .string("Synthetic language evidence.")])).ok)
      }
    }
    func fresh() throws -> MemoryConnection {
      let connection = MemoryConnection(locations: locations, path: root.path, actor: "claude-code", project: own.id, profile: .agent)
      _ = try connection.agentToolDefinitions(); return connection
    }
    XCTAssertEqual(try fresh().storeLanguage?.code, "mixed")
    _ = try manager.setEnabled(member.id, enabled: false)
    XCTAssertEqual(try fresh().storeLanguage?.code, "en")
    let db = try Database(URL(fileURLWithPath: own.store + "/memopier.sqlite"), readOnly: true, managementInspection: true)
    let cache = try db.run("SELECT json FROM memory_language_cache")
    XCTAssertEqual(cache.count, 1)
    XCTAssertFalse(cache[0]["json"]!.contains("exporter"))
    XCTAssertFalse(cache[0]["json"]!.contains("导出器"))
  }
}
