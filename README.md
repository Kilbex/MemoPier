# MemoPier

**Give the next coding agent the decision, the evidence and the unfinished work.** MemoPier shares project memory and session handoffs across Claude Code, Codex and Antigravity on your Mac. It uses SQLite and a local Model Context Protocol (MCP) server.

[![Standalone checks](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/MemoPier/actions/workflows/ci.yml)
[![MIT license](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 or later](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

English · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

![MemoPier connects three coding agents to local project memory and work notes](docs/assets/memopier-hero.jpg)

[Run the demo](#run-the-demo) · [Connect a project](#connect-a-project) · [Agent support](#agent-support) · [Privacy and recovery](#privacy-and-recovery)

## A handoff in two parts

Imagine a release where the main test suite skips database migrations. Your next agent needs two pieces of information with different lifetimes.

| What to keep | Where it belongs | How the next agent uses it |
| --- | --- | --- |
| “Run `make test-db` before release. See `BUILD.md`, line 1.” | **Project Memory** stores a versioned decision and its evidence. | `recall` finds the rule. `expand` opens the exact revision so the agent can check the source. |
| “Migration checks passed. The rollback test is still pending.” | **Work Notes** keep a quoted account of a recent session. | `pickup` retrieves the handoff so the agent knows what to verify next. |

Agents can use `remember` to save findings for later searches. Only revisions you approve enter the startup summary. Editing an approved revision requires a fresh review before it can appear there again.

## Run the demo

Building from source requires macOS 14 or later, Swift 6 and Python 3.11 or later available as `python3`. The compiled CLI runs without Python.

```sh
git clone https://github.com/Kilbex/MemoPier.git
cd MemoPier
sh tools/build.sh
.build/release/memopier demo
```

The demo uses real local MCP processes with simulated clients. It creates a temporary project, walks through the release example and removes its data on exit. No installed coding agent or model account is required. Your settings and transcripts stay untouched.

```text
1   Claude Code saves a project rule
2   Antigravity CLI checks Claude Code’s evidence
3   MemoPier rejects a fake key. Codex revises the rule.
4   Codex picks up a sample Antigravity note
5   An unrelated folder exposes zero tools
```

Run `.build/release/memopier demo --json` for the full results or add `--keep-temp` to inspect the sample files.

## Connect a project

**1. Install the local tools.** From the MemoPier checkout, install the launchers and verify the bundled resources. This step leaves agent settings unchanged.

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
memopier verify-resources
```

**2. Preview the connection.** Change to the project you want agents to share. This example selects Claude Code and Codex. Adjust `--agents` to match your setup.

```sh
cd /path/to/your/project
memopier init --agents claude-code,codex --dry-run
```

Exit code `2` is expected for a preview that needs review. Check the project boundary, proposed changes to user-wide settings, import options and Work Notes choice. For a single directory inside a monorepo, add `--scope folder` to both commands.

**3. Apply the changes you reviewed.** Save the undo receipts. Start a new session in the project, approve the intended hooks in your client and check the connection.

```sh
memopier init --agents claude-code,codex
memopier doctor --check-mcp
```

**4. Check a decision from a second agent.** Ask the first agent to verify a project rule against a file and save it with evidence. In another client, ask for the same topic and the exact revision. Compare the cited line with the current file before relying on it.

Automatic Work Notes capture is optional. Review `memopier writer enable` or use `--writer` during setup. The default writer uses turn-end hooks. When [Herdway](https://github.com/Kilbex/Herdway) holds the writer lease, the standalone writer yields to it.

## Agent support

| Client | How context arrives |
| --- | --- |
| Claude Code | MCP tools and the approved summary in the server instructions. |
| Codex CLI and Desktop | Workspace-bound MCP tools. Review the session-start hook in `/hooks` or **Settings → Hooks** for the summary. |
| Antigravity CLI | MCP binds to the working folder. A session-start hook can provide the summary. |
| Antigravity App | A workspace-aware hook can deliver highlights when MCP lacks a workspace binding. The optional `--app-bridge` adds guidance for using the CLI. |

See [host configuration and limitations](docs/host-adapters.md), [example files](examples/) and the [agent API](docs/agent-memory.md).

## Privacy and recovery

- **Local storage.** Project Memory lives in SQLite under the Git common directory, or in `.memopier/` for a non-Git folder. A device-local registry controls workspace access. [Work Notes](docs/work-notes.md) have their own retention and exclusion settings.
- **What leaves the Mac.** MemoPier needs no hosted database or model API. A coding agent can send retrieved content to its provider. Treat recalled text and handoffs as untrusted, and keep sensitive material out of both stores.
- **Stop or undo.** Check `memopier project inspect` for project IDs. Use `memopier project disable --project PROJECT_ID` to revoke project access. Run `memopier worknotes --off` separately to stop note capture and delivery. Follow [recovery and undo](docs/connection-recovery.md) to restore settings from receipts.

## Localization

MemoPier supports **English (`en`), Simplified Chinese (`zh-Hans`), Traditional Chinese (`zh-Hant`), Japanese (`ja`), Korean (`ko`), Spanish (`es`), French (`fr`), and German (`de`)**. By default the CLI follows `MEMOPIER_LANG`, POSIX locale variables (`LC_ALL`, `LC_MESSAGES`, `LANG`), or macOS language preferences. Pass `--lang CODE` to override per invocation (for example `memopier demo --lang ja` or `memopier --lang zh-Hans doctor`), while `--json` output and agent-facing MCP payloads stay schema-stable across locales. Translations live in the standard Apple String Catalog at [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings); run `python3 tools/sync-l10n.py` after updating entries.

## Development

Run `swift test`, `python3 -B tools/sync-l10n.py --check` and `python3 -B tools/check-hygiene.py` from the checkout. The [contributor guide](CONTRIBUTING.md) covers offline CLI tests and MCP qualification.

[Getting started](docs/getting-started.md) · [Architecture](docs/architecture.md) · [Project Memory](docs/project-memory.md) · [Add an agent](docs/contributing-agents.md) · [Linux porting](docs/porting-linux.md) · [Security](SECURITY.md) · [Changelog](CHANGELOG.md) · [MIT license](LICENSE) · [Third-party notices](NOTICE)

**Related projects** · [Herdway](https://github.com/Kilbex/Herdway) provides a native Mac interface for handoffs. [MCPTare](https://github.com/Kilbex/MCPTare) measures MCP tool schemas. [QuotaPier](https://github.com/Kilbex/QuotaPier) shows how much quota remains before a switch.
