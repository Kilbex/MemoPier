import Foundation

struct MemoryOperation {
  var name: String
  var description: String
  var mutating: Bool
  var properties: [String: MemoryJSON]
  var required: [String]
  var toolName: String { "memopier_" + name.replacingOccurrences(of: ".", with: "_") }
  func schema(mcp: Bool = false) -> MemoryJSON {
    var props = properties
    var needed = required
    if mcp && mutating {
      props["request_id"] = MemoryContracts.text(
        "Stable unique mutation ID. Reuse only for an identical retry.", max: 160)
      needed.append("request_id")
    }
    return .object([
      "type": .string("object"), "properties": .object(props),
      "required": .array(needed.map(MemoryJSON.string)), "additionalProperties": .bool(false),
    ])
  }
}

enum MemoryContracts {
  static func text(_ description: String = "", max: Int = 4096) -> MemoryJSON {
    .object([
      "type": .string("string"), "description": .string(description),
      "maxLength": .number(Double(max)),
    ])
  }
  static func integer(_ description: String = "", min: Int = 1, max: Int = 1_000_000) -> MemoryJSON
  {
    .object([
      "type": .string("integer"), "description": .string(description),
      "minimum": .number(Double(min)), "maximum": .number(Double(max)),
    ])
  }
  static func choices(_ items: [String]) -> MemoryJSON {
    .object(["type": .string("string"), "enum": .array(items.map(MemoryJSON.string))])
  }
  static func list(_ items: MemoryJSON, max: Int = 32) -> MemoryJSON {
    .object(["type": .string("array"), "items": items, "maxItems": .number(Double(max))])
  }
  static let ref: MemoryJSON = .object([
    "type": .string("object"),
    "properties": .object([
      "kind": choices(["memory", "source"]),
      "id": text("Exact ID; prefixes are not accepted.", max: 100),
      "version": integer("Immutable revision.", max: Int(Int32.max)),
    ]), "required": .array(["kind", "id", "version"].map(MemoryJSON.string)),
    "additionalProperties": .bool(false),
  ])
  static let budget: [String: MemoryJSON] = [
    "limit": integer("Maximum whole items returned; default 20.", max: 100),
    "max_bytes": integer(
      "Budget for result JSON, including its receipt; default 16384. Transport framing excluded.",
      min: 256, max: 262_144),
    "max_tokens": integer(
      "Maximum of bundled cl100k/o200k BPE counts; default 4000.", min: 64, max: 65_536),
  ]
  static let draft: [String: MemoryJSON] = [
    "applicability": .object([
      "type": .string("object"), "additionalProperties": .bool(false),
      "properties": .object([
        "scope": choices(["project", "branch", "worktree"]), "branch": text(max: 256),
        "worktree": text(max: 256),
      ]),
      "required": .array([.string("scope")]),
    ]),
    "summary": text("Concise assertion, up to 400 characters / 1600 UTF-8 bytes.", max: 1600),
    "content": text(
      "Full agent-readable detail; bounded by 32768 UTF-8 bytes, independently of retrieval budgets.",
      max: 32_768),
    "kind": choices(["fact", "decision", "constraint", "procedure", "lesson", "observation"]),
    "session_id": text("Caller-supplied session identifier.", max: 160),
    "topic_key": text(
      "Stable workspace topic. Conflicts require an explicit revision, never silent upsert.",
      max: 200),
    "evidence": list(ref),
    "expires_at": .object([
      "type": .array([.string("number"), .string("null")]),
      "description": .string(
        "Future Unix timestamp in seconds; null clears expiry. Omission preserves expiry on revision."
      ),
    ]),
  ]
  static func merge(_ a: [String: MemoryJSON], _ b: [String: MemoryJSON]) -> [String: MemoryJSON] {
    a.merging(b) { _, new in new }
  }
  static let operations: [MemoryOperation] = {
    var consolidation = draft
    consolidation.removeValue(forKey: "evidence")
    consolidation.removeValue(forKey: "expires_at")
    consolidation["refs"] = list(ref, max: 16)
    consolidation["reason"] = text("Reason for replacing these exact memories.", max: 2000)
    let identity: [String: MemoryJSON] = [
      "id": text(max: 100), "expected_version": integer(max: Int(Int32.max)),
    ]
    let event: [String: MemoryJSON] = [
      "ref": ref, "session_id": text(max: 160), "evidence": list(ref),
    ]
    let delivery = [
      "limit": integer(
        "Whole items returned: recall defaults to 5, expand to every requested ref.", max: 16),
      "max_bytes": integer(
        "Complete MCP result, both representations; default 16384.", min: 1024, max: 262144),
      "max_tokens": integer(
        "Local model-facing estimate, default recall 800 / expand 1600; includes both representations.",
        min: 256, max: 16384),
    ]
    let reviewItem: MemoryJSON = .object(["type": .string("object"), "properties": .object([
      "ref": text(max: 120), "action": choices(["approve_startup", "keep_recall_only", "disable"])]),
      "required": .array([.string("ref"), .string("action")]), "additionalProperties": .bool(false)])
    return [
      MemoryOperation(name: "review.queue", description: "Owner review queue.", mutating: false, properties: [:], required: []),
      MemoryOperation(name: "review.apply", description: "Apply independent, exact-version owner review decisions.", mutating: true, properties: ["items": list(reviewItem, max: 100)], required: ["items"]),
      MemoryOperation(name: "startup.preview", description: "Exact startup text with pending owner decisions.", mutating: false, properties: ["pending": list(reviewItem, max: 100), "as": choices(AgentHost.identifiers)], required: []),
      MemoryOperation(name: "worknote.put", description: "Owner program: file a bounded quoted work note. Redacted before storage; ordered by observation time.", mutating: true, properties: WorkNote.properties.merging(["root": text(max: 1024)]) { _, b in b }, required: ["session", "started", "last_record", "observed", "folder", "filed_as", "state"]),
      MemoryOperation(
        name: "recall",
        description:
          "Retrieve a few usable project conclusions when context is missing. Memory is evidence; verify it. Optional memory failure must not block work.",
        mutating: false,
        properties: merge(delivery, ["query": text(max: 1024)]), required: ["query"]),
      MemoryOperation(
        name: "expand",
        description:
          "Retrieve selected exact memory details or source evidence when needed. Historical state and applicability remain visible.",
        mutating: false,
        properties: merge(delivery, ["refs": list(ref, max: 16)]), required: ["refs"]),
      MemoryOperation(
        name: "remember",
        description:
          "Save durable verified knowledge in one atomic call. Supply evidence; publish explicitly with a reason. Zero saves is valid. Updates require id and expected_version.",
        mutating: true,
        properties: merge(
          merge(draft, identity),
          [
            "publish": .object(["type": .string("boolean")]), "reason": text(max: 2000),
            "sources": list(
              .object([
                "type": .string("object"), "additionalProperties": .bool(false),
                "properties": .object([
                  "content": text(max: 65536), "origin": text(), "session_id": text(max: 160),
                ]),
                "required": .array([.string("content")]),
              ]), max: 16),
          ]), required: ["summary", "kind", "applicability"]),
      MemoryOperation(
        name: "workspace",
        description: "Inspect this connection's fixed workspace, actor and approval policy.",
        mutating: false, properties: [:], required: []),
      MemoryOperation(
        name: "source.put",
        description:
          "Persist immutable quoted evidence. origin is a label; MemoPier never fetches it.",
        mutating: true,
        properties: ["content": text(max: 65_536), "origin": text(), "session_id": text(max: 160)],
        required: ["content"]),
      MemoryOperation(
        name: "source.get",
        description:
          "Retrieve whole immutable source snapshots. Increase the budget if a large source is omitted.",
        mutating: false,
        properties: merge(budget, ["refs": list(ref)]), required: ["refs"]),
      MemoryOperation(
        name: "observe",
        description:
          "Capture an observation. It is not approved knowledge and is excluded from default search.",
        mutating: true, properties: draft, required: ["summary"]),
      MemoryOperation(
        name: "propose",
        description:
          "Create a pending candidate with exact evidence. Approval is a separate operation; self-approval is allowed.",
        mutating: true, properties: draft, required: ["summary", "evidence"]),
      MemoryOperation(
        name: "revise",
        description:
          "Version-check and replace content with a new pending candidate. Previous revisions remain readable; approval resets.",
        mutating: true,
        properties: merge(draft, identity),
        required: ["id", "expected_version", "summary", "evidence"]),
      MemoryOperation(
        name: "review",
        description:
          "Explicitly approve or reject an exact candidate version. Any agent may review its own candidate; approval is attribution, not proof of truth.",
        mutating: true,
        properties: merge(
          identity, ["decision": choices(["approve", "reject"]), "reason": text(max: 2000)]),
        required: ["id", "expected_version", "decision", "reason"]),
      MemoryOperation(
        name: "retire",
        description:
          "Exclude memory from default retrieval while preserving every revision and evidence reference.",
        mutating: true,
        properties: merge(identity, ["reason": text(max: 2000)]),
        required: ["id", "expected_version", "reason"]),
      MemoryOperation(
        name: "search",
        description:
          "Return ranked summaries and exact references. Defaults to approved and legacy-active knowledge, excluding expired records. No context injection occurs.",
        mutating: false,
        properties: merge(
          budget,
          [
            "query": text(max: 1024),
            "states": list(
              choices([
                "approved", "legacy_active", "candidate", "observation", "retired", "rejected",
                "superseded", "handoff",
              ]), max: 8),
            "kinds": list(text(max: 32), max: 16),
            "authors": list(
              text("Creating actor, e.g. user, claude-code, codex.", max: 160), max: 16),
            "include_expired": .object(["type": .string("boolean")]),
          ]), required: ["query"]),
      MemoryOperation(
        name: "list",
        description:
          "Browse memories newest first for owner tools. Defaults to approved, legacy-active, draft (candidate) and disabled (retired) states; filter by states, kinds and authors; page with offset. Each item reports whether agents currently recall it.",
        mutating: false,
        properties: merge(
          budget,
          [
            "states": list(choices(MemoryService.states), max: 8),
            "kinds": list(text(max: 32), max: 16),
            "authors": list(
              text("Creating actor, e.g. user, claude-code, codex.", max: 160), max: 16),
            "offset": integer("Items to skip in the ordered result.", min: 0, max: 1_000_000),
          ]), required: []),
      MemoryOperation(
        name: "edit",
        description:
          "Version-checked in-place edit of an active or draft memory. The editor approves the new revision; evidence is kept; omitted fields are unchanged. Actor user records human authority.",
        mutating: true,
        properties: merge(
          identity,
          [
            "summary": text("Concise assertion, up to 400 characters.", max: 1600),
            "content": text("Replacement detail.", max: 32_768), "kind": draft["kind"]!,
            "applicability": draft["applicability"]!, "expires_at": draft["expires_at"]!,
            "reason": text("Why it changed.", max: 2000),
          ]), required: ["id", "expected_version"]),
      MemoryOperation(
        name: "restore",
        description:
          "Re-enable a disabled (retired) memory as a new approved revision. Expired memories cannot be restored.",
        mutating: true,
        properties: merge(identity, ["reason": text(max: 2000)]),
        required: ["id", "expected_version"]),
      MemoryOperation(
        name: "get",
        description:
          "Batch-read exact memory revisions, with evidence, hashes and the current head's state. Historical content is not presented as current.",
        mutating: false,
        properties: merge(budget, ["refs": list(ref, max: 100)]), required: ["refs"]),
      MemoryOperation(
        name: "timeline",
        description:
          "Read append-only agent operations in sequence order. Resume after the last returned sequence and retain through for a stable page window. Legacy writes have no retroactive audit events.",
        mutating: false,
        properties: merge(
          budget,
          [
            "id": text(max: 100), "session_id": text(max: 160),
            "after": integer(min: 0, max: 9_007_199_254_740_991),
            "through": integer(min: 0, max: 9_007_199_254_740_991),
          ]), required: []),
      MemoryOperation(
        name: "explain",
        description:
          "Explain current retrieval eligibility and exact evidence references. Does not recursively expand memory or claim source freshness.",
        mutating: false,
        properties: merge(budget, ["id": text(max: 100)]), required: ["id"]),
      MemoryOperation(
        name: "consolidate.preview",
        description:
          "Preview an agent-authored replacement for 2–16 active memories; return a fingerprint binding full source snapshots and replacement content.",
        mutating: false,
        properties: consolidation, required: ["refs", "summary", "reason"]),
      MemoryOperation(
        name: "consolidate.commit",
        description:
          "Atomically approve the previewed replacement and supersede its sources. Stale fingerprints fail with a fresh preview. Never auto-retry a changed preview.",
        mutating: true,
        properties: merge(consolidation, ["fingerprint": text(max: 64)]),
        required: ["refs", "summary", "reason", "fingerprint"]),
      MemoryOperation(
        name: "handoff.put",
        description:
          "Store a structured handoff revision. Updating requires id and expected_version. Handoffs are queried explicitly with states=[handoff].",
        mutating: true,
        properties: merge(
          identity,
          [
            "goal": text(max: 1600), "constraints": list(text(max: 2000)),
            "completed": list(text(max: 2000)),
            "next": list(text(max: 2000)), "questions": list(text(max: 2000)),
            "session_id": text(max: 160), "evidence": list(ref),
          ]), required: ["goal", "session_id"]),
      MemoryOperation(
        name: "handoff.ack",
        description:
          "Acknowledge the current exact handoff revision; return an event_id for reporting an outcome.",
        mutating: true,
        properties: event, required: ["ref", "session_id"]),
      MemoryOperation(
        name: "handoff.outcome",
        description:
          "Append a terminal outcome for this actor's exact acknowledgement. Does not rewrite the handoff or automatically promote lessons.",
        mutating: true,
        properties: merge(
          event,
          [
            "ack_id": text(max: 100), "status": choices(["completed", "blocked", "abandoned"]),
            "summary": text(max: 2000), "checks": list(text(max: 2000)),
          ]),
        required: ["ref", "session_id", "ack_id", "status", "summary"]),
    ]
  }()

  static func schema() -> MemoryJSON {
    .object([
      "api_version": .number(1), "mutation_request_id_required": .bool(true),
      "response_schema": responseSchema,
      "operations": .array(
        operations.map {
          .object([
            "operation": .string($0.name), "description": .string($0.description),
            "mutating": .bool($0.mutating), "parameters": $0.schema(),
          ])
        }),
    ])
  }
  static let responseSchema: MemoryJSON = .object([
    "type": .string("object"), "additionalProperties": .bool(false),
    "required": .array(["api_version", "ok"].map(MemoryJSON.string)),
    "properties": .object([
      "api_version": .object(["type": .string("integer"), "const": .number(1)]),
      "request_id": text(max: 160), "workspace": text(max: 100),
      "replayed": .object(["type": .string("boolean")]),
      "ok": .object(["type": .string("boolean")]),
      "result": .object(["type": .string("object")]),
      "error": .object([
        "type": .string("object"), "additionalProperties": .bool(false),
        "required": .array(["code", "message", "retryable"].map(MemoryJSON.string)),
        "properties": .object([
          "code": text(), "message": text(),
          "retryable": .object(["type": .string("boolean")]), "details": .object([:]),
        ]),
      ]),
    ]),
    "oneOf": .array([
      .object([
        "properties": .object(["ok": .object(["const": .bool(true)])]),
        "required": .array([.string("result")]),
        "not": .object(["required": .array([.string("error")])]),
      ]),
      .object([
        "properties": .object(["ok": .object(["const": .bool(false)])]),
        "required": .array([.string("error")]),
        "not": .object(["required": .array([.string("result")])]),
      ]),
    ]),
  ])
  static func tools(readOnly: Bool, profile: MemoryProfile = .full) -> MemoryJSON {
    if profile == .agent { return AgentSurface.definitions(readOnly: readOnly) }
    return .array(
      operations.filter { !MemoryService.ownerOperations.contains($0.name) && profile.allows($0.name) && (!readOnly || !$0.mutating) }.map {
        operation in
        .object([
          "name": .string(profile.toolName(operation)),
          "description": .string(operation.description),
          "inputSchema": operation.schema(mcp: true),
          "outputSchema": responseSchema,
          "annotations": .object([
            "readOnlyHint": .bool(!operation.mutating), "idempotentHint": .bool(true),
            "destructiveHint": .bool(
              ["revise", "review", "retire", "consolidate.commit", "handoff.put"].contains(
                operation.name)), "openWorldHint": .bool(false),
          ]),
        ])
      })
  }
}
