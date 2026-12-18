import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class StandaloneInstallTests: FixtureTest {
  private let fm = FileManager.default
  private var products: URL { Bundle(for: Self.self).bundleURL.deletingLastPathComponent() }
  private var source: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  func testInstallerLeavesSettingsAloneAndVerifiesDownloadsBeforeExtraction() throws {
    // Stage test products instead of nesting a release build inside an active SwiftPM test.
    let staging = root.appendingPathComponent("source")
    let payload = staging.appendingPathComponent(".build/release")
    let tools = staging.appendingPathComponent("tools")
    let prefix = root.appendingPathComponent("local install")
    try IO.mkdir(payload)
    try IO.mkdir(tools)
    for name in ["memopier", "memopier-writer", Resources.bundleName] {
      try fm.copyItem(at: products.appendingPathComponent(name), to: payload.appendingPathComponent(name))
    }
    for name in ["tools/install.sh", "tools/install-standalone.sh", "LICENSE", "NOTICE"] {
      try fm.copyItem(at: source.appendingPathComponent(name), to: staging.appendingPathComponent(name))
    }
    try write(tools.appendingPathComponent("build.sh"), "exit 0\n")
    let settings = [".claude/settings.json", ".claude.json", ".codex/config.toml", ".gemini/config/hooks.json"]
    for name in settings { try write(locations.user(name), "owner data") }
    var env = [
      "HOME": locations.home.path, "MEMOPIER_HOME": locations.home.path, "MEMOPIER_PREFIX": prefix.path,
      "MEMOPIER_REPOSITORY": "example/MemoPier", "PATH": tools.path + ":/usr/bin:/bin",
    ]
    func run(_ args: [String]) throws -> Run.Result {
      try Run.command("/bin/sh", args, timeout: 30, outputLimit: 16384, environment: env, directory: staging)
    }
    let result = try run(["tools/install.sh"])
    XCTAssertEqual(result.status, 0)
    XCTAssertTrue(result.output.contains("export PATH="))
    for name in ["memopier", "memopier-writer"] {
      let link = prefix.appendingPathComponent("bin/" + name)
      XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), "../libexec/memopier/" + name)
    }
    env["PATH"] = prefix.path + "/bin:" + (env["PATH"] ?? "")
    let upgrade = try run(["tools/install-standalone.sh", "--from-source"])
    XCTAssertEqual(upgrade.status, 0)
    XCTAssertFalse(upgrade.output.contains("export PATH="))
    // Both downloads are deliberately invalid. A failed checksum must not even invoke tar.
    let fakeCurl = """
      #!/bin/sh
      while [ "$#" -gt 0 ] && [ "$1" != --output ]; do shift; done
      printf 'invalid checksum or archive' > "$2"
      """
    try IO.atomic(Data(fakeCurl.utf8), to: tools.appendingPathComponent("curl"), mode: 0o755)
    try IO.atomic(Data("#!/bin/sh\ntouch extracted\nexit 1\n".utf8), to: tools.appendingPathComponent("tar"), mode: 0o755)
    XCTAssertNotEqual(try run(["tools/install-standalone.sh", "--from-release", "0.4.0"]).status, 0)
    XCTAssertFalse(fm.fileExists(atPath: staging.appendingPathComponent("extracted").path))
    XCTAssertEqual(try run(["-c", "memopier --version"]).status, 0)
    for name in settings { XCTAssertEqual(try IO.text(locations.user(name)), "owner data") }
    XCTAssertFalse(fm.fileExists(atPath: locations.user(".codex/hooks.json").path))
    XCTAssertFalse(fm.fileExists(atPath: locations.user(".gemini/config/mcp_config.json").path))
  }

  // Run a separate process for each layout, so a cached Bundle cannot mask a bad installation.
  func testRelocatedCLIUsesTheSameBundleForRulesAndBothTokenizers() throws {
    let built = try XCTUnwrap(Wire.resourceBundle()?.bundleURL)
    XCTAssertEqual(Resources.bundle?.bundleURL, built)
    let libexec = root.appendingPathComponent("install/libexec")
    let link = root.appendingPathComponent("install/bin/memopier")
    try IO.mkdir(libexec)
    try IO.mkdir(link.deletingLastPathComponent())
    try fm.copyItem(at: products.appendingPathComponent("memopier"),
                    to: libexec.appendingPathComponent("memopier"))
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../libexec/memopier")
    let environment = ["HOME": locations.home.path, "MEMOPIER_HOME": locations.home.path, "PATH": root.path]
    func verify() throws -> Run.Result {
      try Run.command(link.path, ["verify-resources"], timeout: 10, outputLimit: 4096,
                      environment: environment, directory: root)
    }
    // A bundle in an arbitrary working directory must never satisfy the verifier.
    try fm.copyItem(at: built, to: root.appendingPathComponent(Resources.bundleName))
    XCTAssertNotEqual(try verify().status, 0)
    for location in ["libexec", "Resources", "share/memopier"] {
      let directory = root.appendingPathComponent("install/" + location)
      try IO.mkdir(directory)
      let bundle = directory.appendingPathComponent(Resources.bundleName)
      try fm.copyItem(at: built, to: bundle)
      let result = try verify()
      XCTAssertEqual(result.status, 0, location)
      let report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
      XCTAssertEqual(report["tokenizer_counts"] as? [Int], [9, 7])
      XCTAssertEqual(report["secret_rules"] as? Int, TextSafety.addedSecretRuleCount)
      XCTAssertGreaterThan(TextSafety.addedSecretRuleCount, 0)
      let rules = try XCTUnwrap(Bundle(url: bundle)?.url(
        forResource: "secret-rules", withExtension: "json", subdirectory: "RuleResources"))
      try write(rules, "[]")
      XCTAssertNotEqual(try verify().status, 0)
      try fm.removeItem(at: bundle)
    }
  }

  func testStableLauncherSurvivesHomebrewUpgradeAndRejectsOtherTargets() throws {
    let bin = root.appendingPathComponent("opt/homebrew/bin")
    let symlink = bin.appendingPathComponent("memopier")
    let first = try executable("opt/homebrew/Cellar/memopier/0.3.0/libexec")
    let second = try executable("opt/homebrew/Cellar/memopier/0.4.0/libexec")
    try IO.mkdir(bin)
    try fm.createSymbolicLink(atPath: symlink.path, withDestinationPath: first)
    func path(_ executable: String, argv0: String = "memopier") -> String {
      LauncherPath.preferred(argv0: argv0, executableURL: URL(fileURLWithPath: executable),
                             path: bin.path, stableDirectories: [bin.path])
    }
    XCTAssertTrue(LauncherPath.stableDirectories.contains("/opt/homebrew/bin"))
    XCTAssertEqual(path(first), symlink.path)
    XCTAssertEqual(path(first, argv0: symlink.path), symlink.path)
    XCTAssertEqual(path(second), second)
    XCTAssertEqual(LauncherPath.preferred(argv0: symlink.path, executableURL: URL(fileURLWithPath: first)), first)

    let manager = ProjectManager(locations: locations)
    for agent in AgentHost.allCases {
      let plan = try manager.previewConnection(agent: agent, binary: path(first), digestHook: agent != .claudeCode)
      XCTAssertTrue(plan.preview.contains(symlink.path))
      XCTAssertFalse(plan.preview.contains("/Cellar/"))
      XCTAssertNotNil(try manager.applyConnection(plan))
    }
    try fm.removeItem(at: symlink)
    try fm.removeItem(atPath: first)
    try fm.createSymbolicLink(atPath: symlink.path, withDestinationPath: second)
    XCTAssertEqual(path(second), symlink.path)
    for agent in AgentHost.allCases {
      XCTAssertEqual(AgentConfiguration.classify(command: path(second), args: AgentConfiguration.arguments(agent),
                                                 agent: agent, project: "auto"), "configured")
      XCTAssertFalse(try manager.previewConnection(agent: agent, binary: path(second),
                                                  digestHook: agent != .claudeCode).hasChanges)
    }
    let fingerprint = AgentConfiguration.fingerprint(.codex, locations: locations, project: nil)
    try fm.removeItem(atPath: second)
    XCTAssertNil(LauncherPath.executable(named: "memopier", path: bin.path))
    XCTAssertNotEqual(fingerprint, AgentConfiguration.fingerprint(.codex, locations: locations, project: nil))
    XCTAssertEqual(AgentConfiguration.classify(command: symlink.path, args: AgentConfiguration.arguments(.codex),
                                               agent: .codex, project: "auto"), "unusable")
  }
}
