import Darwin
import Foundation
import MemoPierWire

/// Launch configuration selects scope and attribution, never tool arguments.
/// Actor names are local attribution, not authentication.
public final class MemoryConnection {
  /// `--project auto`: one agent-wide launcher serves whichever enabled managed project
  /// contains its working directory, and nothing (no tools, no store access) elsewhere.
  public static let automatic = "auto"
  let locations: Locations
  private(set) var path: String
  /// The folder the agent was launched in. Binding may widen `path` to the registered project
  /// containing it; Claude Code keys its own notes by this folder, as it would launched here.
  let launchFolder: String
  let actor: String
  /// Transport attribution is set by MemoPier, never accepted as a tool argument.
  var auditSurface: String?
  let readOnly: Bool
  private var boundWorkspace: String?
  public let profile: MemoryProfile
  private(set) var project: String?
  private let resolvesProject: Bool
  /// True once automatic resolution found no enabled managed project for the path.
  public private(set) var unbound = false
  /// `--no-digest`: initialize returns usage guidance only, no memory digest.
  public var digestEnabled = true
  public var ranker = "lex2"
  let openedAt = Date().timeIntervalSince1970
  var frameStarted: UInt64?
  var announcedNote: String?
  /// Set when initialize spent the start-up line's lock budget; the rest still arrives.
  var startupLineSkipped = false
  fileprivate(set) var pickupAdmissionError: Error?
  /// Claude Code's notes for the launch folder as `withDeliveryPolicy` listed them, nil inside
  /// when it found none; unset outside a delivered `pickup`.
  fileprivate(set) var listedClaudeNotes: ClaudeMemory.FolderNotes??
  #if DEBUG
  var claudeFilesEnumerated: (() throws -> Void)?
  /// Called when `pickup`'s lookup of Claude Code's notes has listed their folder.
  var claudeNotesListed: (() -> Void)?
  #endif
  public let instanceID = "inst_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
  let manager: ProjectManager
  private(set) var managedAccess: ManagedAccess?
  var tokenizer: TokenCounter?
  var storeLanguage: MemoryLanguageSummary?
  public init(
    locations: Locations, path: String, actor: String, readOnly: Bool = false,
    project: String? = nil, profile: MemoryProfile = .full, manager: ProjectManager? = nil
  ) {
    self.locations = locations
    // Launchers may pass a symlinked or /private-aliased spelling of the root.
    self.path = path.hasPrefix("/") ? Wire.canonical(path) : path
    self.launchFolder = self.path
    self.actor = actor
    self.readOnly = readOnly
    self.resolvesProject = project == Self.automatic
    self.project = resolvesProject ? nil : project
    self.profile = profile
    self.manager = manager ?? ProjectManager(locations: locations)
  }
  /// The managed project this connection serves, once bound.
  public var projectID: String? { project }
  public func bind() throws {
    if resolvesProject && project == nil {
      if unbound { return }
      // Resolve once per connection so a session sees a stable tool list. The most
      // specific registered binding (root or attached worktree) containing the path wins.
      try manager.locked {
        guard let (p, root) = try manager.resolve(path), p.enabled else {
          unbound = true
          return
        }
        project = p.id
        path = root
      }
      if unbound { return }
    }
    if let project {
      if managedAccess == nil {
        try manager.locked {
          guard let p = try manager.load().projects.first(where: { $0.id == project }) else {
            throw MemoryAPIError("authorization_failed", "Unknown device-local project")
          }
          try manager.validateForAccess(p, path: path)
          managedAccess = ManagedAccess(
            manager: manager, project: project, path: path, generation: p.generation)
          boundWorkspace = project
        }
      }
    } else {
      try manager.refuseLegacy(path)
    }
  }
  func withPolicy<T>(_ body: () throws -> T) throws -> T {
    try bind()
    if let managedAccess { return try managedAccess.withAccess(body) }
    return try body()
  }
  /// Keep admitted results serialized through delivery. If optional pickup cannot
  /// enter policy promptly, let its own validated reader return the fallback.
  func withDeliveryPolicy<T>(pickup: Bool, _ body: () throws -> T) throws -> T {
    guard pickup else { return try withPolicy(body) }
    // Claude Code's notes sit outside MemoPier's store, perhaps on a slow volume: list them
    // before taking the lock that every agent's pickup on this Mac waits on.
    listedClaudeNotes = .some(listClaudeNotes())
    defer { listedClaudeNotes = nil }
    return try manager.withDeadline(min(2, manager.remainingWait)) {
      var admitted = false
      do {
        // Notes-only folders have no ManagedAccess gate. Keep their global
        // off/exclude/clear policy ordered through delivery just like registered projects.
        return try manager.locked {
          try withPolicy { admitted = true; return try body() }
        }
      } catch {
        guard !admitted else { throw error }
        pickupAdmissionError = error
        defer { pickupAdmissionError = nil }
        return try body()
      }
    }
  }
  /// Session-start awareness for the MCP `instructions` field, or nil when there is
  /// nothing to say. Failures are silent: optional memory must not block a session.
  func digest(mentionRecall: Bool = true) -> String? {
    guard profile == .agent, !unbound, digestEnabled else { return nil }
    return try? withPolicy { () -> String? in
      guard let project, let p = try manager.load().projects.first(where: { $0.id == project })
      else { return nil }
      let name = URL(fileURLWithPath: p.root).lastPathComponent
      if !(p.includes ?? []).isEmpty { return try includedDigest(name: name, mentionRecall: mentionRecall) }
      let store = try Store(
        Locations(home: locations.home, data: URL(fileURLWithPath: p.store)),
        access: managedAccess, lockWait: manager.remainingWait)
      return try MemoryService(store: store, workspace: project, actor: actor, path: path)
        .digest(name: name, mentionRecall: mentionRecall)
    }
  }
  /// Configured startup context for owner-facing forecasts. This is not a delivery event.
  public func startupText() throws -> String? { try startupContext().text }
  func startupContext(countBusy: Bool = false) throws -> (text: String?, pickup: StartupWorkNote?) {
    try withPolicy {
      if unbound {
        guard workNotesAvailable() else { return (nil, nil) }
        let line = pickupLine(countBusy: countBusy)
        return ((line.map { $0.text + "\n\n" } ?? "") + AgentSurface.notesOnlyInstructions, line)
      }
      let guidance = profile.instructions(readOnly: readOnly) + includeInstructions()
      let line = pickupLine(countBusy: countBusy)
      var text = line.map { $0.text + "\n\n" } ?? ""
      text += guidance
      if let digest = digest() { text += boundedDigest(digest, otherUnits: text.utf16.count) }
      return (text, line)
    }
  }
  /// Configuration evidence is useful even when a native host starts its server
  /// outside a workspace. Record the boundary without recording or guessing a path.
  func recordWorkNoteConnection(client: MemoryJSON?, capabilities: MemoryJSON?, bound: Bool) {
    guard profile == .agent, let host = AgentHost(rawValue: actor),
      host.recognizes(client: client?["name"]?.string) else { return }
    try? manager.withDeadline(0.25) { try manager.locked {
      let app = host == .antigravity && capabilities?["extensions"]?["com.google.antigravity/ui"]?.object != nil
      let workspaceBound = bound || (app && projectID != nil && !unbound)
      guard try manager.workNotesEnabled() else {
        if app {
          try manager.recordProjectOnlyAppBinding(
            fingerprint: AgentConfiguration.globalFingerprint(host, locations: locations), bound: workspaceBound)
        }
        return
      }
      let db = try manager.notesDatabase(writing: true)
      try manager.noteAudit("worknote.connection", actor: actor, session: instanceID, detail: .object([
        "client": .string(String((client?["name"]?.string ?? "").prefix(80))),
        "version": .string(String((client?["version"]?.string ?? "").prefix(80))),
        "workspace_bound": .bool(workspaceBound),
        "surface": .string(app ? "app" : "client"),
        "fingerprint": .string(AgentConfiguration.globalFingerprint(host, locations: locations)),
        "engine": .string(BuildInfo.sourceHash)]), db: db)
    } }
  }
  /// Device-local evidence that this agent reached the project (Herdway's "Connected").
  func recordConnection(client: MemoryJSON?) {
    guard let project, !unbound else { return }
    try? withPolicy {
      try manager.recordConnection(
        project: project, actor: actor, client: client?["name"]?.string,
        version: client?["version"]?.string)
    }
  }
  public func execute(_ request: MemoryRequest) -> MemoryResponse {
    do {
      if request.operation == "worknote.put", let root = request.parameters["root"]?.string {
        guard profile == .full, actor == "user", !readOnly else { throw MemoryAPIError("authorization_failed", "Only an owner program can file work notes") }
        var fields = request.parameters; fields.removeValue(forKey: "root")
        return MemoryResponse(ok: true, result: try manager.putWorkNote(root: root, note: .object(fields)))
      }
      if request.operation == "pickup" {
        guard profile.allows(request.operation) else {
          throw MemoryAPIError("unavailable_tool", "Operation is unavailable in this profile")
        }
        let p = try MemoryParameters(request.parameters, allowed: ["session", "agent"])
        // Pickup performs its own binding and policy validation within the optional
        // reader's short deadline. Do not queue it behind the memory writer here.
        let text = try pickup(session: p.text("session", max: 40), agent: p.text("agent", max: 16))
        return MemoryResponse(workspace: projectID, ok: true, result: .object(["text": .string(text)]))
      }
      if request.operation == "recall" { prepareStoreLanguage() }
      let response = try withPolicy {
        guard !unbound || request.operation == "pickup" && workNotesAvailable() else {
          throw MemoryAPIError(
            "project_disabled", "Project Memory is not enabled for this folder")
        }
        guard profile.allows(request.operation) else {
          throw MemoryAPIError("unavailable_tool", "Operation is unavailable in this profile")
        }
        if request.operation == "worknote.put" {
          guard profile == .full, actor == "user", !readOnly, let project else { throw MemoryAPIError("authorization_failed", "Only an owner program can file work notes") }
          return MemoryResponse(workspace: project, ok: true, result: try manager.putWorkNote(project, note: .object(request.parameters)))
        }
        if readOnly && request.operation == "remember" {
          throw MemoryAPIError("read_only", "This memory connection is read-only")
        }
        if profile == .full, MemoryService.ownerOperations.contains(request.operation), let project,
          !(try manager.load().projects.first { $0.id == project }?.includes ?? []).isEmpty {
          return try executeIncludedOwner(request)
        }
        if profile == .agent, let project, !(try manager.load().projects.first { $0.id == project }?.includes ?? []).isEmpty {
          return try executeIncluded(request)
        }
        let store: Store
        let workspace: String
        let startupName: String?
        if let managedAccess, let project {
          let p = try manager.load().projects.first { $0.id == project }!
          store = try Store(
            Locations(home: locations.home, data: URL(fileURLWithPath: p.store)),
            access: managedAccess, lockWait: manager.remainingWait)
          workspace = project
          startupName = URL(fileURLWithPath: p.root).lastPathComponent
        } else {
          store = try Store(locations, access: nil, lockWait: manager.remainingWait)
          workspace = try Identity(store).resolve(path, persistent: true).workspace
          startupName = nil
        }
        if let boundWorkspace, workspace != boundWorkspace {
          throw MemoryAPIError("identity_conflict", "Connection identity changed; reconnect")
        }
        boundWorkspace = workspace
        let service = try MemoryService(
          store: store, workspace: workspace, actor: actor,
          readOnly: readOnly, path: path)
        // Cache immutable tokenizer data only, never authorization or retrieval results.
        service.tokenizer = tokenizer
        service.textDelivery = profile == .agent
        service.storeLanguage = storeLanguage ?? .unknown
        service.startupName = startupName
        service.instanceID = instanceID
        service.auditSurface = auditSurface
        service.ranker = ranker
        var translated = profile == .agent ? try AgentSurface.translate(request) : request
        if profile == .agent, let id = translated.parameters["id"]?.string,
          let version = translated.parameters["expected_version"]?.number
        {
          // An agent revision changes what it names and keeps the rest: stored scope,
          // details unless replaced, and earlier evidence with the new snapshot appended.
          // CAS on the expected version still guards the whole revision.
          // Preserve fields from the exact base revision. Reading the newer head here
          // changes the retry hash after a successful save and defeats durable replay.
          let old = try service.exact(MemoryReference(id: id, version: Int(version)))
          if translated.parameters["publish"] == .bool(false) && old.status == "active" {
            throw MemoryAPIError(
              "invalid_transition",
              "A published memory cannot be revised into a draft; omit draft to publish the revision"
            )
          }
          if translated.parameters["applicability"] == nil {
            translated.parameters["applicability"] = try .value(
              old.applicability ?? MemoryApplicability())
          }
          if translated.parameters["content"] == nil {
            translated.parameters["content"] = .string(old.detail)
          }
          translated.parameters["evidence"] = try .value(Array((old.evidence ?? []).suffix(31)))
        }
        let response = service.execute(translated)
        tokenizer = service.tokenizer
        guard profile == .agent else { return response }
        guard response.ok, let result = response.result else {
          return errorResponse(response.error ?? MemoryAPIError("storage_error", "No result"))
        }
        let text =
          request.operation == "remember"
          ? AgentSurface.remember(result, replayed: response.replayed == true)
          : result["text"]?.string ?? ""
        return MemoryResponse(
          replayed: response.replayed, workspace: workspace, ok: true,
          result: .object(["text": .string(text)]))
      }
      if request.operation == "startup.preview", response.ok {
        return try withPolicy { try startupPreviewResponse(response, request: request) }
      }
      return response
    } catch {
      return errorResponse(error, requestID: request.safeResponseID)
    }
  }
  func errorResponse(_ error: Error, requestID: String? = nil) -> MemoryResponse {
    var value = MemoryAPIError.wrapping(error)
    if profile == .agent {
      // Keep the actionable reference (for example a conflict's current revision) in the
      // text the model reads; drop every other structured detail.
      value.message = AgentSurface.error(value)
      value.details = nil
    }
    return MemoryResponse(
      requestID: profile == .full ? requestID : nil, workspace: boundWorkspace,
      ok: false, error: value)
  }

}

public final class MemoryMCP {
  private let connection: MemoryConnection
  /// Doctor can inspect tool names. It cannot read or mutate content or create
  /// a language cache, startup audit, or connection record in the user's store.
  private let inspection: Bool
  private var initialized = false
  private var ready = false
  public init(_ connection: MemoryConnection) {
    self.connection = connection
    self.inspection = false
    if connection.profile == .agent { connection.auditSurface = "mcp" }
  }
  fileprivate init(inspecting connection: MemoryConnection) {
    self.connection = connection
    self.inspection = true
    connection.storeLanguage = .unknown
  }
  enum Admission {
    case initialize, pickup, notification, ordinary
  }
  /// Classify a frame only to choose its admission budget. handle validates it.
  func admission(_ data: Data) -> Admission {
    guard let message = try? JSONDecoder().decode(MemoryJSON.self, from: data) else { return .ordinary }
    if message["method"] == .string("initialize") { return .initialize }
    if message["id"] == nil, message["method"] == .string("notifications/initialized") { return .notification }
    if connection.profile == .agent, message["method"] == .string("tools/call"),
       message["params"]?["name"] == .string("pickup") { return .pickup }
    return .ordinary
  }
  public func handle(_ data: Data) -> MemoryJSON? { handle(data, initializationError: nil) }
  private func handle(_ data: Data, initializationError: Error?) -> MemoryJSON? {
    let handledAt = DispatchTime.now().uptimeNanoseconds
    let message: MemoryJSON
    do { message = try JSONDecoder().decode(MemoryJSON.self, from: data) } catch {
      return failure(.null, -32700, "Invalid JSON")
    }
    guard message.object != nil, message["jsonrpc"]?.string == "2.0",
      let method = message["method"]?.string
    else {
      return failure(.null, -32600, "Invalid JSON-RPC request")
    }
    let id = message["id"]
    if let id {
      guard Self.isValidID(id) else {
        return failure(.null, -32600, "Invalid request id")
      }
    }
    if id == nil {
      if method == "notifications/initialized", initialized { ready = true }
      return nil
    }
    if method == "ping" { return success(id!, .object([:])) }
    let params: [String: MemoryJSON]
    if let supplied = message["params"] {
      guard let value = supplied.object else {
        return failure(id!, -32602, "params must be an object")
      }
      params = value
    } else {
      params = [:]
    }
    if method == "initialize" {
      guard !initialized, params["protocolVersion"]?.string != nil,
        params["capabilities"]?.object != nil, params["clientInfo"]?.object != nil
      else {
        return failure(id!, -32602, "Invalid or repeated initialization")
      }
      if inspection {
        guard initializationError == nil, (try? connection.bind()) != nil else {
          return failure(id!, -32000, "Inspection unavailable")
        }
      }
      initialized = true
      let requested = params["protocolVersion"]!.string!
      let version = ["2025-11-25", "2025-06-18"].contains(requested) ? requested : "2025-11-25"
      var result: [String: MemoryJSON] = [
        "protocolVersion": .string(version), "capabilities": .object(["tools": .object([:])]),
        "serverInfo": .object([
          "name": .string("memopier"), "version": .string(BuildInfo.version),
        ]),
      ]
      if inspection { return success(id!, .object(result)) }
      // Instructions and digest only for a bound, usable project; unbound host metadata
      // records the observed boundary without exposing a workspace or any tools.
      // a failed bind is not retried (and not waited for) twice in one message.
      if let initializationError {
        if case MPError.lockBusy = initializationError { connection.recordBusyStartup() }
      } else if connection.bindForStartup() {
        let notesBound = connection.workNotesAvailable()
        connection.recordWorkNoteConnection(client: params["clientInfo"], capabilities: params["capabilities"], bound: notesBound)
        if !connection.unbound || notesBound {
          connection.prepareStoreLanguage()
          let context = try? connection.startupContext(countBusy: true)
          let instructions = context?.text
            ?? (connection.unbound
              ? AgentSurface.notesOnlyInstructions
              : connection.profile.instructions(readOnly: connection.readOnly))
          let pickup = context?.pickup
          result["instructions"] = .string(instructions)
          connection.announcedNote = pickup?.note
          connection.recordNoteStartup(pickup)
          connection.recordConnection(client: params["clientInfo"])
          connection.recordEvent("session.open", detail: .object([
            "client": params["clientInfo"]?["name"] ?? .null,
            "ms": .number(Double(DispatchTime.now().uptimeNanoseconds - (connection.frameStarted ?? handledAt)) / 1_000_000),
            "client_version": params["clientInfo"]?["version"] ?? .null,
            "profile": .string(connection.profile.rawValue),
            "tools": .number(Double(connection.toolDefinitions().array?.count ?? 0)),
            "startup_chars": .number(Double(instructions.utf16.count)),
            "startup_refs": .array(AgentSurface.references(in: instructions).map(MemoryJSON.string)),
            "pickup_tool": .bool(connection.workNotesAvailable()),
            "pickup_line": .bool(pickup != nil), "pickup_note": pickup.map { .string($0.note) } ?? .null,
            "includes": .array(connection.memberIDs().map(MemoryJSON.string))
          ]))
        }
      }
      return success(id!, .object(result))
    }
    guard ready else { return failure(id!, -32002, "Initialize the MCP connection first") }
    if method == "tools/list" {
      guard params["cursor"] == nil else {
        return failure(id!, -32602, "No pagination cursor is supported")
      }
      if inspection {
        guard let tools = try? connection.agentToolDefinitions() else {
          return failure(id!, -32000, "Inspection unavailable")
        }
        return success(id!, .object(["tools": tools]))
      }
      // Folders without enabled Project Memory cost the host no tool definitions.
      return success(
        id!,
        .object([
          "tools": connection.unbound && !connection.workNotesAvailable() ? .array([]) : connection.toolDefinitions()
        ]))
    }
    guard !inspection, method == "tools/call" else { return failure(id!, -32601, "Method not found") }
    guard let name = params["name"]?.string else { return failure(id!, -32602, "Unknown tool") }
    let operationName: String
    if name == "pickup", connection.profile == .agent { operationName = "pickup" }
    else if let operation = MemoryContracts.operations.first(where: {
      connection.profile.toolName($0) == name && connection.profile.allows($0.name)
    }) { operationName = operation.name }
    else { return failure(id!, -32602, "Unknown tool") }
    var arguments = params["arguments"]?.object ?? [:]
    if params["arguments"] != nil && params["arguments"]?.object == nil {
      return failure(id!, -32602, "arguments must be an object")
    }
    let requestID = arguments.removeValue(forKey: "request_id")
    if let requestID, requestID.string == nil {
      return failure(id!, -32602, "request_id must be a string")
    }
    let response = connection.execute(
      MemoryRequest(operation: operationName, requestID: requestID?.string, parameters: arguments))
    do {
      return success(id!, try Self.toolResult(response, profile: connection.profile))
    } catch { return failure(id!, -32603, "Cannot encode result") }
  }
  static func toolResult(_ response: MemoryResponse, profile: MemoryProfile = .full) throws
    -> MemoryJSON
  {
    if profile == .agent {
      // One text block: hosts forward a single representation to the model.
      let text =
        response.ok ? response.result?["text"]?.string ?? "" : response.error?.message ?? ""
      return .object([
        "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
        "isError": .bool(!response.ok),
      ])
    }
    return .object([
      "structuredContent": try .value(response),
      "content": .array([
        .object([
          "type": .string("text"),
          "text": .string(String(decoding: try Wire.encode(response), as: UTF8.self)),
        ])
      ]),
      "isError": .bool(!response.ok),
    ])
  }
  private static func isValidID(_ id: MemoryJSON) -> Bool {
    let validNumber =
      id.number.map { $0.isFinite && $0.rounded() == $0 && abs($0) <= 9_007_199_254_740_991 }
      ?? false
    return id.string != nil || validNumber
  }
  func denied(_ data: Data, error: Error) -> MemoryJSON? {
    guard let message = try? JSONDecoder().decode(MemoryJSON.self, from: data),
      message["jsonrpc"]?.string == "2.0",
      let id = message["id"], Self.isValidID(id)
    else { return handle(data) }
    let method = message["method"]?.string
    if method == "initialize" { return handle(data, initializationError: error) }
    guard ready else { return handle(data) }
    if method == "tools/list" {
      return failure(id, -32000, MemoryAPIError.wrapping(error).message)
    }
    if method != "tools/call" { return handle(data) }
    return try? success(
      id, Self.toolResult(connection.errorResponse(error), profile: connection.profile))
  }
  private func success(_ id: MemoryJSON, _ result: MemoryJSON) -> MemoryJSON {
    .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
  }
  func failure(_ id: MemoryJSON, _ code: Int, _ message: String) -> MemoryJSON {
    .object([
      "jsonrpc": .string("2.0"), "id": id,
      "error": .object(["code": .number(Double(code)), "message": .string(message)]),
    ])
  }
}

public struct MemoryCommandExit: Error { public let code: Int32 }

enum MemoryCommand {
  static let maximumInput = 1 << 20
  static func run(_ raw: [String], locations: Locations = Locations()) throws {
    do {
      let args = try Arguments(raw)
      let mode = args.words.dropFirst().first
      if mode == "schema" || args.has("--help") || args.has("-h") {
        try emit(MemoryContracts.schema())
        return
      }
      if mode == "brief" {
        try brief(args, locations: locations)
        return
      }
      try Resources.requireSecretRules()
      guard args.words == ["memory"] || args.words == ["memory", "mcp"] else {
        throw MemoryAPIError("invalid_request", "Use memory, memory schema, or memory mcp")
      }
      let inspector = ProjectManager(locations: locations, inspectionOnly: true)
      let registeredRoot = try args.value("--project").flatMap { id in
        guard id != MemoryConnection.automatic, args.value("--workspace") == nil else { return nil as String? }
        // This is only a launch-path hint from an atomically published registry.
        // Binding below revalidates authorization while holding the policy lock.
        return try inspector.load().projects.first { $0.id == id }?.root
      }
      guard
        Set(args.values.keys).isSubset(of: [
          "--workspace", "--actor", "--input", "--project", "--profile", "--ranker",
        ]),
        args.flags.isSubset(of: ["--read-only", "--no-digest"]),
        args.values.values.allSatisfy({ $0.count == 1 }),
        // `--project auto` defaults the workspace to the launcher's working directory.
        let path = args.value("--workspace")
          ?? (args.value("--project") == MemoryConnection.automatic
            ? FileManager.default.currentDirectoryPath : registeredRoot),
        path.hasPrefix("/"), let actor = args.value("--actor")
      else {
        throw MemoryAPIError(
          "invalid_request",
          "memory requires --workspace ABSOLUTE_PATH (optional with --project auto) and --actor NAME; optional --input FILE|- and --read-only"
        )
      }
      let validateActor = try MemoryParameters(["actor": .string(actor)], allowed: ["actor"])
      _ = try validateActor.text("actor", required: true, max: 160)
      guard let profile = MemoryProfile(rawValue: args.value("--profile") ?? "full") else {
        throw MemoryAPIError("invalid_request", "profile must be agent or full")
      }
      let probe = mode == "mcp" && actor == "doctor" && profile == .agent
        && args.value("--project") == MemoryConnection.automatic
      if probe { inspector.lockWait = 0.25 }
      let connection = MemoryConnection(
        locations: locations, path: path, actor: actor, readOnly: args.has("--read-only"),
        project: args.value("--project"), profile: profile, manager: probe ? inspector : nil)
      guard ["lex1", "lex2"].contains(args.value("--ranker") ?? "lex2") else {
        throw MemoryAPIError("invalid_request", "ranker must be lex1 or lex2")
      }
      connection.ranker = args.value("--ranker") ?? "lex2"
      connection.digestEnabled = !args.has("--no-digest")
      if mode == "mcp" {
        guard args.value("--input") == nil else {
          throw MemoryAPIError("invalid_request", "MCP reads only stdin")
        }
        let server = probe ? MemoryMCP(inspecting: connection) : MemoryMCP(connection)
        try lines { line in
          if let line {
            // Keep policy serialized through stdout delivery; an already-admitted frame
            // finishes before disable can succeed. Errors remain available while disabled.
            // Every lock acquisition for one message shares one waiting budget.
            connection.frameStarted = DispatchTime.now().uptimeNanoseconds
            let admission = server.admission(line)
            if admission == .notification {
              _ = server.handle(line)
              return
            }
            try connection.manager.withDeadline(connection.manager.lockWait) {
              do {
                if probe {
                  try inspector.locked { if let response = server.handle(line) { try emit(response) } }
                } else if admission == .initialize {
                  // Order the startup line and its delivery with a concurrent clear or exclusion,
                  // including notes-only folders which have no managed project access gate.
                  // The line waits at most 1.5 s for policy (MP-72). Past that the session still
                  // gets its guidance and digest within the frame's budget, without the line.
                  do {
                    try connection.manager.withDeadline(1.5) {
                      try connection.manager.locked { if let response = server.handle(line) { try emit(response) } }
                    }
                  } catch MPError.lockBusy {
                    connection.startupLineSkipped = true
                    try connection.manager.locked { if let response = server.handle(line) { try emit(response) } }
                  }
                } else {
                  try connection.withDeliveryPolicy(pickup: admission == .pickup) {
                    if let response = server.handle(line) { try emit(response) }
                  }
                }
              } catch is MemoryOutput.Failure {
                throw MemoryCommandExit(code: 1)
              } catch {
                if let response = server.denied(line, error: error) { try emit(response) }
              }
            }
          } else {
            try emit(server.failure(.null, -32600, "Message exceeds 1 MiB"))
          }
        }
        return
      }
      let data: Data
      if let input = args.value("--input"), input != "-" {
        data = try IO.read(URL(fileURLWithPath: input), limit: maximumInput)
      } else {
        var buffer = Data()
        while let chunk = try FileHandle.standardInput.read(upToCount: 65_536), !chunk.isEmpty {
          guard buffer.count + chunk.count <= maximumInput else {
            throw MemoryAPIError("input_too_large", "Request exceeds 1 MiB")
          }
          buffer.append(chunk)
        }
        data = buffer
      }
      let request = try JSONDecoder().decode(MemoryRequest.self, from: data)
      let response: MemoryResponse
      do {
        response = try connection.withDeliveryPolicy(pickup: request.operation == "pickup") {
          let value = connection.execute(request)
          try emit(value)
          return value
        }
      } catch is MemoryOutput.Failure {
        throw MemoryCommandExit(code: 1)
      } catch {
        response = MemoryResponse(
          requestID: request.safeResponseID, ok: false, error: .wrapping(error))
        try emit(response)
      }
      if !response.ok {
        throw MemoryCommandExit(code: response.error?.code.contains("conflict") == true ? 3 : 1)
      }
    } catch let error as MemoryCommandExit { throw error } catch is MemoryOutput.Failure {
      throw MemoryCommandExit(code: 1)
    } catch {
      try emit(MemoryResponse(ok: false, error: .wrapping(error)))
      throw MemoryCommandExit(code: 1)
    }
  }
  /// Session-start digest beyond Codex's 250-character deferred namespace prefix.
  /// Hook mode reads the host's event JSON for its `cwd`, prints the host's
  /// SessionStart shape (Codex rejects a bare `{}`), and always exits 0: optional memory
  /// must never block or delay a session beyond the hook's own timeout.
  static func brief(_ args: Arguments, locations: Locations) throws {
    let format = args.value("--format") ?? "text"
    let event = format.hasSuffix("-hook") ? hookInput(within: 0.5) : nil
    // Never supply the helper process's own working directory to an Antigravity hook.
    let cwd = format == "antigravity-hook" ? nil : (args.value("--workspace") ?? FileManager.default.currentDirectoryPath)
    let output = briefOutput(
      format: format, actor: args.value("--actor"), project: args.value("--project"), cwd: cwd,
      readOnly: args.has("--read-only"), locations: locations, hookEvent: event)
    if let output { try MemoryOutput.write(Data((output + "\n").utf8)) }
  }
  /// The process that runs an App hook may start at /. Only the host event can
  /// select a workspace. Never guess from array order in a multi-root window.
  static func antigravityWorkspace(_ event: MemoryJSON) -> String? {
    func directory(_ raw: String) -> String? {
      guard raw.hasPrefix("/"), !raw.contains("\0") else { return nil }
      let path = Wire.canonical(raw)
      var directory: ObjCBool = false
      guard path != "/", FileManager.default.fileExists(atPath: path, isDirectory: &directory),
            directory.boolValue else { return nil }
      return path
    }
    let roots = event["workspacePaths"]?.array ?? []
    guard event["workspacePaths"] == nil || event["workspacePaths"]?.array != nil else { return nil }
    if let field = event["cwd"], field != .string("") {
      guard let raw = field.string, let cwd = directory(raw) else { return nil }
      if roots.isEmpty { return cwd }
      let paths = roots.compactMap { $0.string.flatMap(directory) }
      guard paths.count == roots.count else { return nil }
      return paths.contains(cwd) || paths.filter({ Wire.under(cwd, $0) }).count == 1 ? cwd : nil
    }
    guard roots.count == 1, let path = roots.first?.string else { return nil }
    return directory(path)
  }
  /// The host's hook event, read until it parses, stdin closes, or the deadline passes:
  /// a host that keeps stdin open must not stall the hook.
  static func hookInput(within seconds: Double) -> MemoryJSON? {
    let end = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1e9)
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while data.count <= maximumInput {
      let now = DispatchTime.now().uptimeNanoseconds
      guard now < end else { break }
      var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
      let ready = poll(&descriptor, 1, Int32((end - now) / 1_000_000) + 1)
      if ready < 0 && errno == EINTR { continue }
      guard ready > 0 else { break }
      let remaining = maximumInput - data.count + 1
      let count = Darwin.read(STDIN_FILENO, &buffer, min(buffer.count, remaining))
      if count < 0 && errno == EINTR { continue }
      guard count > 0 else { break }
      data.append(contentsOf: buffer.prefix(count))
      guard data.count <= maximumInput else { return nil }
      if let event = try? JSONDecoder().decode(MemoryJSON.self, from: data) { return event }
    }
    guard data.count <= maximumInput else { return nil }
    return try? JSONDecoder().decode(MemoryJSON.self, from: data)
  }
  /// Antigravity hook payloads carry product-specific `transcriptPath` / `artifactDirectoryPath`
  /// directories (`antigravity/` for App, `antigravity-cli/` for CLI, `antigravity-ide/` for IDE).
  static func antigravityHookIsApp(_ hookEvent: MemoryJSON?) -> Bool {
    guard let hookEvent else { return false }
    let paths = [hookEvent["transcriptPath"]?.string, hookEvent["artifactDirectoryPath"]?.string].compactMap { $0 }
    guard !paths.isEmpty else { return false }
    for raw in paths {
      let components = URL(fileURLWithPath: raw).standardizedFileURL.pathComponents
      if components.contains("antigravity-cli") || components.contains("antigravity-ide") { return false }
    }
    for raw in paths {
      let components = URL(fileURLWithPath: raw).standardizedFileURL.pathComponents
      if let index = components.firstIndex(of: ".gemini"),
         index + 1 < components.count,
         components[index + 1] == "antigravity" {
        return true
      }
    }
    return false
  }
  /// `budget` bounds every lock wait together; hosts kill slow hooks (Codex example: 5 s).
  static func briefOutput(
    format: String, actor: String?, project: String?, cwd: String?, readOnly: Bool,
    locations: Locations, budget: TimeInterval = 2, hookEvent: MemoryJSON? = nil
  ) -> String? {
    var text = ""
    if TextSafety.hasBundledSecretRules, let actor,
       ["text", "codex-hook", "claude-hook", "antigravity-hook"].contains(format) {
      let folder: String
      if format == "antigravity-hook" {
        if let event = hookEvent, event["cwd"] != nil || event["workspacePaths"] != nil {
          guard let path = antigravityWorkspace(event) else { return "{}" }
          folder = path
        } else if let cwd { folder = cwd }
        else { return "{}" }
      } else if let path = hookEvent?["cwd"]?.string, path.hasPrefix("/") {
        folder = path
      } else if let cwd { folder = cwd }
      else { return nil }
      let connection = MemoryConnection(
        locations: locations, path: folder, actor: actor, readOnly: readOnly,
        project: project ?? MemoryConnection.automatic, profile: .agent)
      connection.manager.deadline =
        DispatchTime.now().uptimeNanoseconds + UInt64(max(0, min(1.5, budget)) * 1e9)
      let source = hookEvent?["source"]?.string ?? "startup"
      let app = format == "antigravity-hook" && actor == "antigravity" && antigravityHookIsApp(hookEvent)
        ? connection.manager.antigravityAppEvidence() : nil
      if let app, app.bound != true {
        // An App hook can run before the first handshake. Promise native tools
        // only after the App itself has demonstrated a workspace-bound session.
        if ["startup", "clear"].contains(source) {
          text = connection.appBrief(bridge: app.bridge)
        }
      } else {
        let bound = connection.bindForStartup(attemptLine: ["startup", "clear"].contains(source))
        // Codex displays the MCP instructions prefix on fresh start. Its approved
        // hook still carries the longer digest, but must not repeat that pickup line.
        let suppliedByMCP = bound && format == "codex-hook" && actor == "codex" && source == "startup"
          && AgentConfiguration.codexSuppliesStartup(locations, project: connection.projectID,
            path: connection.path, launchFolder: connection.launchFolder)
        let includePickup = ["startup", "clear"].contains(source) && !suppliedByMCP
        if bound, connection.unbound {
          let line = includePickup ? connection.pickupLine(countBusy: true) : nil
          text = line?.text ?? ""
          connection.recordNoteStartup(line)
        } else if bound, !connection.unbound {
          // Connection evidence comes from the MCP server's initialize, not from this hook.
          // Empty/new projects still need usage guidance; unreviewed content stays out.
          text = connection.profile.instructions(readOnly: readOnly) + connection.includeInstructions()
          let pickup = includePickup ? connection.pickupLine(countBusy: true) : nil
          if let pickup { text = pickup.text + "\n\n" + text }
          connection.recordNoteStartup(pickup)
          if let digest = connection.digest() { text += connection.boundedDigest(digest, otherUnits: text.utf16.count) }
          connection.manager.withDeadline(min(0.25, connection.manager.remainingWait)) {
            connection.recordEvent("brief.delivered", detail: .object([
              "format": .string(format), "chars": .number(Double(text.utf16.count)),
              "refs": .array(AgentSurface.references(in: text).map(MemoryJSON.string)),
              "pickup_line": .bool(pickup != nil), "pickup_note": pickup.map { .string($0.note) } ?? .null,
              "host_session": (hookEvent?["session_id"]?.string ?? hookEvent?["conversationId"]?.string).map { .string(String($0.prefix(128))) } ?? .null,
              "source": hookEvent?["source"]?.string.map { .string(String($0.prefix(128))) } ?? .null
            ]))
          }
        }
      }
    }
    if format == "text" { return text.isEmpty ? nil : text }
    if format == "antigravity-hook" {
      let hook: MemoryJSON = text.isEmpty ? .object([:]) : .object(["injectSteps": .array([
        .object(["systemMessage": .object(["systemMessage": .string(text)])])
      ])])
      return (try? Wire.encode(hook)).map { String(decoding: $0, as: UTF8.self) }
    }
    let hook = MemoryJSON.object([
      "hookSpecificOutput": .object([
        "hookEventName": .string("SessionStart"), "additionalContext": .string(text),
      ])
    ])
    return (try? Wire.encode(hook)).map { String(decoding: $0, as: UTF8.self) }
  }
  static func emit<T: Encodable>(_ value: T) throws {
    var data = try Wire.encode(value)
    data.append(10)
    try MemoryOutput.write(data)
  }
  /// Bound frames before decoding; drain an oversized frame without accumulating it.
  private static func lines(_ consume: (Data?) throws -> Void) throws {
    var pending = Data()
    var discarding = false
    var bytes = [UInt8](repeating: 0, count: 8192)
    while true {
      let count = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
      if count < 0 && errno == EINTR { continue }
      guard count >= 0 else { throw MemoryAPIError("input_error", "Cannot read stdin") }
      if count == 0 {
        if !pending.isEmpty && !discarding { try consume(pending) }
        return
      }
      for byte in bytes.prefix(count) {
        if byte == 10 {
          while pending.last == 13 { pending.removeLast() }
          if !discarding && !pending.isEmpty { try consume(pending) }
          pending.removeAll(keepingCapacity: true)
          discarding = false
        } else if !discarding {
          pending.append(byte)
          if pending.count > maximumInput {
            pending.removeAll(keepingCapacity: true)
            discarding = true
            try consume(nil)
          }
        }
      }
    }
  }
}
