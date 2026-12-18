import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class DemoCommandTests: FixtureTest {
  func testRealStdioDemoViaSymlinkIgnoresCallerState() throws {
    let bin = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let link = root.appendingPathComponent("memopier")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: bin.appendingPathComponent("memopier"))
    let fake = root.appendingPathComponent("untouched")
    let demoCache = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Caches/MemoPierDemoTest-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: demoCache) }
    let result = try Run.command(link.path, ["demo", "--json"], timeout: 45, outputLimit: 32 << 10,
      environment: ["PATH": "/nonexistent", "MEMOPIER_HOME": fake.path, "MEMOPIER_DATA": fake.path,
                    "MEMOPIER_DEMO_CACHE": demoCache.path,
                    "CLAUDE_CONFIG_DIR": fake.path, "CODEX_HOME": fake.path, "GIT_DIR": fake.path], directory: root)
    XCTAssertEqual(result.status, 0)
    let response = try JSONDecoder().decode(MemoryJSON.self, from: Data(result.output.utf8))
    XCTAssertEqual(response["removed"], .bool(true))
    XCTAssertFalse(FileManager.default.fileExists(atPath: demoCache.path))
    let steps = try XCTUnwrap(response["steps"]?.array)
    XCTAssertEqual(steps.count, 5)
    XCTAssertTrue(steps.allSatisfy { $0["ok"] == .bool(true) })
    XCTAssertTrue(steps[2]["assertions"]?.array?.contains(.string("unsafe_content")) == true)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fake.path))
    XCTAssertFalse(result.output.contains("sk-demo"))
  }
}
