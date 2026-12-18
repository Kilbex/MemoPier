import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class LegacyMemoryRetrievalRegressionTests: AgentMemoryFixture {
  func testWithheldImportsStayUnavailableEvenWhenTheSecretWasOutsideTheStoredExcerpt() throws {
    let repo = try repository("withheld-import")
    let identity = try Identity(store).resolve(repo.path)
    let reader = try MemoryService(store: store, workspace: identity.workspace, actor: "reader")
    let folder = memory(repo)
    let file = folder.appendingPathComponent("build.md")
    let mapped = MemoryFolder(
      folder: folder.path, oldPath: repo.path, classification: "live",
      candidates: [.init(path: repo.path, score: 1000, evidence: [])], entries: 1)
    try write(
      file,
      "---\ndescription: Archived build note\n---\n"
        + String(repeating: "Harmless context. ", count: 180)
        + "\npassword=fixture-withheld-secret\n")
    _ = try Importer(store).run([mapped])
    let withheld = try XCTUnwrap(store.records(workspace: identity.workspace).first)
    XCTAssertEqual(withheld.status, "withheld_secret")
    XCTAssertFalse(TextSafety.secret(withheld.statement + "\n" + withheld.detail))
    let historical = MemoryReference(id: withheld.id, version: withheld.version)
    failure("get", ["refs": try refs(historical)], code: "not_found", using: reader)
    failure("explain", ["id": .string(withheld.id)], code: "not_found", using: reader)
    failure(
      "propose", ["summary": .string("Build guidance"), "evidence": try refs(historical)],
      code: "not_found", using: reader)

    // A safe reimport must not make the withheld historical revision readable.
    try write(file, "---\ndescription: Archived build note\n---\nSafe build guidance.\n")
    _ = try Importer(store).run([mapped])
    let current = try XCTUnwrap(store.record(withheld.id))
    XCTAssertEqual(current.status, "active")
    XCTAssertEqual(current.version, historical.version + 1)
    failure("get", ["refs": try refs(historical)], code: "not_found", using: reader)
    XCTAssertEqual(
      try items(
        result(
          "get", ["refs": refs(MemoryReference(id: current.id, version: current.version))],
          using: reader)
      ).count, 1)
  }
}

final class PayloadSummaryRegressionTests: FixtureTest {
  func testChangingAnExpiredSummaryChangesThePayloadVersionAndArchive() throws {
    let repo = try repository("summary-version")
    let store = try Store(locations)
    let identity = try Identity(store).resolve(repo.path)
    let builder = try Builder(store, counter: TokenCounter())
    var record = MemoryRecord(workspace: identity.workspace, statement: "Earlier stale note")
    record.status = "expired"
    try store.save(record, expected: nil)
    try builder.render()
    let path = locations.file("payloads/\(identity.workspace)/codex.json")
    let before = try IO.decode(Payload.self, path)
    record.version += 1
    record.statement = "Updated stale note"
    try store.save(record, expected: 1)
    try builder.render()
    let after = try IO.decode(Payload.self, path)
    XCTAssertNotEqual(after.version, before.version)
    let archived = try IO.decode(
      Payload.self, locations.file("payloads/versions/\(after.version).json"))
    XCTAssertEqual(archived.withheldStatements?[record.id], record.statement)
  }

  func testHookDoesNotQuoteLegacyCachedCredentialsOrTheirTruncatedPrefixes() throws {
    let repo = try repository("legacy-summary")
    let store = try Store(locations)
    let identity = try Identity(store).resolve(repo.path)
    try IO.json(Identity(store).pathMap(), to: locations.file("payloads/paths.json"))
    var payload = Payload(
      workspace: identity.workspace, version: "legacy", heading: "Legacy summary", sections: [],
      more: "")
    payload.withheld = ["expired-record": "expired"]
    let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let hookDir = root.appendingPathComponent("isolated-hook")
    try IO.mkdir(hookDir)
    let hook = hookDir.appendingPathComponent("memopier-hook")
    try FileManager.default.copyItem(at: products.appendingPathComponent("memopier-hook"), to: hook)
    try FileManager.default.createSymbolicLink(
      at: hookDir.appendingPathComponent(Wire.bundleName),
      withDestinationURL: products.appendingPathComponent(Wire.bundleName))
    let environment = [
      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
      "HOME": locations.home.path,
      "MEMOPIER_HOME": locations.home.path,
      "MEMOPIER_DATA": locations.data.path,
      "TMPDIR": root.path,
    ]
    for (vendor, title) in [
      ("claude", "password=fixture-legacy-secret"), ("codex", "ghp_abcde"),
    ] {
      payload.withheldStatements = ["expired-record": title]
      try IO.json(payload, to: locations.file("payloads/\(identity.workspace)/\(vendor).json"))
      let input = MemoryJSON.object([
        "hook_event_name": .string("SessionStart"), "session_id": .string("legacy-" + vendor),
        "cwd": .string(repo.path), "source": .string("startup"),
      ])
      let response = try Run.command(
        hook.path, [vendor],
        input: Wire.encode(input), environment: environment)
      XCTAssertEqual(response.status, 0)
      let value = try JSONDecoder().decode(MemoryJSON.self, from: Data(response.output.utf8))
      let context = try XCTUnwrap(value["hookSpecificOutput"]?["additionalContext"]?.string)
      XCTAssertTrue(context.contains("Withheld 1 as stale"))
      XCTAssertTrue(context.contains("\"note\""))
      XCTAssertFalse(context.contains("fixture-legacy-secret"))
      XCTAssertFalse(context.contains("ghp_"))
    }
  }

  func testCachedSummaryRedactsCredentialsBeforeShortening() throws {
    let repo = try repository("summary-redaction")
    let store = try Store(locations)
    let identity = try Identity(store).resolve(repo.path)
    let credential = "ghp_abcdefghijklmnopqrstuvwxyz1234567890"
    let statement = String(repeating: "x", count: 50) + " " + credential
    var record = MemoryRecord(workspace: identity.workspace, statement: statement)
    record.status = "expired"
    try store.save(record, expected: nil)
    try Builder(store, counter: TokenCounter()).render()
    for vendor in ["claude", "codex"] {
      let payload = try IO.decode(
        Payload.self, locations.file("payloads/\(identity.workspace)/\(vendor).json"))
      XCTAssertEqual(payload.withheldStatementsRedacted, true)
      let summary = try XCTUnwrap(payload.withheldStatements?[record.id])
      XCTAssertEqual(summary, String(TextSafety.redact(statement).prefix(60)))
      XCTAssertFalse(summary.contains("ghp_"))
    }
  }
}
