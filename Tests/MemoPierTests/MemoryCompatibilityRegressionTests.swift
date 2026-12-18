import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class MemoryCompatibilityRegressionTests: AgentMemoryFixture {
  private func importedNotes(_ names: [String]) throws -> (MemoryFolder, [URL], [MemoryReference]) {
    let repo = try repository("imported-notes")
    workspace = try Identity(store).resolve(repo.path).workspace
    service = try MemoryService(store: store, workspace: workspace, actor: "author-agent")
    let folder = memory(repo)
    let files = names.map { folder.appendingPathComponent($0) }
    for file in files {
      try write(
        file, "---\ndescription: Legacy build guidance\n---\nOriginal build instructions.\n")
    }
    let mapped = MemoryFolder(
      folder: folder.path, oldPath: repo.path, classification: "live",
      candidates: [.init(path: repo.path, score: 1000, evidence: [])], entries: files.count)
    _ = try Importer(store).run([mapped])
    let records = try store.records(workspace: workspace)
    let references = try files.map { file in
      let record = try XCTUnwrap(records.first { $0.provenance["file"] == file.path })
      return MemoryReference(id: record.id, version: record.version)
    }
    return (mapped, files, references)
  }

  func testReimportDoesNotOverwriteAnAgentRevisionOrBypassItsReview() throws {
    let (folder, files, imported) = try importedNotes(["build.md"])
    let original = imported[0]
    let revised = try ref(
      result(
        "revise",
        [
          "id": .string(original.id), "expected_version": .number(Double(original.version)),
          "summary": .string("Agent's corrected build guidance"),
          "content": .string("Run the newly verified build command."),
          "evidence": try refs(original),
        ]))
    let before = try XCTUnwrap(store.record(revised.id))
    try write(
      files[0], "---\ndescription: External build update\n---\nChanged by the source owner.\n")
    _ = try Importer(store).run([folder])
    XCTAssertEqual(try store.record(revised.id), before)
    XCTAssertTrue(try items(result("search", ["query": .string("build")])).isEmpty)
    let fetched = try items(result("get", ["refs": refs(revised)]))[0]
    XCTAssertEqual(fetched["current"]?["ref"], try .value(revised))
    XCTAssertEqual(fetched["current"]?["state"]?.string, "candidate")
  }

  func testReimportDoesNotResurrectConsolidatedSources() throws {
    let (folder, files, imported) = try importedNotes(["build-one.md", "build-two.md"])
    var proposal: [String: MemoryJSON] = [
      "refs": try .value(imported), "summary": .string("Consolidated build guidance"),
      "reason": .string("One procedure replaces the overlapping notes."),
    ]
    proposal["fingerprint"] = try result("consolidate.preview", proposal)["fingerprint"]
    let committed = try result("consolidate.commit", proposal)
    let replacement = try ref(XCTUnwrap(committed["memory"]))
    let before = try imported.map { try XCTUnwrap(store.record($0.id)) }
    for file in files {
      try write(file, "---\ndescription: External build update\n---\nLater source content.\n")
    }
    _ = try Importer(store).run([folder])
    XCTAssertEqual(try imported.map { try XCTUnwrap(store.record($0.id)) }, before)
    let found = try items(result("search", ["query": .string("build")]))
    XCTAssertEqual(try found.map(ref), [replacement])
    let history = try items(result("get", ["refs": .value(imported)]))
    XCTAssertTrue(history.allSatisfy { $0["current"]?["state"]?.string == "superseded" })
  }

  func testRetiredImportsKeepTheirSnapshotWhenTheFileChanges() throws {
    let (folder, files, imported) = try importedNotes(["build-r2.md"])
    let original = imported[0]
    let retired = try ref(
      result(
        "retire",
        [
          "id": .string(original.id), "expected_version": .number(Double(original.version)),
          "reason": .string("This procedure is no longer used."),
        ]))
    let before = try XCTUnwrap(store.record(retired.id))
    // A later unsafe file must neither replace the retired snapshot nor have
    // its withheld status overwritten by the earlier retirement.
    try write(
      files[0],
      "---\ndescription: External build update\n---\n"
        + String(repeating: "Later source content. ", count: 150)
        + "\npassword=fixture-retired-secret\n")
    try write(
      files[0].deletingLastPathComponent().appendingPathComponent("build-r1.md"),
      "An older build snapshot discovered later.\n")
    _ = try Importer(store).run([folder])
    XCTAssertEqual(try store.record(retired.id), before)
    XCTAssertEqual(
      try items(result("get", ["refs": refs(retired)]))[0]["current"]?["ref"],
      try .value(retired))
  }

  func testSnapshotBookkeepingDoesNotChangeConsolidatedHeads() throws {
    let (folder, files, imported) = try importedNotes(["build-r2.md", "other.md"])
    var proposal: [String: MemoryJSON] = [
      "refs": try .value(imported), "summary": .string("Consolidated build guidance"),
      "reason": .string("Replace the latest snapshot and the overlapping note."),
    ]
    proposal["fingerprint"] = try result("consolidate.preview", proposal)["fingerprint"]
    _ = try result("consolidate.commit", proposal)
    let before = try XCTUnwrap(store.record(imported[0].id))
    try write(
      files[0].deletingLastPathComponent().appendingPathComponent("build-r1.md"),
      "An older build snapshot discovered later.\n")
    _ = try Importer(store).run([folder])
    XCTAssertEqual(try store.record(before.id), before)
  }

  func testUnmanagedImportsStillRefreshAndKeepTheirOriginalRevision() throws {
    let (folder, files, imported) = try importedNotes(["build.md"])
    try write(files[0], "---\ndescription: Updated build guidance\n---\nUpdated instructions.\n")
    let report = try Importer(store).run([folder])
    XCTAssertEqual(report.imported, 1)
    let current = try XCTUnwrap(store.record(imported[0].id))
    XCTAssertEqual(current.version, imported[0].version + 1)
    XCTAssertEqual(current.statement, "Updated build guidance")
    XCTAssertEqual(current.authority, "imported")
    XCTAssertEqual(current.status, "active")
    let original = try items(result("get", ["refs": .value(imported)]))[0]
    XCTAssertEqual(original["summary"]?.string, "Legacy build guidance")
    XCTAssertEqual(original["current"]?["is_requested_revision"], .bool(false))
  }
}
