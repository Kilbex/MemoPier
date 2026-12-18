# Reviewed connections and project recovery

Run `memopier init --dry-run` for a setup preview, or use the individual owner commands below. Project registration, connection changes and backup recovery are unavailable to agent tools. Herdway exposes the same owner operations in its desktop interface.

## Connect, update, disconnect and undo

Choose Claude Code, Codex or Antigravity, preview the exact settings diff, then apply. One
agent-wide entry serves every enabled project. Claude uses `.claude.json`, Codex uses
`.codex/config.toml` and Antigravity uses `.gemini/config/mcp_config.json`.
Antigravity's optional startup hook lives in `.gemini/config/hooks.json` and is part of
the same reviewed change. See [host adapters](host-adapters.md) for the optional `--app-bridge` skill.
Existing unrelated settings and formatting are preserved. The TOML editor uses
parsed source positions, including quoted keys and multiline string boundaries.
Malformed files and foreign or externally edited entries remain visible conflicts.
A project override is called out because it can supersede the agent-wide entry.

Each apply compares the preview's settings bytes, permissions and project
authorization again, and journals the original bytes before writing. Use the printed receipt with `project undo-connection` to restore the original settings. Undo refuses intervening
edits; **Disconnect** removes only the unchanged MemoPier entry while preserving
other edits. A moved MemoPier executable can be updated through a new preview if its
entry still matches the last owned configuration. Configuration changes require a
fresh handshake; an unknown host (including unqualified Desktop) stays Pending.
Connected still means handshake evidence, not a running agent or task usefulness.

```sh
memopier project connect --project PROJECT_ID --agent codex --binary /absolute/memopier
memopier project connect --project PROJECT_ID --agent codex --binary /absolute/memopier \
  --apply --review-token TOKEN_FROM_PREVIEW
memopier project disconnect --project PROJECT_ID --agent codex --binary /absolute/memopier
memopier project undo-connection --undo RECEIPT_FROM_APPLY
```

Connection setup preserves native memory and instruction files. With `--digest-hook`, Codex setup includes the startup hook in the same reviewed preview/apply/undo group. The owner still trusts its exact definition in Codex `/hooks` or Desktop Settings > Hooks. Disconnect affects future host sessions across projects. To revoke
already-open memory sessions immediately, disable the project. Neither operation
can retract context already delivered to an agent.

The settings shapes follow the [official Codex MCP documentation](https://learn.chatgpt.com/docs/extend/mcp?surface=cli)
and [Claude Code MCP documentation](https://code.claude.com/docs/en/mcp). Supported
host versions still require local qualification after upgrades.

## Export and restore

Export uses the [SQLite online backup API](https://www.sqlite.org/backup.html), so
committed WAL pages are included. The result is one standalone SQLite database,
including memory IDs, revisions, evidence, creator/approver, audit events and retry
receipts. It contains no device registry or authorization. Exports are private
(mode 0600), integrity checked, and atomically published without replacing an
existing destination. An owner can export a disabled project without enabling it.

```sh
memopier project export --project PROJECT_ID --out /absolute/new-backup.sqlite
memopier project recover --project PROJECT_ID --path /absolute/new-project \
  --from /absolute/new-backup.sqlite
# Review the identity, counts and destination, then repeat with:
# --apply --review-token TOKEN_FROM_PREVIEW
```

Restore requires a new destination with no `.memopier (or Git metadata)`. It never merges or
replaces the current store. This preserves edits made after the backup. Recovery
validates schema, integrity, project identity and the reviewed snapshot hash,
publishes the complete store, preserves its identity, clears worktree attachments
and leaves it **disabled**. Re-enable only at the recovered project. The original
store remains available for an explicit rebind if needed. Sources remain snapshots;
restoring them does not prove they match current files.

On a new device, select **Use identity from backup**, or omit `--project` with
`recover --from`. The portable identity is retained in a new disabled registration.
No handshake history or enabled state is imported. Only current schema-3 snapshots
are accepted; export through the current engine before migrating an older backup.

An interrupted publish can leave a complete unregistered destination. Inspect it
and explicitly rebind it; recovery never treats those files as permission to enable
memory. If device registration is absent, repeat recovery into a fresh directory.

## Moved folders and explicit copies

Use Recover Memory without a backup to select a moved project's new directory.
An actual move must match the stored filesystem identity. A copied folder requires
**Adopt a copied folder** (`--adopt` on the CLI); its manifest alone is insufficient.
Rebinding leaves history in place, revokes old sessions, clears attachments and
starts disabled. The existing `project rebind` command remains compatible; the
new `project recover` command adds an immutable, version-checked preview.

The canonical store is still `./.memopier (or Git metadata)`. No Markdown mirror, second memory
format, cloud synchronization, model service or capture daemon is introduced.

Codex startup hook installation is now included in Herdway’s preview/apply/undo flow. The CLI opts in with `project connect --digest-hook`. Disconnect removes an owned hook while preserving unrelated handlers. Trust remains a Codex host decision; installation alone does not establish trust. See [official hook guidance](https://learn.chatgpt.com/docs/hooks).

Empty or JSON-whitespace-only owner settings files are connectable. Preview interprets them as an empty object; Apply records their exact original bytes, and Undo restores the original empty file or whitespace. This applies to Claude and Antigravity MCP settings and Codex/Antigravity startup hooks. Nonempty malformed JSON, duplicate keys, foreign entries, and settings changed after preview still require owner attention and are never silently replaced.

The Mac-wide connection inspection is read-only, including a completely fresh home: Recheck creates no policy lock, registry, journal, database, or settings file. An owned missing/moved helper or absent hook can be repaired through the same exact preview, Apply, and Undo flow. Malformed settings, foreign edited hooks, and disabled owner controls remain explicit conflicts; a helper missing from the currently installed Herdway requires reinstalling Herdway.

Observed connection/read evidence belongs to the current settings fingerprint, current engine source, and the time after Apply. A removed helper, changed settings, Apply, or Undo cannot inherit a stale “Report read” state. A report's displayed client belongs to the connection that actually read it, even if another client connected later. Unbound App connections never count as a successful connection or report read.

SQLite may advance the existing shared-memory (`-shm`) sidecar modification time while taking a read lock. Recheck leaves its final bytes and inode unchanged, and leaves settings, registry, database and WAL bytes and modification times unchanged. It does not use stale immutable reads or copy the store to claim a stronger filesystem guarantee.
