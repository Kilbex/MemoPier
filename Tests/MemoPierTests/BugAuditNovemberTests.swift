import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class MemoryExpiryAuditTests: AgentMemoryFixture {
  func testConsolidationPreservesEarliestSourceExpiry() throws {
    let expiry = Date().timeIntervalSince1970 + 3600
    let first = try approved("Temporary build procedure", extra: ["expires_at": .number(expiry)])
    let second = try approved(
      "Later build procedure", extra: ["expires_at": .number(expiry + 3600)])
    let third = try approved("Permanent build procedure")
    var args: [String: MemoryJSON] = [
      "refs": try refs(first, second, third), "summary": .string("Combined build procedure"),
      "reason": .string("Combine the verified procedures without extending their validity."),
    ]
    let preview = try result("consolidate.preview", args)
    XCTAssertEqual(preview["replacement"]?["expires_at"], .number(expiry))
    args["fingerprint"] = preview["fingerprint"]
    let committed = try result("consolidate.commit", args)
    let replacement = try ref(XCTUnwrap(committed["memory"]))
    XCTAssertEqual(try store.record(replacement.id)?.expiresAt, expiry)
  }
}

final class ConnectionConfigurationAuditTests: FixtureTest {
  func testInvalidLauncherArgumentsDoNotReportAConfiguredConnection() throws {
    let good = AgentConfiguration.arguments(.codex)
    XCTAssertEqual(
      AgentConfiguration.classify(
        command: try executable(), args: good,
        agent: .codex, project: "project_fixture"), "configured")
    XCTAssertEqual(
      AgentConfiguration.classify(
        command: try executable(), args: good + ["--read-only", "--no-digest"],
        agent: .codex, project: "project_fixture"), "configured")
    for suffix in [["--help"], ["extra"], ["--project", "auto"], ["--unsupported"]] {
      XCTAssertEqual(
        AgentConfiguration.classify(
          command: try executable(), args: good + suffix,
          agent: .codex, project: "project_fixture"), "conflict", "\(suffix)")
    }
  }

  func testMalformedClaudeServerContainersReportConflicts() throws {
    let manager = ProjectManager(locations: locations)
    let repo = try repository("claude-status")
    let project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    let file = locations.user(".claude.json")
    for text in ["{\"mcpServers\":true}", "{\"mcpServers\":{\"memopier\":null}}"] {
      try write(file, text)
      XCTAssertEqual(
        try manager.agentStatuses(project.id).first { $0.agent == .claudeCode }?.configuration,
        "conflict")
    }
    try FileManager.default.removeItem(at: file)
    try write(
      repo.appendingPathComponent(".mcp.json"), "{\"mcpServers\":{\"memopier\":\"broken\"}}")
    XCTAssertEqual(
      try manager.agentStatuses(project.id).first { $0.agent == .claudeCode }?.configuration,
      "conflict")
  }

  func testMalformedCodexSettingsAreConflictsInsteadOfConfiguredOrAbsent() throws {
    let manager = ProjectManager(locations: locations)
    let repo = try repository("connection-status")
    let project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    let config = locations.user(".codex/config.toml")
    let valid = AgentConfiguration.plan(.codex, binary: try executable())["config_toml"]!.string!
    func status() throws -> AgentStatus {
      try XCTUnwrap(manager.agentStatuses(project.id).first { $0.agent == .codex })
    }
    for invalid in [
      valid + "\ninvalid = [\n",
      valid.replacingOccurrences(of: "args = [", with: "args = [42, "),
      valid + "\nenabled = \"yes\"\n",
    ] {
      try write(config, invalid)
      XCTAssertEqual(try status().configuration, "conflict", invalid)
    }
    try IO.atomic(Data((valid + "\n# invalid encoding: ").utf8) + Data([0xFF]), to: config)
    XCTAssertEqual(try status().configuration, "conflict")
    try write(config, "invalid = [\n")
    XCTAssertEqual(try status().configuration, "conflict")
    // A malformed higher-priority file must not fall through to the user entry.
    try write(config, valid)
    let local = repo.appendingPathComponent(".codex/config.toml")
    try write(local, "invalid = [\n")
    XCTAssertEqual(try status().configuration, "conflict")
    XCTAssertEqual(try status().configurationSource, local.path)
    try FileManager.default.removeItem(at: local)
    try IO.mkdir(local)
    XCTAssertEqual(try status().configuration, "conflict")
    try FileManager.default.removeItem(at: local)
    XCTAssertEqual(try status().configuration, "configured")
  }

  func testExplicitAgentHomesControlConnectionSetupAndStatus() throws {
    let codex = root.appendingPathComponent("custom-codex")
    let claude = root.appendingPathComponent("custom-claude")
    let configured = Locations(
      home: locations.home, data: locations.data,
      agentEnvironment: [
        "CODEX_HOME": codex.path, "CLAUDE_CONFIG_DIR": claude.path,
      ])
    let manager = ProjectManager(locations: configured)
    let repo = try repository("custom-config")
    let project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    let plans = try XCTUnwrap(manager.agents(project.id)["plans"]?.array)
    let codexPlan = try XCTUnwrap(plans.first { $0["agent"] == .string("codex") })
    XCTAssertEqual(
      codexPlan["config_file"], .string(codex.appendingPathComponent("config.toml").path))
    XCTAssertEqual(
      codexPlan["hooks_file"], .string(codex.appendingPathComponent("hooks.json").path))
    for (agent, file, defaultFile) in [
      (
        AgentHost.codex, codex.appendingPathComponent("config.toml"),
        locations.user(".codex/config.toml")
      ),
      (.claudeCode, claude.appendingPathComponent(".claude.json"), locations.user(".claude.json")),
    ] {
      let plan = try manager.previewConnection(project.id, agent: agent, binary: try executable())
      XCTAssertTrue(plan.preview.contains(file.path), plan.preview)
      let receipt = try XCTUnwrap(manager.applyConnection(plan))
      XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: defaultFile.path))
      let status = try XCTUnwrap(manager.agentStatuses(project.id).first { $0.agent == agent })
      XCTAssertEqual(status.configuration, "configured")
      XCTAssertTrue(status.configurationSource?.hasSuffix(file.path) == true)
      try manager.undoConnection(receipt)
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
  }
}
