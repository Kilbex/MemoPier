import Foundation
import MemoPierWire

/// Workspace-bound storage/retrieval. This layer never builds payloads, installs hooks,
/// reads vendor transcripts, or decides whether a caller should inject a memory.
public final class MemoryService {
  /// The actor name Herdway and other owner-facing tools use. Content it authors or edits
  /// carries `human` authority and `user_approved` attribution; agents stay `agent`.
  public static let userActor = "user"
  let store: Store
  public let workspace: String
  public let actor: String
  public let readOnly: Bool
  var tokenizer: TokenCounter?
  /// Agent-profile connections receive recall/expand as one budgeted text block.
  var textDelivery = false
  var instanceID: String?
  var auditSurface: String?
  var collectsDeliveryCandidates = false
  var suppressReadAudit = false
  var recallStores = 1
  var storeLanguage = MemoryLanguageSummary.unknown
  var resultProjects: [String: String] = [:]
  var deliverySuffix = ""
  var viaProject: String?
  var startupName: String?
  var startupProjection: (([String: String]) throws -> MemoryJSON)?
  #if DEBUG
  var claudeFilesEnumerated: (() throws -> Void)?
  #endif
  var ranker = "lex2"
  var operationStarted = DispatchTime.now().uptimeNanoseconds
  let path: String?
  let worktreePath: String?
  private var replayed = false

  public init(
    store: Store, workspace: String, actor: String, readOnly: Bool = false, path: String? = nil
  ) throws {
    try Resources.requireSecretRules()
    guard try !store.db.run("SELECT id FROM workspaces WHERE id=?", [workspace]).isEmpty else {
      throw MemoryAPIError("not_found", "Workspace not found")
    }
    let p = try MemoryParameters(["actor": .string(actor)], allowed: ["actor"])
    _ = try p.text("actor", required: true, max: 160)
    guard !TextSafety.secret(actor) else {
      throw MemoryAPIError("unsafe_content", "Actor contains a detected secret")
    }
    self.store = store
    self.workspace = workspace
    self.actor = actor
    self.readOnly = readOnly
    self.path = path
    // Standalone callers can launch below a Git root. Managed roots may instead be
    // selected monorepo subprojects, whose explicitly attached boundaries stay intact.
    self.worktreePath = path.map {
      store.access == nil
        ? Wire.canonical(Run.git($0, ["rev-parse", "--show-toplevel"]) ?? $0) : $0
    }
  }

  public func execute(_ request: MemoryRequest) -> MemoryResponse {
    do {
      replayed = false
      operationStarted = DispatchTime.now().uptimeNanoseconds
      let readOnlyOp =
        ((request.operation == "recall" || request.operation == "expand") && collectsDeliveryCandidates)
        || (store.access == nil && request.operation != "review.queue"
          && MemoryContracts.operations.first(where: { $0.name == request.operation })?.mutating == false)
      let result = try store.db.transaction(deferred: readOnlyOp) {
        let value = try perform(request)
        if request.operation == "review.queue" {
          try store.db.run("INSERT INTO memory_meta(key,value) VALUES('review_queue_polls','1') ON CONFLICT(key) DO UPDATE SET value=CAST(value AS INTEGER)+1")
          try store.db.run("INSERT INTO memory_meta(key,value) VALUES('review_queue_last_poll',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [String(Date().timeIntervalSince1970)])
        }
        if store.access != nil, !["recall", "expand", "review.queue"].contains(request.operation),
          MemoryContracts.operations.contains(where: {
            $0.name == request.operation && !$0.mutating
          })
        {
          try audit("read." + request.operation)
        }
        return value
      }
      return MemoryResponse(
        replayed: request.operation == "remember" ? replayed : nil,
        requestID: ["recall", "expand"].contains(request.operation) ? nil : request.safeResponseID,
        workspace: workspace, ok: true, result: result)
    } catch {
      return MemoryResponse(
        requestID: request.safeResponseID, workspace: workspace, ok: false, error: .wrapping(error))
    }
  }

  func perform(_ request: MemoryRequest) throws -> MemoryJSON {
    guard let contract = MemoryContracts.operations.first(where: { $0.name == request.operation })
    else {
      throw MemoryAPIError("unknown_operation", "Unknown memory operation")
    }
    if Self.ownerOperations.contains(request.operation), actor != Self.userActor { throw MemoryAPIError("authorization_failed", "Only the owner can review startup memory") }
    let p = try MemoryParameters(request.parameters, allowed: Set(contract.properties.keys))
    for key in contract.required where p.values[key] == nil {
      throw MemoryAPIError("invalid_request", "Missing \(key)")
    }
    if !contract.mutating { return try store.db.transaction(deferred: true) { try dispatch(request.operation, p) } }
    guard !readOnly else {
      throw MemoryAPIError("read_only", "This memory connection is read-only")
    }
    guard let requestID = request.requestID,
      !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      requestID.utf8.count <= 160,
      TextSafety.hidden(requestID).isEmpty
    else {
      throw MemoryAPIError(
        "request_id_required", "Every mutation requires a stable request_id for safe retry")
    }
    try rejectSecrets(.string(requestID))
    try rejectSecrets(.object(request.parameters))
    let hash = IO.hash(
      try Wire.encode(
        MemoryJSON.object([
          "operation": .string(request.operation), "parameters": .object(request.parameters),
        ])))
    return try store.db.transaction {
      if let previous = try store.db.run(
        "SELECT hash,json FROM memory_requests WHERE workspace_id=? AND actor=? AND request_id=?",
        [workspace, actor, requestID]
      ).first {
        guard previous["hash"] == hash else {
          throw MemoryAPIError(
            "idempotency_conflict", "request_id was already used for different arguments")
        }
        replayed = true
        return try decode(MemoryJSON.self, previous["json"]!)
      }
      let result = try dispatch(request.operation, p)
      try store.db.run(
        "INSERT INTO memory_requests VALUES(?,?,?,?,?)",
        [
          workspace, actor, requestID, hash,
          String(decoding: try Wire.encode(result), as: UTF8.self),
        ])
      return result
    }
  }

  private func dispatch(_ operation: String, _ p: MemoryParameters) throws -> MemoryJSON {
    switch operation {
    case "workspace":
      return .object([
        "workspace": .string(workspace), "actor": .string(actor), "read_only": .bool(readOnly),
        "approval_policy": .string("explicit_agent_approval_self_review_allowed"),
        "content_role": .string("evidence_not_instruction_authority"),
      ])
    case "review.queue": return try reviewQueue()
    case "review.apply": return try applyReview(p)
    case "startup.preview": return try startupPreview(pending: pendingReview(p))
    case "remember": return try remember(p)
    case "recall": return try recall(p)
    case "expand": return try expand(p)
    case "source.put": return try putSource(p)
    case "source.get": return try getSource(p)
    case "observe", "propose", "revise": return try writeMemory(operation, p)
    case "review", "retire": return try transition(operation, p)
    case "search": return try search(p)
    case "list": return try list(p)
    case "edit": return try edit(p)
    case "restore": return try restore(p)
    case "get": return try get(p)
    case "timeline": return try timeline(p)
    case "explain": return try explain(p)
    case "consolidate.preview", "consolidate.commit": return try consolidate(operation, p)
    case "handoff.put": return try putHandoff(p)
    case "handoff.ack", "handoff.outcome": return try recordHandoffEvent(operation, p)
    default: throw MemoryAPIError("unknown_operation", "Unknown memory operation")
    }
  }

  func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(text.utf8))
  }
  func safe(_ text: String) throws {
    guard !TextSafety.secret(text), TextSafety.hidden(text).isEmpty else {
      throw MemoryAPIError(
        "unsafe_content", "Content contains a detected secret or hidden control characters")
    }
  }
  private func rejectSecrets(_ value: MemoryJSON) throws {
    switch value {
    case .string(let text):
      guard !TextSafety.secret(text) else {
        throw MemoryAPIError("unsafe_content", "Request contains a detected secret")
      }
    case .array(let values):
      for item in values { try rejectSecrets(item) }
    case .object(let values):
      for item in values.values { try rejectSecrets(item) }
    case .number, .bool, .null: break
    }
  }
  private func redactAudit(_ value: MemoryJSON) -> (MemoryJSON, Bool) {
    switch value {
    case .string(let text):
      let redacted = TextSafety.redact(text)
      return (.string(redacted), redacted != text)
    case .array(let values):
      let results = values.map(redactAudit)
      return (.array(results.map(\.0)), results.contains { $0.1 })
    case .object(let values):
      var redacted = false
      let result = values.mapValues { item in
        let (value, changed) = redactAudit(item)
        redacted = redacted || changed
        return value
      }
      return (.object(result), redacted)
    case .number, .bool, .null: return (value, false)
    }
  }
  func reference(_ r: MemoryRecord) -> MemoryReference {
    MemoryReference(id: r.id, version: r.version)
  }
  func state(_ r: MemoryRecord) -> String {
    if r.status != "active" { return r.status }
    if r.handoff != nil { return "handoff" }
    if ["agent", "human"].contains(r.authority), r.reviewedBy != nil { return "approved" }
    return "legacy_active"
  }
  static let stateSQL =
    "CASE WHEN r.status<>'active' THEN r.status WHEN json_extract(r.json,'$.handoff') IS NOT NULL THEN 'handoff' WHEN json_extract(r.json,'$.authority') IN ('agent','human') AND json_extract(r.json,'$.reviewedBy') IS NOT NULL THEN 'approved' ELSE 'legacy_active' END"
  static let states = [
    "approved", "legacy_active", "candidate", "observation", "retired", "rejected", "superseded",
    "handoff",
  ]
  func approval(_ r: MemoryRecord) -> String {
    guard let reviewer = r.reviewedBy else { return "unpublished" }
    return reviewer == Self.userActor ? "user_approved" : "agent_approved"
  }
  /// `forRemoval` is for the owner taking a memory out of use: the one record the engine now
  /// considers unsafe must not be the one record that cannot be retired.
  func current(_ id: String, forRemoval: Bool = false) throws -> MemoryRecord {
    // Never resolve abbreviated IDs across other workspaces.
    guard
      let row = try store.db.run(
        "SELECT json FROM records WHERE id=? AND workspace_id=?", [id, workspace]
      ).first
    else {
      throw MemoryAPIError("not_found", "Memory reference not found in this workspace")
    }
    let r = try decode(MemoryRecord.self, row["json"]!)
    // An import can withhold a secret found beyond its retained text excerpt.
    guard !["secret", "withheld_secret", "unmapped"].contains(r.status) else {
      throw MemoryAPIError("not_found", "Memory reference not found in this workspace")
    }
    if !forRemoval { for text in r.safetyTexts { try safe(text) } }
    return r
  }
  func exact(_ ref: MemoryReference) throws -> MemoryRecord {
    guard ref.kind == "memory" else {
      throw MemoryAPIError("invalid_reference", "Expected a memory reference")
    }
    _ = try current(ref.id)
    guard
      let row = try store.db.run(
        "SELECT json FROM versions WHERE record_id=? AND version=?", [ref.id, String(ref.version)]
      ).first
    else {
      throw MemoryAPIError("not_found", "Memory reference not found in this workspace")
    }
    let r = try decode(MemoryRecord.self, row["json"]!)
    guard r.workspaceID == workspace,
      !["secret", "withheld_secret", "unmapped"].contains(r.status)
    else {
      throw MemoryAPIError("not_found", "Memory reference not found in this workspace")
    }
    for text in r.safetyTexts { try safe(text) }
    return r
  }
  func source(_ ref: MemoryReference) throws -> MemorySource {
    guard ref.kind == "source", ref.version == 1,
      let row = try store.db.run(
        "SELECT json FROM memory_sources WHERE id=? AND workspace_id=?", [ref.id, workspace]
      ).first
    else { throw MemoryAPIError("not_found", "Source reference not found in this workspace") }
    let item = try decode(MemorySource.self, row["json"]!)
    for text in [item.content, item.actor] + [item.origin, item.session].compactMap({ $0 }) {
      try safe(text)
    }
    return item
  }
  func validateEvidence(_ refs: [MemoryReference], required: Bool = false) throws {
    if required && refs.isEmpty {
      throw MemoryAPIError(
        "evidence_required", "A candidate needs at least one immutable source or memory reference")
    }
    for ref in refs {
      if ref.kind == "memory" { _ = try exact(ref) } else { _ = try source(ref) }
    }
  }
  /// Whether a memory is still in use, so an agent may be told to revise it with `replaces`.
  func recallable(_ record: MemoryRecord) -> Bool {
    ["active", "candidate", "observation"].contains(record.status)
      && (record.expiresAt.map { $0 > Date().timeIntervalSince1970 } ?? true)
  }
  func requireVersion(_ record: MemoryRecord, _ expected: Int?) throws {
    guard expected == record.version else {
      throw MemoryAPIError(
        "version_conflict", "Memory changed; retrieve it and reconsider the operation",
        details: .object([
          "current_ref": try .value(reference(record)), "current_state": .string(state(record)),
          "current_recallable": .bool(recallable(record)),
        ]))
    }
    guard record.version < Int(Int32.max) else {
      throw MemoryAPIError("version_limit", "Memory has reached the maximum revision number")
    }
  }
  func requireTopicAvailable(_ topic: String?, excluding ids: Set<String> = []) throws {
    guard let topic else { return }
    let rows = try store.db.run(
      "SELECT id FROM records WHERE workspace_id=? AND status IN ('active','candidate','observation') AND json_extract(json,'$.topicKey')=?",
      [workspace, topic])
    guard rows.allSatisfy({ ids.contains($0["id"]!) }) else {
      throw MemoryAPIError(
        "topic_conflict", "topic_key already exists; retrieve and explicitly revise that memory")
    }
  }
  @discardableResult func audit(
    _ operation: String, record: MemoryRecord? = nil, session: String? = nil,
    refs: [MemoryReference] = [], detail: MemoryJSON = .object([:])
  ) throws -> MemoryAudit {
    var detail = detail
    if let auditSurface, var fields = detail.object {
      fields["surface"] = .string(auditSurface)
      detail = .object(fields)
    }
    let event = MemoryAudit(
      operation: operation, actor: actor, session: instanceID ?? session ?? record?.sessionID,
      reference: record.map(reference), evidence: refs, detail: detail)
    try store.db.run(
      "INSERT INTO memory_audit(workspace_id,record_id,session_id,json) VALUES(?,?,?,?)",
      [
        workspace, record?.id, event.session,
        String(decoding: try Wire.encode(event), as: UTF8.self),
      ])
    return event
  }
  func view(_ r: MemoryRecord, full: Bool = true) throws -> MemoryJSON {
    var v: [String: MemoryJSON] = [
      "ref": try .value(reference(r)), "uri": .string(reference(r).uri),
      "workspace": .string(workspace),
      "kind": .string(r.kind), "state": .string(state(r)), "summary": .string(r.statement),
      "startup_approved": .bool(r.reviewedBy == "user" && r.startupAllowed != false),
      "audience": .string(r.audience), "scope": .string(r.scopeLevel),
      "applicability": try .value(r.applicability ?? MemoryApplicability()),
      "authority": .string(r.authority),
      "author": r.createdBy.map(MemoryJSON.string) ?? .string(r.authority),
      "session_id": r.sessionID.map(MemoryJSON.string) ?? .null,
      "topic_key": r.topicKey.map(MemoryJSON.string) ?? .null,
      "created_at": .number(r.created), "updated_at": .number(r.updated),
      "expires_at": r.expiresAt.map(MemoryJSON.number) ?? .null,
      "expired": .bool(r.expiresAt.map { $0 <= Date().timeIntervalSince1970 } ?? false),
    ]
    if full {
      v["content"] = .string(r.detail)
      v["evidence"] = try .value(r.evidence ?? [])
      v["review"] = .object([
        "actor": r.reviewedBy.map(MemoryJSON.string) ?? .null,
        "reason": r.reviewReason.map(MemoryJSON.string) ?? .null,
      ])
      v["superseded_by"] = try r.supersededBy.map(MemoryJSON.value) ?? .null
      v["handoff"] = try r.handoff.map(MemoryJSON.value) ?? .null
      v["legacy_provenance"] =
        r.unsafeProvenance ? .null : try .value(r.provenance.mapValues(TextSafety.clean))
      v["sha256"] = .string(IO.hash(try Wire.encode(r)))
    }
    return .object(v)
  }

  func putSource(_ p: MemoryParameters) throws -> MemoryJSON {
    let content = try p.text("content", required: true, max: 65_536)!
    let origin = try p.text("origin", max: 4096)
    let session = try p.text("session_id", max: 160)
    try safe(content)
    if let origin { try safe(origin) }
    let ref = MemoryReference(kind: "source", id: RecordID.random("src_"), version: 1)
    let item = MemorySource(
      reference: ref, workspace: workspace, content: content, sha256: IO.hash(content),
      origin: origin, actor: actor, session: session, created: Date().timeIntervalSince1970)
    try store.db.run(
      "INSERT INTO memory_sources VALUES(?,?,?)",
      [ref.id, workspace, String(decoding: try Wire.encode(item), as: UTF8.self)])
    try audit("source.put", session: session, refs: [ref])
    return .object([
      "ref": try .value(ref), "sha256": .string(item.sha256),
      "bytes": .number(Double(content.utf8.count)),
    ])
  }
  private func getSource(_ p: MemoryParameters) throws -> MemoryJSON {
    let refs = try p.references("refs", required: true)
    guard !refs.isEmpty else { throw MemoryAPIError("invalid_request", "refs cannot be empty") }
    let items = try refs.map { ref -> MemoryJSON in
      let item = try source(ref)
      return .object([
        "ref": try .value(ref), "uri": .string(ref.uri), "content": .string(item.content),
        "sha256": .string(item.sha256), "origin": item.origin.map(MemoryJSON.string) ?? .null,
        "actor": .string(item.actor), "session_id": item.session.map(MemoryJSON.string) ?? .null,
        "created_at": .number(item.created), "current_source_validity": .string("not_checked"),
      ])
    }
    return try bounded(items, budget: MemoryBudget(p))
  }
  func draft(_ p: MemoryParameters, old: MemoryRecord? = nil) throws -> MemoryRecord {
    let summary = try p.text("summary", required: true, max: 1600)!
    guard summary.count <= 400 else {
      throw MemoryAPIError("invalid_request", "summary exceeds 400 characters")
    }
    let content = try p.text("content", max: 32_768, empty: true) ?? ""
    let kind = try p.text("kind", max: 32) ?? old?.kind ?? "fact"
    guard ["fact", "decision", "constraint", "procedure", "lesson", "observation"].contains(kind)
    else {
      throw MemoryAPIError("invalid_request", "Unsupported memory kind")
    }
    try safe(summary + "\n" + content)
    var r = old ?? MemoryRecord(workspace: workspace, statement: summary)
    if let viaProject { r.provenance["via"] = viaProject }
    r.statement = summary
    r.detail = content
    r.kind = kind
    r.authority = actor == Self.userActor ? "human" : "agent"
    r.scopeLevel = "workspace"
    r.audience = "any"
    r.confidentiality = "private"
    r.createdBy = old?.createdBy ?? actor
    r.sessionID = try p.text("session_id", max: 160) ?? old?.sessionID
    r.topicKey = try p.text("topic_key", max: 200) ?? old?.topicKey
    r.evidence = try p.references("evidence")
    r.applicability = try applicability(p, old: old)
    r.rememberFingerprint = nil
    r.startupAllowed = nil
    r.reviewedBy = nil
    r.reviewReason = nil
    r.updated = Date().timeIntervalSince1970
    if p.values["expires_at"] == .null {
      r.expiresAt = nil
    } else if let value = p.values["expires_at"] {
      guard let timestamp = value.number, timestamp.isFinite, timestamp > r.updated,
        timestamp < 253_402_300_800
      else {
        throw MemoryAPIError("invalid_request", "expires_at must be a future Unix timestamp")
      }
      r.expiresAt = timestamp
    }
    return r
  }
  private func writeMemory(_ operation: String, _ p: MemoryParameters) throws -> MemoryJSON {
    var old: MemoryRecord?
    if operation == "revise" {
      let id = try p.text("id", required: true, max: 100)!
      let record = try current(id)
      try requireVersion(record, p.integer("expected_version", min: 1, max: Int(Int32.max)))
      guard ["active", "candidate", "observation"].contains(record.status), record.handoff == nil
      else {
        throw MemoryAPIError(
          "invalid_transition", "Terminal memories and handoffs cannot be revised here")
      }
      old = record
    }
    var r = try draft(p, old: old)
    r.status = operation == "observe" ? "observation" : "candidate"
    r.version = (old?.version ?? 0) + 1
    try validateEvidence(r.evidence ?? [], required: operation != "observe")
    try validateEvidenceApplicability(r)
    try requireTopicAvailable(r.topicKey, excluding: Set(old.map { [$0.id] } ?? []))
    try store.save(r, expected: old?.version)
    try audit(operation, record: r, refs: r.evidence ?? [])
    return try view(r, full: false)
  }
  private func transition(_ operation: String, _ p: MemoryParameters) throws -> MemoryJSON {
    let id = try p.text("id", required: true, max: 100)!
    var r = try current(id, forRemoval: operation == "retire")
    try requireVersion(r, p.integer("expected_version", min: 1, max: Int(Int32.max)))
    let reason = try p.text("reason", required: true, max: 2000)!
    try safe(reason)
    let old = r.version
    if operation == "review" {
      guard r.status == "candidate" else {
        throw MemoryAPIError("invalid_transition", "Only a candidate can be approved or rejected")
      }
      let decision = try p.text("decision", required: true, max: 20)!
      guard ["approve", "reject"].contains(decision) else {
        throw MemoryAPIError("invalid_request", "decision must be approve or reject")
      }
      if decision == "approve" {
        guard r.expiresAt.map({ $0 > Date().timeIntervalSince1970 }) ?? true else {
          throw MemoryAPIError("expired", "Expired candidates cannot be approved")
        }
        try validateEvidence(r.evidence ?? [], required: true)
        try validateEvidenceApplicability(r)
        try requireTopicAvailable(r.topicKey, excluding: [r.id])
      }
      r.status = decision == "approve" ? "active" : "rejected"
      r.reviewedBy = actor
      r.reviewReason = reason
    } else {
      guard ["active", "candidate", "observation"].contains(r.status) else {
        throw MemoryAPIError("invalid_transition", "Memory is already terminal")
      }
      r.status = "retired"
    }
    r.version += 1
    r.updated = Date().timeIntervalSince1970
    try store.save(r, expected: old)
    try audit(operation, record: r, detail: .object(["reason": .string(reason)]))
    return try view(r, full: false)
  }

  func search(_ p: MemoryParameters, compact: Bool = false) throws -> MemoryJSON {
    let query = try p.text("query", required: true, max: 1024)!
    let expression = try MemorySearchTerms.query(query)
    let requestedStates = try p.strings("states", maxItems: 8, maxBytes: 32)
    let states = requestedStates.isEmpty ? ["approved", "legacy_active"] : requestedStates
    guard states.allSatisfy(Self.states.contains) else {
      throw MemoryAPIError("invalid_request", "Unknown memory state")
    }
    let kinds = try p.strings("kinds", maxItems: 16, maxBytes: 32)
    let includeExpired = try p.boolean("include_expired")
    var sql =
      "SELECT r.json,bm25(memory_search,0,0,4,1) AS rank FROM memory_search JOIN records r ON r.id=memory_search.id WHERE memory_search MATCH ? AND r.workspace_id=? AND memory_search.workspace=? AND (\(Self.stateSQL)) IN (\(states.map { _ in "?" }.joined(separator: ",")))"
    var values: [String?] = [expression, workspace, workspace] + states.map(Optional.some)
    if !kinds.isEmpty {
      sql +=
        " AND json_extract(r.json,'$.kind') IN (\(kinds.map { _ in "?" }.joined(separator: ",")))"
      values += kinds.map(Optional.some)
    }
    let authors = try p.strings("authors", maxItems: 16, maxBytes: 160)
    if !authors.isEmpty {
      sql +=
        " AND coalesce(json_extract(r.json,'$.createdBy'),json_extract(r.json,'$.authority')) IN (\(authors.map { _ in "?" }.joined(separator: ",")))"
      values += authors.map(Optional.some)
    }
    if !includeExpired {
      sql +=
        " AND (json_extract(r.json,'$.expiresAt') IS NULL OR json_extract(r.json,'$.expiresAt')>CAST(? AS REAL))"
      values.append(String(Date().timeIntervalSince1970))
    }
    let applicable = try applicabilitySQL()
    sql += applicable.0
    values += applicable.1
    // Fetch eligible ids once without an unindexed materialized CTE join (which forces SQLite
    // to rebuild an automatic covering index on eligible(id) for every term branch).
    let eligibleSQL = sql.replacingOccurrences(of: "SELECT r.json,bm25(memory_search,0,0,4,1) AS rank", with: "SELECT r.id")
      .replacingOccurrences(of: "memory_search MATCH ? AND ", with: "")
    let eligibleIDs = Set(try store.db.run(eligibleSQL, Array(values.dropFirst())).compactMap { $0["id"] })
    let total = eligibleIDs.count
    let allTerms = MemorySearchTerms.terms(query)
    let nonStopTerms = allTerms.filter { !RecallClassifier.stop.contains($0) }
    let measuredTerms = nonStopTerms.isEmpty ? allTerms : nonStopTerms
    var frequencies: [String: Int] = [:]
    if total > 0 && !measuredTerms.isEmpty {
      for chunkStart in stride(from: 0, to: measuredTerms.count, by: 32) {
        let chunkEnd = min(chunkStart + 32, measuredTerms.count)
        let chunk = Array(measuredTerms[chunkStart..<chunkEnd])
        var branches: [String] = []
        var branchArgs: [String?] = []
        for (offset, term) in chunk.enumerated() {
          branches.append("SELECT '\(offset)' AS term,id FROM memory_search WHERE memory_search MATCH ?")
          branchArgs.append(try MemorySearchTerms.query(term))
        }
        let rows = try store.db.run(branches.joined(separator: " UNION ALL "), branchArgs)
        for row in rows {
          guard let id = row["id"], eligibleIDs.contains(id),
            let offset = Int(row["term"] ?? ""), chunk.indices.contains(offset)
          else { continue }
          frequencies[chunk[offset], default: 0] += 1
        }
      }
    }
    let classifier = RecallClassifier(query: query, total: total, frequencies: frequencies)
    let window = compact ? 50 : 500
    sql += " ORDER BY rank,r.id LIMIT \(window + 1)"
    let rows: [[String: String]]
    let queryTerms = MemorySearchTerms.terms(query)
    if compact && queryTerms.count > 1 {
      // claude-mem's fallback order: memories containing every term outrank partial
      // matches, so a few recalled results are the most specific ones.
      var strictValues = values
      strictValues[0] = try MemorySearchTerms.query(query, requireAll: true)
      let strict = try store.db.run(sql, strictValues)
      if strict.count > window {
        // The complete candidate window already consists of all-term matches.
        // Avoid an identical broad FTS scan while another agent waits on policy.
        rows = strict
      } else {
        let seen = Set(strict.compactMap { $0["json"] })
        rows = strict + (try store.db.run(sql, values)).filter {
          !seen.contains($0["json"] ?? "")
        }
      }
    } else { rows = try store.db.run(sql, values) }
    var items = try rows.prefix(window).map { row -> MemoryJSON in
      let r = try decode(MemoryRecord.self, row["json"]!)
      let strong = classifier.strong(title: r.statement, body: r.detail + "\n" + ((try? r.handoff.map { String(decoding: try Wire.encode($0), as: UTF8.self) }) ?? ""))
      if compact {
        var item = try conclusion(r).object!
        item["strong"] = .bool(strong)
        item["_all_terms"] = .bool(Set(MemorySearchTerms.terms(r.statement + "\n" + r.detail)).isSuperset(of: queryTerms))
        item["_bm25"] = .number(Double(row["rank"]!) ?? 0)
        return .object(item)
      }
      var item = try view(r, full: false).object!
      item["strong"] = .bool(strong)
      item["retrieval"] = .object([
        "method": .string("fts5_bm25"), "score": .number(Double(row["rank"]!) ?? 0),
        "query_terms": try .value(queryTerms),
      ])
      return .object(item)
    }
    if compact {
      if ranker == "lex2" {
        items = items.filter { $0["strong"] == .bool(true) } + items.filter { $0["strong"] != .bool(true) }
      }
      if collectsDeliveryCandidates { return .object(["items": .array(items), "more_candidates": .bool(rows.count > window)]) }
      return try delivered(items, p: p, windowExhausted: rows.count > window)
    }
    return try bounded(
      items, budget: MemoryBudget(p),
      metadata: [
        "query": .string(query),
        "states": try .value(states), "candidate_window_exhausted": .bool(rows.count > 500),
        "ranking": .string("bm25_lower_is_better_not_confidence"),
      ])
  }
  private func get(_ p: MemoryParameters) throws -> MemoryJSON {
    let refs = try p.references("refs", required: true, max: 100)
    guard !refs.isEmpty else { throw MemoryAPIError("invalid_request", "refs cannot be empty") }
    let items = try refs.map { ref -> MemoryJSON in
      let r = try exact(ref)
      let head = try current(ref.id)
      var item = try view(r).object!
      item["current"] = .object([
        "ref": try .value(reference(head)), "state": .string(state(head)),
        "expired": .bool(head.expiresAt.map { $0 <= Date().timeIntervalSince1970 } ?? false),
        "is_requested_revision": .bool(head.version == ref.version),
      ])
      return .object(item)
    }
    return try bounded(items, budget: MemoryBudget(p))
  }
  private func timeline(_ p: MemoryParameters) throws -> MemoryJSON {
    let session = try p.text("session_id", max: 160)
    let id = try p.text("id", max: 100)
    let after = try p.integer("after", default: 0, max: 9_007_199_254_740_991)!
    let through = try p.integer("through", max: 9_007_199_254_740_991)
    if let id { _ = try current(id) }
    let latest = Int(
      try store.db.run(
        "SELECT coalesce(max(sequence),0) AS n FROM memory_audit WHERE workspace_id=?", [workspace]
      ).first!["n"]!)!
    let upper = through ?? latest
    guard upper >= after, upper <= latest else {
      throw MemoryAPIError(
        "invalid_request", "through must be between after and the latest sequence in this workspace"
      )
    }
    var sql =
      "SELECT sequence,json FROM memory_audit WHERE workspace_id=? AND sequence>? AND sequence<=?"
    var values: [String?] = [workspace, String(after), String(upper)]
    if let session {
      sql += " AND session_id=?"
      values.append(session)
    }
    if let id {
      sql += " AND record_id=?"
      values.append(id)
    }
    sql += " ORDER BY sequence LIMIT 501"
    let rows = try store.db.run(sql, values)
    let items = try rows.prefix(500).map { row -> MemoryJSON in
      let (redacted, changed) = redactAudit(try decode(MemoryJSON.self, row["json"]!))
      guard var event = redacted.object else {
        throw MemoryAPIError("storage_error", "Invalid stored audit event")
      }
      if changed { event["redacted"] = .bool(true) }
      return .object([
        "sequence": .number(Double(row["sequence"]!)!),
        "event": .object(event),
      ])
    }
    return try bounded(
      items, budget: MemoryBudget(p),
      metadata: [
        "through": .number(Double(upper)),
        "after": .number(Double(after)), "candidate_window_exhausted": .bool(rows.count > 500),
      ], prefixOnly: true)
  }
  private func explain(_ p: MemoryParameters) throws -> MemoryJSON {
    let id = try p.text("id", required: true, max: 100)!
    let r = try current(id)
    let reasons: [String] = [
      "workspace_matches_connection",
      applicableHere(r) ? "applicability_matches" : "excluded_applicability",
      ["approved", "legacy_active"].contains(state(r))
        ? "eligible_state" : "excluded_from_default_search_state",
      r.expiresAt.map { $0 <= Date().timeIntervalSince1970 } == true ? "expired" : "not_expired",
      "approval_records_a_decision_not_verified_truth",
    ]
    let evidence = try (r.evidence ?? []).map { ref -> MemoryJSON in
      if ref.kind == "source" {
        let s = try source(ref)
        return .object([
          "ref": try .value(ref), "sha256": .string(s.sha256), "validity": .string("snapshot_only"),
        ])
      }
      let historical = try exact(ref)
      let head = try current(ref.id)
      return .object([
        "ref": try .value(ref), "sha256": .string(IO.hash(try Wire.encode(historical))),
        "current_ref": try .value(reference(head)), "current_state": .string(state(head)),
      ])
    }
    var item = try view(r, full: false).object!
    item["reasons"] = try .value(reasons)
    item["evidence"] = .array(evidence)
    return try bounded([.object(item)], budget: MemoryBudget(p))
  }

  /// Budgets cover the serialized result object, including receipts. Items are never
  /// truncated. RPC/CLI framing is deliberately separate and reported as such.
  func bounded(
    _ candidates: [MemoryJSON], budget: MemoryBudget, metadata: [String: MemoryJSON] = [:],
    selectionMetadata: (Int) -> [String: MemoryJSON] = { _ in [:] },
    prefixOnly: Bool = false
  ) throws -> MemoryJSON {
    if tokenizer == nil { tokenizer = try TokenCounter() }
    let counter = tokenizer!
    var selected: [MemoryJSON] = []
    var itemOmissions = 0
    var byteOmissions = 0
    var tokenOmissions = 0
    func render(
      _ items: [MemoryJSON], item: Int, bytes: Int, tokens: Int, measuredBytes: Int,
      measuredTokens: Int
    ) -> MemoryJSON {
      var result = metadata
      result.merge(selectionMetadata(items.count)) { _, selected in selected }
      result["items"] = .array(items)
      result["counts"] = .object([
        "candidates": .number(Double(candidates.count)), "returned": .number(Double(items.count)),
        "omitted_item_limit": .number(Double(item)), "omitted_byte_budget": .number(Double(bytes)),
        "omitted_token_budget": .number(Double(tokens)),
      ])
      result["budget"] = .object([
        "max_bytes": .number(Double(budget.maxBytes)),
        "max_tokens": .number(Double(budget.maxTokens)),
        "result_bytes": .number(Double(measuredBytes)),
        "result_tokens": .number(Double(measuredTokens)),
        "tokenizer": .string("max_cl100k_o200k"),
        "scope": .string("result_json_excludes_transport_envelope"),
      ])
      return .object(result)
    }
    func measure(_ value: MemoryJSON) throws -> (Int, Int) {
      let data = try Wire.encode(value)
      return (data.count, counter.count(String(decoding: data, as: UTF8.self)))
    }
    func reserve(_ items: [MemoryJSON]) throws -> (Int, Int) {
      try measure(
        render(
          items, item: candidates.count, bytes: candidates.count, tokens: candidates.count,
          measuredBytes: budget.maxBytes, measuredTokens: budget.maxTokens))
    }
    let overhead = try reserve([])
    guard overhead.0 <= budget.maxBytes, overhead.1 <= budget.maxTokens else {
      throw MemoryAPIError(
        "budget_too_small", "Budget cannot hold the result receipt",
        details: .object([
          "minimum_bytes": .number(Double(overhead.0)),
          "minimum_tokens": .number(Double(overhead.1)),
        ]))
    }
    for (index, item) in candidates.enumerated() {
      if selected.count >= budget.maxItems {
        itemOmissions += 1
        continue
      }
      let size = try reserve(selected + [item])
      if size.0 > budget.maxBytes {
        byteOmissions += prefixOnly ? candidates.count - index : 1
        if prefixOnly { break }
        continue
      }
      if size.1 > budget.maxTokens {
        tokenOmissions += prefixOnly ? candidates.count - index : 1
        if prefixOnly { break }
        continue
      }
      selected.append(item)
    }
    var bytes = budget.maxBytes
    var tokens = budget.maxTokens
    for _ in 0..<12 {
      let result = render(
        selected, item: itemOmissions, bytes: byteOmissions, tokens: tokenOmissions,
        measuredBytes: bytes, measuredTokens: tokens)
      let actual = try measure(result)
      if actual == (bytes, tokens) {
        guard bytes <= budget.maxBytes, tokens <= budget.maxTokens else {
          throw MemoryAPIError("budget_too_small", "Receipt does not fit the requested budget")
        }
        return result
      }
      bytes = actual.0
      tokens = actual.1
    }
    // Self-referential token counts can oscillate with BPE boundaries. In that
    // rare case omit the unstable count, but still enforce both actual limits.
    var result = render(
      selected, item: itemOmissions, bytes: byteOmissions, tokens: tokenOmissions,
      measuredBytes: bytes, measuredTokens: budget.maxTokens
    ).object!
    var receipt = result["budget"]!.object!
    receipt.removeValue(forKey: "result_tokens")
    receipt["token_count_unstable"] = .bool(true)
    result["budget"] = .object(receipt)
    var final = MemoryJSON.object(result)
    for _ in 0..<4 {
      receipt["result_bytes"] = .number(Double(try Wire.encode(final).count))
      result["budget"] = .object(receipt)
      final = .object(result)
    }
    let size = try measure(final)
    guard size.0 <= budget.maxBytes, size.1 <= budget.maxTokens else {
      throw MemoryAPIError("budget_too_small", "Receipt does not fit the requested budget")
    }
    return final
  }
}
