import Darwin
import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

/// Product regressions: useful startup context, honest connection status and safe retries.
final class ReadinessAuditTests: FixtureTest {
  var manager: ProjectManager!
  var project: ManagedProject!

  override func setUpWithError() throws {
    try super.setUpWithError()
    manager = ProjectManager(locations: locations)
    project = try manager.setEnabled(
      manager.register(root: repository("audit").path).id, enabled: true)
  }

  func agent(_ actor: String = "codex") -> MemoryConnection {
    MemoryConnection(
      locations: locations, path: project.root, actor: actor, project: project.id, profile: .agent)
  }

  func seed(_ records: [MemoryRecord]) throws {
    let connection = agent()
    try connection.withPolicy {
      let store = try Store(
        Locations(home: locations.home, data: URL(fileURLWithPath: project.store)),
        access: connection.managedAccess)
      try store.db.transaction {
        for record in records { try store.save(record, expected: nil) }
      }
    }
  }

  func record(_ text: String, kind: String = "fact", updated: Double = 1) -> MemoryRecord {
    var record = MemoryRecord(workspace: project.id, statement: text)
    record.kind = kind
    record.authority = "agent"
    record.createdBy = "claude-code"
    record.reviewedBy = "user"
    record.updated = updated
    return record
  }

  func testDigestKeepsOlderConstraintsBeyondTheRecentWindow() throws {
    try seed(
      [record("Never deploy without owner approval", kind: "constraint")]
        + (0..<205).map { record("Recent fact \($0)", updated: Double($0 + 2)) })
    let digest = try XCTUnwrap(agent().digest())
    XCTAssertTrue(digest.contains("Never deploy without owner approval"), digest)
  }

  func testExpiredRecordsCannotCrowdUsefulMemoriesOutOfDigest() throws {
    let expired = (0..<205).map { i -> MemoryRecord in
      var r = record("Expired fact \(i)", updated: Double(i + 2))
      r.expiresAt = 1
      return r
    }
    try seed([record("Build with swift test")] + expired)
    let digest = try XCTUnwrap(agent().digest())
    XCTAssertTrue(digest.contains("Build with swift test"), digest)
    XCTAssertFalse(digest.contains("Expired fact"), digest)
  }

  func testDigestSkipsAnOversizedHighlightAndKeepsSmallUsefulOnes() throws {
    // The second complete constraint cannot fit the remaining budget; a short fact can.
    try seed([
      record(String(repeating: "😀", count: 400), kind: "constraint", updated: 3),
      record(String(repeating: "😀", count: 399), kind: "constraint", updated: 2),
      record("Build with swift test"),
    ])
    let digest = try XCTUnwrap(agent().digest())
    XCTAssertTrue(digest.contains("Build with swift test"), digest)
    XCTAssertLessThanOrEqual(digest.utf16.count, 1200)
  }

  func testDigestPreservesScopeAndExpiryInTheContextTheAgentSees() throws {
    let branch = try XCTUnwrap(Run.git(project.root, ["symbolic-ref", "--short", "HEAD"]))
    var scoped = record("Use staging deploys", kind: "constraint")
    scoped.applicability = MemoryApplicability(scope: "branch", branch: branch)
    scoped.expiresAt = 2_000_000_000
    try seed([scoped])
    let digest = try XCTUnwrap(agent().digest())
    XCTAssertTrue(digest.contains("branch " + branch), digest)
    XCTAssertTrue(digest.contains("until " + AgentSurface.date(2_000_000_000)), digest)
  }

  func configureAndConnect() throws {
    try write(
      locations.user(".codex/config.toml"),
      AgentConfiguration.plan(.codex, binary: try executable())["config_toml"]!.string!)
    let connection = agent()
    try connection.bind()
    connection.recordConnection(client: .object(["name": .string("codex")]))
    XCTAssertEqual(try codexStatus().state, "connected")
  }

  func codexStatus() throws -> AgentStatus {
    try XCTUnwrap(manager.agentStatuses(project.id).first { $0.agent == .codex })
  }

  func testConnectionEvidenceDoesNotSurviveRevocation() throws {
    try configureAndConnect()
    _ = try manager.setEnabled(project.id, enabled: false)
    XCTAssertEqual(try codexStatus().state, "disabled")
    _ = try manager.setEnabled(project.id, enabled: true)
    XCTAssertEqual(try codexStatus().state, "pending_connection")
    // A new handshake verifies the new authorization; retain the historical count.
    try configureAndConnect()
    XCTAssertEqual(try codexStatus().sessions, 2)
  }

  func testUnavailableProjectCannotReportConnected() throws {
    try configureAndConnect()
    try FileManager.default.moveItem(
      atPath: project.root, toPath: root.appendingPathComponent("moved").path)
    XCTAssertEqual(try codexStatus().state, "unavailable")
  }

  func testAgentRevisionRetryWorksWithoutAnUndisclosedRequestID() throws {
    let original = agent().execute(MemoryRequest(operation: "remember", parameters: agentInput()))
    let base = try XCTUnwrap(agentRefs(original).first)
    var parameters = agentInput("Build cache now uses the green directory")
    parameters["replaces"] = .string(base)
    let request = MemoryRequest(operation: "remember", parameters: parameters)
    let first = agent().execute(request)
    XCTAssertTrue(first.ok, "\(first)")
    // The advertised agent schema has no request_id. Retry exactly what it exposes.
    let retry = agent().execute(request)
    XCTAssertTrue(retry.ok, "\(retry)")
    XCTAssertEqual(retry.replayed, true)
    XCTAssertEqual(agentRefs(retry), agentRefs(first))
    var changed = parameters
    changed["summary"] = .string("Different conclusion from the same stale revision")
    XCTAssertEqual(
      agent().execute(MemoryRequest(operation: "remember", parameters: changed)).error?.code,
      "version_conflict")
  }

  func testOwnerListingRechecksBranchApplicabilityOnEachRequest() throws {
    let branch = try XCTUnwrap(Run.git(project.root, ["symbolic-ref", "--short", "HEAD"]))
    try seed(
      (0..<100).map { i in
        var r = record("Scoped procedure \(i)")
        r.applicability = MemoryApplicability(scope: "branch", branch: branch)
        return r
      })
    let owner = MemoryConnection(
      locations: locations, path: project.root, actor: "user", project: project.id)
    let request = MemoryRequest(
      operation: "list",
      parameters: [
        "limit": .number(100), "max_bytes": .number(262_144), "max_tokens": .number(65_536),
      ])
    let before = try XCTUnwrap(owner.execute(request).result?["items"]?.array)
    XCTAssertEqual(before.count, 100)
    XCTAssertTrue(before.allSatisfy { $0["recalled"] == .bool(true) })
    XCTAssertNotNil(Run.git(project.root, ["checkout", "-qb", "another-branch"]))
    let after = try XCTUnwrap(owner.execute(request).result?["items"]?.array)
    XCTAssertEqual(after.count, 100)
    XCTAssertTrue(after.allSatisfy { $0["recalled"] == .bool(false) })
  }

  func testOutputTimeoutAndClosedReaderDoNotLeaveDescriptorFlagsChanged() throws {
    let pipe = Pipe()
    let descriptor = pipe.fileHandleForWriting.fileDescriptor
    let flags = fcntl(descriptor, F_GETFL)
    let noSignal = fcntl(descriptor, F_GETNOSIGPIPE)
    let start = Date()
    XCTAssertThrowsError(
      try MemoryOutput.write(
        Data(repeating: 65, count: 1 << 20), descriptor: descriptor, timeout: 0.05))
    XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    // Darwin adds internal status bits when a pipe buffer grows. Compare the mutable
    // options this writer owns, not those kernel-maintained bits.
    XCTAssertEqual(fcntl(descriptor, F_GETFL) & O_NONBLOCK, flags & O_NONBLOCK)
    XCTAssertEqual(fcntl(descriptor, F_GETNOSIGPIPE), noSignal)
    try pipe.fileHandleForReading.close()
    XCTAssertThrowsError(try MemoryOutput.write(Data([65]), descriptor: descriptor))
    XCTAssertEqual(fcntl(descriptor, F_GETFL) & O_NONBLOCK, flags & O_NONBLOCK)
    XCTAssertEqual(fcntl(descriptor, F_GETNOSIGPIPE), noSignal)
  }

  func testOldConnectionLogsRequireANewHandshake() throws {
    try configureAndConnect()
    let file = manager.directory.appendingPathComponent("connections.json")
    var log = try JSONDecoder().decode(ConnectionLog.self, from: Data(contentsOf: file))
    log.projects[project.id]![0].generation = nil
    try IO.json(log, to: file)
    XCTAssertEqual(try codexStatus().state, "pending_connection")
    try configureAndConnect()
    XCTAssertEqual(try codexStatus().sessions, 2)
  }
}
