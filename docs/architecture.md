# MemoPier architecture

## Standalone entry points

The `memopier` CLI routes owner commands and the workspace-bound `agent` bridge through MemoPierKit. `init` uses read-only detection and reviewed configuration plans. Every settings write compares the proposal against the current bytes and records an Undo journal. `doctor` inspects stores through private snapshots. Its optional MCP probe can only initialize and list tools. `demo` uses disposable data and real MCP child processes.

The separate `memopier-writer` executable owns vendor transcript access. Its hook process passes a bounded event to a detached worker. Optional watch mode checks for missed sessions. Both modes recheck the project identity, Work Notes policy and live writer lease before committing. Herdway takes priority. [Work Notes](work-notes.md) live outside the knowledge index.

MemoPierWire provides shared resource lookup for both executables, including relocated bundles. The loader checks the exact bytes of the bundled secret rules before it compiles them. If a rule set is missing or altered, setup and capture stop and optional hooks omit context. Run `memopier verify-resources` after installation. Stable launcher paths in agent settings survive a Homebrew upgrade.

## Agent memory storage and retrieval

The current product boundary is memory for AI agents. `MemoryService` owns workspace-scoped storage, evidence, explicit approval, retrieval, atomic consolidation, and structured handoffs. The agent profile returns usage guidance and a bounded owner-approved digest in MCP initialization. For Codex, a separately installed SessionStart hook asks `memory brief` for the same context; hook installation is an explicit, reversible owner operation. The service never reads transcripts or edits native memory as part of retrieval. The [versioned API guide](agent-memory.md) describes all operations and budget semantics.

```mermaid
flowchart LR
    Agent[AI agent] --> CLI[JSON CLI]
    Agent --> MCP[MCP stdio tools]
    CLI --> Connection[Fixed workspace and actor]
    MCP --> Connection
    Connection --> Identity[Persistent Git identity]
    Connection --> Service[MemoryService]
    Service <--> Store[SQLite records and immutable revisions]
    Service <--> Evidence[Immutable evidence snapshots]
    Service <--> Search[Workspace-filtered FTS5]
    Service --> Audit[Append-only audit and retry receipts]
    Service --> Results[Structured bounded results]
    Results --> Agent
```

`MemoryContracts` supplies parameter schemas and MCP tool descriptions; `MemoryTransport` implements JSON envelopes and bounded stdio frames. Every mutation has a durable request ID. One outer SQLite transaction encloses its nested record writes, search updates, audit, and retry result. Database savepoints preserve existing `Store.save` callers while enabling atomic consolidation. Connections release the store lock between requests.

Schema 2 added `memory_sources`, `memory_search`, `memory_audit`, and `memory_requests`, plus immutability triggers on those history tables and `versions`. Schema 3 rebuilds the memory index using unescaped content and metadata for safety checks. Migration preserves record/version JSON. New record fields are optional for backward decoding. The new search index covers explicitly selectable lifecycle states; existing search indexes remain for legacy commands.

Agents may publish their own candidates for recall, with exact-version checks and a recorded reason. Agent publication does not make a memory eligible for the startup digest. Only current revisions with `reviewedBy == user` enter it, with author and approver shown. An agent revision removes that owner approval. Approval does not confer instruction authority on content. A revision returns knowledge to candidate state. Consolidation fingerprints bind complete source snapshots and the caller-authored replacement; the commit atomically creates the approved replacement and supersedes sources. Inconsistent heads cannot be substituted for immutable evidence.

Retrieval uses summaries first, then exact revisions, then timeline/evidence reads. Whole records fit independently bounded byte and tokenizer budgets, with explicit omission counts. Timeline cursors preserve a fixed upper sequence. Handoffs, acknowledgements, and terminal outcomes remain versioned storage objects/events; no delivery decision follows from storing or acknowledging them.

Private Git common-directory bindings use fsync and exclusive link publication, with filesystem/history checks before reusing an identity. Bindings do not alter tracked repository content. Non-Git identity and existing recovery remain compatible.

Managed storage lives outside tracked source: `<git-common-dir>/memopier/root/`, separate relative-boundary namespaces for monorepo subprojects, and `.memopier/` for non-Git roots. Linked worktrees share their canonical store by private Git common-directory identity. Clones, nested repositories and unrelated subprojects do not inherit access. `memory_audit` records local recall queries (secret-redacted), actual returned/matched counts and limits. Herdway displays a bounded 14-day activity report; these counts do not establish relevance or benefit.

## Historical recovery and delivery architecture (0.1/0.2)

The sections below describe retained compatibility code. They are not called by the memory API; delivery features and their qualification gates are outside the current storage/retrieval work.

The package builds `MemoPierKit`, `memopier`, and `memopier-hook`. `MemoPierWire` shares Codable contracts and input hygiene. The hook links Foundation, CryptoKit and Darwin, without SQLite, tokenizers, transcript parsers, network access, or a model dependency.

```mermaid
flowchart LR
    Vendor[Vendor hook event] --> Hook[memopier-hook]
    Payload[Precomputed payload and path map] --> Hook
    Hook --> Context[Bounded additionalContext]
    Hook --> Events[Append-only JSONL]
    Hook -->|detached| Builder[memopier build]
    Events --> Builder
    Notes[Read-only notes and transcript tails] --> Builder
    Builder <--> Store[SQLite WAL and record versions]
    Builder --> Payload
    Hook -->|PreCompact deadline| Checkpoint[memopier checkpoint]
    Notes --> Checkpoint
    Checkpoint --> Payload
```

## Storage

`MEMOPIER_HOME` and `MEMOPIER_DATA` are fixture overrides. Normal data lives in `~/Library/Application Support/MemoPier/`.

| Relative path | Purpose |
| --- | --- |
| `memopier.sqlite`, `store.lock` | Single writer; records, immutable versions, aliases, checkouts, review, FTS |
| `events/YYYY-MM-DD.jsonl` | Hook receipts and explicit captures, ingested idempotently by UUID |
| `events/sessions/` | Bounded-tail session state; each receipt propagates delivery flags |
| `payloads/paths.json` | Canonical checkout map; longest path prefix wins |
| `payloads/<workspace>/<vendor>.json` | Ranked whole sections, precomputed tokens and predicates |
| `payloads/versions/` | Immutable payloads for historical explain |
| `handoffs/<workspace>/`, `handoffs/versions/` | Current packets/checkpoints and immutable checkpoint versions |
| `mirror/<workspace>/INDEX.md` | Read-only human-record view |
| `journal/`, `installation/` | External-write plans, original bytes, hook ownership |
| `review-decisions/`, `identity-decisions/` | Reversible internal decisions |

External writes use preview, expected hashes, temporary-file fsync/rename, and a journal written first. A killed process can leave a prepared/partial group; undo checks every path before restoring any. There is no cross-file atomic filesystem transaction. Concurrent third-party edits cause refusal. SQLite record updates use transactional version compare-and-set; SQL triggers reject event UPDATE/DELETE. Builders debounce through a build lock and dirty flag. A later build recovers logged captures after a failed builder.

## Identity and delivery

Identity uses the complete Git root-commit set with a compatible origin, or a shared worktree common directory. Known paths are revalidated. Nested repositories are separate; an unknown nested `.git` prevents parent-context leakage. Non-Git folders use canonical paths, with move links requiring review. Identity decisions can be undone. Workspaces start private.

Discovery reads Claude metadata/transcript heads and a copied Codex database/WAL snapshot. It never reverses lossy folder encoding. Git commands are bounded, noninteractive, read-only, and disable lazy fetching. Name/origin matches are suggestions; moved folders require explicit mappings or reviewed aliases. Unmounted and unmapped sources remain counted.

Imports retain source path/hash/time, index line, and Unicode findings. Identical imports create no versions. Snapshots expire after 14 days; older revisions become superseded. Secrets are withheld; Claude mechanics stay Claude-only. Native/instruction deduplication is per checkout. Private workspace evidence cannot become global candidates.

The hook accepts at most 1 MiB of input and evaluates at most 50 filesystem checks. Failures exit zero with empty output and never make permission decisions. Normal events target 10 ms. PreCompact has a 300 ms target, with a 285 ms child wait allowance. Installation launches the copied CLI once before installing hooks, moving macOS first-launch overhead out of that deadline.

The builder takes the maximum of bundled `cl100k_base` and `o200k_base` BPE counts. Large pre-token chunks use a conservative byte bound to bound CPU work. Checkpoints use the byte bound directly. These are not claims about Claude's proprietary tokenizer. Framing, footer, and withheld-summary space are reserved before whole sections are selected.

Unchanged resumes avoid reinjection. A prompt can receive late context once an unknown workspace's payload is ready. Handoffs cross vendors within a workspace; checkpoints belong to a vendor/session chain. Explicit captures sync to the event log before acknowledgement. Broader-scope captures create review items.

## Reuse and boundaries

Herdway source snapshots retain paths and commit provenance in [the manifest](../Sources/HerdwayShared/provenance.json). The package compiles Foundation-only front-matter/TOML/JSON/diff utilities. Snapshots coupled to app models remain references; MemoPier independently implements the journal, SQLite adapter, and bounded reader contracts. Hand-off rules adapt `Herdway/App/HandoffNote.swift` at the same commit. No Herdway UI code is linked.

MCP memory tools and agent-proposed records were outside 0.1 and are now implemented by the separate API above. Semantic retrieval, model-driven consolidation, FSEvents invalidation and SSH identities remain outside the current retrieval scope. Herdway supplies the opt-in memory UI. There is no launchd service. Repeat detection is batch-only. Historical release gates remain explicit in the ledger.
