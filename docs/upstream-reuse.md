# Upstream reuse

## Stage three — 2026-11-10

The 18 provider-specific expressions in `Sources/RuleResources/secret-rules.json`
were read individually from gitleaks' [default configuration at
5f6ec56cfa6f8c67648d863582c7ae2f206d5c1c](https://github.com/gitleaks/gitleaks/blob/5f6ec56cfa6f8c67648d863582c7ae2f206d5c1c/config/gitleaks.toml).
Each entry retains its upstream rule id and commit. The MIT license is bundled at
[Sources/ThirdPartyNotices/gitleaks/LICENSE](../Sources/ThirdPartyNotices/gitleaks/LICENSE),
and both the rules and notice are covered by Herdway's runtime-resource pin.

Modification notice: these are Swift/ICU adaptations. Go's ASCII word, digit and
space classes and token boundaries are spelled explicitly to preserve their meaning
under ICU; the Slack refresh-token dot is literal. Provider positives and near
misses cover each rule. The existing four patterns and assignment fallback remain
in code when the bundle is missing. The entropy-based generic-api-key rule is not
adopted. Synthetic tests also cover quote cuts, PEM text and controls. Counts-only
screening found no additional matches in the committed recall fixture, the two
pilot stores, or 374 local Claude note files before rejection used the new rules.
See the stage-three delivery receipt for the timing and exact count evidence.

Reviewed and not adopted for work notes: Engram's `mem_session_summary`
(`internal/mcp/mcp.go`, same pinned tree recorded below) receives a `content` string
from an explicit ending-agent tool call. A session stopped at its usage limit can
leave no such call. Claude-mem's worker summary path
(`src/services/worker/session/GeneratorRunner.ts` and `model-aliases.ts`, same pinned
tree below) routes a summarize request to a configured model. MemoPier instead
accepts owner-written quotations and counts; no generated summary, worker or model
dependency was copied. The managed engine does not reuse the retired hook
runtime's transcript reader. Herdway's existing clipboard reads supply the quotes.

## P1 implementation additions — 2026-11-03

The same pinned Engram and claude-mem trees were read and left unchanged.
Engram's `internal/setup/codex_toml.go` reinforces source-aware editing: strings
are opaque, unknown layouts fail closed, and unrelated settings are preserved.
`ConnectionSetup.swift` uses MemoPier's existing TOML/JSON parsers and journal,
adding preview CAS and persistent undo; no Go parser/runtime is copied.
Engram's export/import identity handling and transactional replay informed the
recovery boundary. MemoPier exports its own SQLite database with the online backup
API and restores into a new canonical store, preserving immutable revisions and
retry receipts; it does not import Engram's JSON schema or sync behavior.
claude-mem's `mcp-text-format.ts` was reviewed again; its progressive bounded text
pattern remains in the existing surface. Cost qualification now counts exactly
that returned text. The all-terms query now runs first and skips the broad
fallback when it already fills the complete recall candidate window, preserving
selection and overflow semantics while shortening the serialized request. Existing MIT/Apache notices are unchanged and still bundled.

## Earlier reuse record, 2026-11-02

Readiness audit addition (same pinned upstream commits): Engram's
`FormatContextWithOptions` queries pinned observations separately from recent ones.
MemoPier now does the equivalent for constraints so older important rules survive
the recent-memory window. `AddObservationWithResult`'s operation-ledger ordering
also informs the derived revision retry key: it uses MemoPier's existing receipt
transaction, without another ledger or relaxed CAS. The digest reuses the compact
validity labels already adapted from claude-mem's progressive text results. No
upstream runtime or new dependency was copied; the bundled notices still apply.

## Earlier adaptations

Only MemoPier was modified. Reference trees were inspected at the following exact
commits (matching supplied baselines); no upstream products were installed.

| Source | Inspected files | Adaptation in MemoPier |
| --- | --- | --- |
| Engram `d33a14a2ed822784752e5678b1673289ee1c0de4` | `internal/store/store.go`, `AddObservationWithResult` | `AgentMemory.swift`: save, conservative duplicate lookup and compact receipt inside the existing MemoryService transaction/retry ledger. Exact byte-sensitive fields, supplied evidence and applicability replace normalized hashes. No time-window merging, topic overwrite, sync queue or session adoption. CAS remains mandatory. |
| Engram, same commit | `internal/mcp/mcp.go`, `ResolveTools`, `buildServerInstructions`; `plugin/claude-code/skills/memory/SKILL.md`, `plugin/codex/skills/memory/SKILL.md` | `MemoryProfile`, MCP discovery/call enforcement, and `docs/host-adapters.md`: fixed three-tool profile and restrained guidance. No compulsory summaries, passive capture, lifecycle hooks, global search or topic upserts. Upstream skills were reference data, not task instructions. |
| claude-mem `26ccf4d8a029d97fb5fb88a9f1ddd73729ad1b1a` | `src/servers/mcp-text-format.ts`, `src/services/context/ContextBudget.ts`, `tests/servers/mcp-text-format.test.ts`, `tests/context/context-budget-3802.test.ts` | `AgentMemory.swift`, `ManagedMemoryTests.swift`: explicit projection, render-before-measure, complete Unicode records and omission explanations including all delivered overhead. No database-column dump, title-only mandatory-fetch flow, hook limits, worker runtime or token-savings claims. MemoPier's existing token counters and storage budgets remain authoritative. |

Second iteration, same commits (both reference trees unchanged):

| Source | Inspected files | Adaptation in MemoPier |
| --- | --- | --- |
| claude-mem | `src/services/context/formatters/AgentFormatter.ts`, `TimelineRenderer.ts` (compact `ID TYPE TITLE` index lines) | `AgentSurface.swift`: one text line per memory with reference, kind and attribution; no economics line, emoji or column legend |
| claude-mem | `src/services/sqlite/SessionSearch.ts` (all-terms query before broader fallbacks) | `MemoryService.search`: recall runs an all-terms FTS5 query first, then the OR query; full search keeps plain BM25 |
| claude-mem | `src/cli/hook-command.ts` (#2972: Codex rejects a bare SessionStart response; fail open with exit 0), `src/cli/handlers/context.ts` (skip `resume` to keep the prompt cache) | `memory brief --format codex-hook`: always the `hookSpecificOutput` shape, exit 0; example matcher `startup|clear|compact` |
| claude-mem | `src/services/memory/*` (native memory as a read source, not a write target) | `ClaudeMemoryImport.swift`: on-demand, one-way import of Claude auto-memory topic files, no watcher |
| Engram | `internal/store/store.go` `FormatContextWithOptions` (session context: recent items under a byte cap) | `MemoryService.digest`: up to three constraints then the newest conclusions, 1,200 characters, deterministic |
| Engram | `internal/mcp/serverinstructions_length_test.go` (Claude Code cuts instructions at 2,048 characters) | `CrossAgentBridgeTests`: guidance plus a full digest stays below 2,048 characters |
| Engram | `internal/setup/setup.go` (`claude mcp add --scope user`, Absent/Exact/Conflict classification), `internal/setup/codex_toml.go` (`[mcp_servers.*]` table), `registry.go` doctor | `AgentConnections.swift`: read-only status and an exact connection plan; MemoPier writes no agent configuration and never sets `model_instructions_file` |
| Engram | `cmd/engram` hook timeouts and busy-retry guidance | `FileLock(wait:)` and `ProjectManager.lockWait`: requests queue instead of failing |

Not adopted, with reasons: worker daemons, HTTP servers and spool directories (MemoPier
answers in-process in ~25 ms), model summarisation and conflict scans (no model calls
in the engine), Chroma/cloud sync, passive "Key Learnings" capture, folder `CLAUDE.md`
writers (they rewrite tracked files), 15-minute merge windows and topic overwrites
(conflict with immutable revisions and CAS), and claude-mem's per-agent source filter at
session start (MemoPier deliberately shares across agents).

These are Swift adaptations of patterns, not a vendored runtime or line-for-line
translation. Modification notice: MemoPier's implementations differ in identity,
authorization, immutable evidence, CAS, scope, exact duplicate semantics, output
structure and delivery counting. Regression fixtures were rewritten for those
contracts. Engram's MIT license and copyright are retained in
[Sources/ThirdPartyNotices/engram/LICENSE](../Sources/ThirdPartyNotices/engram/LICENSE). Claude-Mem's Apache-2.0
license and NOTICE are retained in [Sources/ThirdPartyNotices/claude-mem](../Sources/ThirdPartyNotices/claude-mem/).
These notices are bundled with release resources. No AGPL UI or other dependency files were copied. Existing tokenizer/Herdway
resource attributions remain in their original locations.

The 10,000-character upstream ContextBudget constant concerns automatic hook
context. It is not an MCP limit and was not copied. Current official Claude MCP
documentation describes a 25,000-token default and a separate 50,000-character
text persistence threshold; Codex documents configurable per-tool output limits.
MemoPier uses much smaller application budgets, independently of those defaults.
See [host adapters](host-adapters.md) for sources and measured host behavior.
