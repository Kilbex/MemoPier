import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

private final class HeldLock: @unchecked Sendable { var lock: FileLock? }

/// Findings of the independent review of the cross-agent iteration, each reproduced first.
final class ReviewRegressionTests: FixtureTest {
  func enable(_ path: URL) throws -> (ProjectManager, ManagedProject) {
    let manager = ProjectManager(locations: locations)
    return (manager, try manager.setEnabled(manager.register(root: path.path).id, enabled: true))
  }
  func agent(_ p: ManagedProject, _ actor: String = "codex", path: String? = nil)
    -> MemoryConnection
  {
    MemoryConnection(
      locations: locations, path: path ?? p.root, actor: actor, project: p.id, profile: .agent)
  }
  func call(_ c: MemoryConnection, _ op: String, _ args: [String: MemoryJSON]) -> MemoryResponse {
    c.execute(MemoryRequest(operation: op, parameters: args))
  }
  func text(_ r: MemoryResponse) -> String { r.result?["text"]?.string ?? r.error?.message ?? "" }

  // Linked worktrees share project memory automatically, while branch scope stays local.
  func testAutoResolutionServesNestedLinkedWorktreeWithItsOwnBranch() throws {
    let repo = try repository("nested")
    let (_, p) = try enable(repo)
    var input = agentInput("Main branch only rule")
    input["scope"] = .string("branch")
    XCTAssertTrue(call(agent(p, "claude-code"), "remember", input).ok)
    let tree = repo.appendingPathComponent(".claude/worktrees/feature")
    XCTAssertNotNil(Run.git(repo.path, ["worktree", "add", "-q", "-b", "feature", tree.path]))
    let auto = MemoryConnection(
      locations: locations, path: tree.path, actor: "codex", project: MemoryConnection.automatic,
      profile: .agent)
    try auto.bind()
    XCTAssertFalse(auto.unbound)
    XCTAssertEqual(auto.projectID, p.id)
    XCTAssertTrue(call(auto, "recall", ["query": .string("rule")]).result?["text"]?.string?.contains("No project memory") == true)
    // The main checkout's own subfolders still resolve.
    let sub = repo.appendingPathComponent("Sources")
    try IO.mkdir(sub)
    let inside = MemoryConnection(
      locations: locations, path: sub.path, actor: "codex", project: MemoryConnection.automatic,
      profile: .agent)
    try inside.bind()
    XCTAssertEqual(inside.projectID, p.id)
  }

  func testAgentRevisionKeepsDetailsEvidenceAndNeverUnpublishes() throws {
    let (_, p) = try enable(try repository("revise"))
    var input = agentInput("Deploy script needs the staging flag")
    input["details"] = .string("Run ./deploy --staging; prod requires sign-off.")
    let ref = try XCTUnwrap(agentRefs(call(agent(p, "claude-code"), "remember", input)).first)
    var revision = agentInput("Deploy script needs the --staging flag")
    revision["evidence"] = .string("Codex re-ran the script")
    revision["replaces"] = .string(ref)
    var draft = revision
    draft["draft"] = .bool(true)
    let refused = call(agent(p), "remember", draft)
    XCTAssertEqual(refused.error?.code, "invalid_transition")
    let revised = try XCTUnwrap(agentRefs(call(agent(p), "remember", revision)).first)
    let shown = text(call(agent(p), "expand", ["refs": .array([.string(revised)])]))
    XCTAssertTrue(shown.contains("prod requires sign-off"), shown)
    XCTAssertTrue(shown.contains("Verified with the build fixture"), shown)
    XCTAssertTrue(shown.contains("Codex re-ran the script"), shown)
  }

  func testExpandReturnsEveryRequestedReference() throws {
    let (_, p) = try enable(try repository("expand"))
    let refs = (0..<5).flatMap {
      agentRefs(call(agent(p), "remember", agentInput("Probe fact number \($0)")))
    }
    XCTAssertEqual(refs.count, 5)
    let shown = text(call(agent(p), "expand", ["refs": .array(refs.map(MemoryJSON.string))]))
    XCTAssertEqual(refs.filter(shown.contains).count, 5, shown)
    XCTAssertFalse(shown.contains("did not fit"), shown)
  }

  func testWorktreeMemoriesSavedWithDeviceNumberIdentityStillApply() throws {
    let (_, p) = try enable(try repository("legacy-worktree"))
    let full = MemoryConnection(locations: locations, path: p.root, actor: "user", project: p.id)
    var input = rememberInput("Worktree scoped legacy note")
    input["applicability"] = .object([
      "scope": .string("worktree"), "worktree": .string(Wire.fileIdentity(p.root)!),
    ])
    XCTAssertTrue(
      full.execute(MemoryRequest(operation: "remember", requestID: "w", parameters: input)).ok)
    XCTAssertEqual(
      agentRefs(call(agent(p), "recall", ["query": .string("legacy note")])).count, 1)
  }

  // Identities written before durable identities upgrade one at a time when they match;
  // a folder that is away during the first registry access is not stranded.
  func testRegistryUpgradeWaitsForUnavailableFolders() throws {
    let repo = try repository("away")
    let (manager, p) = try enable(repo)
    var old = p
    old.bindings[0].identity = Wire.fileIdentity(p.root)!
    old.bindings[0].gitIdentity = Run.git(
      p.root, ["rev-parse", "--path-format=absolute", "--git-common-dir"]
    ).flatMap { Wire.fileIdentity($0) }
    old.storeIdentity = Wire.fileIdentity(p.store)!
    let file = manager.directory.appendingPathComponent("projects.json")
    try IO.json(MemoryJSON.object(["format": .number(1), "projects": try .value([old])]), to: file)
    let away = root.appendingPathComponent("elsewhere")
    try FileManager.default.moveItem(at: repo, to: away)
    _ = try? ProjectManager(locations: locations).inspect()
    try FileManager.default.moveItem(at: away, to: repo)
    XCTAssertTrue(call(agent(p), "recall", ["query": .string("x")]).ok)
    let upgraded = try JSONDecoder().decode(MemoryJSON.self, from: Data(contentsOf: file))
    XCTAssertEqual(
      upgraded["projects"]?.array?.first?["bindings"]?.array?.first?["identity"],
      .string(Wire.persistentIdentity(repo.path)!))
  }

  func testClaudeImportSkipsOneUnsafeFileAndKeepsTheRest() throws {
    let repo = try repository("import")
    let (manager, p) = try enable(repo)
    let folder = memory(repo)
    try write(folder.appendingPathComponent("MEMORY.md"), "- index\n")
    try write(
      folder.appendingPathComponent("good.md"),
      "---\nname: good\ndescription: Good durable note about builds\nmetadata:\n  type: project\n---\n\nBody.\n"
    )
    try write(
      folder.appendingPathComponent("bad.md"),
      "---\nname: bad\ndescription: \"Escaped zero\\u200bwidth note\"\nmetadata:\n  type: project\n---\n\nBody.\n"
    )
    let report = try manager.importClaudeMemory(p.id)
    XCTAssertEqual(report["counts"]?["created"], .number(1), "\(report)")
    XCTAssertEqual(report["counts"]?["skipped_secret_or_hidden_characters"], .number(1))
    XCTAssertEqual(
      agentRefs(call(agent(p), "recall", ["query": .string("durable builds")])).count, 1)
  }

  func testRestoreNeverPublishesWhatWasNotPublished() throws {
    let (_, p) = try enable(try repository("restore"))
    let full = MemoryConnection(locations: locations, path: p.root, actor: "codex", project: p.id)
    let observed = try XCTUnwrap(
      full.execute(
        MemoryRequest(
          operation: "observe", requestID: "o",
          parameters: ["summary": .string("Unverified port note"), "kind": .string("fact")])
      ).result?["ref"])
    let retired = try XCTUnwrap(
      full.execute(
        MemoryRequest(
          operation: "retire", requestID: "r",
          parameters: [
            "id": observed["id"]!, "expected_version": observed["version"]!,
            "reason": .string("x"),
          ])
      ).result?["ref"])
    let restored = full.execute(
      MemoryRequest(
        operation: "restore", requestID: "s",
        parameters: ["id": retired["id"]!, "expected_version": retired["version"]!]))
    XCTAssertEqual(restored.error?.code, "invalid_transition")
  }

  func testListPagesAreContiguousWhenAnItemExceedsTheBudget() throws {
    let (_, p) = try enable(try repository("paging"))
    let user = MemoryConnection(locations: locations, path: p.root, actor: "user", project: p.id)
    for summary in [
      "S4 short", "S3 short", "S2 short", "BIG " + String(repeating: "缓存数据目录 ", count: 55),
      "S1 short",
    ] {
      XCTAssertTrue(
        user.execute(
          MemoryRequest(
            operation: "remember", requestID: UUID().uuidString,
            parameters: rememberInput(summary))
        ).ok)
      Thread.sleep(forTimeInterval: 0.01)
    }
    var seen: [String] = []
    var offset: MemoryJSON = .number(0)
    while offset != .null {
      let page = user.execute(
        MemoryRequest(
          operation: "list",
          parameters: ["offset": offset, "limit": .number(3), "max_bytes": .number(4000)]))
      XCTAssertTrue(page.ok, page.error?.message ?? "")
      seen += (page.result?["items"]?.array ?? []).compactMap {
        $0["summary"]?.string.map { String($0.prefix(3)) }
      }
      offset = page.result?["next_offset"] ?? .null
    }
    XCTAssertEqual(seen, ["S1 ", "BIG", "S2 ", "S3 ", "S4 "])
  }

  // Every lock acquisition for one MCP message shares one waiting budget.
  func testInitializeWithAStuckLockHolderWaitsOnceNotPerStep() throws {
    let (manager, p) = try enable(try repository("stuck"))
    for project in [MemoryConnection.automatic, p.id] {
      let connection = MemoryConnection(
        locations: locations, path: p.root, actor: "codex", project: project, profile: .agent)
      connection.manager.lockWait = 0.4
      let holder = HeldLock()
      holder.lock = try FileLock(manager.directory.appendingPathComponent("policy.lock"))
      let server = MemoryMCP(connection)
      let line = Data(
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"codex","version":"1"}}}"#
          .utf8)
      let started = Date()
      let response = connection.manager.withDeadline(connection.manager.lockWait) {
        () -> MemoryJSON? in
        do { return try connection.withPolicy { server.handle(line) } } catch {
          return server.denied(line, error: error)
        }
      }
      XCTAssertNotNil(response?["result"])
      XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, project)
      holder.lock = nil
    }
  }

  func testDigestStaysUnderTheInstructionCapInUTF16Units() throws {
    let (_, p) = try enable(try repository("emoji"))
    for i in 0..<8 {
      var input = agentInput(String(repeating: "😀发布", count: 120) + " \(i)")
      input["kind"] = .string(i < 3 ? "constraint" : "decision")
      XCTAssertTrue(call(agent(p, "user"), "remember", input).ok)
    }
    let digest = try XCTUnwrap(agent(p, "claude-code").digest())
    let instructions = MemoryProfile.agent.instructions(readOnly: false) + "\n\n" + digest
    XCTAssertLessThanOrEqual(digest.utf16.count, 1200)
    XCTAssertLessThan(instructions.utf16.count, 2048)
  }
}
