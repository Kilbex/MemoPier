import Foundation
import XCTest
@testable import MemoPierKit

final class MemoPierLocalizationTests: XCTestCase {
  func testLanguageParsingAndPrecedence() {
    XCTAssertEqual(MemoPierLanguage.parse("en"), .en)
    XCTAssertEqual(MemoPierLanguage.parse("zh"), .zhHans)
    XCTAssertEqual(MemoPierLanguage.parse("zh_CN.UTF-8"), .zhHans)
    XCTAssertEqual(MemoPierLanguage.parse("zh-TW"), .zhHant)
    XCTAssertEqual(MemoPierLanguage.parse("ja_JP.UTF-8"), .ja)
    XCTAssertEqual(MemoPierLanguage.parse("ko_KR.UTF-8"), .ko)
    XCTAssertEqual(MemoPierLanguage.parse("es"), .es)
    XCTAssertEqual(MemoPierLanguage.parse("fr"), .fr)
    XCTAssertEqual(MemoPierLanguage.parse("de"), .de)
    XCTAssertEqual(MemoPierLanguage.parse("C.UTF-8"), .en)
    XCTAssertNil(MemoPierLanguage.parse("unknown-xx"))

    XCTAssertEqual(
      MemoPierLanguage.resolve(explicit: "ja", environment: ["MEMOPIER_LANG": "ko"], preferredLanguages: ["de"]),
      .ja
    )
    XCTAssertEqual(
      MemoPierLanguage.resolve(environment: ["MEMOPIER_LANG": "zh-TW", "LANG": "fr_FR.UTF-8"], preferredLanguages: ["es"]),
      .zhHant
    )
    XCTAssertEqual(
      MemoPierLanguage.resolve(environment: ["LC_ALL": "C.UTF-8"], preferredLanguages: ["ja-JP"]),
      .en
    )
  }

  func testCatalogCompletenessAndLocalizedHelp() {
    let englishKeys = Set(MemoPierL10nCatalog.tables[.en]?.keys.map { $0 } ?? [])
    XCTAssertFalse(englishKeys.isEmpty)
    for lang in MemoPierLanguage.allCases {
      let table = MemoPierL10nCatalog.tables[lang] ?? [:]
      XCTAssertEqual(Set(table.keys), englishKeys, "Key mismatch for \(lang.rawValue)")
      for (key, value) in table {
        XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty value for \(lang.rawValue): \(key)")
      }
    }
    MemoPierLocalization.withLanguage(.zhHans) {
      XCTAssertTrue(Command.help.contains("面向编程智能体的本地项目记忆"))
      XCTAssertEqual(MemoPierLocalization.string("Healthy"), "健康")
    }
    MemoPierLocalization.withLanguage(.ja) {
      XCTAssertTrue(Command.help.contains("エージェント可読メモリ"))
      XCTAssertEqual(MemoPierLocalization.string("Healthy"), "正常")
    }
    MemoPierLocalization.withLanguage(.ko) {
      XCTAssertTrue(Command.help.contains("로컬 프로젝트 메모리"))
      XCTAssertEqual(MemoPierLocalization.string("Healthy"), "정상")
    }
  }

  func testCJKDisplayWidthAndColumnPadding() {
    XCTAssertEqual(MemoPierLocalization.displayWidth("项目记忆"), 8)
    XCTAssertEqual(MemoPierLocalization.displayWidth(MemoPierLocalization.padColumn("项目记忆", minWidth: 22)), 22)
    XCTAssertEqual(SetupLanguage.parse("zh-Hans"), .zh)
    XCTAssertEqual(SetupLanguage.parse("en"), .en)
  }
}
