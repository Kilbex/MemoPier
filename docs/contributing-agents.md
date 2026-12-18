# Add a coding agent

This is a community contribution guide. The shipped adapters cover Claude Code, Codex and Antigravity. We welcome proposals for Cursor, OpenCode, Gemini CLI, GitHub Copilot CLI, Windsurf, Zed, Aider and Continue. Start with one host and one tier. A host without a reliable workspace signal must stay unbound.

## Tier 1 — Workspace-bound MCP

Record the host version, actual launch directory, MCP `clientInfo.name`, support for server instructions and how the host selects a workspace. Supply a synthetic stdio fixture. A connection launched from a project directory can use this template after you register the actor.

```sh
memopier memory mcp --project auto --actor HOST_ID --profile agent
```

1. Extend `AgentHost` and `AgentConfiguration` in [AgentConnections.swift](../Sources/MemoPierKit/AgentConnections.swift). Define a stable actor ID, display name, exact known client identifiers, default settings location and config format. Check every exhaustive switch, including setup and writer inventory. Keep unsupported tiers unavailable.
2. Exercise initialization, `notifications/initialized`, `tools/list` and `tools/call` with real JSON-RPC frames against a private temporary home. Test the three memory calls, optional `pickup` and a stale `replaces` reference.
3. Assert an unbound launch at `/`, an unrelated folder with Work Notes off and a nested foreign repository each expose zero tools. Verify a live session loses access when its project is disabled. Tool arguments cannot choose a root. If a host launches globally without a trustworthy workspace, document that limitation.

## Tier 2 — Setup and diagnostics

Classify a host’s effective settings read-only. Cover disabled entries, overrides, unusual quoting, malformed files and missing binaries. Add detection to [AgentDetector](../Sources/MemoPierKit/AgentDetector.swift) without invoking host executables, and add a doctor row. Distinguish saved settings from a recognized, currently authorized handshake.

Use [ConnectionSetup](../Sources/MemoPierKit/ConnectionSetup.swift) and [Journal](../Sources/MemoPierKit/Journal.swift) for preview, review-token comparison, atomic changes and Undo. Show exact paths. Reject a stale token or a hand-edited owned entry. Prove that untouched bytes and modes survive a round trip. Add a SessionStart adapter only when native delivery is insufficient. Test duplicate suppression, resume and empty context, and describe any host trust prompt.

## Tier 3 — Optional Work Notes

Contribute a bounded local reader to [MemoPierWriterKit](../Sources/MemoPierWriterKit/) or a Stop/SessionEnd adapter. Keep raw transcript access outside the MCP server. Validate the agent directory, session ID, workspace and file ownership. Honor exclusions, clear watermarks and Herdway priority. Screen whole quotations before truncation and mark incomplete file counts. Follow the [WorkNote fields](work-notes.md#writer-contract). A synthetic note can be submitted with `memopier worknote put --root /absolute/project --file note.json --writer Fixture`.

Test a normal ending, interrupted turn, missing tail, malformed JSON, secret crossing a cut, edited file outside the root, duplicate hook, disabled source and a quoted pickup by another host. Missing evidence must stay unknown.

## Pull request checklist

- [ ] All fixtures run offline with made-up records and zero paid model calls.
- [ ] No silent config changes, foreign entry replacement or in-server transcript reading.
- [ ] Stale-review refusal and byte-exact Undo for every proposed configuration edit.
- [ ] No new MCP tools or context-budget regression. Include before and after measurements.
- [ ] Add a synthetic [example](../examples/), a [host guide](host-adapters.md) entry and a [README](../README.md) compatibility row identifying the tested tier and limitations.
