import Foundation
import MemoPierWire
import XCTest
@testable import MemoPierKit

final class DoctorCommandTests: FixtureTest {
  // Work Notes deliberately refuse macOS temporary directories.
  override var fixtureDirectory: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
  }
  private var manager: ProjectManager { ProjectManager(locations: locations) }
  private var cli: URL {
    Bundle(for: DoctorCommandTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("memopier")
  }

  private func runCLI(_ arguments: [String], from folder: URL? = nil, helper: URL? = nil,
                      input: Data? = nil) throws -> Run.Result {
    try Run.command((helper ?? cli).path, arguments, timeout: 6, input: input, outputLimit: 1 << 20,
      environment: [
        "MEMOPIER_HOME": locations.home.path, "MEMOPIER_DATA": locations.user("data").path,
        "HOME": locations.home.path, "PATH": "/usr/bin:/bin",
      ], directory: folder ?? root)
  }

  private func doctor(_ options: [String] = [], from folder: URL? = nil, helper: URL? = nil,
                      code: Int32, file: StaticString = #filePath, line: UInt = #line) throws -> MemoryJSON {
    let result = try runCLI(["doctor", "--json"] + options, from: folder, helper: helper)
    XCTAssertEqual(result.status, code, result.output, file: file, line: line)
    XCTAssertFalse(result.output.contains(locations.home.path), file: file, line: line)
    let report = try JSONDecoder().decode(MemoryJSON.self, from: Data(result.output.utf8))
    XCTAssertEqual(report["exit_code"], .number(Double(code)), file: file, line: line)
    XCTAssertEqual(report["format"], .number(1), file: file, line: line)
    return report
  }

  private func codes(_ report: MemoryJSON) -> Set<String> {
    Set(report["issues"]?.array?.compactMap { $0["code"]?.string } ?? [])
  }

  /// File bytes, permissions, inodes and modification times, including directories.
  /// Creating and then removing a lock or staging file still changes its parent.
  private func snapshot() throws -> [String: String] {
    let fm = FileManager.default
    let files = try XCTUnwrap(fm.enumerator(at: root, includingPropertiesForKeys: nil))
    var result: [String: String] = [:]
    for case let path as URL in files {
      let attributes = try fm.attributesOfItem(atPath: path.path)
      let bytes = attributes[.type] as? FileAttributeType == .typeRegular ? try IO.hash(IO.read(path, limit: 64 << 20)) : ""
      let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
      result[path.path] = "\(modified):\(attributes[.systemFileNumber] ?? 0):\(attributes[.posixPermissions] ?? 0):\(bytes)"
    }
    return result
  }

  func testFreshHomeAndOptionalProbeNeverCreateControlFiles() throws {
    let folder = locations.user("Empty")
    try IO.mkdir(folder)
    let before = try snapshot()
    let report = try doctor(from: folder, code: 2)
    XCTAssertEqual(report["errors"], .number(0))
    XCTAssertEqual(report["project"]?["folder"], .string("~/Empty"))
    XCTAssertGreaterThan(report["installation"]?["secret_rules"]?.number ?? 0, 0)
    XCTAssertTrue(report["issues"]?.array?.contains { $0["fix"]?.string?.contains("Run memopier init") == true } == true)
    let probed = try doctor(["--check-mcp"], from: folder, code: 2)
    XCTAssertEqual(probed["mcp"]?["tools"], .array([]))
    XCTAssertGreaterThan(probed["mcp"]?["cold_ms"]?.number ?? 0, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: manager.directory.path))
    XCTAssertEqual(before, try snapshot())
  }

  func testHealthyProjectProbePreservesStoreAndConnectionLogAndOmitsContent() throws {
    let folder = locations.user("Ledger")
    try IO.mkdir(folder)
    let pm = manager
    let project = try pm.setEnabled(pm.register(root: folder.path).id, enabled: true)
    _ = try pm.applyConnection(pm.previewConnection(project.id, agent: .claudeCode, binary: cli.path))
    try pm.recordConnection(project: project.id, actor: "claude-code", client: "claude-code", version: "private-peer-version")
    let session = MemoryConnection(locations: locations, path: folder.path, actor: "claude-code",
                                   project: project.id, profile: .agent)
    XCTAssertTrue(session.execute(MemoryRequest(operation: "remember", parameters: [
      "kind": .string("fact"), "summary": .string("Private memory text"), "evidence": .string("Private source text"),
    ])).ok)
    XCTAssertTrue(session.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("Private query text")])).ok)
    let before = try snapshot()
    let report = try doctor(["--check-mcp", "--project", project.id, "--verbose"], code: 0)
    XCTAssertEqual(report["mcp"]?["tools"], .array(["recall", "expand", "remember"].map(MemoryJSON.string)))
    XCTAssertEqual(report["project"]?["quick_check"], .string("ok"))
    XCTAssertEqual(report["project"]?["memories"]?["recall_only"], .number(1))
    XCTAssertEqual(report["project"]?["memories"]?["startup"], .number(0))
    let json = String(decoding: try Wire.encode(report), as: UTF8.self)
    let text = try runCLI(["doctor", "--verbose", "--project", folder.path])
    XCTAssertEqual(text.status, 0)
    XCTAssertTrue(text.output.contains("Healthy"))
    for forbidden in ["private-peer-version", "Private memory text", "Private source text", "Private query text"] {
      XCTAssertFalse(json.contains(forbidden) || text.output.contains(forbidden))
    }
    XCTAssertEqual(before, try snapshot())
  }

  func testProjectCodexHookNeedsFreshDeliveryAndHandshake() throws {
    let pm = manager
    let repo = try repository("codex")
    let project = try pm.setEnabled(pm.register(root: repo.path).id, enabled: true)
    _ = try pm.applyConnection(pm.previewConnection(project.id, agent: .codex, binary: cli.path, digestHook: true))
    let pending = try doctor(from: repo, code: 2)
    XCTAssertTrue(codes(pending).isSuperset(of: ["handshake", "codex_hook_trust"]))
    try pm.recordConnection(project: project.id, actor: "codex", client: "codex-mcp-client", version: "1.0.3")
    XCTAssertNotNil(MemoryCommand.briefOutput(format: "codex-hook", actor: "codex", project: "auto",
      cwd: repo.path, readOnly: false, locations: locations))
    let ready = try doctor(from: repo, code: 0)
    XCTAssertEqual(ready["agents"]?.array?.first { $0["agent"] == .string("codex") }?["brief_observed"], .bool(true))
  }

  func testDiagnosticMCPRoleRefusesToolCallsEvenWithARecognizedClient() throws {
    let pm = manager
    let repo = try repository("probe")
    _ = try pm.setEnabled(pm.register(root: repo.path).id, enabled: true)
    try pm.setGlobalWorkNotes(true)
    let frames = """
      {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"codex","version":"1"}}}
      {"jsonrpc":"2.0","method":"notifications/initialized"}
      {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"pickup"}}

      """
    let before = try snapshot()
    let result = try runCLI(["memory", "mcp", "--project", "auto", "--actor", "doctor", "--profile", "agent"],
                            from: repo, input: Data(frames.utf8))
    let replies = try result.output.split(separator: "\n").map {
      try JSONDecoder().decode(MemoryJSON.self, from: Data($0.utf8))
    }
    XCTAssertNil(replies.first?["result"]?["instructions"])
    XCTAssertEqual(replies.last?["error"]?["code"], .number(-32601))
    XCTAssertEqual(before, try snapshot())
  }

  func testBrokenHelperAndCellarVersionWarnAlongsideDisabledClaudeAndInvalidCodex() throws {
    let pm = manager
    let helper = try executable("Cellar/memopier/0.3.0/libexec")
    _ = try pm.applyConnection(pm.previewConnection(agent: .antigravity, binary: helper, digestHook: true))
    try FileManager.default.removeItem(atPath: helper)
    let secret = "ghp_" + String(repeating: "x", count: 36)
    try write(locations.user(".claude.json"), #"{"disabledMcpServers":["memopier"]}"#)
    try write(locations.user(".codex/config.toml"), "[invalid\nsecret = \"\(secret)\"\n")
    let before = try snapshot()
    let report = try doctor(code: 1)
    XCTAssertTrue(codes(report).isSuperset(of: ["configuration_conflict", "disabledMcpServers", "cellar", "helper"]))
    XCTAssertFalse(String(decoding: try Wire.encode(report), as: UTF8.self).contains(secret))
    XCTAssertTrue(try runCLI(["doctor"]).output.contains("/mcp enable memopier"))
    XCTAssertEqual(before, try snapshot())
  }

  func testMissingBundleAndCorruptRegistryAreReportedSeparately() throws {
    let token = "npm_" + String(repeating: "a", count: 36)
    let helper = root.appendingPathComponent(token + "/memopier")
    try IO.mkdir(helper.deletingLastPathComponent())
    try FileManager.default.copyItem(at: cli, to: helper)
    let missing = try doctor(helper: helper, code: 1)
    XCTAssertTrue(codes(missing).contains("resources"))
    XCTAssertFalse(String(decoding: try Wire.encode(missing), as: UTF8.self).contains(token))
    try write(manager.directory.appendingPathComponent("projects.json"), "Not a registry")
    let corrupt = try doctor(code: 1)
    XCTAssertEqual(codes(corrupt), ["registry"])
  }

  func testTrackedArtifactsAndMissingProjectStore() throws {
    let repo = try repository("tracked")
    let pm = manager
    let project = try pm.setEnabled(pm.register(root: repo.path).id, enabled: true)
    try write(repo.appendingPathComponent(".memopier/private"), "Synthetic fixture")
    XCTAssertNotNil(Run.git(repo.path, ["add", "-f", "--", ".memopier/private"]))
    let tracked = try doctor(from: repo, code: 1)
    XCTAssertTrue(codes(tracked).contains("tracked_artifacts"))
    XCTAssertNotNil(Run.git(repo.path, ["reset", "--", ".memopier/private"]))
    try FileManager.default.removeItem(atPath: project.store + "/memopier.sqlite")
    let before = try snapshot()
    let missing = try doctor(["--project", project.id], code: 1)
    XCTAssertTrue(codes(missing).contains("storage_unavailable"))
    XCTAssertEqual(before, try snapshot())
  }

  func testDisabledAndCorruptIncludesAreDistinguishedWithoutRecreatingStores() throws {
    let pm = manager
    let primary = try repository("primary")
    let other = try pm.register(root: repository("other").path)
    let owner = try pm.setEnabled(pm.register(root: primary.path).id, enabled: true)
    _ = try pm.include(owner.id, member: other.id)
    let disabled = try doctor(from: primary, code: 2)
    XCTAssertTrue(codes(disabled).contains("includes"))
    _ = try pm.setEnabled(other.id, enabled: true)
    let healthy = try doctor(from: primary, code: 0)
    XCTAssertEqual(healthy["project"]?["readable"], .number(1))
    try write(URL(fileURLWithPath: other.store + "/memopier.sqlite"), "Corrupt member")
    let before = try snapshot()
    XCTAssertTrue(codes(try doctor(from: primary, code: 1)).contains("includes"))
    XCTAssertEqual(before, try snapshot())
  }

  func testHookWriterYieldsToHerdwayAndNoticesDrift() throws {
    let pm = manager
    let repo = try repository("writer")
    try pm.setGlobalWorkNotes(true)
    _ = try pm.applyWriter(pm.previewWriter(mode: "hooks", agents: [.claudeCode], binary: cli.path))
    func state(_ code: Int32) throws -> String? {
      try doctor(from: repo, code: code)["work_notes"]?["writer"]?["state"]?.string
    }
    XCTAssertEqual(try state(2), "hooks_active")
    try pm.noteWriterStarted(writer: "Herdway", version: "fixture")
    XCTAssertEqual(try state(2), "yielded")
    try pm.noteWriterStopped(reason: .ownerQuit)
    try write(locations.user(".claude/settings.json"), "{}")
    let before = try snapshot()
    XCTAssertEqual(try state(1), "invalid")
    XCTAssertEqual(before, try snapshot())
  }

  func testWorkNotesLiveWALAppEvidenceStoppedWriterAndPermissionChecks() throws {
    let pm = manager
    let repo = try repository("notes")
    try pm.setGlobalWorkNotes(true)
    _ = try pm.applyConnection(pm.previewConnection(agent: .antigravity, binary: cli.path, digestHook: true))
    let now = Date().timeIntervalSince1970
    _ = try pm.putWorkNote(root: repo.path, note: .object([
      "session": .object(["agent": .string("codex"), "id": .string("fixture")]),
      "state": .string("ended"), "started": .number(now - 300), "last_record": .number(now - 20),
      "observed": .number(now), "folder": .string(repo.path), "filed_as": .string("started_here"),
      "last_reply": .object(["text": .string("Private work note payload")]),
    ]), now: now)
    try pm.noteWriterStarted(writer: "Herdway", version: "fixture")
    try pm.noteWriterStopped(reason: .ownerQuit)
    let connection = MemoryConnection(locations: locations, path: "/", actor: "antigravity",
                                      project: "auto", profile: .agent)
    connection.recordWorkNoteConnection(client: .object(["name": .string("antigravity-client")]),
      capabilities: .object(["extensions": .object(["com.google.antigravity/ui": .object([:])])]), bound: false)
    let db = try XCTUnwrap(pm.notesDatabase(writing: true))
    try pm.noteAudit("read.pickup", actor: "codex", detail: .object(["outcome": .string("busy")]), db: db)
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: pm.workNotesFile.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: pm.directory.path)
    let before = try snapshot()
    try withExtendedLifetime(db) {
      let report = try doctor(["--check-mcp"], from: repo, code: 2)
      let notes = report["work_notes"]
      XCTAssertEqual(report["mcp"]?["tools"], .array([.string("pickup")]))
      XCTAssertEqual(notes?["stored"], .number(1))
      XCTAssertEqual(notes?["put_lag_seconds"]?["median"], .number(20))
      XCTAssertEqual(notes?["busy_refusals_14d"], .number(1))
      XCTAssertTrue(codes(report).isSuperset(of: ["writer_stopped", "app_unbound", "worknotes_permissions", "control_permissions"]))
      let json = String(decoding: try Wire.encode(report), as: UTF8.self)
      XCTAssertTrue(json.contains("Limited (hook orientation only)"))
      XCTAssertFalse(json.contains("Private work note payload"))
      XCTAssertEqual(before, try snapshot())
    }
    try pm.excludeWorkNotes(root: repo.path, excluded: true)
    let excluded = try doctor(["--check-mcp"], from: repo, code: 2)
    XCTAssertEqual(excluded["work_notes"]?["excluded"], .bool(true))
    XCTAssertEqual(excluded["mcp"]?["tools"], .array([]))
  }

  func testLegacyDoctorRemainsSeparateAndModernGrammarIsStrict() throws {
    let legacy = try runCLI(["legacy", "doctor", "--since", "2026-01-01"])
    XCTAssertEqual(legacy.status, 0)
    let report = try JSONDecoder().decode(MemoryJSON.self, from: Data(legacy.output.utf8))
    XCTAssertEqual(report["network"], .string("none"))
    XCTAssertEqual(report["data_directory"], .string(locations.user("data").path))
    XCTAssertNil(report["installation"])
    for arg in [["--since", "2026-01-01"], ["--project"], ["--project", "--json"], ["--apply"]] {
      XCTAssertEqual(try runCLI(["doctor"] + arg).status, 1)
    }
  }
}
