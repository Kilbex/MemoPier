import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

/// What one agent learns reaches the others: Claude Code's native auto-memory is imported
/// with attribution, every host's connection state is visible, and the session digest
/// reaches hosts that ignore MCP instructions through a fail-open hook.
final class CrossAgentBridgeTests: FixtureTest {
  var repo: URL!
  var manager: ProjectManager!
  var project: ManagedProject!
  override func setUpWithError() throws {
    try super.setUpWithError()
    repo = try repository("bridge")
    manager = ProjectManager(locations: locations)
    project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
  }
  func claudeNote(
    _ folder: URL, _ name: String, type: String, description: String, body: String,
    modified: Date = Date()
  ) throws {
    let file = folder.appendingPathComponent(name)
    try write(
      file,
      "---\nname: \(name)\ndescription: \"\(description)\"\nmetadata:\n  type: \(type)\n---\n\n\(body)\n"
    )
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
  }
  func counts(_ report: MemoryJSON) -> [String: Int] {
    (report["counts"]?.object ?? [:]).compactMapValues { $0.number.map(Int.init) }
  }
  func codexRecall(_ query: String) -> String {
    MemoryConnection(
      locations: locations, path: repo.path, actor: "codex", project: project.id, profile: .agent
    ).execute(MemoryRequest(operation: "recall", parameters: ["query": .string(query)]))
      .result?["text"]?.string ?? ""
  }

  func testClaudeAutoMemoryImportIsAttributedIdempotentAndRespectsEdits() throws {
    let folder = memory(repo)
    try write(
      folder.appendingPathComponent("MEMORY.md"), "- [Commits](commits.md) — owner commits\n")
    let old = Date(timeIntervalSinceNow: -3600)
    try claudeNote(
      folder, "commits.md", type: "feedback",
      description: "The owner commits; agents never run git commit",
      body: "**Why:** reviewed commits.", modified: old)
    try claudeNote(
      folder, "release.md", type: "project", description: "Release 0.3 ships after the pilot",
      body: "Pilot ends 2026-11-20.", modified: old)
    try claudeNote(
      folder, "token.md", type: "reference", description: "Deploy token",
      body: "API_KEY=sk-live-abcdefghijklmnopqrstuvwxyz0123456789", modified: old)
    let first = try manager.importClaudeMemory(project.id)
    XCTAssertEqual(counts(first)["created"], 2, "\(first)")
    XCTAssertEqual(counts(first)["skipped_secret_or_hidden_characters"], 1)
    // Codex now recalls what Claude learned, attributed to Claude and approved by the user.
    let recalled = codexRecall("commits")
    XCTAssertTrue(recalled.contains("lesson · claude-code · approved by user"), recalled)
    XCTAssertTrue(recalled.contains("The owner commits; agents never run git commit"), recalled)
    XCTAssertEqual(counts(try manager.importClaudeMemory(project.id))["unchanged"], 2)

    // A newer file refreshes its memory; an edited memory is never overwritten.
    try claudeNote(
      folder, "release.md", type: "project",
      description: "Release 0.3 ships after the 14-day pilot",
      body: "Pilot ends 2026-11-20.")
    let user = MemoryConnection(
      locations: locations, path: repo.path, actor: MemoryService.userActor, project: project.id)
    let listed = try XCTUnwrap(
      user.execute(MemoryRequest(operation: "list")).result?["items"]?.array)
    let commits = try XCTUnwrap(
      listed.first { $0["topic_key"] == .string("claude-memory:commits.md") })
    XCTAssertTrue(
      user.execute(
        MemoryRequest(
          operation: "edit", requestID: "edit",
          parameters: [
            "id": commits["ref"]!["id"]!, "expected_version": commits["ref"]!["version"]!,
            "content": .string("Edited by the owner."),
          ])
      ).ok)
    try claudeNote(
      folder, "commits.md", type: "feedback", description: "Agents may commit now",
      body: "Changed in Claude's file.")
    let second = try manager.importClaudeMemory(project.id)
    XCTAssertEqual(counts(second)["updated"], 1, "\(second)")
    XCTAssertEqual(counts(second)["skipped_changed_since_import"], 1, "\(second)")
    XCTAssertTrue(codexRecall("release").contains("14-day pilot"))
    XCTAssertFalse(codexRecall("commit").contains("Agents may commit now"))

    // An older copy (for example a pre-move folder) never replaces a newer import.
    let orphan = root.appendingPathComponent("orphan/memory")
    XCTAssertThrowsError(try manager.importClaudeMemory(project.id, folders: [repo.path]))
    try write(orphan.appendingPathComponent("MEMORY.md"), "- [Release](release.md)\n")
    try claudeNote(
      orphan, "release.md", type: "project", description: "Release 0.2 ships in October",
      body: "Stale.", modified: Date(timeIntervalSinceNow: -86_400))
    let stale = try manager.importClaudeMemory(project.id, folders: [orphan.path])
    XCTAssertEqual(counts(stale)["skipped_older_copy"], 1, "\(stale)")
  }

  func testAgentStatusesDistinguishNotConfiguredPendingConnectedAndConflict() throws {
    func states() throws -> [String: String] {
      Dictionary(
        uniqueKeysWithValues: try manager.agentStatuses(project.id).map {
          ($0.agent.rawValue, $0.state)
        })
    }
    XCTAssertEqual(try states(), ["claude-code": "not_configured", "codex": "not_configured", "antigravity": "not_configured"])
    let binary = try executable()
    let claudeArgs = AgentConfiguration.arguments(.claudeCode)
    try IO.json(
      MemoryJSON.object([
        "mcpServers": .object([
          "memopier": .object([
            "command": .string(binary), "args": .array(claudeArgs.map(MemoryJSON.string)),
          ])
        ])
      ]), to: locations.user(".claude.json"))
    let plan = AgentConfiguration.plan(.codex, binary: binary)
    try write(
      locations.user(".codex/config.toml"), "model = \"x\"\n\n" + plan["config_toml"]!.string!)
    XCTAssertEqual(
      try states(), ["claude-code": "pending_connection", "codex": "pending_connection", "antigravity": "not_configured"])
    // A real session reaching the project turns pending into connected.
    let mcp = MemoryMCP(
      MemoryConnection(
        locations: locations, path: repo.path, actor: "claude-code",
        project: MemoryConnection.automatic, profile: .agent))
    _ = mcp.handle(
      Data(
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"claude-code","version":"2.1.294"}}}"#
          .utf8))
    let statuses = try manager.agentStatuses(project.id)
    XCTAssertEqual(statuses.first { $0.agent == .claudeCode }?.state, "connected")
    XCTAssertEqual(statuses.first { $0.agent == .claudeCode }?.clientVersion, "2.1.294")
    // An entry that launches something else is a conflict, never silently "connected".
    try write(
      locations.user(".codex/config.toml"),
      "[mcp_servers.memopier]\ncommand = \"\(binary)\"\nargs = [\"memory\", \"mcp\", \"--actor\", \"claude-code\"]\n"
    )
    XCTAssertEqual(try states()["codex"], "conflict")
    XCTAssertEqual(
      try manager.agentStatuses(project.id).first { $0.agent == .codex }?.digestHook, false)
  }

  func testClaudeConfigurationPrefersLocalThenProjectThenUserScope() throws {
    let entry = MemoryJSON.object([
      "command": .string(try executable()),
      "args": .array(AgentConfiguration.arguments(.claudeCode).map(MemoryJSON.string)),
    ])
    let conflict = MemoryJSON.object([
      "command": .string("/opt/another-server"), "args": .array([]),
    ])
    let userFile = locations.user(".claude.json")
    let sharedFile = repo.appendingPathComponent(".mcp.json")
    try IO.json(MemoryJSON.object(["mcpServers": .object(["memopier": entry])]), to: userFile)
    try IO.json(MemoryJSON.object(["mcpServers": .object(["memopier": conflict])]), to: sharedFile)
    let shared = AgentConfiguration.claude(locations, project: project)
    XCTAssertEqual(shared.0, "conflict")
    XCTAssertEqual(shared.1, "project scope " + sharedFile.path)

    try IO.json(
      MemoryJSON.object([
        "mcpServers": .object(["memopier": conflict]),
        "projects": .object([repo.path: .object(["mcpServers": .object(["memopier": entry])])]),
      ]), to: userFile)
    let local = AgentConfiguration.claude(locations, project: project)
    XCTAssertEqual(local.0, "configured")
    XCTAssertEqual(local.1, "local scope " + repo.path)

    try IO.json(MemoryJSON.object(["mcpServers": .object(["memopier": entry])]), to: userFile)
    try FileManager.default.removeItem(at: sharedFile)
    let user = AgentConfiguration.claude(locations, project: project)
    XCTAssertEqual(user.0, "configured")
    XCTAssertEqual(user.1, "user scope " + userFile.path)
  }

  func testInstructionsDigestAndCodexHookStayWithinHostLimitsAndFailOpen() throws {
    let claude = MemoryConnection(
      locations: locations, path: repo.path, actor: "user", project: project.id,
      profile: .agent)
    for i in 0..<12 {
      var input = agentInput(
        String(repeating: "Long constraint text about release gating number \(i). ", count: 6))
      input["kind"] = .string(i % 2 == 0 ? "constraint" : "decision")
      XCTAssertTrue(claude.execute(MemoryRequest(operation: "remember", parameters: input)).ok)
    }
    let digest = try XCTUnwrap(claude.digest())
    let instructions = MemoryProfile.agent.instructions(readOnly: false) + "\n\n" + digest
    // Claude Code 2.1.294 cuts MCP server instructions at 2,048 characters.
    XCTAssertLessThan(instructions.count, 2048)
    XCTAssertEqual(digest.components(separatedBy: "\n- constraint:").count - 1, 3)
    XCTAssertEqual(digest, try XCTUnwrap(claude.digest()), "digest must be deterministic")
    claude.digestEnabled = false
    XCTAssertNil(claude.digest(), "--no-digest leaves only the usage guidance")
    try IO.mkdir(repo.appendingPathComponent("Sources"))
    let hook = try XCTUnwrap(
      MemoryCommand.briefOutput(
        format: "codex-hook", actor: "codex", project: nil, cwd: repo.path + "/Sources",
        readOnly: false, locations: locations))
    let payload = try JSONDecoder().decode(MemoryJSON.self, from: Data(hook.utf8))
    XCTAssertEqual(payload["hookSpecificOutput"]?["hookEventName"], .string("SessionStart"))
    XCTAssertTrue(
      payload["hookSpecificOutput"]?["additionalContext"]?.string?.contains("Project Memory for")
        == true)
    // Outside an enabled project the hook still answers with Codex's required shape.
    let elsewhere = try XCTUnwrap(
      MemoryCommand.briefOutput(
        format: "codex-hook", actor: "codex", project: nil, cwd: root.path, readOnly: false,
        locations: locations))
    XCTAssertEqual(
      try JSONDecoder().decode(MemoryJSON.self, from: Data(elsewhere.utf8))["hookSpecificOutput"]?[
        "additionalContext"], .string(""))
  }
}
