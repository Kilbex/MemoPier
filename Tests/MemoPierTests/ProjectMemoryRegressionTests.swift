import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

/// Lets a background queue release a lock held by the test thread.
private final class LockHolder: @unchecked Sendable {
  var lock: FileLock?
}

final class ProjectMemoryRegressionTests: FixtureTest {
  func enabled(_ path: URL) throws -> (ProjectManager, ManagedProject, MemoryConnection) {
    let manager = ProjectManager(locations: locations)
    let p = try manager.setEnabled(manager.register(root: path.path).id, enabled: true)
    return (
      manager, p,
      MemoryConnection(
        locations: locations, path: path.path, actor: "claude-code", project: p.id,
        profile: .agent)
    )
  }

  // Agents never retry a busy response, so a held policy lock must queue the request.
  func testConcurrentRequestQueuesBehindPolicyLockInsteadOfFailing() throws {
    let (manager, p, connection) = try enabled(repository("busy"))
    XCTAssertTrue(
      connection.execute(
        MemoryRequest(operation: "remember", requestID: "seed", parameters: agentInput())
      ).ok)
    let holder = LockHolder()
    holder.lock = try FileLock(manager.directory.appendingPathComponent("policy.lock"))
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { holder.lock = nil }
    let started = Date()
    let recalled = MemoryConnection(
      locations: locations, path: p.root, actor: "codex", project: p.id, profile: .agent
    ).execute(MemoryRequest(operation: "recall", parameters: ["query": .string("cache")]))
    XCTAssertTrue(recalled.ok, recalled.error?.message ?? "")
    XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.25)
    // A bounded wait still reports retryable contention instead of hanging.
    holder.lock = try FileLock(manager.directory.appendingPathComponent("policy.lock"))
    let impatient = ProjectManager(locations: locations)
    impatient.lockWait = 0.1
    XCTAssertThrowsError(try impatient.setEnabled(p.id, enabled: false)) {
      XCTAssertTrue(MemoryAPIError.wrapping($0).retryable)
    }
    holder.lock = nil
  }

  func testRepeatingEnableKeepsExistingConnectionsAuthorized() throws {
    let (manager, p, connection) = try enabled(repository("repeat"))
    XCTAssertTrue(
      connection.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("x")]))
        .ok)
    let again = try manager.setEnabled(p.id, enabled: true)
    XCTAssertEqual(again.generation, p.generation)
    XCTAssertTrue(
      connection.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("x")]))
        .ok)
    let disabled = try manager.setEnabled(p.id, enabled: false)
    XCTAssertEqual(try manager.setEnabled(p.id, enabled: false).generation, disabled.generation)
  }

  // The selected subproject moved while its repository stayed: the worktree still shares
  // the Git common directory, but the registered root has no top level any more.
  func testAttachWithUnavailableRootFailsClosedWithoutCrashing() throws {
    let repo = try repository("vanishing")
    let selected = repo.appendingPathComponent("packages/a")
    try IO.mkdir(selected)
    let (manager, p, _) = try enabled(selected)
    let tree = root.appendingPathComponent("tree")
    XCTAssertNotNil(Run.git(repo.path, ["worktree", "add", "--detach", tree.path]))
    try IO.mkdir(tree.appendingPathComponent("packages/a"))
    try FileManager.default.moveItem(at: selected, to: repo.appendingPathComponent("packages/b"))
    XCTAssertThrowsError(
      try manager.attach(p.id, path: tree.appendingPathComponent("packages/a").path)
    ) {
      XCTAssertEqual(MemoryAPIError.wrapping($0).code, "identity_conflict")
    }
  }

  // A parent folder named "Memory" previously corrupted the attachment-marker rule.
  func testGitExcludeRulesSurviveMemoryNamedParentFolders() throws {
    let repo = try repository("monorepo")
    let selected = repo.appendingPathComponent("Memory/app")
    try IO.mkdir(selected)
    _ = try enabled(selected)
    for artifact in [
      "Memory/app/Herdway/Memory/project.json", "Memory/app/Herdway/.memopier-managed",
    ] {
      XCTAssertNotNil(
        Run.git(repo.path, ["check-ignore", artifact]),
        "\(artifact): \((try? IO.text(repo.appendingPathComponent(".git/info/exclude"))) ?? "")")
    }
    XCTAssertNil(Run.git(repo.path, ["check-ignore", "Memory/app/Sources/main.swift"]))
  }

  func testSymlinkedAndAliasedRootsRegisterCanonically() throws {
    let repo = try repository("canonical")
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo)
    let manager = ProjectManager(locations: locations)
    let registered = try manager.register(root: link.path)
    XCTAssertEqual(registered.root, Wire.canonical(repo.path))
    XCTAssertEqual(try manager.register(root: repo.path).id, registered.id)
    _ = try manager.setEnabled(registered.id, enabled: true)
    XCTAssertTrue(
      MemoryConnection(
        locations: locations, path: link.path, actor: "codex", project: registered.id,
        profile: .agent
      ).execute(MemoryRequest(operation: "recall", parameters: ["query": .string("x")])).ok)
  }

  func testBindingsUseVolumeUUIDNotMountOrderDeviceNumber() throws {
    let repo = try repository("volume")
    let identity = try XCTUnwrap(Wire.persistentIdentity(repo.path))
    let volume = try XCTUnwrap(
      URL(fileURLWithPath: repo.path).resourceValues(forKeys: [.volumeUUIDStringKey])
        .volumeUUIDString)
    XCTAssertTrue(identity.hasPrefix(volume + ":"), identity)
    let (_, p, _) = try enabled(repo)
    XCTAssertEqual(p.bindings.first?.identity, identity)
    XCTAssertTrue(p.storeIdentity.hasPrefix(volume + ":"))
  }

  // A development registry with device-number identities is upgraded in place; an
  // identity that no longer matches its folder still fails closed until rebind.
  func testFormatOneRegistryUpgradesMatchingIdentitiesOnly() throws {
    let current = try repository("upgrade")
    let (manager, kept, connection) = try enabled(current)
    let (_, changed, staleConnection) = try enabled(repository("stale"))
    func legacy(_ p: ManagedProject, matching: Bool) -> ManagedProject {
      var old = p
      old.bindings[0].identity = matching ? Wire.fileIdentity(p.root)! : "16777000:1:2:3"
      old.bindings[0].gitIdentity = Run.git(
        p.root, ["rev-parse", "--path-format=absolute", "--git-common-dir"]
      ).flatMap { Wire.fileIdentity($0) }
      old.storeIdentity = Wire.fileIdentity(p.store)!
      return old
    }
    let registry = MemoryJSON.object([
      "format": .number(1),
      "projects": try .value([legacy(kept, matching: true), legacy(changed, matching: false)]),
    ])
    let file = manager.directory.appendingPathComponent("projects.json")
    try IO.json(registry, to: file)
    XCTAssertTrue(
      connection.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("x")]))
        .ok)
    let upgraded = try JSONDecoder().decode(MemoryJSON.self, from: Data(contentsOf: file))
    XCTAssertEqual(upgraded["format"], .number(2))
    XCTAssertEqual(
      upgraded["projects"]?.array?.first?["bindings"]?.array?.first?["identity"],
      .string(Wire.persistentIdentity(current.path)!))
    XCTAssertEqual(
      staleConnection.execute(
        MemoryRequest(operation: "recall", parameters: ["query": .string("x")])
      ).error?.code, "identity_conflict")
  }
}
