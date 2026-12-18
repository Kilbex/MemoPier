# Get started on macOS

## Install one copy

Use macOS 14 or later. The CLI and demo run without Python. The source build and release tooling use Swift 6 and Python 3.11 or later.

- From this checkout, run `sh tools/install.sh`. This builds the release binaries, verifies the bundled tokenizers and secret rules, and installs launchers in `~/.local/bin`. Set `MEMOPIER_PREFIX` to change the destination. Keep the launcher path stable across upgrades.
- With a published tap, run `brew install Kilbex/tap/memopier`. Use `brew install --build-from-source Kilbex/tap/memopier` if you prefer a local build.
- For a published binary, obtain the installer from the same trusted release or checkout. Substitute the actual version in `MEMOPIER_REPOSITORY=Kilbex/MemoPier sh tools/install-standalone.sh --from-release 0.4.0`. The script checks the universal archive against the release’s SHA-256 list before extraction. That check relies on the integrity of the release channel. An ad-hoc signature does not identify a publisher. If Gatekeeper blocks the download, use the source build.

Run `memopier --version` and `memopier verify-resources` to verify the installation. Run `memopier demo --json` for a machine-readable five-step walkthrough. `--keep-temp` retains the private sample folder for inspection.

## Enable one project

From the intended directory, preview `memopier init --dry-run`. Exit 2 means preview or attention needed. Run `memopier init` in a terminal to review the project boundary and each proposed file. In a monorepo, pick the repository root for shared knowledge or `--scope folder` for just the subdirectory. Use `--agents claude-code,codex` to limit which user-wide connections change.

For unattended setup, specify your preferences explicitly.

```sh
memopier init --yes --scope folder --agents codex,antigravity --no-import-claude --no-worknotes
```

Without `--yes`, piped input cannot authorize changes. On first setup `--yes` defaults to the Git root, enables Work Notes if undecided and can import matching Claude notes as recall-only. It preserves a previous Work Notes choice. The capture writer and App skill require separate opt-in. `--import-claude` requests a one-way import. Check the folder carefully because Claude can keep notes for a whole repository.

A conflict leaves the affected agent’s settings alone. Inspect the reported file before retrying. Exit 3 means the reviewed state changed concurrently. Save the printed receipts even after a partial setup.

## Start a new session

Approve the intended Codex hooks in `/hooks`. Ask one agent to save a verified rule with a specific file and line as evidence. Ask another to recall the topic and expand its reference. Check the original file before relying on the result. For Antigravity App, see the [optional skill and CLI bridge](host-adapters.md).

`memopier doctor` reports installation, store, host and Work Notes health. `--check-mcp` runs a local initialization and tool-list probe. `--verbose` adds diagnostic detail. Exit 0 indicates healthy checks, 2 flags warnings such as a pending handshake, and 1 indicates an error. Review `--json` before sharing, especially any folder names.

## Stop or reverse a change

- Revoke project access using `memopier project disable --project PROJECT_ID`. Find IDs with `memopier project inspect`.
- Stop note delivery and capture using `memopier worknotes --off`. This independent switch also covers notes-only folders. `memopier worknotes --clear --root /absolute/folder` deletes retained notes for that root.
- If you enabled capture during setup, first run `memopier writer undo --undo RECEIPT`. Then run `memopier project undo-connection --undo RECEIPT` for each connection, newest first. Undo checks bytes and permissions before restoring a file. See [recovery](connection-recovery.md) if you edited it later.
- To stop ongoing capture while retaining your connections, review `memopier writer disable` and repeat with `--apply --review-token TOKEN`. See [Work Notes](work-notes.md) for writer modes.

Version 0.1 installations have their own recovery commands. Use `memopier legacy doctor` and `memopier legacy --help`. A standalone install never installs the historical delivery hooks.
