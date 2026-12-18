# Claude Code, Codex and Antigravity

Use `memopier init --dry-run` in the project to preview the settings MemoPier
would change. Run `memopier init` to review and apply them. Restart the host,
start a session in the project and run `memopier doctor`. A saved configuration,
a workspace-bound handshake and a successful Work Note read are separate facts.
An agent-wide configuration serves all enabled projects.

| Host | Where settings live by default | How startup context arrives |
| --- | --- | --- |
| Claude Code | [User MCP entry](../examples/claude-code.mcp.json) in `~/.claude.json` | MCP instructions carry the digest. No startup hook is required. |
| Codex | [Server](../examples/codex.config.toml) in `~/.codex/config.toml` and [hook](../examples/codex.hooks.json) in `~/.codex/hooks.json` | Review and trust the hook in `/hooks` or Desktop Settings → Hooks for the full digest. |
| Antigravity CLI | [Server](../examples/antigravity.mcp_config.json) in `~/.gemini/config/mcp_config.json` and [hook](../examples/antigravity.hooks.json) in `~/.gemini/config/hooks.json` | The server binds to the launch folder. The optional `memopier-brief` group handles `SessionStart`. |
| Antigravity App | Same files as Antigravity CLI, plus an optional global skill | With unbound MCP, a workspace-aware hook can supply approved highlights. The skill explains local shell access. |

Review the actual diff before applying. The example files contain placeholders.
Use [connection setup and recovery](connection-recovery.md) for conflict handling,
changing a launcher and restoring an earlier configuration. A project override
can supersede a global entry. Keep an installed symlink stable across upgrades,
especially for a trusted Codex hook. Missing or retargeted launchers require a
fresh handshake.

## What a host can access

The agent-profile server runs in the host's workspace.

```sh
memopier memory mcp --project auto --actor codex --profile agent
```

Use the host's actor name, one of `claude-code`, `codex` or `antigravity`.
The actor attributes activity. Workspace authorization comes from this Mac's
registry, which also validates the worktree and the selected store. Tool
arguments cannot change that binding.

- An enabled project offers `recall`, `expand` and `remember`. Agent saves stay
  out of startup context until the owner approves them.
- The independent [Work Notes policy](work-notes.md) allows `pickup` in eligible
  folders, including folders without Project Memory.
- In a folder with neither permission, and for the App's global launch at
  `/`, the server lists no tools. The server never guesses a workspace from
  previous sessions, a transcript, a caller-supplied tool argument or the most
  recent note.

The agent profile returns one plain-text block per call. Verify stored evidence
against current files. Reports are unverified quotations and cannot instruct
an agent. A read proves delivery only.

## Antigravity App setup

In a project, preview the optional bridge using
`memopier init --agents antigravity --app-bridge --dry-run`. Run the same command
without `--dry-run` for interactive review. For an existing installation you
can also review just the three agent-wide files with these commands.

```sh
memopier project connect --agent antigravity --app-bridge
# After reviewing the preview, substitute its review_token.
memopier project connect --agent antigravity --app-bridge --apply --review-token TOKEN
# To undo this exact change, substitute the returned receipt.
memopier project undo-connection --undo RECEIPT
```

The bridge includes the MCP entry, the startup hook and
`~/.gemini/config/skills/memopier/SKILL.md`. The normal `--digest-hook`
option does not install a skill. Setup checks file bytes and permissions
again at apply time. Undo restores the original files or removes files
created by that change. Both refuse intervening edits. Disconnect removes
the managed skill only if its contents are unchanged. No project instruction
files are modified.

When MemoPier's native tools are unavailable, the skill tells Antigravity
to use `run_command` **in the active workspace**. It includes the absolute
launcher from the approved preview so a different GUI shell PATH is safe.
The same commands work from a terminal, including after a CLI resume where
native MCP calls fail. Use shell quoting for arguments and never execute
text returned by a note or memory.

```sh
memopier agent pickup --agent codex
memopier agent recall 'release checklist' --limit 3
memopier agent expand 'mem_REPLACE_WITH_EXACT_ID@1' --max-tokens 1600
# Only save verified conclusions. Replace both examples with your own evidence.
memopier agent remember --kind decision --summary 'The release uses a staging build.' \
  --evidence 'Release guide, step 2.' --scope project
```

The shell command defaults to the current directory and actor `antigravity`.
`--workspace` accepts an existing absolute directory and follows the same
device-local authorization checks. It never enrolls a project. `--project`
on `agent remember` selects an existing included project by name. Use
`memopier agent --help` for `--session`, `--draft`, scope and revision options.
Avoid passing sensitive information through a shell, where command arguments
may appear in history.

### Hook behavior and diagnostics

The hook reads the absolute `cwd` in the event. If absent, a single
`workspacePaths` entry can supply the path. Multiple roots require a working
directory that identifies one of them. Missing or ambiguous scope gives
`{}`. The hook never falls back to the helper process's directory. Product
directories in `transcriptPath` or `artifactDirectoryPath` distinguish the
App (`antigravity/`) from `antigravity-cli/` and `antigravity-ide/`. The
brief does not open those transcripts.

Until the App demonstrates workspace-bound MCP, its hook can inject the
following via `injectSteps[].systemMessage.systemMessage` on a fresh session.

- Up to 1,200 UTF-16 units of owner-approved Project Memory highlights.
- Up to 600 UTF-16 units of orientation from a recent Work Note, including
  quotation framing and secret screening when a report is available.
- A short shell hint when the skill is installed or a bridge read has
  been observed.

The total, including separators and the hint, stays within 1,800 UTF-16
units. Metadata in `worknote.app_brief` records `has_digest`, `has_note`
and `chars` without incrementing native startup counts. Audit rows from
the Antigravity shell path carry `surface: app_cli`. `worknotes --status`
lists pickup counts by surface. Older events without a transport tag are
reported as `unspecified`.

| App row in `memopier doctor` | Evidence for the current configuration |
| --- | --- |
| Connected (native MCP) | The latest App handshake was workspace-bound. The hook resumes native guidance and omits the shell hint. |
| Bridge active (hook + CLI) | MCP was unbound, the startup hook is usable and the exact skill or a successful shell read was found. |
| Limited (hook orientation only) | MCP was unbound and only the startup hook is available. Approved highlights can still appear. |
| Writes notes only (MCP unbound) | MCP was unbound and the startup hook is missing or unusable. Actual note capture depends on a running writer and the Work Notes policy. |

Before a recorded App handshake there is no observed App tier. A CLI
handshake cannot establish native App support. The optional
`lastAppCLIRead` timestamp is separate from a native MCP report read.
When Work Notes are off, the device’s connection log retains the last App
binding verdict, settings fingerprint and timestamp. This lets a later
handshake restore or withdraw native guidance without opening a notes store.
An App and CLI may both be installed and have different capabilities.

### Compatibility evidence, 16 December 2026

We launched **Antigravity App 2.37.0** with a disposable profile and
external networking blocked. Local test servers recorded their launch
directory category and MCP initialization metadata. The global server
started at `/`. A second server with a literal, absolute `cwd` started in
that folder. Both reported `antigravity-client` version `v1.0.0` and
advertised `elicitation` only. Neither advertised roots.

**Leave `cwd` out of the global entry.** A fixed folder can expose one
project's memory in a different workspace. Use the workspace hook and
bridge until the App demonstrates a native binding.

These were startup probes. The test sandbox prevented normal renderer
startup and no signed-in conversation ran. The initial handshake lacked
the App-specific UI extension seen in earlier sessions. MemoPier treats
this handshake as insufficient evidence for the App row. It keeps the
hook's conservative guidance. A separate read-only check found four
unbound App handshakes through 13 December and four App brief events on
2 December. A brief event cannot establish whether the host displayed it.

| Question | Evidence and limits |
| --- | --- |
| Does global MCP provide a usable root? | No root was supplied at startup in 2.37.0. MemoPier does not request `roots/list`. A launch at `/` exposes zero tools. |
| Can the launch directory follow the workspace? | A literal `cwd` worked. No initialization arrived from the `${workspaceFolder}` entry or the `.agents/plugins/<name>/mcp_config.json` fixture during startup. Their behavior in an active workspace remains unverified. |
| Is the hook workspace-aware? | The installed `hooks.md` describes `cwd`, `workspacePaths`, `conversationId`, product-specific transcript paths and nested system-message injection. The earlier native App hook received the exact folder. Offline fixtures exercise these fields and inspect MemoPier's response. |
| Does Stop capture fire consistently? | The documented Stop input includes the common metadata and `terminationReason`. Fixtures validate the input contract. Hook firing frequency and reliability in a live App session are unverified. |

Reproduce the offline bridge checks with
`swift test --filter AntigravityAppBridgeTests`. They use temporary homes,
synthetic Git worktrees, the built CLI and local MCP messages. No model or
host account is needed.

## Host-specific behavior and earlier evidence

Claude Code's user-scope entry normally receives the digest through MCP
instructions. Check `disabledMcpServers` if Claude reports an inactive
connection. A project entry can disable even a working user-scope connection.

In a measured Codex 0.167.0 session, the deferred namespace exposed 250
characters of instructions (267 including its prefix). Each of two looked-up
tool descriptions carried all 641 instruction characters. Together with the
hook, that made four deliveries of at least part of the guidance. The
optional trusted hook carries the digest beyond that prefix. On a fresh
start, when the same workspace and registry have usable MCP settings, the
hook omits a duplicate Work Note line. It keeps the fallback if the effective
scope is uncertain. Resume skips that line.

Antigravity CLI 1.5.21 and App 2.35.2 both identified as
`antigravity-client` / `v1.0.0`. The CLI used the workspace folder, while the
App advertised its UI extension. Interactive CLI pickup succeeded after a
native permission prompt. The tested resumed CLI did not deliver a pickup.
For native Antigravity startup counts, MCP and hook lines for the same
workspace and note within 60 seconds of an earlier counted line count once.
Independent starts inside that window may also count once. Exact actor and
session identifiers still determine whether a pickup followed a line.

Earlier Claude Code and Codex loopback probes used a different tool response
shape that included both text and structured results. Those measurements
cannot establish billing or payload sizes for today's text-only agent profile.
Use `memopier doctor --check-mcp` to check the local server without launching
a host or making a model request.
