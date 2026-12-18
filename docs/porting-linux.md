# Port MemoPier to Linux

Linux is a proposed community port. The current release targets macOS 14 and later. A good first PR isolates one dependency, preserves macOS behavior and adds a deterministic fixture. Keep the core CLI usable without a desktop or service manager.

## Nine areas to address

All paths below are relative to [Sources](../Sources/). The inventory includes the standalone writer. Recheck with `git grep -nE 'import (Darwin|CryptoKit|NaturalLanguage|SQLite3)' -- Sources` when starting a port.

| Area | Files to inspect | Implementation and regression check |
| --- | --- | --- |
| 1. POSIX | `MemoPierWire/Wire.swift`, `MemoPierCLI/main.swift`, `MemoPierHook/main.swift`, `MemoPierKit/{Support,AnchoredDirectory,MemoryOutput,MemoryTransport,AgentConnections,LauncherPath,Setup,Command,DemoCommand,DoctorCommand,InitCommand,Rescue,Continuity,WorkNotes,WorkNoteDelivery,GlobalWorkNotes,NoteWriter,ProjectRecovery,WriterSetup}.swift`, `MemoPierWriterKit/{WriterCommand,WriterHooks,WriterInventory,WriterTranscriptReader}.swift` | Isolate Darwin, Glibc and Musl imports. Audit `O_NOFOLLOW_ANY`, `renameatx_np`, birth and modification times, spawning, signal and process-group behavior. Use a descriptor walk or appropriate `openat2` safeguards. Test symlink redirection, crash-safe compare-and-swap and bounded pipes. |
| 2. SHA-256 | `MemoPierWire/Wire.swift` and `MemoPierKit/ProjectRecovery.swift` | Use a reviewed portable implementation or conditional Swift Crypto. Match existing hex and digest fixtures exactly, including backup hashes. |
| 3. Language | `MemoPierKit/MemoryLanguage.swift` | Guard NaturalLanguage with `canImport` and retain the existing Unicode script classifier for fallback. Verify mixed Chinese and English recall with no model download. |
| 4. SQLite | `MemoPierKit/Store.swift` and upstream snapshot `HerdwayShared/Util/SQLite.swift` | Add a SwiftPM system library such as `CSQLite` with `pkgConfig: "sqlite3"`. Test FTS, WAL, read-only snapshots, lock budgets and backup restoration. Keep vendored snapshots and their provenance intact. |
| 5. Durable identity | `MemoPierWire/Wire.swift`, `MemoPierKit/RepositoryBinding.swift` | Replace `st_birthtimespec` and volume UUID lookups using `statx` birth time where available plus a stable filesystem identifier. Check mount information through `/proc/self/mountinfo`. Version the identity encoding and fail closed when ambiguous. Test inode reuse, moves, linked worktrees and remounts. |
| 6. Writer liveness | `MemoPierKit/NoteWriter.swift` | Replace Darwin `sysctl` process start time with `/proc/PID/stat` field 22, clock ticks and `/proc/stat` boot time. Handle spaces in process names, PID reuse, access denial and stale leases. |
| 7. Directory layout | `MemoPierWire/Wire.swift`, `MemoPierKit/{ManagedProjects,DataDirectory,DemoCommand,Resources}.swift` | Use XDG state, data and cache directories with user-local defaults. Keep `MEMOPIER_HOME` and `MEMOPIER_DATA` isolation, 0700 directories and 0600 stores. Test SwiftPM resource layout and relocated symlinks with `verify-resources`. |
| 8. Protected roots | `MemoPierKit/{GlobalWorkNotes,Identity,ProjectDiscovery,InitCommand}.swift`, `MemoPierHook/main.swift` | Centralize platform rules. Cover `/home`, `/mnt`, `/media`, `/run/media`, `/tmp`, `/var/tmp`, `/proc`, `/sys` and `/dev`. Use actual mount boundaries, test bind mounts and refuse the login home. Use a private cache workspace for demo and work-note tests. |
| 9. Background capture | `MemoPierKit/WriterSetup.swift` and `MemoPierWriterKit/WriterCommand.swift` | Keep hooks as the default. Optionally replace the user LaunchAgent with a reviewed `systemd --user` unit. Test enable, disable, stale preview, Undo, restart and absence of a user service manager. |

## Proposed CI

Add an `ubuntu-24.04` job using an official Swift 6 container. Install Git, pkg-config and `libsqlite3-dev`. Run `swift test`, `swift build -c release`, `memopier verify-resources`, `memopier demo --json` and `memopier doctor --json`. Assert doctor exits 2 on a fresh home with no writes. Add a configured fixture for the healthy path. Keep both macOS jobs passing and document any missing host functionality before claiming Linux support.
