import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class ProductPlanTests: FixtureTest {
  var repo: URL!
  var manager: ProjectManager!
  var project: ManagedProject!
  var binary: String { root.appendingPathComponent("helper/memopier").path }
  override func setUpWithError() throws {
    try super.setUpWithError()
    _ = try executable()
    repo = try repository("product-plan")
    manager = ProjectManager(locations: locations)
    project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
  }

  func testEmptyJSONConnectionAndHooksHaveExactUndoWithoutRegistration() throws {
    let locations = Locations(home: root.appendingPathComponent("notes-only-home"))
    let manager = ProjectManager(locations: locations)
    for agent in AgentHost.allCases {
      let file: URL = switch agent {
      case .claudeCode: locations.user(".claude.json")
      case .codex: locations.user(".codex/config.toml")
      case .antigravity: locations.user(".gemini/config/mcp_config.json")
      }
      let hook: URL? = switch agent {
      case .claudeCode: nil
      case .codex: locations.user(".codex/hooks.json")
      case .antigravity: locations.user(".gemini/config/hooks.json")
      }
      for original in ["", " \n\t\r\n  "] {
        try write(file, original)
        if let hook { try write(hook, original) }
        XCTAssertFalse(try manager.hasAgentConnection(agent))
        let plan = try manager.previewConnection(agent: agent, binary: binary, digestHook: true)
        XCTAssertTrue(plan.hasChanges)
        XCTAssertEqual(try IO.text(file), original)
        if let hook { XCTAssertEqual(try IO.text(hook), original) }
        let receipt = try XCTUnwrap(manager.applyConnection(plan))
        XCTAssertTrue(try manager.hasAgentConnection(agent))
        XCTAssertFalse(try manager.previewConnection(agent: agent, binary: binary, digestHook: true).hasChanges)
        try manager.undoConnection(receipt)
        XCTAssertEqual(try IO.text(file), original)
        if let hook { XCTAssertEqual(try IO.text(hook), original) }
        let stale = try manager.previewConnection(agent: agent, binary: binary, digestHook: true)
        try write(file, original + " ")
        XCTAssertThrowsError(try manager.applyConnection(stale))
        XCTAssertEqual(try IO.text(file), original + " ")
      }
    }
    // This home has no Project Memory registry or registration.
    XCTAssertTrue(try manager.registeredProjects().isEmpty)
  }

  func testNonemptyMalformedAndDuplicateJSONRemainConflicts() throws {
    for malformed in ["{", "[]", "null", "{\"mcpServers\":{},\"mcpServers\":{}}", "{\"mcpServers\":{},}"] {
      for agent in [AgentHost.claudeCode, .antigravity] {
        let file = agent == .claudeCode ? locations.user(".claude.json") : locations.user(".gemini/config/mcp_config.json")
        try write(file, malformed)
        XCTAssertThrowsError(try manager.hasAgentConnection(agent))
        XCTAssertThrowsError(try manager.previewConnection(agent: agent, binary: binary, digestHook: true))
        XCTAssertEqual(try IO.text(file), malformed)
      }
    }
  }

  func testConnectionPreviewCASUndoAndDisconnectPreserveUserSettings() throws {
    for agent in AgentHost.allCases {
      let file: URL = switch agent {
      case .claudeCode: locations.user(".claude.json")
      case .codex: locations.user(".codex/config.toml")
      case .antigravity: locations.user(".gemini/config/mcp_config.json")
      }
      let original =
        agent == .codex
        ? "# Keep this comment\nmodel = \"fixture\"\n[mcp_servers.other]\ncommand = \"other\"\n"
        : "{\n  \"theme\": \"dark\",\n  \"mcpServers\": {\"other\": {\"command\": \"other\"}}\n}\n"
      try write(file, original)
      let plan = try manager.previewConnection(project.id, agent: agent, binary: binary)
      XCTAssertTrue(plan.hasChanges)
      XCTAssertEqual(try IO.text(file), original, "Preview must be read-only")
      let receipt = try XCTUnwrap(manager.applyConnection(plan))
      XCTAssertTrue(try IO.text(file).contains("other"))
      XCTAssertFalse(
        try manager.previewConnection(project.id, agent: agent, binary: binary).hasChanges)
      try manager.undoConnection(receipt)
      XCTAssertEqual(try IO.text(file), original, "Exact undo including whitespace")

      let stale = try manager.previewConnection(project.id, agent: agent, binary: binary)
      try write(file, original + (agent == .codex ? "# Edited elsewhere\n" : "\n"))
      XCTAssertThrowsError(try manager.applyConnection(stale))
      let changed = try manager.previewConnection(project.id, agent: agent, binary: binary)
      let changedReceipt = try XCTUnwrap(manager.applyConnection(changed))
      let connected = try IO.text(file)
      try write(file, connected + (agent == .codex ? "# Later owner edit\n" : "\n\n"))
      XCTAssertThrowsError(try manager.undoConnection(changedReceipt))
      let disconnect = try manager.previewConnection(
        project.id, agent: agent, binary: binary, disconnect: true)
      _ = try manager.applyConnection(disconnect)
      XCTAssertTrue(try IO.text(file).contains("other"))
      XCTAssertFalse(try IO.text(file).contains(binary))
    }
  }

  func testSetupDoesNotOverwriteForeignEntriesAndCanUpdateMovedHelper() throws {
    let file = locations.user(".codex/config.toml")
    try write(file, "[mcp_servers.memopier]\ncommand = \"someone-else\"\n")
    XCTAssertThrowsError(try manager.previewConnection(project.id, agent: .codex, binary: binary))
    try FileManager.default.removeItem(at: file)
    _ = try manager.applyConnection(
      manager.previewConnection(project.id, agent: .codex, binary: binary))
    try manager.recordConnection(
      project: project.id, actor: "codex", client: "codex", version: "fixture")
    XCTAssertEqual(
      try manager.agentStatuses(project.id).first { $0.agent == .codex }?.state, "connected")
    let moved = try executable("Moved Herdway.app/Contents/MacOS")
    _ = try manager.applyConnection(
      manager.previewConnection(project.id, agent: .codex, binary: moved))
    XCTAssertTrue(try IO.text(file).contains(moved))
    XCTAssertEqual(
      try manager.agentStatuses(project.id).first { $0.agent == .codex }?.state,
      "pending_connection")
  }

  func testRemovingConfiguredLauncherInvalidatesHandshake() throws {
    let launcher = root.appendingPathComponent("Installed/memopier")
    try write(launcher, "#!/bin/sh\nexit 0\n")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)
    _ = try manager.applyConnection(manager.previewConnection(project.id, agent: .codex, binary: launcher.path))
    try manager.recordConnection(project: project.id, actor: "codex", client: "codex", version: "fixture")
    XCTAssertEqual(try manager.agentStatuses(project.id).first { $0.agent == .codex }?.state, "connected")
    try FileManager.default.removeItem(at: launcher)
    XCTAssertEqual(try manager.agentStatuses(project.id).first { $0.agent == .codex }?.state, "unavailable")
  }

  func testTOMLStringExamplesCRLFAndMalformedInput() throws {
    let file = locations.user(".codex/config.toml")
    let original =
      "# Preserve\r\nexample = '''\r\n[mcp_servers.memopier]\r\ncommand = \"example\"\r\n'''\r\n"
    try write(file, original)
    _ = try manager.applyConnection(
      manager.previewConnection(project.id, agent: .codex, binary: binary))
    XCTAssertTrue(try IO.text(file).hasPrefix(original))
    XCTAssertNil(TOMLParser.parse(try IO.text(file)).error)
    _ = try manager.applyConnection(
      manager.previewConnection(project.id, agent: .codex, binary: binary, disconnect: true))
    XCTAssertTrue(try IO.text(file).hasPrefix(original))
    for text in [
      "model = unquoted", "[mcp_servers]\nmemopier = { command = \"foreign\" }",
      "[mcp_servers]\n[mcp_servers]\n",
    ] {
      try write(file, text)
      XCTAssertThrowsError(try manager.previewConnection(project.id, agent: .codex, binary: binary))
      XCTAssertEqual(try IO.text(file), text)
    }
  }

  func testCodexConnectionRejectsInvalidUTF8BeforeEditing() throws {
    let file = locations.user(".codex/config.toml")
    let original = Data([35, 32, 255, 10])  // Invalid byte in a TOML comment
    try IO.atomic(original, to: file)
    XCTAssertThrowsError(try manager.hasAgentConnection(.codex))
    XCTAssertThrowsError(try manager.previewConnection(project.id, agent: .codex, binary: binary))
    XCTAssertEqual(try IO.read(file), original)
  }

  func testUpdatingCodexStartupHookPreservesOtherGroupsAndOrder() throws {
    let file = locations.user(".codex/hooks.json")
    _ = try manager.applyConnection(manager.previewConnection(agent: .codex, binary: binary, digestHook: true))
    let installed = try XCTUnwrap(SettingsJSON.value(IO.read(file))["hooks"]?["SessionStart"]?.array?.first)
    let other: MemoryJSON = .object(["hooks": .array([.object(["type": .string("command"), "command": .string("echo after")])])])
    let customized: MemoryJSON = .object(["hooks": .object(["SessionStart": .array([installed, other])])])
    try IO.json(customized, to: file)
    XCTAssertFalse(try manager.previewConnection(agent: .codex, binary: binary, digestHook: true).hasChanges)
    let moved = try executable("Moved")
    _ = try manager.applyConnection(manager.previewConnection(agent: .codex, binary: moved, digestHook: true))
    let groups = try XCTUnwrap(SettingsJSON.value(IO.read(file))["hooks"]?["SessionStart"]?.array)
    XCTAssertEqual(groups.count, 2)
    XCTAssertEqual(groups.last, other)
    XCTAssertTrue(groups.first?["hooks"]?.array?.first?["command"]?.string?.contains(moved) == true)
  }

  func testUndoDisconnectRequiresFreshEvidenceAndRetryKeepsNewHandshake() throws {
    try manager.setGlobalWorkNotes(true)
    _ = try XCTUnwrap(manager.notesDatabase(writing: true))
    func row() throws -> GlobalAgentStatus {
      try XCTUnwrap(manager.globalAgentStatuses(binary: binary).first { $0.agent == .codex })
    }
    func handshake(_ session: String) throws {
      try manager.recordConnection(project: project.id, actor: "codex", client: "codex", version: "fixture")
      _ = try manager.noteAudit("worknote.connection", actor: "codex", session: session, detail: .object([
        "workspace_bound": .bool(true), "fingerprint": .string(AgentConfiguration.globalFingerprint(.codex, locations: locations)),
        "engine": .string(BuildInfo.sourceHash), "client": .string("codex")]))
      _ = try manager.noteAudit("read.pickup", actor: "codex", session: session, detail: .object(["outcome": .string("found")]))
    }
    _ = try manager.applyConnection(manager.previewConnection(agent: .codex, binary: binary))
    try handshake("before")
    XCTAssertEqual(try row().state, "report_read")
    let receipt = try XCTUnwrap(manager.applyConnection(manager.previewConnection(agent: .codex, binary: binary, disconnect: true)))
    try manager.undoConnection(receipt)
    XCTAssertEqual(try row().state, "settings_saved")
    try handshake("after")
    XCTAssertEqual(try row().state, "report_read")
    try manager.undoConnection(receipt)
    XCTAssertEqual(try manager.agentStatuses(project.id).first { $0.agent == .codex }?.state, "connected")
    XCTAssertEqual(try row().state, "report_read")
  }

  @discardableResult func remember(_ summary: String) throws -> MemoryJSON {
    let response = MemoryConnection(
      locations: locations, path: repo.path, actor: "claude-code", project: project.id
    )
    .execute(
      MemoryRequest(
        operation: "remember", requestID: UUID().uuidString,
        parameters: [
          "summary": .string(summary),
          "content": .string("Preserve original evidence and approval."),
          "kind": .string("fact"), "publish": .bool(true),
          "reason": .string("Owner confirmed the decision."),
          "applicability": .object(["scope": .string("project")]),
          "sources": .array([.object(["content": .string("Owner confirmed this decision.")])]),
        ]))
    XCTAssertTrue(response.ok, "\(response.error?.message ?? "")")
    return try XCTUnwrap(response.result)
  }

  func testAmbiguousClaudeSettingsCannotConnectDisconnectOrAppearConnected() throws {
    let file = locations.user(".claude.json")
    let documents = [
      #"{"mcpServers":{},"mcpServers":{"memopier":{"command":"foreign"}}}"#,
      #"{"mcpServers":{"memopier":{},"memopier":{"command":"foreign"}}}"#,
      #"{"mcpServers":{},"\u006dcpServers":{}}"#,
      #"{"mcpServers":{"memopier":{"command":"first","command":"last"}}}"#,
      "{\"mcpServers\":{},\r\n}",
    ]
    for original in documents {
      try write(file, original)
      for disconnect in [false, true] {
        XCTAssertThrowsError(try manager.previewConnection(
          project.id, agent: .claudeCode, binary: binary, disconnect: disconnect))
        XCTAssertEqual(try IO.text(file), original)
      }
      XCTAssertEqual(try manager.agentStatuses(project.id).first { $0.agent == .claudeCode }?.state, "conflict")
    }
  }

  func testClaudeApplyRechecksAmbiguityAndStrictJSONAllowsIndependentObjects() throws {
    let file = locations.user(".claude.json")
    let original = #"{"examples":[{"name":"a"},{"name":"b"}],"literal":"},\"mcpServers\":{}"}"#
    try write(file, original)
    let plan = try manager.previewConnection(project.id, agent: .claudeCode, binary: binary)
    let ambiguous = #"{"mcpServers":{},"mcpServers":{}}"#
    try write(file, ambiguous)
    XCTAssertThrowsError(try manager.applyConnection(plan))
    XCTAssertEqual(try IO.text(file), ambiguous)
    try write(file, original)
    let receipt = try XCTUnwrap(manager.applyConnection(
      manager.previewConnection(project.id, agent: .claudeCode, binary: binary)))
    try manager.undoConnection(receipt)
    XCTAssertEqual(try IO.text(file), original)
    try write(repo.appendingPathComponent(".mcp.json"), ambiguous)
    XCTAssertEqual(try manager.agentStatuses(project.id).first { $0.agent == .claudeCode }?.state, "conflict")
  }

  func testOldEngineHandshakeDoesNotQualifyAnAppReplacement() throws {
    _ = try manager.applyConnection(manager.previewConnection(project.id, agent: .codex, binary: binary))
    try manager.recordConnection(project: project.id, actor: "codex", client: "codex", version: "0.166.0")
    let file = manager.directory.appendingPathComponent("connections.json")
    let current = try IO.text(file)
    XCTAssertTrue(current.contains(BuildInfo.sourceHash))
    try write(file, current.replacingOccurrences(of: BuildInfo.sourceHash, with: "previous-engine"))
    XCTAssertEqual(try manager.agentStatuses(project.id).first { $0.agent == .codex }?.state, "pending_connection")
    try manager.recordConnection(project: project.id, actor: "codex", client: "codex", version: "0.166.0")
    XCTAssertEqual(try manager.agentStatuses(project.id).first { $0.agent == .codex }?.state, "connected")
  }

  func testSQLiteSnapshotRestoresIdentityEvidenceHistoryAndPreservesLaterEdits() throws {
    // Keep a reader open so committed writes remain in WAL while export runs.
    let reader = try Database(URL(fileURLWithPath: project.store + "/memopier.sqlite"), managementInspection: true)
    try reader.run("PRAGMA query_only=ON")
    try reader.run("BEGIN")
    try reader.run("SELECT COUNT(*) FROM records")
    defer { withExtendedLifetime(reader) {} }
    try remember("The cache uses blue buckets")
    let wal = try FileManager.default.attributesOfItem(atPath: project.store + "/memopier.sqlite-wal")
    XCTAssertGreaterThan((wal[.size] as? NSNumber)?.intValue ?? 0, 32)
    let backup = root.appendingPathComponent("snapshot.sqlite")
    let info = try manager.exportMemory(project.id, to: backup.path)
    XCTAssertEqual(info.records, 1)
    XCTAssertGreaterThan(info.revisions, 0)
    XCTAssertEqual(info.sources, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path + "-wal"))
    XCTAssertEqual(try IO.mode(backup), 0o600)
    XCTAssertThrowsError(try manager.exportMemory(project.id, to: backup.path))
    try remember("Later edits stay in the original store")
    let destination = try repository("recovered")
    let stale = MemoryConnection(
      locations: locations, path: repo.path, actor: "codex", project: project.id, profile: .agent)
    XCTAssertTrue(
      stale.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")])).ok)
    let plan = try manager.previewRecovery(project.id, root: destination.path, backup: backup.path)
    XCTAssertEqual(plan.info.sha256, info.sha256)
    let recovered = try manager.applyRecovery(plan)
    XCTAssertEqual(recovered.id, project.id)
    XCTAssertFalse(recovered.enabled)
    XCTAssertEqual(recovered.bindings.count, 1)
    XCTAssertFalse(
      stale.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")])).ok)
    XCTAssertTrue(FileManager.default.fileExists(atPath: project.store + "/memopier.sqlite"))
    let old = try Database(
      URL(fileURLWithPath: project.store + "/memopier.sqlite"), readOnly: true,
      managementInspection: true)
    XCTAssertEqual(try old.run("SELECT COUNT(*) AS n FROM records").first?["n"], "2")
    _ = try manager.setEnabled(project.id, enabled: true)
    let connection = MemoryConnection(
      locations: locations, path: destination.path, actor: "codex", project: project.id,
      profile: .agent)
    let recalled = connection.execute(
      MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))
    XCTAssertTrue(recalled.result?["text"]?.string?.contains("blue buckets") == true)
    XCTAssertFalse(recalled.result?["text"]?.string?.contains("Later edits") == true)
    XCTAssertThrowsError(try manager.applyRecovery(plan))
  }

  func testInspectionAndExportOfClosedWALStoreLeaveItsSidecarsAbsent() throws {
    try remember("The project uses a blue cache")
    let database = URL(fileURLWithPath: project.store + "/memopier.sqlite")
    do {
      let writer = try Database(database, managementInspection: true)
      XCTAssertEqual(try writer.run("PRAGMA wal_checkpoint(TRUNCATE)").first?["busy"], "0")
    }
    let sidecars = ["-wal", "-shm"].map { URL(fileURLWithPath: database.path + $0) }
    for file in sidecars where FileManager.default.fileExists(atPath: file.path) {
      try FileManager.default.removeItem(at: file)
    }
    let original = try IO.read(database)
    XCTAssertEqual(original[18], 2)
    XCTAssertEqual(try manager.inspect(project.id)["projects"]?.array?.first?["schema"], .number(3))
    XCTAssertEqual(try manager.usage(project.id)["memories"]?["recallable"], .number(1))
    XCTAssertEqual(try manager.exportMemory(project.id, to: root.appendingPathComponent("closed.sqlite").path).records, 1)
    XCTAssertEqual(try IO.read(database), original)
    XCTAssertTrue(sidecars.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
  }

  func testExportAcceptsThePhysicalSpellingOfAnExistingTemporaryDirectory() throws {
    let parent = try XCTUnwrap(realpath(root.path, nil))
    defer { free(parent) }
    let backup = String(cString: parent) + "/physical-path.sqlite"
    XCTAssertEqual(try manager.exportMemory(project.id, to: backup).project, project.id)
    XCTAssertTrue(FileManager.default.fileExists(atPath: backup))
  }

  func testRecoveryRejectsWrongProjectStalePreviewAndExistingDestination() throws {
    try remember("Release uses staging")
    let backup = root.appendingPathComponent("snapshot.sqlite")
    _ = try manager.exportMemory(project.id, to: backup.path)
    let other = try manager.register(root: repository("other").path)
    let destination = try repository("destination")
    XCTAssertThrowsError(
      try manager.previewRecovery(other.id, root: destination.path, backup: backup.path))
    XCTAssertThrowsError(
      try manager.previewRecovery(project.id, root: repo.path, backup: backup.path))
    let plan = try manager.previewRecovery(project.id, root: destination.path, backup: backup.path)
    _ = try manager.setEnabled(project.id, enabled: false)
    XCTAssertThrowsError(try manager.applyRecovery(plan))
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path + "/Herdway/Memory"))
    let disabledBackup = root.appendingPathComponent("disabled.sqlite")
    XCTAssertEqual(try manager.exportMemory(project.id, to: disabledBackup.path).records, 1)
    XCTAssertFalse(try XCTUnwrap(manager.project(at: repo.path)).enabled)
  }

  func testMovedFolderRebindAndExplicitCopyAdoption() throws {
    try remember("Move keeps the release decision")
    let copied = root.appendingPathComponent("copied")
    try FileManager.default.copyItem(at: repo, to: copied)
    XCTAssertThrowsError(try manager.previewRecovery(project.id, root: copied.path))
    let copy = try manager.previewRecovery(project.id, root: copied.path, adoptCopy: true)
    XCTAssertFalse(try manager.applyRecovery(copy).enabled)
    _ = try manager.setEnabled(project.id, enabled: true)
    let moved = root.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: copied, to: moved)
    let move = try manager.previewRecovery(project.id, root: moved.path)
    let rebound = try manager.applyRecovery(move)
    XCTAssertEqual(rebound.id, project.id)
    XCTAssertFalse(rebound.enabled)
  }

  func testBackupRestoresOnANewDeviceWithoutPortableAuthorization() throws {
    try remember("External volumes preserve project identity")
    let backup = root.appendingPathComponent("snapshot.sqlite")
    _ = try manager.exportMemory(project.id, to: backup.path)
    let newHome = root.appendingPathComponent("new-device-home")
    try IO.mkdir(newHome)
    let newManager = ProjectManager(locations: Locations(home: newHome))
    let destination = try repository("new-device-project")
    let plan = try newManager.previewBackupRestore(root: destination.path, backup: backup.path)
    let restored = try newManager.applyRecovery(plan)
    XCTAssertEqual(restored.id, project.id)
    XCTAssertFalse(restored.enabled)
    XCTAssertTrue(try newManager.connections(project.id).isEmpty)
    XCTAssertEqual(
      try manager.project(at: repo.path)?.id, project.id, "Original device is untouched")
    _ = try newManager.setEnabled(project.id, enabled: true)
    let recall = MemoryConnection(
      locations: Locations(home: newHome), path: destination.path,
      actor: "codex", project: project.id, profile: .agent
    )
    .execute(MemoryRequest(operation: "recall", parameters: ["query": .string("external volumes")]))
    XCTAssertTrue(recall.result?["text"]?.string?.contains("External volumes") == true)
  }

  func testSettingsEditsAndUnsupportedDesktopInvalidateConnectionEvidence() throws {
    _ = try manager.applyConnection(
      manager.previewConnection(project.id, agent: .codex, binary: binary))
    try manager.recordConnection(
      project: project.id, actor: "codex", client: "codex", version: "0.166.0")
    XCTAssertEqual(
      try manager.agentStatuses(project.id).first { $0.agent == .codex && $0.client == "codex" }?.state, "connected")
    let file = locations.user(".codex/config.toml")
    try write(file, try IO.text(file) + "\n# Host settings changed\n")
    XCTAssertEqual(
      try manager.agentStatuses(project.id).first { $0.agent == .codex && $0.client == "codex" }?.state,
      "pending_connection")
    try manager.recordConnection(
      project: project.id, actor: "codex", client: "Codex Desktop", version: "unqualified")
    XCTAssertEqual(
      try manager.agentStatuses(project.id).first { $0.agent == .codex && $0.client == "codex" }?.state,
      "pending_connection")
  }

  func testSymlinkSettingsAndChangedProjectOverridesRequireNewReview() throws {
    _ = try manager.applyConnection(
      manager.previewConnection(project.id, agent: .claudeCode, binary: binary))
    try manager.recordConnection(project: project.id, actor: "claude-code", client: "claude-code", version: "fixture")
    try manager.recordConnection(project: project.id, actor: "claude-code", client: nil, version: nil)
    XCTAssertEqual(try manager.agentStatuses(project.id).first { $0.agent == .claudeCode }?.state, "pending_connection")
    let target = root.appendingPathComponent("owner-config.toml")
    try write(target, "# Owned settings\nmodel = \"fixture\"\n")
    let file = locations.user(".codex/config.toml")
    try IO.mkdir(file.deletingLastPathComponent())
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
    let plan = try manager.previewConnection(project.id, agent: .codex, binary: binary)
    let override = repo.appendingPathComponent(".codex/config.toml")
    try write(override, "[mcp_servers.memopier]\ncommand = \"foreign\"\n")
    XCTAssertThrowsError(try manager.applyConnection(plan))
    try FileManager.default.removeItem(at: override)
    _ = try manager.applyConnection(
      manager.previewConnection(project.id, agent: .codex, binary: binary))
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(atPath: file.path), target.path)
    try manager.recordConnection(
      project: project.id, actor: "codex", client: "codex", version: "fixture")
    XCTAssertEqual(
      try manager.agentStatuses(project.id).first { $0.agent == .codex }?.state, "connected")
    try write(target, try IO.text(target) + "\n# New owner edit\n")
    XCTAssertEqual(
      try manager.agentStatuses(project.id).first { $0.agent == .codex }?.state,
      "pending_connection")
  }
}
