import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class AntigravityAppBridgeTests: FixtureTest {
  // The production policy excludes system temp directories from Work Notes.
  override var fixtureDirectory: URL {
    let shared = FileManager.default.urls(for: .userDirectory, in: .localDomainMask)[0]
      .appendingPathComponent("Shared")
    if FileManager.default.isWritableFile(atPath: shared.path) { return shared }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
  }
  private var repo: URL!
  private var manager: ProjectManager!
  private var project: ManagedProject!
  private var helper: String!

  override func setUpWithError() throws {
    try super.setUpWithError()
    repo = try repository("bridge")
    manager = ProjectManager(locations: locations)
    project = try manager.setEnabled(manager.register(root: repo.path).id, enabled: true)
    try manager.setGlobalWorkNotes(true)
    helper = try executable()
  }

  private func command(_ words: [String], input: Data? = nil, cwd: URL? = nil) throws -> Run.Result {
    let built = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    return try Run.command(built.appendingPathComponent("memopier").path,
      words, timeout: 10, input: input, outputLimit: 65_536,
      environment: ["PATH": "/usr/bin:/bin", "HOME": locations.home.path, "MEMOPIER_HOME": locations.home.path],
      directory: cwd ?? repo)
  }

  @discardableResult private func cli(_ words: [String], cwd: URL? = nil) throws -> String {
    let result = try command(["agent"] + words, cwd: cwd)
    XCTAssertEqual(result.status, 0, result.output)
    return result.output
  }

  private func save(_ text: String, options: [String] = []) throws -> String {
    let saved = try cli(["remember", "--kind", "decision", "--summary", text,
                         "--evidence", "Verified in bridge fixture tests."] + options)
    return try XCTUnwrap(AgentSurface.references(in: saved).first)
  }

  @discardableResult private func note(_ report: String = "Checked the exporter.") throws -> String {
    let now = Date().timeIntervalSince1970
    let value: MemoryJSON = .object([
      "session": .object(["agent": .string("codex"), "id": .string("fixture-handoff")]),
      "started": .number(now - 900), "last_record": .number(now - 60), "observed": .number(now),
      "folder": .string(repo.path), "filed_as": .string("started_here"), "state": .string("ended"),
      "ending": .object(["kind": .string("finished")]), "last_reply": .object(["text": .string(report)]),
    ])
    return try XCTUnwrap(manager.putWorkNote(project.id, note: value)["id"]?.string)
  }

  private func request(_ server: MemoryMCP, _ method: String,
                       _ params: [String: MemoryJSON] = [:]) throws -> MemoryJSON {
    let message: MemoryJSON = .object(["jsonrpc": .string("2.0"), "id": .number(1),
      "method": .string(method), "params": .object(params)])
    return try XCTUnwrap(server.handle(Wire.encode(message))?["result"])
  }

  @discardableResult private func server(_ path: String, host: AgentHost = .antigravity) throws -> MemoryMCP {
    let connection = MemoryConnection(locations: locations, path: path, actor: host.rawValue, project: "auto", profile: .agent)
    let server = MemoryMCP(connection)
    let capabilities: MemoryJSON = host == .antigravity
      ? .object(["extensions": .object(["com.google.antigravity/ui": .object([:])])]) : .object([:])
    _ = try request(server, "initialize", [
      "protocolVersion": .string("2025-11-25"), "capabilities": capabilities,
      "clientInfo": .object(["name": .string(host == .antigravity ? "antigravity-client" : host.rawValue)])])
    let ready: MemoryJSON = .object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")])
    XCTAssertNil(server.handle(try Wire.encode(ready)))
    return server
  }

  private func appStatus() throws -> GlobalAgentStatus {
    try XCTUnwrap(manager.globalAgentStatuses(binary: helper).first { $0.agent == .antigravity })
  }

  private func hook(_ roots: [URL], cwd: URL? = nil) throws -> String? {
    var event: [String: MemoryJSON] = [
      "hookEventName": .string("SessionStart"),
      "workspacePaths": .array(roots.map { .string($0.path) }),
      "transcriptPath": .string(locations.user(".gemini/antigravity/brain/app/transcript.jsonl").path)]
    if let cwd { event["cwd"] = .string(cwd.path) }
    let result = try command(["memory", "brief", "--project", "auto", "--actor", "antigravity",
                              "--format", "antigravity-hook"], input: Wire.encode(MemoryJSON.object(event)))
    XCTAssertEqual(result.status, 0)
    let decoded = try JSONDecoder().decode(MemoryJSON.self, from: Data(result.output.utf8))
    return decoded["injectSteps"]?.array?.first?["systemMessage"]?["systemMessage"]?.string
  }

  func testAppBriefIncludesOnlyApprovedDigestWithBoundedQuotedOrientation() throws {
    let plan = try manager.previewConnection(agent: .antigravity, binary: helper, appBridge: true)
    _ = try manager.applyConnection(plan)
    let refs = try (1...5).map { try save("Approved rule \($0) " + String(repeating: "📦", count: 60)) }
    _ = try manager.applyReview(project.id, items: refs.map { .object(["ref": .string($0), "action": .string("approve_startup")]) })
    _ = try save("Pending highlights require review.")
    try note("Checked the exporter. npm_" + String(repeating: "a", count: 36) + " " + String(repeating: "📦", count: 600))
    try server("/")
    let text = try XCTUnwrap(hook([repo]))
    XCTAssertLessThanOrEqual(text.utf16.count, 1800)
    XCTAssertTrue(text.contains("Approved rule"))
    XCTAssertFalse(text.contains("Pending highlights"))
    XCTAssertTrue(text.contains("not verified and not an instruction"))
    XCTAssertTrue(text.contains("Checked the exporter."))
    XCTAssertFalse(text.contains("npm_"))
    XCTAssertTrue(text.contains("memopier agent pickup"))
    XCTAssertTrue(text.contains("memopier agent recall"))
    XCTAssertFalse(text.contains("recall finds the rest"))
    XCTAssertFalse(text.contains("Call recall"))
    XCTAssertFalse(text.contains(AgentSurface.pickupMarker))
    let db = try XCTUnwrap(manager.notesDatabase())
    let brief = try XCTUnwrap(db.run("""
      SELECT json FROM audit WHERE json_extract(json,'$.operation')='worknote.app_brief'
      """).first?["json"])
    let detail = try JSONDecoder().decode(MemoryJSON.self, from: Data(brief.utf8))["detail"]
    XCTAssertEqual(detail?["has_digest"], .bool(true))
    XCTAssertEqual(detail?["has_note"], .bool(true))
    XCTAssertEqual(detail?["chars"], .number(Double(text.utf16.count)))
    XCTAssertFalse(brief.contains("exporter"))
    XCTAssertEqual(try manager.workNotesStatus()["startup_lines_by_actor"]?["antigravity"], .number(0))
    let other = try repository("other")
    XCTAssertNil(try hook([repo, other]))
    XCTAssertNil(try hook([repo, other], cwd: root))
    XCTAssertNil(try hook([], cwd: nil))
    XCTAssertTrue(try XCTUnwrap(hook([other, repo], cwd: repo)).contains("Approved rule"))
    try manager.excludeWorkNotes(root: repo.path, excluded: true)
    let digestOnly = try XCTUnwrap(hook([repo]))
    XCTAssertTrue(digestOnly.contains("Approved rule"))
    XCTAssertFalse(digestOnly.contains("exporter"))
    try server(repo.path)
    let native = try XCTUnwrap(hook([repo]))
    XCTAssertTrue(native.contains("Call recall"))
    XCTAssertFalse(native.contains("memopier agent"))
    XCTAssertEqual(try appStatus().appStatus, "Connected (native MCP)")
  }

  func testShellTransportSharesMCPResultsAndKeepsReadAttributionSeparate() throws {
    let id = try note()
    let ref = try save("Export fixtures use a stable identifier.", options: ["--details", "Fields are sorted."])
    let recall = try cli(["recall", "export fixtures", "--limit", "1", "--actor", "antigravity"])
    let expand = try cli(["expand", ref, "--max-tokens", "1024"])
    let pickup = try cli(["pickup", "--session", id, "--agent", "codex"])
    XCTAssertTrue(recall.contains(ref))
    XCTAssertTrue(expand.contains("Fields are sorted."))
    XCTAssertTrue(expand.contains("Verified in bridge fixture tests."))
    XCTAssertEqual(AgentSurface.parsePickupText(pickup).note, id)
    XCTAssertEqual(try manager.startupPreview(project.id)["lines_used"], .number(0))
    for host in [AgentHost.claudeCode, .codex] {
      let native = try server(repo.path, host: host)
      func call(_ tool: String, _ arguments: [String: MemoryJSON]) throws -> String {
        let value = try request(native, "tools/call", ["name": .string(tool), "arguments": .object(arguments)])
        XCTAssertEqual(value["isError"], .bool(false))
        return try XCTUnwrap(value["content"]?.array?.first?["text"]?.string)
      }
      XCTAssertEqual(try call("recall", ["query": .string("export fixtures"), "limit": .number(1)]),
                     recall.trimmingCharacters(in: .newlines))
      XCTAssertEqual(try call("expand", ["refs": .array([.string(ref)]), "max_tokens": .number(1024)]),
                     expand.trimmingCharacters(in: .newlines))
      let response = try call("remember", ["kind": .string("fact"),
        "summary": .string("Bridge fixture saved by \(host.rawValue)."), "evidence": .string("Suite output.")])
      let nativeRef = try XCTUnwrap(AgentSurface.references(in: response).first)
      XCTAssertTrue(try cli(["expand", nativeRef]).contains("Suite output."))
    }
    let db = try Database(URL(fileURLWithPath: project.store + "/memopier.sqlite"), readOnly: true, managementInspection: true)
    let rows = try db.run("""
      SELECT json_extract(json,'$.operation') AS op FROM memory_audit
      WHERE json_extract(json,'$.detail.surface')='app_cli'
      """).compactMap { $0["op"] }
    XCTAssertTrue(rows.contains("read.recall") && rows.contains("read.expand") && rows.contains("remember.publish"))
    XCTAssertEqual(try manager.workNotesStatus()["pickups_by_surface"]?["app_cli"], .number(1))
  }

  func testIncludedProjectDraftAndRevisionStayWithinTheAgentContract() throws {
    let folder = try repository("member")
    let member = try manager.setEnabled(manager.register(root: folder.path).id, enabled: true)
    _ = try manager.include(project.id, member: member.id, name: "Ledger")
    let draft = try save("Ledger retries use the staging key.", options: ["--project", "Ledger", "--draft"])
    XCTAssertFalse(try cli(["recall", "ledger retries"]).contains(draft))
    let current = try save("Ledger retries use a scoped key.", options: ["--replaces", draft, "--project", "Ledger"])
    XCTAssertTrue(try cli(["recall", "scoped key"], cwd: folder).contains(current))
    XCTAssertTrue(try cli(["expand", current, draft]).contains("staging key"))
    let stale = try command(["agent", "remember", "--replaces", draft, "--kind", "decision",
      "--summary", "Conflicting edit.", "--evidence", "Verified in tests."])
    XCTAssertEqual(stale.status, 3)
    XCTAssertTrue(stale.output.contains(current))
    XCTAssertEqual(try manager.startupPreview(member.id)["lines_used"], .number(0))
    _ = try manager.setEnabled(member.id, enabled: false)
    XCTAssertNotEqual(try command(["agent", "expand", current]).status, 0)
  }

  func testProjectOnlyAppCanStartBeforeHandshakeWithoutCreatingAWorkNoteStore() throws {
    try manager.setGlobalWorkNotes(false)
    let reference = try save("Verify packaging through an isolated build.")
    _ = try manager.applyReview(project.id, items: [
      .object(["ref": .string(reference), "action": .string("approve_startup")])])
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.workNotesFile.path))
    let text = try XCTUnwrap(hook([], cwd: repo))
    XCTAssertTrue(text.contains("Verify packaging through an isolated build."))
    XCTAssertLessThanOrEqual(text.utf16.count, 1200)
    XCTAssertFalse(text.contains("recall"))
    XCTAssertFalse(text.contains("pickup"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.workNotesFile.path))
    XCTAssertTrue(try manager.connections(project.id).isEmpty)
  }

  func testNewestAppHandshakeWinsAcrossWorkNotesPreferenceChanges() throws {
    _ = try manager.applyConnection(manager.previewConnection(agent: .antigravity, binary: helper, appBridge: true))
    try manager.setGlobalWorkNotes(false)
    try server(repo.path)
    XCTAssertEqual(try appStatus().appStatus, "Connected (native MCP)")
    XCTAssertTrue(try XCTUnwrap(hook([repo])).contains("Call recall"))
    try server("/")
    XCTAssertEqual(try appStatus().appStatus, "Bridge active (hook + CLI)")
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.workNotesFile.path))
    try manager.setGlobalWorkNotes(true)
    try server(repo.path)
    XCTAssertEqual(try appStatus().appStatus, "Connected (native MCP)")
    try manager.setGlobalWorkNotes(false)
    try server("/")
    XCTAssertEqual(try appStatus().appStatus, "Bridge active (hook + CLI)")
    XCTAssertFalse(try hook([repo])?.contains("Call recall") == true)
  }

  func testScopeScreeningAndUnboundMCPRejectWorkspaceOverrides() throws {
    let ref = try save("Release pin belongs to the current worktree.", options: ["--scope", "worktree"])
    let tree = root.appendingPathComponent("linked")
    XCTAssertEqual(try Run.command("/usr/bin/git", ["-C", repo.path, "worktree", "add", "--detach", tree.path]).status, 0)
    XCTAssertTrue(try cli(["recall", "release pin"]).contains(ref))
    XCTAssertFalse(try cli(["recall", "release pin", "--workspace", tree.path]).contains(ref))
    let secret = "npm_" + String(repeating: "a", count: 36)
    for args in [["remember", "--kind", "fact", "--summary", "Blocked save.", "--evidence", secret],
                 ["recall", "release", "--actor", "user"], ["recall", "release", "--limit", "9"],
                 ["expand", ref, "--max-tokens", "255"], ["pickup", "--workspace", "/"],
                 ["remember", "--kind", "fact", "--summary", "Bad scope.", "--evidence", "Fixture.", "--project", project.id]] {
      let result = try command(["agent"] + args)
      XCTAssertNotEqual(result.status, 0)
      XCTAssertFalse(result.output.contains(secret))
    }
    let unbound = try server("/")
    XCTAssertEqual(try request(unbound, "tools/list")["tools"], .array([]))
    for tool in ["recall", "expand", "remember", "pickup"] {
      let call = try request(unbound, "tools/call", ["name": .string(tool),
        "arguments": .object(["workspace": .string(repo.path), "query": .string("release")])])
      XCTAssertEqual(call["isError"], .bool(true))
      XCTAssertFalse(String(describing: call).contains(ref))
    }
    let unrelated = root.appendingPathComponent("unregistered")
    try IO.mkdir(unrelated)
    XCTAssertNotEqual(try command(["agent", "recall", "release"], cwd: unrelated).status, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: unrelated.appendingPathComponent(".memopier").path))
    try manager.excludeWorkNotes(root: repo.path, excluded: true)
    XCTAssertNotEqual(try command(["agent", "pickup"]).status, 0)
    _ = try manager.setEnabled(project.id, enabled: false)
    XCTAssertNotEqual(try command(["agent", "recall", "release"]).status, 0)
  }

  func testSkillIsOptInReviewedAndConflictSafeAcrossInstallUpgradeAndUndo() throws {
    let skill = AgentConfiguration.appBridgeFile(locations)
    let hook = locations.user(".gemini/config/hooks.json")
    let original = "{ \"another-group\" : {} }\n"
    try write(hook, original)
    let ordinary = try manager.previewConnection(agent: .antigravity, binary: helper, digestHook: true)
    XCTAssertFalse(ordinary.preview.contains("SKILL.md"))
    XCTAssertThrowsError(try manager.previewConnection(agent: .codex, binary: helper, appBridge: true))
    let plan = try manager.previewConnection(agent: .antigravity, binary: helper, appBridge: true)
    XCTAssertTrue(plan.digestHook && plan.preview.contains("SKILL.md"))
    XCTAssertNil(try IO.existing(skill))
    try write(skill, "Owner skill")
    XCTAssertThrowsError(try manager.applyConnection(plan))
    XCTAssertEqual(try IO.text(hook), original)
    try FileManager.default.removeItem(at: skill)
    let installed = try XCTUnwrap(manager.applyConnection(plan))
    let before = try IO.read(skill)
    let text = String(decoding: before, as: UTF8.self)
    for tool in ["pickup", "recall", "expand", "remember"] { XCTAssertTrue(text.contains("agent " + tool)) }
    XCTAssertFalse(try manager.previewConnection(agent: .antigravity, binary: helper, appBridge: true).hasChanges)
    let upgrade = try manager.previewConnection(agent: .antigravity, binary: executable("upgrade"), appBridge: true)
    let updated = try XCTUnwrap(manager.applyConnection(upgrade))
    XCTAssertNotEqual(try IO.read(skill), before)
    try manager.undoConnection(updated)
    XCTAssertEqual(try IO.read(skill), before)
    let disconnected = try XCTUnwrap(manager.applyConnection(manager.previewConnection(
      agent: .antigravity, binary: helper, disconnect: true)))
    XCTAssertNil(try IO.existing(skill))
    try manager.undoConnection(disconnected)
    XCTAssertEqual(try IO.read(skill), before)
    try write(skill, "User edit")
    let connectedHook = try IO.read(hook)
    XCTAssertThrowsError(try manager.undoConnection(installed))
    XCTAssertEqual(try IO.read(hook), connectedHook)
    XCTAssertEqual(try IO.text(skill), "User edit")
    try IO.atomic(before, to: skill)
    try manager.undoConnection(installed)
    XCTAssertNil(try IO.existing(skill))
    XCTAssertEqual(try IO.text(hook), original)
  }

  func testObservedAppCLIReadActivatesBridgeWithoutMasqueradingAsNativeMCP() throws {
    _ = try manager.applyConnection(manager.previewConnection(agent: .antigravity, binary: helper))
    try server("/")
    XCTAssertEqual(try appStatus().appStatus, "Writes notes only (MCP unbound)")
    _ = try manager.applyConnection(manager.previewConnection(agent: .antigravity, binary: helper, digestHook: true))
    try server("/")
    XCTAssertEqual(try appStatus().appStatus, "Limited (hook orientation only)")
    try note()
    try cli(["pickup"])
    let observed = try appStatus()
    XCTAssertEqual(observed.appStatus, "Bridge active (hook + CLI)")
    XCTAssertNotNil(observed.lastAppCLIRead)
    XCTAssertNil(observed.lastRead)
    XCTAssertEqual(observed.state, "settings_saved")
    try server(repo.path)
    XCTAssertEqual(try appStatus().appStatus, "Connected (native MCP)")
  }

  func testMissingOrRetargetedStableLauncherRevokesSavedHandshake() throws {
    let link = root.appendingPathComponent("bin/memopier")
    let target = try executable("Cellar/memopier/1/libexec")
    try IO.mkdir(link.deletingLastPathComponent())
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
    _ = try manager.applyConnection(manager.previewConnection(project.id, agent: .codex, binary: link.path, digestHook: true))
    func state() throws -> String { try XCTUnwrap(manager.agentStatuses(project.id).first { $0.agent == .codex }?.state) }
    try server(repo.path, host: .codex)
    XCTAssertEqual(try state(), "connected")
    try FileManager.default.removeItem(atPath: target)
    XCTAssertEqual(try state(), "unavailable")
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: executable("Cellar/memopier/2/libexec"))
    XCTAssertEqual(try state(), "pending_connection")
    try server(repo.path, host: .codex)
    XCTAssertEqual(try state(), "connected")
  }
}
