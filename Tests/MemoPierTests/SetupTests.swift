import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit

final class SetupTests: FixtureTest {
  func testFullAllNoWithUnqualifiedVendorsIsReadOnly() throws {
    try FileManager.default.removeItem(at: locations.data)
    var messages: [String] = []
    let answers = SetupAnswers(
      rescue: [], macTier: [.init(text: "Always retain evidence", action: "d")], switchOn: false)
    try Setup(locations, language: .zh, output: { messages.append($0) }).run(
      answers: answers,
      vendorSnapshot: VendorSnapshot(checkedAt: 1, versions: ["codex": "9.9.9"], features: [:]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.data.path))
    XCTAssertTrue(IO.files(locations.home).isEmpty)
    XCTAssertTrue(messages.contains { $0.contains("尚未自检") })
  }

  func testAcceptedMacTierStepIsNotOfferedAgain() throws {
    let answers = SetupAnswers(
      rescue: [], macTier: [.init(text: "Always retain source evidence.", action: "k")],
      switchOn: false)
    let snapshot = VendorSnapshot(checkedAt: 1, versions: [:], features: [:])
    try Setup(locations, output: { _ in }).run(answers: answers, vendorSnapshot: snapshot)
    let before = IO.files(locations.file("journal")).count
    var messages: [String] = []
    try Setup(locations, output: { messages.append($0) }).run(
      answers: answers, vendorSnapshot: snapshot)
    XCTAssertEqual(IO.files(locations.file("journal")).count, before)
    XCTAssertFalse(messages.contains("k keep · e edit · d drop"))
  }
  func testAllNoDoesNotCreateDataOrChangeVendorFiles() throws {
    try FileManager.default.removeItem(at: locations.data)
    let answers = SetupAnswers(rescue: [.init(workspace: "/absent", sources: [], action: "n")])
    try Setup(locations, output: { _ in }).rescue(answers: answers)
    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.data.path))
    XCTAssertTrue(IO.files(locations.home).isEmpty)
  }

  func testRemovedMacTierCanBeInstalledAgainWithTheSameAnswers() throws {
    let answers = SetupAnswers(
      rescue: [], macTier: [.init(text: "Always retain source evidence.", action: "k")],
      switchOn: false)
    let snapshot = VendorSnapshot(checkedAt: 1, versions: [:], features: [:])
    try Setup(locations, output: { _ in }).run(answers: answers, vendorSnapshot: snapshot)
    let install = try Journal.load(XCTUnwrap(IO.files(locations.file("journal")).first))
    // Uninstall ends ownership with a new journal; the original install's
    // state remains applied. Recovery must inspect current bytes as well.
    let removal = try install.changes.map {
      try FileChange(URL(fileURLWithPath: $0.path), after: $0.before, mode: $0.beforeMode)
    }
    _ = try Journal(locations).apply(removal, reason: "Uninstall MemoPier")
    try Setup(locations, output: { _ in }).run(answers: answers, vendorSnapshot: snapshot)
    XCTAssertTrue(try IO.text(locations.user(".codex/AGENTS.md")).contains("Always retain"))
  }

  func testExplicitRestoreAfterPinOnlyIsNotSkipped() throws {
    let repo = try repository("restore-after-pin")
    let source = locations.user(".claude/projects/old-project/memory")
    try write(source.appendingPathComponent("rule.md"), "Preserve the source evidence")
    var answers = SetupAnswers(rescue: [
      .init(workspace: repo.path, sources: [source.path], action: "p")
    ])
    try Setup(locations, output: { _ in }).rescue(answers: answers)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: memory(repo).appendingPathComponent("rule.md").path))
    answers.rescue[0].action = "y"
    try Setup(locations, output: { _ in }).rescue(answers: answers)
    XCTAssertEqual(
      try IO.text(memory(repo).appendingPathComponent("rule.md")), "Preserve the source evidence")
  }

  func testRescueIsResumableBilingualAndUndoable() throws {
    let repo = try repository("new-repository")
    let source = locations.user(".claude/projects/old-repository/memory")
    let body =
      "---\ntype: feedback\nname: Preserve evidence\ndescription: Keep source evidence\n---\nAlways preserve evidence.\n"
    try write(source.appendingPathComponent("rule.md"), body)
    try write(memory(repo).appendingPathComponent("rule.md"), "Existing distinct content")
    let before = try IO.text(repo.appendingPathComponent(".git/info/exclude"))
    let answers = SetupAnswers(rescue: [
      .init(workspace: repo.path, sources: [source.path], action: "y")
    ])
    let plan = try Rescue(locations).plan(workspace: repo.path, sources: [source.path])
    for lang in [SetupLanguage.en, .zh] {
      let screen = try Setup(locations, language: lang).screen(plan)
      XCTAssertLessThanOrEqual(screen.components(separatedBy: "\n").count, 40)
      XCTAssertTrue(
        screen.components(separatedBy: "\n").allSatisfy {
          $0.reduce(0) { $0 + TerminalText.width($1) } <= 100
        })
      XCTAssertTrue(screen.contains("rule.restored-"))
    }
    try Setup(locations, output: { _ in }).rescue(answers: answers)
    let journals = IO.files(locations.file("journal"))
    XCTAssertEqual(journals.count, 1)
    try Setup(locations, output: { _ in }).rescue(answers: answers)
    XCTAssertEqual(IO.files(locations.file("journal")).count, 1)
    let journal = try Journal.load(XCTUnwrap(journals.first))
    try Journal(locations).undo(journal.id)
    XCTAssertEqual(try IO.text(repo.appendingPathComponent(".git/info/exclude")), before)
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: repo.appendingPathComponent(".claude/settings.local.json").path))
    XCTAssertEqual(IO.files(memory(repo), suffix: ".md").count, 1)
    XCTAssertEqual(try IO.text(source.appendingPathComponent("rule.md")), body)
  }

  func testResumeEveryWriteBoundaryAndPostJournalBoundary() throws {
    for boundary in 0...3 {
      let files = (0..<3).map { root.appendingPathComponent("boundary-\(boundary)-\($0)") }
      let changes = try files.map { try FileChange($0, after: Data("new".utf8)) }
      let id = UUID().uuidString
      var entry = JournalEntry(
        id: id, time: Date().timeIntervalSince1970, reason: "fixture",
        command: [], state: boundary == 3 ? "applied" : "prepared", changes: changes,
        hashesBefore: changes.map(\.shaBefore), hashesAfter: changes.map(\.shaAfter),
        sizes: [3, 3, 3])
      entry.appliedPaths = []  // a stale journal checkpoint must not lose a completed write
      try IO.json(entry, to: locations.file("journal/\(id).json"))
      for file in files.prefix(boundary) { try write(file, "new") }
      var state = SetupState()
      state.pending = SetupOperation(
        key: "key-\(boundary)", journal: id, reason: "fixture",
        changes: changes, seconds: 1)
      try IO.json(state, to: locations.file("setup/state.json"))
      try Setup(locations, output: { _ in }).resume()
      XCTAssertTrue(try files.allSatisfy { try IO.text($0) == "new" })
      let saved = try IO.decode(SetupState.self, locations.file("setup/state.json"))
      XCTAssertNil(saved.pending)
      XCTAssertEqual(saved.completed["key-\(boundary)"], id)
      let journal = try Journal.load(locations.file("journal/\(id).json"))
      XCTAssertEqual(journal.state, "applied")
    }
  }

  func testInterruptedOperationRefusesThirdPartyEditsBeforeWritingAnything() throws {
    let a = root.appendingPathComponent("a")
    let b = root.appendingPathComponent("b")
    let changes = try [
      FileChange(a, after: Data("new".utf8)), FileChange(b, after: Data("new".utf8)),
    ]
    let id = UUID().uuidString
    let entry = JournalEntry(
      id: id, time: 0, reason: "fixture", command: [], state: "prepared",
      changes: changes, hashesBefore: changes.map(\.shaBefore),
      hashesAfter: changes.map(\.shaAfter), sizes: [3, 3])
    try IO.json(entry, to: locations.file("journal/\(id).json"))
    try write(b, "outside edit")
    XCTAssertThrowsError(try Journal(locations).apply(changes, reason: "fixture", operationID: id))
    XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
    XCTAssertEqual(try IO.text(b), "outside edit")
  }

  func testInvalidAnswersAreRejectedBeforeAnyWrite() throws {
    try FileManager.default.removeItem(at: locations.data)
    let answers = SetupAnswers(rescue: [
      .init(workspace: "/absent", sources: [], action: "yes please")
    ])
    XCTAssertThrowsError(try Setup(locations).rescue(answers: answers))
    XCTAssertFalse(FileManager.default.fileExists(atPath: locations.data.path))
  }
}
