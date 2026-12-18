import Darwin
import Foundation
import MemoPierWire

struct Arguments {
  var words: [String] = []
  var flags = Set<String>()
  var values: [String: [String]] = [:]
  init(_ args: [String], extraValued: Set<String> = []) throws {
    let valued: Set<String> = [
      "--root", "--exclude", "--include", "--from", "--workspace", "--resolve", "--session", "--vendor", "--reason", "--scope",
      "--event", "--deadline", "--since", "--to", "--path", "--accept", "--reject", "--text",
      "--undo", "--map", "--input", "--expect-version", "--pin-to", "--drop", "--only", "--answers",
      "--lang", "--out", "--actor", "--project", "--profile", "--format", "--agent", "--binary", "--review-token",
      "--days", "--exclude-client", "--after", "--limit", "--ranker", "--member", "--remove", "--file", "--writer", "--show", "--as", "--name",
    ]
    let boolean: Set<String> = [
      "--status", "--roots", "--apply", "--dry-run", "--adopt", "--claude", "--codex", "--all", "--last", "--json",
      "--share", "--purge", "--remove-mactier", "--remove-pins", "--pin-only", "--no-pin",
      "--background", "--private", "--public", "--help", "-h", "--version", "--preserve-conflicts",
      "--requests", "--week", "--read-only", "--draft", "--recall-only", "--current", "--off", "--on", "--list", "--clear", "--include-work-notes", "--no-digest", "--digest-hook", "--app-bridge",
    ]
    var i = 0
    var literalOnly = false
    while i < args.count {
      let a = args[i]
      if literalOnly {
        words.append(a)
        i += 1
      } else if a == "--" {
        literalOnly = true
        i += 1
      } else if valued.contains(a) || extraValued.contains(a) {
        guard i + 1 < args.count else { throw MPError.invalid("Missing value for \(a)") }
        values[a, default: []].append(args[i + 1])
        i += 2
      } else if boolean.contains(a) {
        flags.insert(a)
        i += 1
      } else if a.hasPrefix("--") {
        throw MPError.invalid("Unknown option \(a)")
      } else {
        words.append(a)
        i += 1
      }
    }
  }
  func value(_ flag: String) -> String? { values[flag]?.last }
  func has(_ flag: String) -> Bool { flags.contains(flag) }
}
public enum Command {
  /// A guard that was asked for and cannot be read is an error, not a guard that passes.
  static func expectedVersion(_ args: Arguments) throws -> Int? {
    guard let text = args.value("--expect-version") else { return nil }
    guard let version = Int(text) else {
      throw MPError.invalid("--expect-version needs a whole number, not \"\(text)\"")
    }
    return version
  }
  public static let help = """
    MemoPier — local storage and retrieval of agent-readable memory
    memopier demo [--fast] [--json] [--keep-temp]
    memopier init [PATH] [--scope repo|folder] [--dry-run | --yes] [--json] [--agents claude-code,codex,antigravity]
                  [--worknotes | --no-worknotes] [--import-claude | --no-import-claude]
                  [--binary ABSOLUTE_PATH] [--app-bridge] [--writer]
    memopier doctor [--project PATH|ID] [--json] [--verbose] [--check-mcp]
    memopier verify-resources
    memopier agent pickup|recall|expand|remember [--workspace ABSOLUTE_PATH] [--actor antigravity]
    memopier writer status [--json]
    memopier writer enable [--mode hooks|daemon] [--agents LIST] [--apply --review-token TOKEN]
    memopier writer disable [--apply --review-token TOKEN]
    memopier writer undo --undo RECEIPT
    memopier writer scan [--since 72h] [--dry-run] [--json]

    memopier project register --path ABSOLUTE_PROJECT_ROOT
    memopier project enable|disable|inspect --project PROJECT_ID
    memopier project attach|rebind --project PROJECT_ID --path ABSOLUTE_ROOT [--adopt]
    memopier project import-folders --project PROJECT_ID
    memopier project import-claude --project PROJECT_ID [--path CLAUDE_MEMORY_FOLDER ...] [--draft | --recall-only]
    memopier project include --project PROJECT_ID (--member MEMBER_ID [--name NAME] | --remove MEMBER_ID)
    memopier project follow-claude --project PROJECT_ID (--path FOLDER ... | --current | --off)
    memopier project sync-claude --project PROJECT_ID [--dry-run]
    memopier project activity --project PROJECT_ID [--since EPOCH] [--after SEQUENCE] [--limit N]
    memopier project usage --project PROJECT_ID [--days N | --since EPOCH] [--exclude-client NAME ...]
    memopier project agents --project PROJECT_ID
    memopier project connect|disconnect --project PROJECT_ID --agent claude-code|codex|antigravity [--binary ABSOLUTE_PATH] [--digest-hook] [--app-bridge] [--apply --review-token TOKEN]
    memopier project undo-connection --undo RECEIPT
    memopier worknotes --on | --off | --status [--json] [--days N] [--roots]
    memopier worknotes --exclude PATH | --include PATH | --clear [--root PATH]
    memopier worknote put --root PATH --file NOTE_JSON [--writer NAME]
    memopier project export --project PROJECT_ID --out NEW_SQLITE_FILE
    memopier project recover --project PROJECT_ID --path ROOT [--from BACKUP_SQLITE | --adopt] [--apply --review-token TOKEN]
    memopier memory mcp --project PROJECT_ID|auto [--workspace ABSOLUTE_ROOT] --actor NAME --profile agent [--no-digest]
    memopier memory brief --project PROJECT_ID|auto --actor NAME [--format text|codex-hook|claude-hook|antigravity-hook]
    memopier memory schema
    memopier memory --workspace ABSOLUTE_PATH --actor NAME [--input FILE|-] [--read-only]
    memopier memory mcp --workspace ABSOLUTE_PATH --actor NAME [--read-only]

    Agent saves are recall-only until the owner approves them for startup.
    Agents receive memory only as tool results and a bounded session digest (--no-digest omits it);
    Owner connection setup changes settings after a reviewed --apply; --digest-hook adds the Codex or Antigravity startup hook.

    Historical delivery commands are available under memopier legacy --help.
    Exit codes: 0 success, 1 error, 2 preview/refusal, 3 concurrent/version conflict.
    Fixture overrides: MEMOPIER_HOME and MEMOPIER_DATA. No network or telemetry.
    """
  public static let legacyHelp = """
    MemoPier historical recovery/delivery compatibility commands (deprecated).
    Prefix each command with memopier legacy. Direct aliases exclude install and doctor.
    memopier rescue [--dry-run] [--workspace PATH --from MEMORY_FOLDER ... --apply]
    memopier rescue prune PATH [--apply]
    memopier setup [--only rescue] [--from MAC_TIER_DRAFT] [--answers FILE] [--lang en|zh]
    memopier selftest [--claude] [--codex]
    memopier mactier install --from FILE [--adopt] [--apply]
    memopier mactier edit [--apply]
    memopier build [--all | --resolve PATH] [--map OLD_MEMORY_FOLDER=LIVE_PATH]
    memopier import [--map OLD_MEMORY_FOLDER=LIVE_PATH]
    memopier install [--claude] [--codex] [--apply]
    memopier bridge build|install|uninstall|last [--workspace PATH] [--apply]
    memopier identity resolve PATH | list | link --path PATH --to WORKSPACE_ID | undo DECISION_ID
    memopier remember TEXT [--workspace PATH] [--scope workspace|user|host]
    memopier show ID | retire ID [--expect-version N] [--reason TEXT]
    memopier search TEXT --workspace PATH
    memopier explain [--last | --session ID] [--vendor claude|codex]
    memopier review [--accept ID | --reject ID | --undo DECISION_ID] [--text TEXT] [--to PATH] [--apply]
    memopier repeat --input CANDIDATES_JSON [--requests]
    memopier doctor [--since ISO_DATE]
    memopier report [--since ISO_DATE] [--share | --week [--out FILE]]
    memopier undo JOURNAL_ID [--preserve-conflicts]
    memopier uninstall [--remove-mactier] [--remove-pins] [--purge] [--apply]
    memopier tokens --input FILE

    Setup writes only after an accepted choice. Other agent-file commands require --apply.
    Exit codes:
    0 success, 1 error, 2 preview/refusal, 3 concurrent/version conflict.
    Fixture overrides: MEMOPIER_HOME and MEMOPIER_DATA. No network or telemetry.
    """
  static func printJSON(_ value: Any) throws {
    let data = try JSONSerialization.data(
      withJSONObject: value,
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    print(String(decoding: data, as: UTF8.self))
  }
  static func printValue<T: Encodable>(_ value: T) throws {
    try printJSON(
      JSONSerialization.jsonObject(with: Wire.encode(value), options: .fragmentsAllowed))
  }
  static func prepare(_ locations: Locations) throws {
    try DataDirectory.prepare(locations)
    for path in ["events/sessions", "payloads", "handoffs", "journal", "installation"] {
      try IO.mkdir(locations.file(path))
    }
  }
  static func apply(
    _ changes: [FileChange], _ locations: Locations, _ args: Arguments, reason: String,
    beforeApply: (() throws -> Void)? = nil
  ) throws {
    if changes.allSatisfy({ !$0.hasChanges })
      && !(reason == "Uninstall MemoPier" && !changes.isEmpty && args.has("--apply"))
    {
      print("No changes.")
      return
    }
    print(Journal.preview(changes))
    if args.has("--apply") {
      try beforeApply?()
      print("Journal: " + (try Journal(locations).apply(changes, reason: reason) ?? "unchanged"))
    } else if !args.has("--dry-run") {
      throw MPError.refused("Preview only; rerun with --apply to apply these changes")
    }
  }
  public static func run(_ raw: [String]) throws {
    try run(raw, legacy: false)
  }
  private static func run(_ raw: [String], legacy: Bool) throws {
    if !legacy && raw.first == "legacy" {
      let arguments = Array(raw.dropFirst())
      if arguments.isEmpty || arguments == ["--help"] || arguments == ["-h"] {
        print(legacyHelp)
      } else { try run(arguments, legacy: true) }
      return
    }
    if !legacy {
      if raw.first == "verify-resources" {
        if raw.count == 2, ["--help", "-h"].contains(raw[1]) {
          print("memopier verify-resources")
          return
        }
        guard raw.count == 1 else {
          throw MPError.invalid("Usage: memopier verify-resources")
        }
        try printJSON(Resources.verify())
        return
      }
      switch raw.first {
      case "demo": try DemoCommand.run(raw); return
      case "init": try InitCommand.run(raw); return
      case "doctor": try DoctorCommand.run(raw); return
      case "writer": try WriterCommand.run(raw); return
      case "agent": try AgentCLI.run(raw); return
      default: break
      }
    }
    if raw.first == "worknotes" { try GlobalWorkNotesCommand.run(raw); return }
    if raw.first == "worknote" { try WorkNoteCommand.run(raw); return }
    if raw.first == "project" { try ProjectCommand.run(raw); return }
    if raw.first == "memory" {
      try MemoryCommand.run(raw)
      return
    }
    let args = try Arguments(raw)
    let locations = Locations()
    if args.has("--version") {
      print("memopier \(BuildInfo.version) source=\(BuildInfo.sourceHash)")
      return
    }
    if args.words.isEmpty || args.has("--help") || args.has("-h") {
      print(help)
      return
    }
    let name = args.words[0]
    let sub = args.words.dropFirst().first
    let cwd = FileManager.default.currentDirectoryPath
    if name == "selftest" {
      let vendors =
        args.has("--claude") || args.has("--codex")
        ? ["claude", "codex"].filter { args.has("--" + $0) } : ["claude", "codex"]
      try VendorQualification.run(locations, vendors: vendors)
      return
    }
    if name == "setup" {
      guard args.value("--only") == nil || args.value("--only") == "rescue" else {
        throw MPError.invalid("Use --only rescue")
      }
      let language: SetupLanguage
      if let value = args.value("--lang") {
        guard let selected = SetupLanguage(rawValue: value) else {
          throw MPError.invalid("Use --lang en or zh")
        }
        language = selected
      } else {
        language = .system
      }
      let answers = try args.value("--answers").map {
        try IO.decode(SetupAnswers.self, URL(fileURLWithPath: $0))
      }
      let setup = try Setup(locations, language: language)
      if args.value("--only") == "rescue" {
        try setup.rescue(answers: answers)
      } else {
        try setup.run(
          answers: answers, draftFile: args.value("--from").map(URL.init(fileURLWithPath:)))
      }
      return
    }
    if name == "tokens" {
      guard let path = args.value("--input") else {
        throw MPError.invalid("tokens needs --input FILE")
      }
      let text = try IO.text(URL(fileURLWithPath: path))
      let counter = try TokenCounter()
      try printJSON([
        "counts": counter.counts(text), "maximum": counter.count(text),
        "characters": text.unicodeScalars.count, "utf8_upper_bound": text.utf8.count,
      ])
      return
    }
    if name == "checkpoint" {
      guard let input = args.value("--event"), let data = Data(base64Encoded: input),
        let deadline = args.value("--deadline").flatMap(Double.init)
      else { throw MPError.invalid("checkpoint requires event and deadline") }
      let event = try JSONDecoder().decode(HookEvent.self, from: data)
      try Continuity.checkpoint(
        event, locations: locations, deadline: Date(timeIntervalSince1970: deadline))
      return
    }
    if !legacy && ["doctor", "install"].contains(name) {
      throw MPError.invalid("Use memopier init for agent setup or memopier legacy \(name) for 0.1 recovery.")
    }
    if name == "doctor" {
      try printJSON(Inspection.doctor(locations, since: args.value("--since").map(parseDate)))
      return
    }
    if name == "undo" {
      guard let sub else { throw MPError.invalid("undo needs a journal id") }
      try Journal(locations).undo(sub, preserveConflicts: args.has("--preserve-conflicts"))
      print("Undone \(sub)")
      return
    }
    if name == "rescue" {
      let rescue = Rescue(locations)
      if sub == "prune" {
        let path = args.value("--workspace") ?? args.words.dropFirst(2).first ?? cwd
        try apply(
          rescue.prune(path), locations, args, reason: "Prune snapshots in \(path)",
          beforeApply: { try rescue.requireIdle(path) })
        return
      }
      guard let path = args.value("--workspace") else {
        try printValue(Discovery(locations).scan(extraPaths: [cwd]))
        return
      }
      var sources = args.values["--from"] ?? []
      if sources.isEmpty && !args.has("--pin-only") {
        let matches = Discovery(locations).scan(extraPaths: [path]).filter {
          $0.classification == "moved" && $0.candidates.first?.path == path
        }
        for folder in matches {
          guard folder.candidates.count == 1, folder.candidates[0].score >= 100 else {
            throw MPError.refused(
              "Mapping needs explicit --from \(folder.folder); inspect rescue --dry-run evidence")
          }
        }
        sources = matches.map(\.folder)
      }
      let plan = try rescue.plan(
        workspace: path, sources: sources, pin: !args.has("--no-pin"),
        pinTo: args.value("--pin-to"), dropping: Set(args.values["--drop"] ?? []))
      print("\(path): \(plan.beforeCount) → \(plan.afterCount) topic entries")
      plan.notices.forEach { print($0) }
      print(Journal.preview(plan.changes))
      if args.has("--apply") {
        print("Journal: " + (try rescue.apply(plan) ?? "unchanged"))
      } else if !args.has("--dry-run") {
        throw MPError.refused(
          "Preview only; use --apply after reviewing this mapping, restore and pin")
      }
      return
    }
    if name == "mactier" {
      let tier = MacTier(locations, counter: try TokenCounter())
      var draft: String
      if sub == "edit" {
        let agentsFile = URL(
          fileURLWithPath: Wire.canonical(locations.user(".codex/AGENTS.md").path))
        let current = try IO.existing(agentsFile).map { String(decoding: $0, as: UTF8.self) } ?? ""
        draft = try tier.block(current)?.body ?? ""
        let file = IO.temporaryDirectory.appendingPathComponent(
          "memopier-mactier-" + UUID().uuidString + ".md")
        try IO.atomic(Data(draft.utf8), to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let editor = ProcessInfo.processInfo.environment["EDITOR"] ?? "/usr/bin/vi"
        let editorParts = editor.split(whereSeparator: \.isWhitespace).map(String.init)
        let command = editorParts.isEmpty ? ["/usr/bin/vi"] : editorParts
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command + [file.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw MPError.invalid("Editor failed") }
        draft = try IO.text(file)
      } else {
        guard sub == "install", let file = args.value("--from") else {
          throw MPError.invalid("mactier install requires --from FILE")
        }
        draft = try IO.text(URL(fileURLWithPath: file))
      }
      let changes = try tier.plan(draft, adopt: args.has("--adopt"))
      print(
        "Global instruction budget remaining: \(32_768-(changes.first?.after?.count ?? 0)) bytes; project files also consume this budget."
      )
      try apply(changes, locations, args, reason: "Install Mac tier")
      if args.has("--apply") { print("Claude may ask once to approve @~/.codex/AGENTS.md.") }
      return
    }
    if name == "install" || (name == "bridge" && sub == "install") {
      try prepare(locations)
      let installer = Installer(locations)
      let events = name == "bridge" ? ["SessionStart"] : Wire.events
      let vendors =
        args.has("--claude") || args.has("--codex")
        ? ["claude", "codex"].filter { args.has("--" + $0) }
        : (name == "bridge" ? ["codex"] : ["claude", "codex"])
      let binaries = try binaryPlan(locations)
      let configs = try vendors.flatMap { try installer.plan($0, events: events) }
      print(Journal.preview(binaries + configs))
      guard args.has("--apply") else {
        throw MPError.refused("Preview only; use --apply to install; Codex will require hook trust")
      }
      _ = try Journal(locations).apply(
        binaries, reason: "Install MemoPier binaries and tokenizer resources")
      // macOS can spend hundreds of milliseconds validating a newly copied
      // executable on its first launch. Verify it during installation, before
      // a PreCompact event starts its 300 ms deadline.
      let ready = try Run.command(
        locations.bin.appendingPathComponent("memopier").path, ["--version"], timeout: 10)
      guard ready.status == 0, ready.output.contains(BuildInfo.version) else {
        throw MPError.invalid("Installed CLI did not pass its launch check; hooks were not changed")
      }
      for vendor in vendors { _ = try installer.install(vendor, events: events) }
      if !FileManager.default.fileExists(atPath: locations.file("payloads/paths.json").path) {
        try IO.json(PathMap(), to: locations.file("payloads/paths.json"))
      }
      try InstallationReceipt.save(locations, vendors: vendors)
      print(
        "Installed. Review and trust MemoPier's hook in Codex; run memopier build --resolve <repository>."
      )
      return
    }
    if name == "uninstall" || (name == "bridge" && sub == "uninstall") {
      let installer = Installer(locations)
      let vendors =
        name == "bridge"
        ? ["codex"]
        : args.has("--claude") || args.has("--codex")
          ? ["claude", "codex"].filter { args.has("--" + $0) } : ["claude", "codex"]
      let keepBinaries = try ["claude", "codex"].filter { !vendors.contains($0) }.contains {
        try installer.hasOwnedHooks($0)
      }
      if args.has("--purge") && keepBinaries {
        throw MPError.refused("Uninstall both vendors before purging their shared data")
      }
      var purgeLocks: [FileLock] = []
      defer { withExtendedLifetime(purgeLocks) {} }
      if args.has("--purge") {
        // Validate before any uninstall writes, and never manufacture ownership
        // while evaluating a deletion request.
        try DataDirectory.validatePurge(locations)
        print("Purge MemoPier data: \(locations.data.path)")
        if args.has("--apply") {
          purgeLocks.append(try FileLock(locations.file("build.lock")))
          purgeLocks.append(try FileLock(locations.file("store.lock")))
        }
      }
      var changes = try vendors.flatMap { try installer.uninstallPlan($0) }
      if !keepBinaries {
        for vendor in ["claude", "codex"] {
          let path = installer.config(vendor).resolvingSymlinksInPath().path
          let data: Data?
          if let change = changes.first(where: { $0.path == path }) {
            data = change.after
          } else {
            data = try IO.existing(installer.config(vendor))
          }
          guard try !installer.containsCommand(vendor, in: data) else {
            throw MPError.refused(
              "\(vendor) still references MemoPier; refusing to remove shared binaries or data")
          }
        }
      }
      if !keepBinaries { changes += try binaryUninstallPlan(locations) }
      if args.has("--remove-mactier") {
        changes += try MacTier(locations, counter: TokenCounter()).uninstallPlan()
      }
      if args.has("--remove-pins") { changes += try unpinPlan(locations) }
      try apply(changes, locations, args, reason: "Uninstall MemoPier")
      if args.has("--apply") && !keepBinaries {
        let bundle = locations.bin.appendingPathComponent("MemoPier_MemoPierKit.bundle")
        let children =
          (FileManager.default.enumerator(
            at: bundle, includingPropertiesForKeys: [.isDirectoryKey])?.allObjects as? [URL] ?? [])
          .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
          .sorted { $0.path.count > $1.path.count }
        for directory in children + [bundle] { _ = rmdir(directory.path) }
      }
      if args.has("--purge") {
        guard args.has("--apply") else { return }
        let lock = try FileLock(locations.file("journal.lock"))
        defer { withExtendedLifetime(lock) {} }
        try DataDirectory.validatePurge(locations)
        try FileManager.default.removeItem(at: locations.data)
      }
      return
    }
    try prepare(locations)
    if name == "build" || name == "import" || (name == "bridge" && sub == "build") {
      try build(args, locations: locations, discover: name == "import" || args.has("--all"))
      return
    }
    let store = try Store(locations)
    if name == "identity" {
      if sub == "list" {
        try printJSON(store.db.run("SELECT * FROM workspaces"))
        return
      }
      if sub == "link" {
        guard let path = args.value("--path"), let id = args.value("--to") else {
          throw MPError.refused("identity link needs --path and --to workspace id")
        }
        let identity = Identity(store)
        let plan = try identity.prepareLink(path, to: id)
        let decision = try identity.applyLink(plan)
        try Builder(store, counter: TokenCounter()).render()
        print("Linked \(plan.after["path"]!) to \(id). Undo: memopier identity undo \(decision)")
        return
      }
      if sub == "undo" {
        guard let id = args.words.dropFirst(2).first else {
          throw MPError.invalid("identity undo needs a decision id")
        }
        try Identity(store).undoLink(id)
        try Builder(store, counter: TokenCounter()).render()
        print("Identity decision undone")
        return
      }
      let path = args.value("--workspace") ?? args.words.dropFirst(2).first ?? cwd
      let result = try Identity(store).resolve(path)
      if args.has("--public") || args.has("--private") {
        try store.db.run(
          "UPDATE workspaces SET private=? WHERE id=?",
          [args.has("--public") ? "0" : "1", result.workspace])
      }
      try printValue(result)
      return
    }
    if name == "remember" {
      guard let text = sub ?? args.value("--text"), !text.isEmpty, text.count <= 2000,
        !TextSafety.secret(text)
      else { throw MPError.refused("Remember requires nonsecret text of 1–2000 characters") }
      let cleaned = TextSafety.clean(text)
      guard cleaned.count <= 2000,
        !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { throw MPError.refused("Remember requires 1–2000 visible characters") }
      let scope = args.value("--scope") ?? "workspace"
      guard ["workspace", "user", "host"].contains(scope) else {
        throw MPError.invalid("Invalid scope")
      }
      let identity = try Identity(store).resolve(args.value("--workspace") ?? cwd)
      if scope != "workspace" {
        guard
          try store.db.run("SELECT private FROM workspaces WHERE id=?", [identity.workspace])
            .first?["private"] == "0"
        else {
          throw MPError.refused(
            "Broad-scope proposals from private workspaces are held; explicitly mark a workspace public before promoting evidence"
          )
        }
        let item = ReviewItem(
          kind: "mac_tier", text: cleaned, workspace: identity.workspace,
          evidence: ["scope": scope, "source": "human CLI"], rank: 70)
        try store.queue(item)
        print("Queued for review: \(item.id)")
        return
      }
      var record = MemoryRecord(
        workspace: identity.workspace, statement: String(cleaned.prefix(400)), detail: cleaned)
      record.authority = "human"
      record.kind = "rule"
      record.provenance = [
        "source": "human CLI", "raw_quote": text,
        "hidden_unicode": TextSafety.hidden(text).joined(separator: ","),
      ]
      try store.save(record, expected: nil)
      try Builder(store, counter: TokenCounter()).render()
      print("Saved \(record.id). Undo: memopier retire \(record.id)")
      return
    }
    if name == "show" || name == "retire" {
      try store.ingest()
      try Builder(store, counter: TokenCounter()).processEvents()
      guard let sub, var record = try store.record(sub) else {
        throw MPError.invalid("Record not found")
      }
      if name == "show" {
        try printValue(record)
        return
      }
      let expected = try expectedVersion(args) ?? record.version
      let old = record.version
      guard expected == old else { throw MPError.conflict("Record version changed") }
      if record.status != "retired" {
        record.version += 1
        record.status = "retired"
        record.updated = Date().timeIntervalSince1970
        record.provenance["retired_reason"] = args.value("--reason") ?? "human request"
        try store.save(record, expected: old)
      }
      try Builder(store, counter: TokenCounter()).render()
      print("Retired \(record.id); version history retained.")
      return
    }
    if name == "search" {
      let identity = try Identity(store).resolve(args.value("--workspace") ?? cwd)
      try printValue(store.search(sub ?? "", workspace: identity.workspace))
      return
    }
    if name == "explain" || (name == "bridge" && sub == "last") {
      if name == "explain", let sub {
        guard let record = try store.record(sub) else { throw MPError.invalid("Record not found") }
        try printValue(record)
        return
      }
      try printJSON(
        Inspection.explain(store, session: args.value("--session"), vendor: args.value("--vendor")))
      return
    }
    if name == "report" {
      var since = args.has("--week") ? Date().timeIntervalSince1970 - 7 * 86400 : 0.0
      if let raw = args.value("--since") {
        let date = ISO8601DateFormatter().date(from: raw.count == 10 ? raw + "T00:00:00Z" : raw)
        guard let date else { throw MPError.invalid("--since requires an ISO date or timestamp") }
        since = date.timeIntervalSince1970
      }
      if args.has("--week") && !args.has("--share") {
        let report = try Ledger.collect(
          locations, since: since, until: Date().timeIntervalSince1970)
        if let output = args.value("--out") {
          try IO.atomic(Data(report.markdown().utf8), to: URL(fileURLWithPath: output))
        }
        if !args.has("--json") { print(report.summary) }
        try printValue(report)
      } else {
        try printJSON(Inspection.report(store, since: since, share: args.has("--share")))
      }
      return
    }
    if name == "repeat" {
      guard let file = args.value("--input") else {
        throw MPError.invalid("repeat needs --input CANDIDATES_JSON")
      }
      let candidates = try IO.decode([RepeatCandidate].self, URL(fileURLWithPath: file))
      if args.has("--requests") {
        try printValue(candidates.filter { try Repeats.label($0.text) == .request })
        return
      }
      print(
        "Queued \(try Repeats.queue(candidates,store:store)) repeat candidates; none activated.")
      return
    }
    if name == "review" {
      try review(args, store: store)
      return
    }
    throw MPError.invalid("Unknown command \(name); see --help")
  }
  private static func build(_ args: Arguments, locations: Locations, discover: Bool) throws {
    // Mark dirty before taking the lock. The current builder repeats if an
    // event arrived during its run. A failed contender never loses that wakeup.
    try IO.atomic(Data(), to: locations.file("build.dirty"))
    let lock = try FileLock(locations.file("build.lock"))
    defer { withExtendedLifetime(lock) {} }
    let store = try Store(locations)
    let counter = try TokenCounter()
    if try store.db.run("SELECT id FROM hosts LIMIT 1").isEmpty { try Identity(store).seedHost() }
    var mappings: [String: String] = [:]
    for pair in args.values["--map"] ?? [] {
      let values = pair.split(separator: "=", maxSplits: 1).map(String.init)
      guard values.count == 2 else {
        throw MPError.invalid("--map requires OLD_MEMORY_FOLDER=LIVE_PATH")
      }
      mappings[values[0]] = values[1]
    }
    var passes = 0
    repeat {
      try? FileManager.default.removeItem(at: locations.file("build.dirty"))
      let result = try Builder(store, counter: counter).build(
        resolve: args.value("--resolve") ?? args.value("--workspace"),
        discover: discover && passes == 0, mappings: mappings)
      if !args.has("--background") { try printValue(result) }
      passes += 1
    } while FileManager.default.fileExists(atPath: locations.file("build.dirty").path) && passes < 8
  }
  private static func binaryUninstallPlan(_ locations: Locations) throws -> [FileChange] {
    let paths = try Journal.ownedChanges(locations, includePreserved: false) {
      $0 == "Install MemoPier binaries and tokenizer resources"
    }
    return try paths.keys.sorted().compactMap { path in
      guard Wire.under(path, locations.bin.path), let first = paths[path]?.first,
        let last = paths[path]?.last
      else { throw MPError.refused("Invalid binary installation journal") }
      let file = URL(fileURLWithPath: path)
      let current = try IO.existing(file)
      let mode = try IO.mode(file)
      if current == first.before && mode == first.beforeMode {
        return try FileChange(file, after: current, expectedBefore: .some(current))
      }
      guard current == last.after, mode == (last.after == nil ? nil : last.mode) else {
        throw MPError.conflict("Installed binary/resource changed: \(path); refusing to remove it")
      }
      return try FileChange(
        file, after: first.before, mode: first.beforeMode ?? 0o644, expectedBefore: .some(current))
    }
  }
  static func binaryPlan(_ locations: Locations) throws -> [FileChange] {
    guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
      throw MPError.invalid("Cannot locate the running executable")
    }
    let dir = executable.deletingLastPathComponent()
    var changes: [FileChange] = []
    for name in ["memopier", "memopier-hook"] {
      let source = dir.appendingPathComponent(name)
      let destination = locations.bin.appendingPathComponent(name)
      guard Wire.canonical(destination.path) == locations.bin.appendingPathComponent(name).path
      else {
        throw MPError.refused("Installed binary destination is redirected: \(destination.path)")
      }
      if name == "memopier-hook", !FileManager.default.fileExists(atPath: source.path) {
        throw MPError.refused(
          "Legacy hook installation requires memopier-hook, which is not included in standalone installs. Use 'memopier init' for Project Memory."
        )
      }
      if source.path != destination.path {
        changes.append(
          try FileChange(destination, after: IO.read(source, limit: 64 << 20), mode: 0o755))
      }
    }
    guard let resource = Resources.bundle?.bundleURL else {
      throw MPError.invalid("Missing \(Resources.bundleName) beside the memopier executable")
    }
    if let files = FileManager.default.enumerator(
      at: resource, includingPropertiesForKeys: [.isRegularFileKey])
    {
      for case let file as URL in files
      where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
        let relative = String(file.path.dropFirst(resource.path.count + 1))
        let destination = locations.bin.appendingPathComponent("MemoPier_MemoPierKit.bundle")
          .appendingPathComponent(relative)
        guard Wire.canonical(destination.path) == destination.path else {
          throw MPError.refused("Installed resource destination is redirected: \(destination.path)")
        }
        if file.path != destination.path {
          changes.append(try FileChange(destination, after: IO.read(file), mode: 0o644))
        }
      }
    }
    return changes
  }
  private static func unpinPlan(_ locations: Locations) throws -> [FileChange] {
    let paths = try Journal.ownedChanges(locations) { $0.hasPrefix("Restore and pin") }
    return try paths.keys.sorted().compactMap { path in
      guard path.hasSuffix("/.claude/settings.local.json") || path.hasSuffix("/info/exclude"),
        let first = paths[path]?.first, let last = paths[path]?.last
      else { return nil }
      let file = URL(fileURLWithPath: path)
      let current = try IO.existing(file)
      let mode = try IO.mode(file)
      if current == first.before && mode == first.beforeMode {
        return try FileChange(file, after: current, expectedBefore: .some(current))
      }
      if current == last.after, mode == (last.after == nil ? nil : last.mode),
        Journal.isContinuous(paths[path] ?? [])
      {
        return try FileChange(
          file, after: first.before, mode: first.beforeMode, expectedBefore: .some(current))
      }
      let restored: Data?
      if path.hasSuffix("/.claude/settings.local.json") {
        let original =
          try JSONSerialization.jsonObject(
            with: SettingsJSON.normalized(first.before ?? Data("{}".utf8))) as? [String: Any]
        let installed =
          try JSONSerialization.jsonObject(
            with: SettingsJSON.normalized(last.after ?? Data("{}".utf8))) as? [String: Any]
        let now =
          try JSONSerialization.jsonObject(
            with: SettingsJSON.normalized(current ?? Data("{}".utf8))) as? [String: Any]
        if now?["autoMemoryDirectory"] == nil {
          restored = current
        } else {
          guard let ownedPin = installed?["autoMemoryDirectory"] as? String,
            now?["autoMemoryDirectory"] as? String == ownedPin
          else {
            throw MPError.conflict("Memory pin changed after installation; inspect \(path)")
          }
          let edit: JSONSplice.Edit =
            original?["autoMemoryDirectory"].map {
              .set(path: ["autoMemoryDirectory"], value: $0)
            } ?? .remove(path: ["autoMemoryDirectory"])
          restored = try JSONEdit.change(current, [edit])
        }
      } else {
        let block = "# MemoPier: local Claude memory pin\n/.claude/settings.local.json\n"
        let original = String(decoding: first.before ?? Data(), as: UTF8.self)
        let text = String(decoding: current ?? Data(), as: UTF8.self)
        if original.contains(block) {
          restored = current
        } else if let range = text.range(of: block) {
          var edited = text
          edited.removeSubrange(range)
          restored = Data(edited.utf8)
        } else if !text.contains("/.claude/settings.local.json") {
          restored = current
        } else {
          throw MPError.conflict("Managed exclude lines were edited; inspect \(path)")
        }
      }
      return try FileChange(file, after: restored, expectedBefore: .some(current))
    }
  }
  private static func review(_ args: Arguments, store: Store) throws {
    let queue = ReviewQueue(store)
    if let id = args.value("--undo") {
      try queue.undo(id)
      try Builder(store, counter: TokenCounter()).render()
      print("Review decision undone")
      return
    }
    if let id = args.value("--accept") ?? args.value("--reject") {
      let result = try queue.decide(
        id, action: args.value("--accept") == nil ? "reject" : "accept",
        edited: args.value("--text"), target: args.value("--to"), apply: args.has("--apply"))
      try Builder(store, counter: TokenCounter()).render()
      print("Decision \(result). Undo: memopier review --undo \(result)")
      return
    }
    try store.ingest()
    try Ledger.queueSamples(store)
    if !args.has("--json") {
      print(
        try Ledger.collect(
          store.locations, since: Date().timeIntervalSince1970 - 7 * 86400,
          until: Date().timeIntervalSince1970
        ).summary)
    }
    if isatty(STDIN_FILENO) == 0 || args.has("--json") {
      try printValue(queue.items(markSeen: true))
      return
    }
    let items = try queue.items(markSeen: true)
    let start = Date()
    for item in items {
      if Date().timeIntervalSince(start) >= 600 {
        print("Ten-minute review limit reached.")
        break
      }
      let evidence = item.evidence.keys.sorted().map {
        $0 + ": " + Continuity.cut(TextSafety.redact(item.evidence[$0]!), 300)
      }.joined(separator: "\n")
      let choices =
        item.kind == "repeat"
        ? "w this workspace · a all projects · n no · q quit"
        : "[a]ccept [e]dit [r]eject [s]kip [q]uit"
      print("\n\(item.kind) [\(item.id)]: \(TextSafety.redact(item.text))\n\(evidence)\n\(choices)")
      let before = Date()
      guard let key = readLine(), key != "q" else { break }
      var edit: String?
      if key == "e" {
        print("Replacement text:")
        edit = readLine()
      }
      let action =
        ["a": "accept", "w": "accept", "e": "accept", "r": "reject", "n": "reject", "s": "skip"][
          key] ?? "skip"
      var target: String?
      if item.kind == "repeat", key == "a" { target = "mactier" }
      if item.kind == "repeat", key == "w", (item.evidence["paths"] ?? "").contains("\n") {
        print("Choose one of the evidenced workspace paths:")
        target = readLine()
      }
      if action == "accept" && ["identity", "rescue_mapping"].contains(item.kind) {
        print("Target (one of the evidenced paths or workspace ids):")
        target = readLine()
      }
      do {
        print(
          try queue.decide(
            item.id, action: action, edited: edit, target: target,
            seconds: Date().timeIntervalSince(before), apply: args.has("--apply")))
      } catch { print(error) }
    }
    try Builder(store, counter: TokenCounter()).render()
  }
  private static func parseDate(_ raw: String) throws -> Double {
    guard let date = ISO8601DateFormatter().date(from: raw.count == 10 ? raw + "T00:00:00Z" : raw)
    else {
      throw MPError.invalid("--since requires an ISO date or timestamp")
    }
    return date.timeIntervalSince1970
  }
}
