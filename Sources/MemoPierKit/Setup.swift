import Darwin
import Foundation
import MemoPierWire

enum SetupLanguage: String, Codable {
  case en, zh
  static var system: Self {
    let resolved = MemoPierLocalization.current
    return (resolved == .zhHans || resolved == .zhHant) ? .zh : .en
  }
  static func parse(_ raw: String) -> Self? {
    guard let lang = MemoPierLanguage.parse(raw) else { return nil }
    return (lang == .zhHans || lang == .zhHant) ? .zh : .en
  }
  func text(_ english: String, _ chinese: String) -> String { self == .zh ? chinese : english }
}

/// Scripted answers are explicit decisions, not defaults for unseen proposals.
struct SetupAnswers: Codable {
  struct RescueAnswer: Codable {
    var workspace: String
    var sources: [String]
    var action: String
  }
  struct MacLine: Codable {
    var text: String
    var action: String
    var replacement: String?
  }
  var version: Int = 1
  var rescue: [RescueAnswer] = []
  var macTier: [MacLine]?
  var switchOn: Bool?

  func validate() throws {
    guard version == 1,
      rescue.allSatisfy({ ["y", "r", "p", "n", "l"].contains($0.action) }),
      macTier?.allSatisfy({
        ["k", "e", "d"].contains($0.action)
          && ($0.action != "e" || $0.replacement != nil)
      }) != false,
      Set(rescue.map { Wire.canonical($0.workspace) }).count == rescue.count
    else { throw MPError.invalid("Invalid setup answers; use version 1 and documented keys") }
    for answer in rescue {
      guard answer.workspace.hasPrefix("/"), answer.sources.allSatisfy({ $0.hasPrefix("/") }) else {
        throw MPError.invalid("Setup answers require absolute paths")
      }
    }
  }
}

struct SetupOperation: Codable {
  var key: String
  var journal: String
  var reason: String
  var changes: [FileChange]
  var workspace: String?
  var memory: String?
  var seconds: Double
  var vendor: String? = nil
}

struct SetupState: Codable {
  var version = 1
  var completed: [String: String] = [:]
  var pending: SetupOperation?
  var timing: [String: Double] = [:]
}

/// The pending operation is durable before any external write. Its journal ID
/// closes the crash window between applying that write and advancing setup.
final class Setup {
  let locations: Locations
  let language: SetupLanguage
  private var state: SetupState
  private var lock: FileLock?
  private let output: (String) -> Void
  private let input: () -> String?

  init(
    _ locations: Locations, language: SetupLanguage = .system,
    output: @escaping (String) -> Void = { print($0) },
    input: @escaping () -> String? = { readLine() }
  ) throws {
    self.locations = locations
    self.language = language
    self.output = output
    self.input = input
    state = try Self.readState(locations)
  }

  private static func readState(_ locations: Locations) throws -> SetupState {
    guard FileManager.default.fileExists(atPath: locations.file("setup/state.json").path) else {
      return SetupState()
    }
    let state = try IO.decode(SetupState.self, locations.file("setup/state.json"), limit: 256 << 20)
    guard state.version == 1 else { throw MPError.refused("Unsupported setup state version") }
    return state
  }

  private func beginWriting() throws {
    if lock != nil { return }
    try DataDirectory.prepare(locations)
    lock = try FileLock(locations.file("setup.lock"))
    let current = try Self.readState(locations)
    guard try Wire.encode(current) == Wire.encode(state) else {
      throw MPError.conflict("Setup state changed; rerun to review the current proposals")
    }
  }

  private func save() throws {
    try IO.json(state, to: locations.file("setup/state.json"))
    try IO.json(state.timing, to: locations.file("setup/timing.json"))
  }

  func resume() throws {
    guard let operation = state.pending else { return }
    try beginWriting()
    let journalFile = locations.file("journal/\(operation.journal).json")
    let alreadyApplied = (try? Journal.load(journalFile).state) == "applied"
    if !alreadyApplied, let workspace = operation.workspace {
      try Rescue(locations).requireIdle(
        workspace, memory: operation.memory.map(URL.init(fileURLWithPath:)))
    }
    let journal: String?
    if let vendor = operation.vendor {
      journal = try Installer(locations).install(
        vendor, expectedChanges: operation.changes, operationID: operation.journal)
    } else {
      journal = try Journal(locations).apply(
        operation.changes, reason: operation.reason, operationID: operation.journal)
    }
    state.completed[operation.key] = journal ?? "unchanged"
    state.timing[operation.key] = operation.seconds
    state.pending = nil
    try save()
    if let journal { output(language.text("Undo: ", "撤销：") + "memopier undo \(journal)") }
  }

  func apply(
    key: String, changes: [FileChange], reason: String, seconds: Double,
    workspace: String? = nil, memory: String? = nil, vendor: String? = nil
  ) throws {
    guard changes.contains(where: \.hasChanges) else { return }
    try beginWriting()
    state.pending = SetupOperation(
      key: key, journal: UUID().uuidString, reason: reason,
      changes: changes, workspace: workspace, memory: memory, seconds: seconds, vendor: vendor)
    try save()
    try resume()
  }

  func run(
    answers: SetupAnswers? = nil, draftFile: URL? = nil, vendorSnapshot: VendorSnapshot? = nil
  ) throws {
    try answers?.validate()
    try resume()
    output(
      language.text(
        "MemoPier setup · Nothing changes until you accept a preview.", "MemoPier 设置 · 接受预览后才会写入。"))
    output(language.text("Backups and undo journal: ", "备份和撤销日志：") + locations.file("journal").path)
    let snapshot = try vendorSnapshot ?? VendorQualification.detect(locations)
    let binary = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
      .appendingPathComponent("memopier-hook")
    let hookHash = binary.flatMap { try? IO.hash(IO.read($0, limit: 64 << 20)) }
    var eligible: [String] = []
    for vendor in ["claude", "codex"] {
      if let failure = VendorQualification.failure(
        vendor, current: snapshot, locations: locations, hookHash: hookHash, language: language)
      {
        output("\(vendor): " + language.text("skipped · ", "暂不启用 · ") + failure)
      } else {
        eligible.append(vendor)
        output(
          "\(vendor) \(snapshot.versions[vendor] ?? ""): "
            + language.text("self-test passed", "自检通过"))
      }
    }
    try rescue(answers: answers)
    let counter = try TokenCounter()
    var lines = answers?.macTier ?? []
    if answers == nil, let draftFile {
      lines = MacTier(locations, counter: counter).content(try IO.text(draftFile))
        .components(separatedBy: .newlines).filter { !$0.isEmpty }.map {
          .init(text: $0, action: "")
        }
    }
    var accepted: [String] = []
    let macKey = "mactier_" + IO.hash(try Wire.encode(lines))
    let reviewed = completed(macKey)
    let macStart = Date()
    for line in lines where !reviewed {
      output(line.text)
      output(language.text("k keep · e edit · d drop", "k 保留 · e 编辑 · d 删除"))
      let action = line.action.isEmpty ? (input() ?? "d") : line.action
      var text = line.text
      if action == "e" {
        output(language.text("Replacement line:", "替换内容："))
        text = line.replacement ?? input() ?? ""
      }
      guard ["k", "e", "d"].contains(action) else { throw MPError.invalid("Use k, e or d") }
      if ["k", "e"].contains(action), !text.isEmpty { accepted.append(text) }
      let draft = accepted.joined(separator: "\n")
      output(
        "\(accepted.count) / 40 · \(counter.count(draft)) / 500 " + language.text("tokens", "词元"))
      guard accepted.count <= 40, counter.count(draft) <= 500 else {
        throw MPError.refused(
          language.text(
            "Mac tier exceeds its budget; edit the draft and resume.", "Mac 层超出预算；请修改草稿后重试。"))
      }
    }
    if !accepted.isEmpty {
      let draft = accepted.joined(separator: "\n")
      let changes = try MacTier(locations, counter: counter).plan(draft)
      output(Journal.preview(changes))
      try apply(
        key: macKey, changes: changes, reason: "Install Mac tier",
        seconds: Date().timeIntervalSince(macStart))
    } else if lines.isEmpty {
      output(
        language.text(
          "No Mac-tier draft. Supply --from FILE to review your standing facts.",
          "没有 Mac 层草稿。使用 --from FILE 审阅常用事实。"))
    }
    guard !eligible.isEmpty else { return }
    let installer = Installer(locations)
    let configurations = try eligible.map { ($0, try installer.plan($0)) }
    let binaries = try Command.binaryPlan(locations)
    for (_, changes) in configurations { output(Journal.preview(changes)) }
    output(
      language.text(
        "Binaries and resources: \(binaries.filter(\.hasChanges).count) files in ",
        "程序和资源：\(binaries.filter(\.hasChanges).count) 个文件，位于 ") + locations.bin.path)
    if eligible.contains("codex") {
      output(
        language.text("Codex will ask you to trust this command: ", "Codex 将请求信任此命令：")
          + installer.command("codex"))
      output(installer.config("codex").path)
    }
    output(language.text("y switch on · n no", "y 启用 · n 不启用"))
    let start = Date()
    let install = answers.map { $0.switchOn == true } ?? (input()?.lowercased() == "y")
    guard install else { return }
    try apply(
      key: "binaries_" + IO.hash(try Wire.encode(binaries.map { $0.shaAfter })), changes: binaries,
      reason: "Install MemoPier binaries and tokenizer resources",
      seconds: Date().timeIntervalSince(start))
    let ready = try Run.command(
      locations.bin.appendingPathComponent("memopier").path, ["--version"], timeout: 10)
    guard ready.status == 0, ready.output.contains(BuildInfo.version) else {
      throw MPError.refused("Installed CLI launch check failed")
    }
    for (vendor, changes) in configurations {
      try apply(
        key: "hooks_\(vendor)_" + IO.hash(try Wire.encode(changes.map { $0.shaAfter })),
        changes: changes,
        reason: "Install \(vendor) hooks", seconds: Date().timeIntervalSince(start), vendor: vendor)
    }
    try Command.prepare(locations)
    try InstallationReceipt.save(locations, vendors: eligible)
    let store = try Store(locations)
    _ = try Builder(store, counter: counter).build(discover: true)
    output(
      language.text(
        "Done. Weekly receipt: memopier report --week", "已完成。每周回执：memopier report --week"))
    output(
      language.text("Switch off: ", "停用：") + "memopier uninstall --remove-mactier --remove-pins")
  }

  func rescue(answers: SetupAnswers? = nil) throws {
    try answers?.validate()
    try resume()
    let discovery = Discovery(locations)
    var folders = answers == nil ? discovery.scan() : []
    let unavailable = folders.filter { $0.classification == "unknown" }
    if !unavailable.isEmpty {
      output(
        language.text(
          "Volume not mounted: \(unavailable.count) memory folders; deferred.",
          "卷未挂载：\(unavailable.count) 个记忆目录，暂缓处理。"))
    }
    var proposals = answers?.rescue ?? []
    if answers == nil {
      var grouped: [String: [String]] = [:]
      for folder in folders.filter({ $0.classification != "unknown" && $0.entries > 0 })
        .sorted(by: { priority($0) > priority($1) })
      {
        if folder.classification == "live" { continue }
        let confident = folder.candidates.filter { $0.score >= 100 }
        let path: String
        if confident.count == 1 {
          path = confident[0].path
        } else {
          output(language.text("Choose a repository for ", "选择此目录对应的仓库：") + compact(folder.folder))
          for (i, candidate) in folder.candidates.enumerated() {
            output(
              "\(i + 1). \(compact(candidate.path)) · \(candidate.evidence.joined(separator: "; "))"
            )
          }
          output(language.text("Number or absolute path; n no, l later:", "输入编号或绝对路径；n 不处理，l 稍后："))
          guard let answer = input()?.trimmingCharacters(in: .whitespacesAndNewlines),
            !["n", "l", ""].contains(answer)
          else { continue }
          if let number = Int(answer), folder.candidates.indices.contains(number - 1) {
            path = folder.candidates[number - 1].path
          } else {
            path = answer
          }
          try validateWorkspace(path)
          let checked = discovery.scan(extraPaths: [path])
          if let index = folders.firstIndex(where: { $0.folder == folder.folder }),
            let evidence = checked.first(where: { $0.folder == folder.folder })
          {
            folders[index] = evidence
          }
          output(
            language.text(
              "Git root verified. Mapping requires your explicit restore choice.",
              "已验证 Git 根目录。请审阅并明确选择是否恢复。"))
        }
        grouped[path, default: []].append(folder.folder)
      }
      proposals = grouped.map {
        SetupAnswers.RescueAnswer(workspace: $0.key, sources: $0.value, action: "")
      }.sorted { left, right in
        let a = folders.filter { left.sources.contains($0.folder) }.map(priority).max() ?? 0
        let b = folders.filter { right.sources.contains($0.folder) }.map(priority).max() ?? 0
        return a == b ? left.workspace < right.workspace : a > b
      }
    }
    if proposals.isEmpty { output(language.text("No lost memory to review.", "没有需要审阅的失联记忆。")) }
    for proposal in proposals {
      // A declined scripted item does not even need an available target.
      if ["n", "l"].contains(proposal.action) { continue }
      try validateWorkspace(proposal.workspace)
      let key = try rescueKey(proposal)
      let start = Date()
      let rescue = Rescue(locations)
      let full = try rescue.plan(workspace: proposal.workspace, sources: proposal.sources)
      func chosenPlan(_ action: String) throws -> RescuePlan {
        action == "y"
          ? full
          : try rescue.plan(
            workspace: proposal.workspace,
            sources: action == "p" ? [] : proposal.sources, pin: action != "r")
      }
      if completed(key) {
        if proposal.action.isEmpty { continue }
        if try !chosenPlan(proposal.action).changes.contains(where: \.hasChanges) { continue }
      }
      output(try screen(full, folders: folders))
      var action = proposal.action
      while action.isEmpty || action == "v" {
        guard let answer = input()?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        else { return }
        guard ["y", "r", "p", "v", "n", "l"].contains(answer) else {
          output(language.text("Use y, r, p, v, n or l.", "请输入 y、r、p、v、n 或 l。"))
          continue
        }
        action = answer
        if action == "v" { try details(full) }
      }
      if ["n", "l"].contains(action) { continue }
      let plan = try chosenPlan(action)
      try apply(
        key: key, changes: plan.changes, reason: "Restore and pin \(plan.workspace)",
        seconds: Date().timeIntervalSince(start), workspace: plan.workspace, memory: plan.memory)
      let index =
        (try? IO.text(URL(fileURLWithPath: plan.memory).appendingPathComponent("MEMORY.md"))) ?? ""
      output(
        language.text(
          "Claude can now load \(plan.afterCount) notes.", "Claude 现在可读取 \(plan.afterCount) 条记忆。"))
      output(
        "MEMORY.md: \(index.split(separator: "\n", omittingEmptySubsequences: false).count) / 200 · \(index.utf8.count) / 25000 "
          + language.text("bytes", "字节"))
    }
  }

  private func completed(_ key: String) -> Bool {
    guard let id = state.completed[key],
      let journal = try? Journal.load(locations.file("journal/\(id).json"))
    else { return false }
    guard journal.state == "applied" else { return false }
    do {
      return try journal.changes.allSatisfy { change in
        let file = URL(fileURLWithPath: change.path)
        return try IO.existing(file) == change.after
          && IO.mode(file) == (change.after == nil ? nil : change.mode)
      }
    } catch { return false }
  }

  private func validateWorkspace(_ path: String) throws {
    var directory: ObjCBool = false
    guard path.hasPrefix("/"),
      FileManager.default.fileExists(atPath: path, isDirectory: &directory),
      directory.boolValue,
      Run.git(path, ["rev-parse", "--show-toplevel"]).map(Wire.canonical) == Wire.canonical(path)
    else { throw MPError.refused("Setup needs an existing repository root: \(path)") }
  }

  private func rescueKey(_ answer: SetupAnswers.RescueAnswer) throws -> String {
    var evidence = Wire.canonical(answer.workspace)
    for path in answer.sources.sorted() {
      evidence += "\n" + Wire.canonical(path)
      for file in IO.files(URL(fileURLWithPath: path), suffix: ".md") {
        evidence += "\n" + file.lastPathComponent + ":" + (try IO.hash(IO.read(file)))
      }
    }
    return "rescue_" + IO.hash(evidence)
  }

  private func priority(_ folder: MemoryFolder) -> Double {
    let modified =
      IO.files(URL(fileURLWithPath: folder.folder), suffix: ".md").compactMap {
        try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      }.max()?.timeIntervalSince1970 ?? 0
    let recent = modified > Date().timeIntervalSince1970 - 30 * 86400
    return (recent ? 3e10 : folder.candidates.filter { $0.score >= 100 }.count == 1 ? 2e10 : 1e10)
      + modified
  }

  private func compact(_ path: String) -> String {
    Wire.under(path, locations.home.path) ? "~" + path.dropFirst(locations.home.path.count) : path
  }

  func screen(_ plan: RescuePlan, folders: [MemoryFolder] = []) throws -> String {
    var lines = [
      language.text("MemoPier setup · Lost memory", "MemoPier 设置 · 失联记忆"), compact(plan.workspace),
      language.text(
        "Claude loads \(plan.beforeCount) notes here now → \(plan.afterCount) after restoring",
        "Claude 当前可读取 \(plan.beforeCount) 条 → 恢复后 \(plan.afterCount) 条"),
    ]
    var notes: [(title: String, type: String, modified: Date)] = []
    for source in plan.sources {
      let folder = URL(fileURLWithPath: source)
      let files = IO.files(folder, suffix: ".md").filter { $0.lastPathComponent.lowercased() != "memory.md" }
      let evidence = folders.first { $0.folder == source }?.candidates.first {
        $0.path == plan.workspace
      }?.evidence
      lines.append("\(compact(source)) · \(files.count)")
      lines.append(
        language.text("Evidence: ", "依据：")
          + (evidence?.joined(separator: "; ")
            ?? language.text("explicit mapping; verify before restoring", "明确指定的映射；恢复前请核实")))
      for file in files {
        let text = try IO.text(file)
        let fm = FrontMatter.parse(text)
        // Count only bytes this proposal will actually restore.
        guard plan.changes.contains(where: { $0.after == Data(text.utf8) && $0.before == nil })
        else { continue }
        notes.append(
          (
            TextSafety.redact(
              fm.string("name") ?? fm.string("description") ?? file.lastPathComponent),
            fm.string("type") ?? "project",
            (try? file.resourceValues(forKeys: [.contentModificationDateKey])
              .contentModificationDate) ?? .distantPast
          ))
      }
    }
    let types = Dictionary(grouping: notes, by: \.type).mapValues(\.count)
    lines.append(
      language.text("Restoring: ", "恢复：") + "\(types["feedback", default: 0]) "
        + language.text("rules", "规则") + " · \(types["project", default: 0]) "
        + language.text("project", "项目")
        + " · \(types["reference", default: 0]) " + language.text("reference", "参考")
        + " · \(types["user", default: 0]) " + language.text("user", "用户"))
    for note in notes.sorted(by: { $0.modified > $1.modified }).prefix(5) {
      lines.append(
        "· "
          + TerminalText.prefix(note.title.replacingOccurrences(of: "\n", with: " "), columns: 96))
    }
    let collisions = plan.notices.filter { $0.hasPrefix("Filename collision") }
    lines.append(language.text("Name collisions: \(collisions.count)", "文件名冲突：\(collisions.count)"))
    for collision in collisions {
      lines.append(collision.replacingOccurrences(of: "Filename collision; keep both: ", with: ""))
    }
    let missing = plan.notices.filter { $0.hasPrefix("Missing local paths") }.count
    lines.append(
      language.text(
        "Notes citing missing paths: \(missing) (v to list)", "引用缺失路径的记忆：\(missing)（v 查看）"))
    let duplicates = plan.duplicatePairs.filter { $0.score >= Similarity.displayThreshold }.sorted {
      $0.score > $1.score
    }
    lines.append(
      language.text(
        "Possible duplicates: \(duplicates.count) (v for all \(plan.duplicatePairs.count) weak matches)",
        "疑似重复：\(duplicates.count) 对（v 查看全部 \(plan.duplicatePairs.count) 对弱匹配）"))
    for pair in duplicates.prefix(3) {
      let names = [pair.left, pair.right].map { URL(fileURLWithPath: $0).lastPathComponent }
      lines.append("· " + names.joined(separator: " ↔ "))
    }
    lines.append(
      language.text(
        "Pin: autoMemoryDirectory in untracked .claude/settings.local.json; .git/info/exclude.",
        "固定：未跟踪的 .claude/settings.local.json 中的 autoMemoryDirectory；.git/info/exclude。"))
    lines.append(language.text("The next move keeps these notes.", "下次移动项目时仍保留这些记忆。"))
    lines.append(
      language.text(
        "y restore + pin · r restore · p pin · v details · n no · l later",
        "y 恢复并固定 · r 仅恢复 · p 仅固定 · v 详情 · n 不处理 · l 稍后"))
    let wrapped = lines.flatMap { TerminalText.wrap(TextSafety.clean($0), columns: 100) }
    guard wrapped.count <= 40 else {
      throw MPError.refused(
        language.text(
          "Rescue preview exceeds 40 lines; split the source folders and review again",
          "恢复预览超过 40 行；请拆分来源目录后重新审阅"))
    }
    return wrapped.joined(separator: "\n")
  }

  private func details(_ plan: RescuePlan) throws {
    let text = plan.notices.joined(separator: "\n") + "\n" + Journal.preview(plan.changes)
    guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
      output(text)
      return
    }
    let file = IO.temporaryDirectory.appendingPathComponent(
      "memopier-preview-\(UUID().uuidString).txt")
    try IO.atomic(Data(text.utf8), to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let pager = Process()
    pager.executableURL = URL(fileURLWithPath: "/usr/bin/less")
    pager.arguments = ["-R", "--", file.path]
    try pager.run()
    pager.waitUntilExit()
  }
}

enum TerminalText {
  static func width(_ character: Character) -> Int {
    character.unicodeScalars.contains {
      (0x1100...0x115F).contains($0.value) || (0x2E80...0xA4CF).contains($0.value)
        || (0xAC00...0xD7A3).contains($0.value) || (0xF900...0xFAFF).contains($0.value)
        || (0xFE10...0xFE6F).contains($0.value) || (0xFF01...0xFF60).contains($0.value)
        || (0x1F300...0x1FAFF).contains($0.value) || (0x20000...0x3FFFF).contains($0.value)
    } ? 2 : 1
  }
  static func prefix(_ text: String, columns: Int) -> String {
    var result = ""
    var used = 0
    for c in text {
      guard used + width(c) <= columns else { break }
      result.append(c)
      used += width(c)
    }
    return result
  }
  static func wrap(_ text: String, columns: Int) -> [String] {
    var result: [String] = []
    var line = ""
    var used = 0
    for c in text {
      if c == "\n" || used + width(c) > columns {
        result.append(line)
        line = ""
        used = 0
      }
      if c != "\n" {
        line.append(c)
        used += width(c)
      }
    }
    result.append(line)
    return result
  }
}
