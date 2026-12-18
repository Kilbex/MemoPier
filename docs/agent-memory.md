# Agent memory API, version 1

The full API uses version 1 and schema version 3. [Work notes](work-notes.md) add owner-only `worknote.put` and an optional agent `pickup` tool, separate from knowledge, search and startup approvals. The engine reads no transcript. Project exports contain only Project Memory and never include Work Notes, which are stored separately in the Mac-wide `worknotes.sqlite` database.

All quotes are screened before cuts, including provider-specific rules from pinned MIT gitleaks resources; saves/imports reject those shapes too. Local language recognition changes only `recall.query`'s description for known stores, with a cross-script retry line before the closing line when no strong match exists. Audit adds `query_script` and `store_language`; usage splits outcomes by script, preserving historical unmeasured counts. No translation or model is called. Included projects have short names, 1–16 letters/digits/`._-`, used in results, `remember.project` and startup text; inspect maps each to its full root.

MemoPier stores memory for AI consumption. The caller authors assertions, records evidence, makes review decisions, searches, and retrieves records. A separate consumer decides whether and how to inject results into context. The storage API has no model invocation, automatic summarization, transcript ingestion, instruction-file generation, or delivery hooks.

## Managed projects and compact agent profile

The [managed Project Memory contract](project-memory.md) adds explicit selected-root
storage, device-local enablement, worktree attachment, revocation, and Herdway's
management API. Use `--project PROJECT_ID --workspace SELECTED_OR_ATTACHED_ROOT`
for managed access. A managed root cannot silently use the global store.

`--profile agent` offers `recall`, `remember` and `expand` for enabled projects, with
compact schemas, string references (`mem_…@N`) and one plain-text result block; see
[the managed contract](project-memory.md#agent-interface). `--project auto` resolves
the enabled managed project from the working folder. Separately, Work Notes can enable `pickup` in eligible folders. Without either permission the tool list is empty. The
`full` profile keeps JSON results for every operation, including `recall`/`expand`
(budgeted over the complete MCP result) and the owner operations `list`, `edit` and
`restore`.

New optional applicability fields preserve old JSON compatibility. Search/recall
filter branch/worktree scopes; exact reads label them. Agents never gain management
capabilities through the full profile. Full and compact profiles share authorization.

## Transports and scope

`memopier memory --workspace ABSOLUTE_PATH --actor NAME` accepts one JSON request on stdin and writes one JSON response on stdout. `--input FILE` reads a bounded regular file instead. Requests are limited to 1 MiB. Exit codes are 0 for success, 3 for conflicts, and 1 for other failures; error responses are JSON too.

```json
{
  "operation": "search",
  "parameters": {"query": "build command", "limit": 5}
}
```

The response envelope contains `api_version`, optional `request_id`, resolved `workspace`, `ok`, and either `result` or `error`. A request ID containing a detected secret or hidden control is omitted from the response. An error contains `code`, `message`, `retryable`, and optional structured `details`. Retryable lock contention can be retried unchanged. Version/fingerprint conflicts require a new read and reconsideration, not automatic resubmission of changed arguments.

Run `memopier memory schema` for parameter and response schemas. Unknown operation parameters are rejected. Operations cannot override the workspace or actor selected at launch. IDs are exact, never abbreviated. Actor names are local attribution, not authentication or separate reviewer credentials. Any agent with write access may approve its own or another agent's candidate.

`memopier memory mcp --workspace ABSOLUTE_PATH --actor NAME` exposes the same operations over newline-delimited JSON-RPC stdio. It supports MCP protocol versions `2025-11-25` and `2025-06-18`, initialization, ping, tools/list, and tools/call. Tool names replace dots with underscores and add `memopier_`, for example `memopier_source_put`. Tool results include `structuredContent`, an equivalent text JSON block, and `isError`; discovery includes an output schema. Stdout contains protocol messages only. Oversized frames are drained before the next message.

A launcher can use:

```json
{
  "command": "/absolute/path/to/memopier",
  "args": ["memory", "mcp", "--workspace", "/absolute/path/to/project", "--actor", "coding-agent"]
}
```

`--read-only` removes mutation tools from discovery and refuses mutation calls. Managed stores additionally check device-local policy before opening or migrating and through every transaction; read audit events may still be appended. It protects memory content; opening a store can still initialize/migrate its schema and resolve repository identity. A connection pins its resolved workspace (and managed authorization generation) and releases the writer lock between calls. Another agent may open the store while that connection is idle.

## Lifecycle and exact references

| Operation | Resulting state | Default search |
| --- | --- | --- |
| `observe` | `observation` | Excluded |
| `propose` | `candidate`, with immutable evidence | Excluded |
| `revise` | New `candidate` revision; approval resets | Excluded |
| `review`, decision `approve` | New `approved` revision | Included while unexpired |
| `review`, decision `reject` | New `rejected` revision | Excluded |
| `retire` | New `retired` revision | Excluded |
| `consolidate.commit` | Approved replacement; sources `superseded` | Replacement included |
| `handoff.put` | `handoff` | Explicit handoff search only |

Approval is a recorded agent decision, not a claim that MemoPier independently verified truth. A candidate needs at least one exact source or memory reference. Observations may be captured without evidence. Retired, rejected, and superseded records remain readable but cannot be revised through `revise`; create a new evidence-backed candidate when reconsidering them.

An immutable reference has this shape:

```json
{"kind":"memory","id":"mem_01234567-89AB-CDEF-0123-456789ABCDEF","version":2}
```

Sources use `kind: "source"`, an ID starting `src_`, and version 1. `uri` strings such as `memory/mem_…@2` are identifiers, not URLs to fetch. `source.put` captures the supplied content and SHA-256; `origin` is an optional provenance label and is never dereferenced. Evidence must belong to the connection's workspace. No operation recursively expands evidence or assumes a source is still fresh.

`review`, `revise`, `retire`, and handoff updates require `expected_version`. A stale write returns `version_conflict` with the current reference and state and writes nothing. `review` always requires an explicit decision and reason. A source, memory revision, audit event, or completed retry receipt cannot be updated or deleted through the API or normal SQL updates.

Each mutation also requires `request_id` at the CLI request root, or in MCP tool arguments. Reuse that ID only for an identical retry by the same actor in the same workspace. An exact retry returns the stored result even after a process restart; different arguments return `idempotency_conflict`. The mutation, version history, indexes, audit, and retry receipt commit together. Errors do not consume the retry ID.

Draft fields additionally accept optional `applicability` (see the managed contract). Existing absent applicability retains workspace-wide meaning. Other draft fields are `summary`, optional `content`, `kind`, `session_id`, `topic_key`, `evidence`, and `expires_at`. Kinds are `fact`, `decision`, `constraint`, `procedure`, `lesson`, and `observation`. A summary is at most 400 characters and 1600 UTF-8 bytes; detail is at most 32768 UTF-8 bytes. A source can hold 65536 UTF-8 bytes. These storage limits are independent of retrieval budgets. Detected secrets are refused in actor names, mutation IDs, and mutation fields, including metadata; hidden controls are refused in text inputs.

`revise` replaces summary/detail/evidence; omitted detail becomes empty. It preserves the original author and, unless supplied, kind, session, topic, and expiry. Review attribution resets. `expires_at` is a future Unix timestamp; `null` clears it. `topic_key` identifies an active topic within the workspace: conflicts require an explicit revision, never a silent overwrite. Expiry alone does not release a topic key; revise or retire its record.

## Capture and read example

This Python example uses only the standard library and the CLI. It writes illustrative evidence; callers should supply evidence from their actual work.

```python
import json
import subprocess
import uuid

command = [".build/release/memopier", "memory",
           "--workspace", "/absolute/path/to/project", "--actor", "coding-agent"]

def call(operation, parameters, *, write=False):
    request = {"operation": operation, "parameters": parameters}
    if write:
        request["request_id"] = str(uuid.uuid4())
    # Retain this request, including request_id, if retrying an interrupted call.
    process = subprocess.run(command, input=json.dumps(request),
                             text=True, capture_output=True)
    response = json.loads(process.stdout)
    if not response["ok"]:
        raise RuntimeError(response["error"])
    return response["result"]

source = call("source.put", {
    "content": "The build guide specifies: swift test.",
    "origin": "build guide snapshot", "session_id": "session-1"
}, write=True)["ref"]
candidate = call("propose", {
    "summary": "Run swift test to validate this Swift package.",
    "kind": "procedure", "evidence": [source], "session_id": "session-1"
}, write=True)["ref"]
approved = call("review", {
    "id": candidate["id"], "expected_version": candidate["version"],
    "decision": "approve", "reason": "Checked against the captured build guide."
}, write=True)["ref"]
summaries = call("search", {"query": "validate Swift", "limit": 5})
details = call("get", {"refs": [approved]})
history = call("timeline", {"id": approved["id"]})
```

## Progressive retrieval and budgets

1. `search` returns summaries, exact references, lifecycle state, timestamps, audience/scope/authority, and lexical ranking metadata. It defaults to `approved` and `legacy_active` states. Legacy records keep their prior authority and are never relabelled as agent-approved. `states`, `kinds`, and `include_expired` narrow or explicitly broaden the query.
2. `get` batch-fetches exact revisions with full content, evidence, review attribution, hashes, and the current head's reference/state/expiry. `current.is_requested_revision` distinguishes historical content. `source.get` retrieves complete evidence snapshots.
3. `timeline` reads append-only operations by record or caller-supplied session, in ascending sequence order. `explain` reports current default-search eligibility and one level of evidence hashes/current states. It does not check filesystem or remote-source freshness.

Search uses SQLite FTS5 BM25, weighting summaries above detail. Query text is treated as terms rather than raw FTS syntax; terms are ORed. English words/identifiers and overlapping Han bigrams use the same deterministic projection at index and query time. This is lexical retrieval; no embedding service or semantic-recall claim is implied. BM25 scores are lower-is-better rankings, not confidence. `retrieval.query_terms` describes the query projection, not an exact match explanation.

Read operations returning `items` support:

| Parameter | Default | Allowed range |
| --- | --- | --- |
| `limit` | 20 whole items | 1–100 |
| `max_bytes` | 16384 | 256–262144 |
| `max_tokens` | 4000 | 64–65536 |

Budgets cover the compact, sorted-key result JSON **including its receipt**. The CLI response envelope and MCP framing/text copy are excluded. A consumer constructing a context must account for its own serialization and framing separately. Token counts use the maximum of bundled cl100k/o200k BPE counters, with a conservative byte bound for unusually large tokenizer chunks; these are not vendor-independent exact context counts.

Items are never truncated to fit. The receipt reports candidate and returned counts, plus omissions by item limit, byte budget, and token budget. Oversized items can be skipped so smaller later items fit; `timeline` instead stops at the first item that cannot fit, preserving resumable order. An item that exceeds both byte and token budgets is counted once under the byte budget. `budget_too_small` means the result receipt cannot fit. Increase the appropriate budget to retrieve an omitted record; storage is unchanged.

`budget.result_bytes` measures the entire compact result. `result_tokens` is reported when its self-inclusive count converges. In the rare case where changing that numeric field changes BPE segmentation cyclically, it is omitted and `token_count_unstable: true` is returned. The final result is still measured and must fit **both** limits.

Search and timeline inspect at most 500 candidates per response, after workspace/state filters. `candidate_window_exhausted: true` means more candidates exist; receipt counts cover only that window. Narrow a search to inspect beyond its ranked window. Timeline pagination uses `after` equal to the last returned `sequence` and preserves the first page's `through`. This excludes later insertions. If no item fits, increase the budget without advancing `after`. Schema-1 and legacy command writes have no retroactive agent audit events.

## Consolidation

`consolidate.preview` takes 2–16 distinct approved or legacy-active memory references, a replacement `summary`, optional `content`/`kind`/`topic_key`/`session_id`, and a `reason`. The caller authors the replacement; MemoPier does not call a model. The preview returns current source references, the proposed replacement, a fingerprint, and `sources_changed` when supplied revisions are stale. The replacement has `persisted: false` and `state_after_commit: "approved"`; its prospective reference cannot be fetched until commit. Timestamps and the stored record hash are assigned at commit, not invented in the preview. Identical previews of unchanged sources are stable.

After considering the preview, call `consolidate.commit` with the same proposal, current references, fingerprint, and a new mutation `request_id`. One transaction creates the explicitly approved replacement, supersedes all sources, preserves their previous versions, appends audit events, and records the retry result. The committing actor is the reviewer. Evidence on the replacement points to exact source revisions; source heads point back through `superseded_by`.

The fingerprint binds workspace, actor, full source snapshots (including provenance), and all replacement proposal fields. Source order does not matter. Any changed content/provenance/version or changed proposal causes a conflict; where sources remain eligible the conflict includes a fresh preview. An inconsistent head that differs from its immutable revision cannot be cited by a commit, even after re-previewing. No partial supersession is retained after a failed write.

## Handoffs and outcomes

`handoff.put` stores `goal`, `constraints`, `completed`, `next`, and `questions`, with required `session_id` and optional exact `evidence`. Updating requires `id` and `expected_version`. The goal has the summary bounds; each array holds at most 32 entries of 2000 UTF-8 bytes each, with a 32768-byte total structured payload limit. Handoffs appear only in explicit `states: ["handoff"]` searches.

`handoff.ack` requires the current exact `ref` and a receiver `session_id`; it returns `event_id`. `handoff.outcome` references that `ref` and `ack_id`, with `status` (`completed`, `blocked`, or `abandoned`), `summary`, optional `checks`, and evidence. Only the acknowledging actor may record the outcome; each acknowledgement has one terminal outcome. An already acknowledged historical revision can receive its outcome after the handoff advances. A new acknowledgement of an obsolete revision is refused.

Outcomes append evidence and attribution. They do not change the handoff, automatically create lessons, or decide context delivery. An agent can explicitly propose a lesson citing the relevant handoff revision and captured source evidence.

## Identity, persistence, and compatibility

In standalone mode, the workspace is resolved from the launch path, with nested Git repositories kept separate. Managed mode uses the selected boundary and explicit attachments described above. A private UUID binding in `<git-common-dir>/memopier-identity.json` survives path/remote changes and is shared by worktrees. Atomic exclusive publication preserves the first complete binding during concurrent creation. Existing bindings are validated against recorded filesystem identities or compatible history/origin; corrupt or contradictory bindings fail without replacing them. This binding is local metadata, not a committed project file or an authentication credential. Non-Git folders continue to use existing path identity and explicit linking.

The SQLite schema upgrades from 1 or 2 to 3 transactionally, preserving old canonical JSON and rebuilding the lexical index. Earlier MemoPier versions cannot open the upgraded store. Content and metadata are checked as original text so JSON escaping cannot conceal detected secrets. Older unsafe records and sources are excluded from API retrieval; detected secrets in older audit events are redacted and marked with `redacted: true`. The original values remain in the append-only database history. New tables hold evidence snapshots, the lexical index, audit events, and mutation receipts. SQL triggers protect immutable versions and logs. A process holds the existing exclusive store lock only while handling an operation. The API is local and serializes writes; clients should honor `retryable` contention responses.

Legacy setup/rescue/hook commands remain available for existing installations, with their original review and recovery contracts. They are not called by this API. Their older delivery budgets and immutable payload files are separate from memory storage, retrieval budgets, and structured handoffs described here.

Legacy imports continue to refresh ordinary imported records when source files change. Explicitly revising, retiring, or consolidating an imported record stops automatic refreshes of that record. Later imports preserve its content, version, review state, and supersession links. Capture later source-file changes as new evidence when reconsidering that knowledge.


## Next-stage behavior (10 November 2026)

- Every MCP process has a local `inst_` identity. Initialize, delivered briefs, actual returned references, ranker version and timings are counted. `project activity` pages owner-visible events; `project usage --days 14` reports measured outcomes and treats older calls as unmeasured. `--exclude-client NAME` excludes probes. The historical numeric `saves` key remains compatible; detailed save breakdowns are under `save_activity`.
- Agent recall defaults to `lex2`: strong matches first, with one explicitly weak match only when fewer than three are strong. Dates and a remember nudge make absent answers visible. `memory mcp --ranker lex1` retains the comparison path. No embeddings or model are added.
- Device-local direct includes let an enabled parent read up to eight explicitly selected projects. Each member's switch and identity are checked on every frame. Results name their project; `remember(project: ...)` routes a save, and `replaces` locates its store. Includes do not transitively widen access.
- `project import-claude --recall-only` publishes attributed notes for recall without granting startup approval. `project follow-claude` is off by default and records explicit folder grants. Only `project sync-claude` reads those folders; Herdway invokes that command's shared engine API on its owner-controlled schedule. MCP and startup hooks never read vendor files. Sync is idempotent, supports dry runs and preserves local edits and owner approvals.
- Owner JSON operations `review.queue`, `review.apply` and `startup.preview` provide exact-version batches, keep-for-recall decisions and a bounded startup preview. They add no agent tools. Pending previews project the post-approval references; stale items fail independently.
