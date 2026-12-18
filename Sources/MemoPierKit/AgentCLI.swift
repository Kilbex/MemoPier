import Foundation
import MemoPierWire

/// A shell transport for the same four tools that an agent-profile MCP server serves.
/// Only the process launch picks a folder. No tool argument can select a registry or store.
enum AgentCLI {
  static let usage = """
    memopier agent pickup [--agent claude-code|codex|antigravity] [--session work_…]
    memopier agent recall QUERY [--limit 1..8]
    memopier agent expand REF... [--max-tokens 256..16384]
    memopier agent remember --kind fact|decision|constraint|procedure|lesson|observation
      --summary TEXT --evidence TEXT [--details TEXT] [--scope project|branch|worktree]
      [--replaces REF] [--draft] [--project INCLUDED_NAME]
    All commands accept --workspace ABSOLUTE_DIRECTORY (default cwd) and --actor
    claude-code|codex|antigravity (default antigravity).
    """

  static func run(_ raw: [String], locations: Locations = Locations()) throws {
    do {
      try perform(raw, locations: locations) { try MemoryOutput.write(Data(($0 + "\n").utf8)) }
    } catch let exit as MemoryCommandExit { throw exit }
    catch is MemoryOutput.Failure { throw MemoryCommandExit(code: 1) }
    catch {
      let error = MemoryAPIError.wrapping(error)
      try MemoryOutput.write(Data((AgentSurface.error(error) + "\n").utf8))
      throw MemoryCommandExit(code: error.code.contains("conflict") ? 3 : 1)
    }
  }

  static func perform(_ raw: [String], locations: Locations, emit: (String) throws -> Void) throws {
    let args = try Arguments(raw, extraValued: ["--kind", "--summary", "--evidence", "--details", "--replaces", "--max-tokens"])
    if args.has("--help") || args.has("-h") { try emit(usage); return }
    guard raw.first == "agent", let operation = raw.dropFirst().first,
          args.words.dropFirst().first == operation else {
      throw MemoryAPIError("invalid_request", "Choose pickup, recall, expand or remember. See memopier agent --help.")
    }
    try Resources.requireSecretRules()
    let request = try request(operation, args: args)
    guard let host = AgentHost(rawValue: args.value("--actor") ?? AgentHost.antigravity.rawValue) else {
      throw MemoryAPIError("invalid_request", "Choose a supported agent for --actor.")
    }
    let folder = args.value("--workspace") ?? FileManager.default.currentDirectoryPath
    var directory: ObjCBool = false
    guard folder.hasPrefix("/"), !folder.contains("\0"), Wire.canonical(folder) != "/",
          FileManager.default.fileExists(atPath: folder, isDirectory: &directory), directory.boolValue else {
      throw MemoryAPIError("invalid_request", "Choose an existing absolute workspace directory.")
    }
    let connection = MemoryConnection(locations: locations, path: folder, actor: host.rawValue,
                                      project: MemoryConnection.automatic, profile: .agent)
    connection.auditSurface = host == .antigravity ? "app_cli" : "agent_cli"
    let pickup = operation == "pickup"
    connection.frameStarted = DispatchTime.now().uptimeNanoseconds
    try connection.manager.withDeadline(pickup ? 0.25 : connection.manager.lockWait) {
      try connection.withDeliveryPolicy(pickup: pickup) {
        if pickup, connection.pickupAdmissionError == nil, !connection.workNotesAvailable() {
          throw MemoryAPIError("unavailable_tool", "Work notes are unavailable for this folder.")
        }
        let response = connection.execute(request)
        guard response.ok else {
          let error = response.error ?? MemoryAPIError("storage_error", "No result")
          // The agent profile already rendered this error, including CAS retry guidance.
          try emit(error.message)
          throw MemoryCommandExit(code: error.code.contains("conflict") ? 3 : 1)
        }
        if connection.auditSurface == "app_cli", ["recall", "expand"].contains(operation),
           connection.workNotesAvailable() {
          // The full delivery audit stays with Project Memory. Share only
          // connection evidence with the Mac-wide inspector, never query text.
          var fields = connection.appCLIFields
          fields["outcome"] = .string("ok")
          fields["operation"] = .string(operation)
          _ = try? connection.manager.noteAudit("read.app_cli", actor: host.rawValue,
            session: connection.instanceID, detail: .object(fields))
        }
        try emit(response.result?["text"]?.string ?? "")
      }
    }
  }

  private static func request(_ operation: String, args: Arguments) throws -> MemoryRequest {
    let invalid = MemoryAPIError("invalid_request", "Check the arguments in memopier agent --help.")
    let values = args.words.dropFirst(2)
    var fields = [String: MemoryJSON]()
    let allowed: Set<String>
    switch operation {
    case "pickup":
      guard values.isEmpty else { throw invalid }
      allowed = ["--agent", "--session"]
    case "recall":
      guard values.count == 1, let query = values.first else { throw invalid }
      allowed = ["--limit"]
      fields["query"] = .string(query)
    case "expand":
      guard (1...16).contains(values.count) else { throw invalid }
      allowed = ["--max-tokens"]
      fields["refs"] = .array(values.map(MemoryJSON.string))
    case "remember":
      guard values.isEmpty else { throw invalid }
      allowed = ["--kind", "--summary", "--evidence", "--details", "--scope", "--replaces", "--project"]
      if args.has("--draft") { fields["draft"] = .bool(true) }
    default: throw invalid
    }
    guard args.flags.isSubset(of: operation == "remember" ? ["--draft"] : []),
          args.values.values.allSatisfy({ $0.count == 1 }),
          Set(args.values.keys).isSubset(of: allowed.union(["--actor", "--workspace"])) else { throw invalid }
    for key in allowed {
      guard let value = args.value(key) else { continue }
      let name = key.dropFirst(2).replacingOccurrences(of: "-", with: "_")
      if key == "--limit" || key == "--max-tokens" {
        guard let n = Int(value) else { throw invalid }
        fields[name] = .number(Double(n))
      } else { fields[name] = .string(value) }
    }
    return MemoryRequest(operation: operation, parameters: fields)
  }
}

extension MemoryConnection {
  var appCLIFields: [String: MemoryJSON] {
    ["surface": .string("app_cli"), "engine": .string(BuildInfo.sourceHash),
     "fingerprint": .string(AgentConfiguration.globalFingerprint(.antigravity, locations: locations))]
  }
}
