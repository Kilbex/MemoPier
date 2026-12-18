import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class AgentMemoryIdentityTests: FixtureTest {
  func testPersistentBindingSurvivesRemoteRenameMoveAndWorktree() throws {
    let store = try Store(locations)
    let resolver = Identity(store)
    let repo = try repository("persistent")
    XCTAssertNotNil(
      Run.git(repo.path, ["remote", "add", "origin", "https://example.invalid/old.git"]))
    let original = try resolver.resolve(repo.path, persistent: true)
    let binding = try IO.read(repo.appendingPathComponent(".git/" + RepositoryBinding.filename))
    XCTAssertNotNil(
      Run.git(repo.path, ["remote", "set-url", "origin", "https://example.invalid/renamed.git"]))
    XCTAssertEqual(try resolver.resolve(repo.path, persistent: true).workspace, original.workspace)
    let moved = root.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: repo, to: moved)
    XCTAssertEqual(try resolver.resolve(moved.path, persistent: true).workspace, original.workspace)
    let worktree = root.appendingPathComponent("linked")
    XCTAssertNotNil(Run.git(moved.path, ["worktree", "add", "--detach", worktree.path]))
    XCTAssertEqual(
      try resolver.resolve(worktree.path, persistent: true).workspace, original.workspace)
    XCTAssertEqual(
      try IO.read(moved.appendingPathComponent(".git/" + RepositoryBinding.filename)), binding)
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: worktree.appendingPathComponent(RepositoryBinding.filename).path))
    XCTAssertEqual(
      try Run.command("/usr/bin/git", ["-C", moved.path, "status", "--porcelain"]).output, "")
  }

  func testUnbornBindingCorruptionAndCopiedForkFailClosed() throws {
    let store = try Store(locations)
    let resolver = Identity(store)
    let unborn = root.appendingPathComponent("unborn")
    XCTAssertEqual(try Run.command("/usr/bin/git", ["init", "-q", unborn.path]).status, 0)
    let identity = try resolver.resolve(unborn.path, persistent: true)
    let moved = root.appendingPathComponent("unborn-moved")
    try FileManager.default.moveItem(at: unborn, to: moved)
    XCTAssertEqual(try resolver.resolve(moved.path, persistent: true).workspace, identity.workspace)
    let binding = moved.appendingPathComponent(".git/" + RepositoryBinding.filename)
    try write(binding, "corrupt identity")
    XCTAssertThrowsError(try resolver.resolve(moved.path, persistent: true)) { error in
      XCTAssertEqual((error as? MemoryAPIError)?.code, "repository_binding_invalid")
    }
    XCTAssertEqual(try IO.text(binding), "corrupt identity")

    let repo = try repository("origin")
    XCTAssertNotNil(
      Run.git(repo.path, ["remote", "add", "origin", "https://example.invalid/original.git"]))
    _ = try resolver.resolve(repo.path, persistent: true)
    let copy = root.appendingPathComponent("fork")
    try FileManager.default.copyItem(at: repo, to: copy)
    XCTAssertNotNil(
      Run.git(copy.path, ["remote", "set-url", "origin", "https://example.invalid/fork.git"]))
    XCTAssertThrowsError(try resolver.resolve(copy.path, persistent: true)) { error in
      XCTAssertEqual((error as? MemoryAPIError)?.code, "identity_conflict")
    }
    XCTAssertTrue(try store.db.run("SELECT id FROM checkouts WHERE path=?", [copy.path]).isEmpty)
  }

  func testBindingPublicationCannotReplaceWinnerOrFollowChangedParent() throws {
    let directory = root.appendingPathComponent("publication")
    try IO.mkdir(directory)
    let first = try AnchoredDirectory(directory)
    let second = try AnchoredDirectory(directory)
    XCTAssertTrue(try first.createIfAbsent(Data("winner".utf8), name: "identity"))
    XCTAssertFalse(try second.createIfAbsent(Data("loser".utf8), name: "identity"))
    XCTAssertEqual(try IO.text(directory.appendingPathComponent("identity")), "winner")
    let mode =
      try FileManager.default.attributesOfItem(
        atPath: directory.appendingPathComponent("identity").path)[.posixPermissions] as? NSNumber
    XCTAssertEqual(mode?.intValue, 0o600)
    let renamed = root.appendingPathComponent("publication-old")
    try FileManager.default.moveItem(at: directory, to: renamed)
    try IO.mkdir(directory)
    XCTAssertThrowsError(try first.createIfAbsent(Data("wrong parent".utf8), name: "new-identity"))
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: directory.appendingPathComponent("new-identity").path))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: renamed.path), ["identity"])
  }

  func testConnectionReleasesLockAndRefusesReusedRepositoryPath() throws {
    let repo = try repository("connection")
    let connection = MemoryConnection(locations: locations, path: repo.path, actor: "agent")
    let first = connection.execute(
      MemoryRequest(
        operation: "observe", requestID: "one", parameters: ["summary": .string("Private memory")]))
    XCTAssertTrue(first.ok)
    do {
      let store = try Store(locations)
      XCTAssertEqual(try store.records().count, 1)
    }
    try FileManager.default.moveItem(
      at: repo, to: root.appendingPathComponent("previous-repository"))
    _ = try repository("connection")
    XCTAssertNotNil(Run.git(repo.path, ["checkout", "--orphan", "unrelated-root"]))
    XCTAssertEqual(
      try Run.command(
        "/usr/bin/git",
        [
          "-C", repo.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
          "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", "-c", "core.hooksPath=/dev/null",
          "commit", "--allow-empty", "-qm", "unrelated replacement",
        ],
        environment: Self.isolatedGitEnv
      ).status, 0)
    let response = connection.execute(
      MemoryRequest(operation: "search", parameters: ["query": .string("Private")]))
    XCTAssertFalse(response.ok)
    XCTAssertNil(response.result)
  }
}

final class AgentMemoryMigrationTests: FixtureTest {
  func testSchemaOneMigrationKeepsCanonicalVersionsAndRebuildsSearch() throws {
    let repo = try repository("migration")
    var id = ""
    var workspace = ""
    var originalJSON = ""
    do {
      let store = try Store(locations)
      workspace = try Identity(store).resolve(repo.path).workspace
      let record = MemoryRecord(workspace: workspace, statement: "旧项目缓存 legacy migration")
      id = record.id
      try store.save(record, expected: nil)
      originalJSON = try XCTUnwrap(
        store.db.run("SELECT json FROM versions WHERE record_id=?", [id]).first?["json"])
      // Restore the schema-1 layout, representing an existing installation.
      for table in ["memory_search", "memory_sources", "memory_audit", "memory_requests"] {
        try store.db.run("DROP TABLE \(table)")
      }
      for action in ["update", "delete"] { try store.db.run("DROP TRIGGER versions_no_\(action)") }
      try store.db.run("PRAGMA user_version=1")
    }
    do {
      let upgraded = try Store(locations)
      XCTAssertEqual(try upgraded.db.run("PRAGMA user_version").first?["user_version"], "3")
      XCTAssertEqual(
        try upgraded.db.run("SELECT json FROM versions WHERE record_id=?", [id]).first?["json"],
        originalJSON)
      let service = try MemoryService(store: upgraded, workspace: workspace, actor: "reader")
      let response = service.execute(
        MemoryRequest(operation: "search", parameters: ["query": .string("缓存")]))
      XCTAssertTrue(response.ok)
      XCTAssertEqual(response.result?["items"]?.array?.first?["state"]?.string, "legacy_active")
      XCTAssertThrowsError(try upgraded.db.run("DELETE FROM versions"))
      try upgraded.db.run("PRAGMA user_version=999")
    }
    XCTAssertThrowsError(try Store(locations))
  }

  func testSchemaTwoRebuildExcludesUnsafeHandoffsWithoutChangingHistory() throws {
    let repo = try repository("handoff-migration")
    let credential = "{\"api_key\":\"migrationmarker-secret-value\"}"
    var workspace = ""
    var unsafeRefs: [MemoryReference] = []
    var originalVersions: [String] = []
    do {
      let store = try Store(locations)
      workspace = try Identity(store).resolve(repo.path).workspace
      for unsafeField in ["goal", "constraint", "metadata"] {
        let goal = unsafeField == "goal" ? credential : "migrationmarker handoff"
        var record = MemoryRecord(workspace: workspace, statement: goal)
        record.authority = "agent"
        record.handoff = MemoryHandoff(
          goal: goal, constraints: unsafeField == "constraint" ? [credential] : [], completed: [],
          next: [],
          questions: [])
        record.topicKey = unsafeField == "metadata" ? credential : nil
        try store.save(record, expected: nil)
        unsafeRefs.append(MemoryReference(id: record.id, version: 1))
        originalVersions.append(
          try XCTUnwrap(
            store.db.run("SELECT json FROM versions WHERE record_id=?", [record.id]).first?["json"])
        )
        for table in ["memory_search", "search_words", "search_tri"] {
          XCTAssertTrue(try store.db.run("SELECT id FROM \(table) WHERE id=?", [record.id]).isEmpty)
        }
        // Recreate the stale index entry produced by the old serialized-text check.
        try store.db.run("DELETE FROM memory_search WHERE id=?", [record.id])
        try store.db.run(
          "INSERT INTO memory_search(id,workspace,title,body) VALUES(?,?,?,?)",
          [record.id, workspace, "migrationmarker", "migrationmarker"])
        for table in ["search_words", "search_tri"] {
          try store.db.run("DELETE FROM \(table) WHERE id=?", [record.id])
          try store.db.run(
            "INSERT INTO \(table)(id,workspace,text) VALUES(?,?,?)",
            [record.id, workspace, "migrationmarker"])
        }
      }
      var safe = MemoryRecord(workspace: workspace, statement: "migrationmarker safe handoff")
      safe.authority = "agent"
      safe.handoff = MemoryHandoff(
        goal: safe.statement, constraints: [], completed: [], next: [], questions: [])
      try store.save(safe, expected: nil)
      try store.db.run("PRAGMA user_version=2")
    }
    let upgraded = try Store(locations)
    XCTAssertEqual(try upgraded.db.run("PRAGMA user_version").first?["user_version"], "3")
    for (index, ref) in unsafeRefs.enumerated() {
      XCTAssertEqual(
        try upgraded.db.run("SELECT json FROM versions WHERE record_id=?", [ref.id]).first?["json"],
        originalVersions[index])
      let response = try MemoryService(store: upgraded, workspace: workspace, actor: "reader")
        .execute(
          MemoryRequest(operation: "get", parameters: ["refs": try .value([ref])]))
      XCTAssertFalse(response.ok)
      XCTAssertEqual(response.error?.code, "unsafe_content")
    }
    let service = try MemoryService(store: upgraded, workspace: workspace, actor: "reader")
    let response = service.execute(
      MemoryRequest(
        operation: "search",
        parameters: [
          "query": .string("migrationmarker"), "states": .array([.string("handoff")]),
        ]))
    XCTAssertTrue(response.ok)
    XCTAssertEqual(response.result?["items"]?.array?.count, 1)
    XCTAssertEqual(
      response.result?["items"]?.array?.first?["summary"]?.string, "migrationmarker safe handoff")
    XCTAssertEqual(try upgraded.search("migrationmarker", workspace: workspace).count, 1)
    for table in ["memory_search", "search_words", "search_tri"] {
      for ref in unsafeRefs {
        XCTAssertTrue(try upgraded.db.run("SELECT id FROM \(table) WHERE id=?", [ref.id]).isEmpty)
      }
    }
  }
}

final class AgentMemoryTransportTests: FixtureTest {
  func rpc(
    _ server: MemoryMCP, _ method: String, id: MemoryJSON? = .number(1),
    parameters: [String: MemoryJSON] = [:]
  ) throws -> MemoryJSON? {
    var message: [String: MemoryJSON] = [
      "jsonrpc": .string("2.0"), "method": .string(method), "params": .object(parameters),
    ]
    message["id"] = id
    return server.handle(try Wire.encode(MemoryJSON.object(message)))
  }
  func initialize(_ server: MemoryMCP) throws {
    let response = try rpc(
      server, "initialize",
      parameters: [
        "protocolVersion": .string("2025-11-25"),
        "capabilities": .object([:]),
        "clientInfo": .object(["name": .string("fixture"), "version": .string("1")]),
      ])
    XCTAssertEqual(response?["result"]?["protocolVersion"]?.string, "2025-11-25")
    XCTAssertNil(try rpc(server, "notifications/initialized", id: nil))
  }
  func testMCPDiscoveryLifecycleErrorsAndStructuredContent() throws {
    let server = MemoryMCP(
      MemoryConnection(locations: locations, path: try repository("rpc").path, actor: "rpc-agent"))
    XCTAssertEqual(try rpc(server, "tools/list")?["error"]?["code"]?.number, -32002)
    XCTAssertEqual(server.handle(Data("{".utf8))?["error"]?["code"]?.number, -32700)
    try initialize(server)
    let tools = try XCTUnwrap(rpc(server, "tools/list")?["result"]?["tools"]?.array)
    XCTAssertEqual(tools.count, MemoryContracts.operations.filter { !MemoryService.ownerOperations.contains($0.name) }.count)
    let tool = try XCTUnwrap(tools.first { $0["name"]?.string == "memopier_review" })
    XCTAssertTrue(tool["inputSchema"]?["required"]?.array?.contains(.string("request_id")) == true)
    let result = try rpc(
      server, "tools/call", id: .string("capture"),
      parameters: [
        "name": .string("memopier_observe"),
        "arguments": .object([
          "request_id": .string("rpc-write"), "summary": .string("Machine-readable response"),
        ]),
      ])
    XCTAssertEqual(result?["id"]?.string, "capture")
    XCTAssertEqual(result?["result"]?["isError"]?.bool, false)
    let structured = try XCTUnwrap(result?["result"]?["structuredContent"])
    let text = try XCTUnwrap(result?["result"]?["content"]?.array?.first?["text"]?.string)
    XCTAssertEqual(try JSONDecoder().decode(MemoryJSON.self, from: Data(text.utf8)), structured)
    XCTAssertEqual(structured["result"]?["author"]?.string, "rpc-agent")
    let invalid = try rpc(
      server, "tools/call",
      parameters: ["name": .string("memopier_get"), "arguments": .object([:])])
    XCTAssertEqual(invalid?["result"]?["isError"]?.bool, true)
    XCTAssertEqual(
      invalid?["result"]?["structuredContent"]?["error"]?["code"]?.string, "invalid_request")
    XCTAssertEqual(try rpc(server, "unknown/method")?["error"]?["code"]?.number, -32601)
    XCTAssertEqual(
      try rpc(server, "tools/call", parameters: ["name": .string("unknown")])?["error"]?["code"]?
        .number, -32602)
  }

  func testReadOnlyToolsCannotMutateEvenByCallingHiddenTool() throws {
    let server = MemoryMCP(
      MemoryConnection(
        locations: locations, path: try repository("read-only").path, actor: "reader",
        readOnly: true))
    try initialize(server)
    let tools = try XCTUnwrap(rpc(server, "tools/list")?["result"]?["tools"]?.array)
    XCTAssertTrue(tools.allSatisfy { $0["annotations"]?["readOnlyHint"]?.bool == true })
    let response = try rpc(
      server, "tools/call",
      parameters: [
        "name": .string("memopier_observe"),
        "arguments": .object(["summary": .string("No write"), "request_id": .string("no-write")]),
      ])
    XCTAssertEqual(
      response?["result"]?["structuredContent"]?["error"]?["code"]?.string, "read_only")
    XCTAssertEqual(try Store(locations).records().count, 0)
  }

  func testCLIJSONRetryExitCodesAndMCPFrameRecoveryWithoutDeliveryFiles() throws {
    let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let executable = products.appendingPathComponent("memopier")
    let repo = try repository("cli")
    let isolated = Locations(
      home: root.appendingPathComponent("cli-home"), data: root.appendingPathComponent("cli-data"))
    try IO.mkdir(isolated.home)
    let env = [
      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
      "HOME": isolated.home.path,
      "MEMOPIER_HOME": isolated.home.path,
      "MEMOPIER_DATA": isolated.data.path,
      "TMPDIR": root.path,
    ]
    let args = ["memory", "--workspace", repo.path, "--actor", "cli-agent"]
    let request = MemoryRequest(
      operation: "observe", requestID: "cli-retry", parameters: ["summary": .string("CLI record")])
    let first = try Run.command(
      executable.path, args, input: Wire.encode(request), environment: env)
    XCTAssertEqual(first.status, 0)
    XCTAssertEqual(
      try JSONDecoder().decode(MemoryResponse.self, from: Data(first.output.utf8)).ok, true)
    let retry = try Run.command(
      executable.path, args, input: Wire.encode(request), environment: env)
    XCTAssertEqual(retry.output, first.output)
    let conflict = try Run.command(
      executable.path, args,
      input: Wire.encode(
        MemoryRequest(
          operation: "observe", requestID: "cli-retry",
          parameters: ["summary": .string("Different request")])), environment: env)
    XCTAssertEqual(conflict.status, 3)
    let invalid = try Run.command(
      executable.path, args, input: Data("not JSON".utf8), environment: env)
    XCTAssertEqual(invalid.status, 1)
    XCTAssertFalse(
      try JSONDecoder().decode(MemoryResponse.self, from: Data(invalid.output.utf8)).ok)
    // A frame over the limit is drained; the following ping still succeeds.
    let frames = Data(
      (String(repeating: "x", count: (1 << 20) + 1) + "\n"
        + "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}\n").utf8)
    let framed = try Run.command(
      executable.path, ["memory", "mcp"] + Array(args.dropFirst()), timeout: 5, input: frames,
      environment: env)
    XCTAssertEqual(framed.status, 0)
    let replies = try framed.output.split(separator: "\n").map {
      try JSONDecoder().decode(MemoryJSON.self, from: Data($0.utf8))
    }
    XCTAssertEqual(replies.count, 2)
    XCTAssertEqual(replies[0]["error"]?["code"]?.number, -32600)
    XCTAssertEqual(replies[1]["id"]?.number, 7)
    XCTAssertEqual(replies[1]["result"], .object([:]))
    for path in [".claude", ".codex", ".local/bin"] {
      XCTAssertFalse(FileManager.default.fileExists(atPath: isolated.user(path).path))
    }
    for path in ["payloads", "mirrors", "hooks", "events", "handoffs"] {
      XCTAssertFalse(FileManager.default.fileExists(atPath: isolated.file(path).path))
    }
  }
}
