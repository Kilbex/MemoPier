# Managed Project Memory contract

Managed mode is explicit. The selected Project root, including a monorepo
subdirectory, owns a private store under the Git common directory: `memopier/root/memopier.sqlite` for the repository root, `memopier/<SHA256(relative-boundary)>/memopier.sqlite` for subprojects. Non-Git roots use `.memopier/memopier.sqlite`. Git clean and source/resource discovery cannot reach Git metadata stores. SQLite is authoritative;
there is no writable Markdown mirror. Storage, lexical retrieval, lifecycle and
policy are in MemoPierKit. Host adapters supply launch configuration and usage
guidance; Herdway can consume the interfaces below without hosting a long-lived UI.

## Management interface

Development CLI (JSON `MemoryResponse` on stdout, nonzero exit on failure):

```sh
memopier project register --path /absolute/selected/root
# Use result.id from registration; registration leaves the project disabled.
memopier project enable --project PROJECT_ID
memopier project inspect --project PROJECT_ID
memopier project disable --project PROJECT_ID
memopier project attach --project PROJECT_ID --path /absolute/worktree/subproject
memopier project rebind --project PROJECT_ID --path /absolute/moved/root
# Intentional replacement by a copy, with the previous binding invalidated:
memopier project rebind --project PROJECT_ID --path /absolute/copied/root --adopt
memopier project import-claude --project PROJECT_ID [--path CLAUDE_MEMORY_FOLDER] [--draft | --recall-only]
memopier project agents --project PROJECT_ID
```

Paths may be any absolute spelling (symlinks, `/private` aliases); bindings store the
canonical path. Enabling or disabling a project that is already in that state changes
nothing, so connected agents keep working. Bindings record durable identities (volume
UUID, inode and birth time). Darwin's device numbers change when external volumes mount
in a different order, which previously forced a rebind after a reboot or replug. Identities from the earlier device-number form are
re-expressed one at a time, the first time each still matches its folder; a folder that
is unavailable at that moment keeps its old identity until it returns. Worktree-scoped
memories saved with the old form still apply.

`inspect` without an ID lists registrations. Herdway can instead use the public
Swift API: `ProjectManager(locations:)`, `register(root:)`,
`setEnabled(_:enabled:)`, `inspect(_:)`, `attach(_:path:)`, and
`rebind(_:root:adoptCopy:)`. `ManagedProject` returns ID, selected root, enablement,
initialization, bindings (path/filesystem/Git-common-directory identity), store
identity and authorization generation. Inspection adds canonical store path,
availability, binding status, schema number/compatibility, ingestion exclusions,
and the last 20 attributable read/write audit entries (actor, operation, time).
Activity is evidence of an API operation, never proof that a model used it well.

The control registry is
`<MEMOPIER_HOME or home>/Library/Application Support/MemoPierControl/projects.json`.
It is separate from portable project data and from `MEMOPIER_DATA`. Changing the
legacy data location never redirects managed storage. Registrations survive helper
and Herdway restarts. The registry and portable files must agree; absent, corrupt,
disabled, mismatched or changed identity fails closed. An ordinary MCP tool cannot
register, enable, attach or rebind. Management is a local trusted API, not an
actor-name-based authentication system.

Registration refuses an existing unowned directory, even an empty one, and never
overwrites its contents. A disabled pending registration is persisted before
portable files are created; repeating register resumes only that recorded intent
and refuses foreign contents. Enablement initializes the database only for that
pending owned store. Once initialized, a missing database is an error, never a
new empty store or legacy fallback. Missing store restoration/import from another
device is not automated in this iteration.

A same-volume move preserves filesystem identity but still needs explicit rebind.
A copy has different identity and requires `adoptCopy` on an existing local
registration; the old root is invalidated. Rebind leaves the Project disabled,
drops prior worktree attachments, and requires enablement again. Neither names,
Git remotes nor copied manifests establish identity. Cross-volume moves appear as
copies and require the same explicit adoption. Unrelated same-name repositories
remain independent. Nested selected roots have separate stores.

Linked worktrees resolve automatically by Git common-directory identity at the same relative selected boundary. Attach remains an optional explicit binding and only accepts a different worktree of the same Git common directory and
the same relative monorepo subdirectory. It stores no database there. Git metadata ownership markers prevent legacy fallback, including in linked worktrees, even if the local registry is unavailable. Only the canonical selected root owns the
store. Re-attaching an existing binding is refused; inspect before changing it.

Registration adds exact local Git exclude rules; tracked memory artifacts cause
registration/enablement/access to fail. Ignore rules do not untrack files. The
owner must review and explicitly untrack them (for example, `git rm --cached -r
-- Herdway/Memory` after verifying the intended index changes). MemoPier never
runs that removal. The importer and discovery scanner exclude memory artifact
paths. Herdway and other indexers must honor `ingestion_exclusions`; MemoPier does
not control arbitrary external filesystem readers.

## Revocation boundary

A device-local, cross-process policy lock serializes managed requests and
management changes. The request holds it through SQLite commit and stdout
delivery. Low-level managed database operations and retained services recheck
policy at transaction boundaries, including immutable reads and retry receipts.
No memory-result cache bypasses this check. Idle MCP servers hold no policy or
store lock; only immutable tokenizer tables remain cached.

Requests and management changes queue behind the device policy lock for up to five
seconds (`ProjectManager.lockWait`) instead of failing; agents do not retry, and before
this change 15 of 18 parallel recalls failed. If the wait expires, disable returns a
retryable conflict and has **not completed**. Herdway must retry until it receives success. An operation
already admitted may finish and transmit before that success. Once disable
succeeds, pending/new requests, direct references, old connections and lost-response
retries fail. Re-enabling changes the authorization generation; old connections
must reconnect. Already transmitted context cannot be recalled. This is managed
MemoPier enforcement, not an OS sandbox against arbitrary same-user file access.

Legacy identity routing refuses managed roots, and legacy hooks never deliver
cached global payloads or capture managed-project events. Direct legacy
`MEMOPIER_DATA=.../Herdway/Memory` opens and destructive purge are refused.
Standalone stores outside managed boundaries retain their existing behavior.
Disable, memory retirement and data deletion are distinct: disable retains all
data; retire retains all history; managed deletion is deliberately not exposed.

## Agent interface

Recommended: one agent-wide entry per host, resolving the project from the folder the
session runs in (see [host adapters](host-adapters.md)):

```sh
memopier memory mcp --project auto --actor claude-code --profile agent
# Pinned alternative for a single project:
memopier memory mcp --project PROJECT_ID --workspace /absolute/selected/or/attached/root \
  --actor codex --profile agent
```

`--project auto` binds once per connection to the most specific registered binding
(selected root or attached worktree) that contains the working folder (or
`--workspace`), provided the folder belongs to the same Git work tree as that binding. A linked worktree, including one under `.claude/worktrees/`, resolves the same project automatically. A nested repository or submodule has a different Git common-directory identity and stays unbound. If
the project is disabled or nothing matches, the server offers no knowledge tools and never opens a fallback store. The independent Work Notes policy can still permit `pickup` in an eligible folder. A nested registered root that is
disabled is not replaced by its enabled parent. Enabling a project affects
sessions started afterwards. The selected root and actor are pinned at binding;
requests revalidate it; tool arguments cannot redirect storage or scope.

The `agent` profile exposes three tools with compact schemas and plain-text results, plus optional `pickup` when work notes are on in a readable source.
References are strings, `mem_<id>@<version>` (new IDs carry 64 random bits as 16 hex
digits). Hosts forward one result representation to the model, so the profile returns
a single text block, without `structuredContent` or an output schema.

| Tool | Arguments | Result |
| --- | --- | --- |
| `recall` | `query`, optional `limit` (1–8, default 5) | One line per memory: reference, kind, author, approver when different, branch/worktree limit, expiry; then the assertion. Memories containing every query term rank first. |
| `expand` | `refs` (up to 16 strings), optional `max_tokens` (256–16384, default 1600) | Every requested reference that fits the budget: details, current-revision notes, evidence snapshots inline (600 characters each, marked when longer) |
| `remember` | `summary`, `kind`, `evidence`; optional `details`, `scope`, `replaces`, `draft` | "Saved/Revised/Already remembered …" with the reference |

`remember` maps onto the full `remember` contract in one transaction: the evidence
string becomes an immutable source snapshot captured by the caller, the memory is
published (approved by the caller) unless `draft` is true, and `replaces` supplies the
CAS id and expected version. A revision changes what it names and keeps the rest: the
stored scope, the details unless `details` is given, and the earlier evidence with the new
snapshot appended. A published memory cannot be revised into a draft.
No retry key is needed: an exact repeat (by any agent) is recognised as a duplicate,
and an optional `request_id` still replays an identical earlier request. Errors are
text that names what to do, for example the current reference to pass as `replaces`.
`--read-only` omits `remember`. The `full` profile (default) keeps every operation with
`memopier_*` names and JSON results. Both profiles enforce managed policy.

Session start: when bound, MCP `initialize` returns the usage guidance plus an owner-approved digest of
up to three constraints and the newest owner-approved conclusions (at most 1,200 characters, under
Claude Code's 2,048-character instruction cap). Agent-published memories remain recall-only until the owner approves the exact revision. Attribution is shown in every digest line. Untouched bulk imports rank by source modification time rather than identical import timestamps. The digest is deterministic for
unchanged memory; `--no-digest` omits it. Codex 0.167.0 shows the first 250 instruction characters in its namespace; the digest also arrives
from `memopier memory brief --project auto --actor codex --format codex-hook` in a
SessionStart hook; it reads the event's `cwd`, always prints Codex's required
`hookSpecificOutput` shape and exits 0. Each bound `initialize` records the actor,
client name/version and time in the device-local `connections.json`.

The full-API `remember` keeps its JSON contract:

```json
{
  "operation": "remember",
  "request_id": "stable-unique-operation-id",
  "parameters": {
    "summary": "Run swift test from the package root before release.",
    "kind": "procedure",
    "applicability": {"scope": "project"},
    "sources": [{"content": "The verified build guide says: swift test.", "origin": "build guide snapshot"}],
    "publish": true,
    "reason": "Checked the supplied guide and successful local test run."
  }
}
```

It accepts draft fields, required kind and applicability, supplied `sources`
(content/origin/session_id, at most 16), exact `evidence` refs (32 entries in total),
`id` plus `expected_version` for updates, and `publish` plus `reason`. The transaction
includes sources, revisions, events, indexes and the durable request receipt; failure
leaves none of them. The receipt has `ref`, `state`, `retrieval_eligible`, `approval`
and `outcome` (created/updated/duplicate); an identical retry returns it unchanged.

Duplicate comparison is exact and project/applicability-local over assertion, detail,
kind, topic, expiry, evidence and publication. Attribution is additional provenance.
The same assertion with different evidence or metadata requires an explicit update.
Retired, rejected and expired duplicates are never reactivated, and an owner's edit
makes repeats of the replaced wording a conflict that names the edited revision.

Applicability is `{scope:"project"}`, `{scope:"branch",branch:"…"}` or
`{scope:"worktree",worktree:"…"}`. An omitted branch/worktree value is resolved from
the connection path and fails rather than broadening. Worktree identities use
`Wire.persistentIdentity` (volume UUID, inode, birth time). Recall and search filter
applicability before ranking; `expand` shows the stored scope. Local memory evidence
cannot publish a broader applicability; consolidation keeps it identical.

Full-profile `recall`/`expand` keep JSON results and budget the complete MCP result
(both copies). Their fixed envelope now fits the 256-token minimum for any workspace
identifier; it previously used 253 tokens and failed intermittently.

## Owner operations (Herdway's Memories panel)

Use a `full`-profile connection with actor `user`. Content the user creates or edits
carries `human` authority and `user_approved` attribution.

| Operation | Behaviour |
| --- | --- |
| `list` | Newest first; default states approved, legacy-active, candidate (draft) and retired (disabled); filters `states`, `kinds`, `authors`; contiguous pages via `offset`/`next_offset` (an item that does not fit ends the page); `total`; per item `author`, `reviewer`, `approval`, `recalled` |
| `search` | Adds an `authors` filter |
| `edit` | CAS on `expected_version`; changes summary, content, kind, applicability or expiry; the editor approves the new revision; evidence is kept; a draft becomes approved |
| `retire` / `restore` | Disable and re-enable; both are new revisions; only a memory that was published before it was disabled can be restored, and expired memories cannot |
| `importClaudeMemory` | Imports Claude Code auto-memory topic files (see below) |

Claude Code keys auto-memory by the main worktree's Git root, so a selected monorepo
subdirectory imports the repository's notes (`repository_wide: true` in the report).
Herdway exposes **Import from Claude Code**, enumerates current and other/moved folders, and imports selected folders as drafts by default. Additional folders may be chosen explicitly. CLI `project import-folders` lists them and repeatable `--path` arguments import multiple folders. Only current-path matches are preselected; names never authorize an orphaned folder.

Each topic file (never `MEMORY.md`) becomes one memory with topic key
`claude-memory:<file>`. Its author is `claude-code` and its approver is the importing
actor (or a draft with `--draft`). The full file is kept as an immutable evidence
snapshot. Files with detected secrets or hidden characters are skipped. Re-running is
idempotent; a newer file refreshes its memory unless someone changed that memory after
the import, and an older copy (for example a pre-move folder passed explicitly) never
replaces a newer one. The import is one transaction.

`memopier project agents --project ID` reports each host's state
(`connected`, `pending_connection`, `not_configured`, `conflict`) from a read-only look
at `~/.claude.json` (local and user scope), the project's `.mcp.json`,
`~/.codex/config.toml` (or the project's `.codex/config.toml`) and `~/.codex/hooks.json`,
combined with `connections.json`. It also returns the exact manual connection plan.
Owner-only reviewed `project connect`/`disconnect` and persistent undo are available;
see [connections and SQLite recovery](connection-recovery.md). Agent memory calls
never write configuration. Connection evidence is bound to the authorization and
settings snapshot; unknown host names remain Pending.

## Compatibility and recovery

The full API remains version 1 and SQLite schema remains 3. New optional record
fields (`applicability`, `rememberFingerprint`) decode old records; absent
applicability retains their prior project/workspace-wide meaning. Existing legacy
and standalone files are not moved or imported automatically. Managed and global
stores are never silently merged. Older binaries do not enforce managed policy;
do not use them to open managed data.

Existing schema-1/2 upgrades retain their transactional rebuild. The migration
regression interrupts after index deletion, verifies rollback of schema and index,
verifies retained immutable revisions/receipts, corrects the fixture corruption,
and successfully reopens. An interrupted enable of an uninitialized registration
can be repeated after fixing the storage cause. For a missing initialized store,
restore a consistent SQLite backup at its owned canonical location while helpers
are stopped; never substitute an empty database. No migration marks retained
history as deleted or invents approvals. Explicit data recovery across devices,
per-project lock partitioning, export/import and deletion UI remain future work.

## Local pilot evidence

`project usage --project ID` and the Herdway card report recalls, empty recalls, saves and the latest 20 empty-query events over 14 days. Each managed recall stores the redacted query, actual result count after budget fitting, matched count, limit and candidate-window flag in the existing append-only audit. Earlier calls without counts remain labelled unmeasured. No transcript collection, repeated-correction inference or benefit claim follows from these counts.


## Next-stage behavior (10 November 2026)

Device-local direct includes authorize reads from up to eight selected enabled projects; every member is revalidated on each frame, retains its own store and disable switch, and is named in results. Recall-only imports and explicitly configured Claude-note following stay out of startup until owner approval. Owner-only review.queue, review.apply and startup.preview support exact-version decisions. See the [agent/owner API](agent-memory.md#next-stage-behavior-10-november-2026).

## Work notes, language and short names — stage three

[Work notes](work-notes.md) are separate from knowledge, enabled independently across this Mac and retained for up to 14 days, 20 sessions per root and 2,000 overall. Owner `worknote.put` accepts quotations/counts; agent profiles cannot write them. The count-only startup line names `pickup`, whose quoted result carries attribution and a trust warning. Project exports exclude Work Notes (they are stored separately outside project databases). Clear records a watermark to prevent stale catch-up.

`project include --project ID --member MEMBER --name NAME` sets a short name. After NFC normalization it contains 1–16 Unicode letter/digit scalars or `._-`; residual combining/default-ignorable characters are rejected, keeping the hard text budgets bounded. Names are case-folded for uniqueness, including the parent label. Defaults filter unsupported folder characters, cut to 16 and add numeric suffixes. Names appear in enums, results, include text and note lines; inspect maps each to its full root.

At initialize, system language recognition samples up to 50 newest recallable statements/4,000 characters across readable stores. Fewer than five is unknown; 80% gives one dominant language, or two at 20% each give mixed. The cache stores only codes/counts and a reference/version hash, refreshed when that sample changes. Unknown definitions are unchanged. A known language changes `recall.query`; a cross-script miss adds a retry suggestion before the closing line. Audit adds `query_script` and `store_language`; usage groups total/strong/weak-only/none by script, preserving historical unmeasured counts. No translation or model call occurs.
