import Foundation
import MemoPierWire

enum WriterCommand {
  static let help = """
    memopier writer status [--json]
    memopier writer enable [--mode hooks|daemon] [--agents LIST] [--apply --review-token TOKEN]
    memopier writer disable [--apply --review-token TOKEN]
    memopier writer undo --undo RECEIPT
    memopier writer scan [--since 72h] [--dry-run] [--json]
    """
  static func run(_ raw: [String]) throws {
    let extracted = try Command.extractLanguage(Array(raw.dropFirst()))
    let forward = [raw.first ?? "writer"] + extracted.remaining
    if let lang = extracted.language {
      try MemoPierLocalization.withLanguage(lang) { try runLocalized(forward) }
    } else {
      try runLocalized(forward)
    }
  }

  private static func runLocalized(_ raw: [String]) throws {
    if raw.dropFirst().contains("--help") || raw.dropFirst().contains("-h") {
      print(help)
      return
    }
    if raw.dropFirst().first == "scan" {
      let job = Process()
      job.executableURL = URL(fileURLWithPath: try ProjectManager.writerExecutable(LauncherPath.preferred()))
      job.arguments = Array(raw.dropFirst())
      try job.run()
      job.waitUntilExit()
      if job.terminationStatus != 0 { throw MemoryCommandExit(code: job.terminationStatus) }
      return
    }
    let args = try Arguments(raw, extraValued: ["--mode", "--agents"])
    let usage = MPError.invalid("Use memopier writer status|enable|disable|scan|undo. See memopier --help.")
    guard args.words.count == 2, args.values.values.allSatisfy({ $0.count == 1 }) else { throw usage }
    let locations = AgentDetector.cliLocations()
    let manager = ProjectManager(locations: locations, inspectionOnly: true)
    switch args.words[1] {
    case "status":
      guard args.values.isEmpty, args.flags.isSubset(of: ["--json"]) else { throw usage }
      let settings = try manager.writerSettings()
      var status = manager.standaloneWriterStatus().object ?? [:]
      let yielded = settings != nil && manager.herdwayWriterActive
      let state = status["state"]?.string ?? "unknown"
      let summary = yielded ? MemoPierLocalization.string("Yielded to Herdway (active)") :
        (settings.map { "memopier-writer (\($0.mode)) · \(state)" } ?? MemoPierLocalization.string("Standalone writer disabled"))
      let enabled = try manager.workNotesEnabled()
      status["work_notes"] = .bool(enabled)
      status["summary"] = .string(summary)
      status["yielded"] = .bool(yielded)
      status["configured_mode"] = settings.map { .string($0.mode) } ?? .null
      status["agents"] = try .value(settings?.agents ?? [])
      if args.has("--json") { try Command.printValue(MemoryJSON.object(status)) }
      else {
        print(summary)
        if !enabled { print(MemoPierLocalization.string("Work Notes are off. Run memopier worknotes --on to allow capture.")) }
      }
    case "undo":
      guard args.flags.isEmpty, args.values.count == 1, let receipt = args.value("--undo") else { throw usage }
      try ProjectManager(locations: locations).undoWriter(receipt)
      print(MemoPierLocalization.format("Undone %@", receipt))
    case "enable", "disable":
      let enable = args.words[1] == "enable"
      guard args.flags.isSubset(of: ["--apply", "--json"]),
            Set(args.values.keys).isSubset(of: enable ? ["--mode", "--agents", "--review-token"] : ["--review-token"]),
            args.has("--apply") == (args.value("--review-token") != nil) else { throw usage }
      let agents: [AgentHost]
      if let list = args.value("--agents") {
        agents = try list.split(separator: ",", omittingEmptySubsequences: false).map {
          guard let host = AgentHost(rawValue: String($0)) else { throw usage }
          return host
        }
      } else {
        agents = try manager.writerSettings()?.agents ?? AgentDetector(locations: locations).detected()
      }
      let mode = enable ? (args.value("--mode") ?? "hooks") : nil
      let plan = try manager.previewWriter(mode: mode, agents: agents, binary: LauncherPath.preferred())
      if let token = args.value("--review-token") {
        guard plan.reviewToken == token else { throw MPError.conflict("Stale writer preview. Review the settings again.") }
        let receipt = try ProjectManager(locations: locations).applyWriter(plan)
        try Command.printValue(MemoryJSON.object(["changed": .bool(receipt != nil),
          "receipt": receipt.map(MemoryJSON.string) ?? .null,
          "undo": receipt.map { .string("memopier writer undo --undo " + $0) } ?? .null]))
      } else {
        var warnings = [String]()
        if enable {
          warnings.append("Reads local session records for the selected agents. Capture requires Work Notes to be on.")
          if agents.contains(.codex) { warnings.append("Review and trust the Stop hook in Codex /hooks.") }
          if mode == "daemon" { warnings.append("Starts a background LaunchAgent to check for missed sessions every 30 seconds.") }
        }
        try Command.printJSON(["preview": plan.preview, "review_token": plan.reviewToken, "changed": plan.hasChanges,
                               "warnings": warnings])
      }
    default: throw usage
    }
  }
}
