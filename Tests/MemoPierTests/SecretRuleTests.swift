import Foundation
import XCTest
@testable import MemoPierWire

final class SecretRuleTests: XCTestCase {
  let examples: [(String, String, String)] = [
    ("anthropic-api-key", "sk-ant-api03-" + String(repeating: "a", count: 93) + "AA", "sk-ant-api03-short"),
    ("anthropic-admin-api-key", "sk-ant-admin01-" + String(repeating: "b", count: 93) + "AA", "sk-ant-admin01-short"),
    ("openai-api-key", "sk-proj-" + String(repeating: "a", count: 74) + "T3BlbkFJ" + String(repeating: "b", count: 74), "sk-proj-short"),
    ("gcp-api-key", "AIza" + String(repeating: "a", count: 35), "AIza-short"),
    ("github-fine-grained-pat", "github_pat_" + String(repeating: "a", count: 82), "github_pat_short"),
    ("huggingface-access-token", "hf_" + String(repeating: "a", count: 34), "hf_short"),
    ("huggingface-organization-api-token", "api_org_" + String(repeating: "a", count: 34), "api_org_short"),
    ("jwt", "ey" + String(repeating: "a", count: 18) + ".ey" + String(repeating: "b", count: 18) + "." + String(repeating: "c", count: 12), "eyshort.eyshort.short"),
    ("npm-access-token", "npm_" + String(repeating: "a", count: 36), "npm_short"),
    ("slack-app-token", "xapp-1-ABC-" + String(repeating: "1", count: 3) + "-abc", "xapp-not-a-token"),
    ("slack-bot-token", "xoxb-" + String(repeating: "1234567890-", count: 2) + "abc", "xoxb-short"),
    ("slack-config-access-token", "xoxe.xoxb-1-" + String(repeating: "a", count: 163), "xoxe.xoxb-1-short"),
    ("slack-config-refresh-token", "xoxe-1-" + String(repeating: "a", count: 146), "xoxe-1-short"),
    ("slack-legacy-bot-token", "xoxb-" + String(repeating: "1", count: 8) + "-" + String(repeating: "a", count: 18), "xoxb-short"),
    ("slack-legacy-token", "xoxo-" + String(repeating: "12-", count: 3) + "abcdef", "xoxo-no-token"),
    ("slack-legacy-workspace-token", "xoxa-" + String(repeating: "a", count: 12), "xoxa-a"),
    ("slack-user-token", "xoxp-" + String(repeating: "1234567890-", count: 3) + String(repeating: "a", count: 28), "xoxp-short"),
    ("stripe-access-token", "sk_test_" + String(repeating: "a", count: 24), "sk_test_short"),
  ]
  func testSyntheticProviderRulesAndNearMisses() {
    for (id, positive, negative) in examples {
      XCTAssertTrue(TextSafety.addedSecretMatches(positive).contains(id), id)
      XCTAssertFalse(TextSafety.addedSecretMatches(negative).contains(id), id)
      XCTAssertTrue(TextSafety.secret(positive), id)
      XCTAssertFalse(TextSafety.redact(positive).contains(positive), id)
    }
  }
  func testCountMissingResourceTruncatedKeyAndLineBreakLimit() {
    XCTAssertEqual(TextSafety.redactWithCount("one npm_" + String(repeating: "a", count: 36)).replacements, 1)
    XCTAssertTrue(TextSafety.compileSecretRules(nil).isEmpty)
    XCTAssertTrue(TextSafety.secret("-----BEGIN PRIVATE KEY-----\nunfinished"))
    // Matching tokens split across a line break is deliberately outside the contract.
    XCTAssertFalse(TextSafety.addedSecretMatches("npm_" + String(repeating: "a", count: 18) + "\n" + String(repeating: "a", count: 18)).contains("npm-access-token"))
  }
  func testRE2AsciiClassesDoNotBecomeUnicodeProviderShapes() {
    XCTAssertFalse(TextSafety.addedSecretMatches("AIza" + String(repeating: "中", count: 35)).contains("gcp-api-key"))
    XCTAssertFalse(TextSafety.addedSecretMatches("github_pat_" + String(repeating: "中", count: 82)).contains("github-fine-grained-pat"))
    XCTAssertFalse(TextSafety.addedSecretMatches("xoxb-" + String(repeating: "١", count: 10) + "-" + String(repeating: "٢", count: 10)).contains("slack-bot-token"))
    XCTAssertTrue(TextSafety.addedSecretMatches("中AIza" + String(repeating: "a", count: 35)).contains("gcp-api-key"))
  }
  func testQuotedEnglishWordsArePreserved() {
    for text in ["Rest your eyes", "Look at the eyebrows", "Use hf_embeddings"] {
      XCTAssertEqual(TextSafety.redactQuoted(text).text, text)
    }
    XCTAssertEqual(TextSafety.redactQuoted("Rest your eyes", truncated: true).text, "Rest your eyes")
  }
  func testFourThousandCharactersRedactUnderTwoMillisecondsP95() {
    let sample = String(repeating: "A plain fixture sentence. ", count: 160)
    _ = TextSafety.redact(sample)
    let values = (0..<100).map { _ -> Double in
      let start = DispatchTime.now().uptimeNanoseconds
      _ = TextSafety.redact(sample)
      return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    }.sorted()
    print("SECRET_REDACTION_P95_MS \(values[94])")
    #if DEBUG
    XCTAssertLessThan(values[94], 10)
    #else
    XCTAssertLessThan(values[94], 2)
    #endif
  }
}
