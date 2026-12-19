import Darwin
import Foundation
import MemoPierWire

/// Owner diagnostics use the same policy and host classifiers as a real session.
/// Only explicitly selected metadata is emitted. Never print database rows, settings
/// excerpts, subprocess output or error descriptions from files under inspection.
final class DoctorCommand {
  static let usage = "memopier doctor [--project PATH|ID] [--json] [--verbose] [--check-mcp] [--lang CODE]"
  let manager: ProjectManager
  let binary = LauncherPath.preferred()
  let verbose: Bool
  var locations: Locations { manager.locations }
  var folder = FileManager.default.currentDirectoryPath
  var hasProjectFolder = true
  var project: ManagedProject?
  var codexBriefObserved: Bool?
  var report: [String: MemoryJSON] = ["format": .number(1), "version": .string(BuildInfo.version)]
  var lines = [MemoPierLocalization.format("MemoPier Doctor (v%@)", BuildInfo.version)]
  private var issues: [MemoryJSON] = []

  private init(verbose: Bool) {
    manager = ProjectManager(locations: AgentDetector.cliLocations(), inspectionOnly: true)
    manager.lockWait = 0.25
    manager.snapshotNotesForInspection = true
    self.verbose = verbose
  }

  static func run(_ raw: [String]) throws {
    let extracted = try Command.extractLanguage(Array(raw.dropFirst()))
    if let lang = extracted.language {
      try MemoPierLocalization.withLanguage(lang) { try runLocalized(extracted.remaining) }
    } else {
      try runLocalized(extracted.remaining)
    }
  }

  private static func runLocalized(_ rest: [String]) throws {
    var selector: String?
    var options = Set<String>()
    var arguments = rest.makeIterator()
    while let option = arguments.next() {
      switch option {
      case "--help", "-h":
        print(usage)
        return
      case "--project":
        guard selector == nil, let value = arguments.next(), !value.isEmpty, !value.hasPrefix("--")
        else { throw MPError.invalid(usage) }
        selector = value
      case "--check-mcp", "--verbose", "--json": options.insert(option)
      default: throw MPError.invalid(usage)
      }
    }
    let doctor = DoctorCommand(verbose: options.contains("--verbose"))
    doctor.installation()
    doctor.currentProject(selector)
    doctor.agents()
    doctor.workNotes()
    if options.contains("--check-mcp"), doctor.hasProjectFolder { doctor.probe() }
    try doctor.finish(json: options.contains("--json"))
  }

  func issue(_ code: String, _ message: String, _ fix: String, error: Bool = false) {
    issues.append(.object(["severity": .string(error ? "error" : "warning"), "code": .string(code),
                           "message": .string(message), "fix": .string(fix)]))
  }

  func row(_ label: String, _ value: String) {
    lines.append("  " + MemoPierLocalization.padColumn(label, minWidth: 22) + value)
  }

  func display(_ path: String) -> String {
    // A damaged installation must still explain the problem without printing
    // paths that could contain credentials only the bundled rules recognize.
    guard TextSafety.hasBundledSecretRules else { return "[path withheld]" }
    var value = path
    for home in [locations.home.path, Locations.currentUserHome, NSHomeDirectory()] where home != "/" {
      value = value == home ? "~" : value.replacingOccurrences(of: home + "/", with: "~/")
    }
    return AgentSurface.singleLine(TextSafety.redact(value))
  }

  private func finish(json: Bool) throws {
    let errors = issues.filter { $0["severity"] == .string("error") }.count
    let warnings = issues.count - errors
    let code: Int32 = errors > 0 ? 1 : warnings > 0 ? 2 : 0
    let summary = errors > 0
      ? MemoPierLocalization.string("Errors")
      : warnings > 0 ? MemoPierLocalization.string("Needs attention") : MemoPierLocalization.string("Healthy")
    if json {
      report["issues"] = .array(issues)
      report["errors"] = .number(Double(errors))
      report["warnings"] = .number(Double(warnings))
      report["exit_code"] = .number(Double(code))
      report["status"] = .string(code == 0 ? "healthy" : code == 1 ? "error" : "needs_attention")
      try Command.printValue(MemoryJSON.object(report))
    } else {
      if !issues.isEmpty { lines.append("\n" + MemoPierLocalization.string("Action Needed")) }
      for (index, issue) in issues.enumerated() {
        let label = issue["severity"] == .string("error") ? "ERR" : "WARN"
        lines.append("  \(index + 1). [\(label)] \(issue["message"]?.string ?? "")")
        lines.append("     \(issue["fix"]?.string ?? "")")
      }
      let errWord = MemoPierLocalization.string(errors == 1 ? "error" : "errors")
      let warnWord = MemoPierLocalization.string(warnings == 1 ? "warning" : "warnings")
      lines.append("\n" + MemoPierLocalization.format("%@ (%lld %@, %lld %@)", summary, errors, errWord, warnings, warnWord))
      print(lines.joined(separator: "\n"))
    }
    if code != 0 { throw MemoryCommandExit(code: code) }
  }

  private func installation() {
    let executable = LauncherPath.isExecutable(binary)
    let symlink = (try? FileManager.default.destinationOfSymbolicLink(atPath: binary)) != nil
    let rules = TextSafety.addedSecretRuleCount
    let intact = (try? Resources.verifyIntegrity()) != nil && rules > 0
    if !executable {
      issue("binary", "The MemoPier executable is unavailable.", "Reinstall MemoPier.", error: true)
    }
    if !intact {
      issue("resources", "\(Resources.bundleName) is missing or corrupt.",
            "Reinstall MemoPier and run memopier verify-resources.", error: true)
    }
    lines.append("\n" + MemoPierLocalization.string("Installation"))
    row(MemoPierLocalization.string("Binary"), display(binary) + (symlink ? MemoPierLocalization.string(" (stable symlink)") : ""))
    row(MemoPierLocalization.string("Resource Bundle"), intact ? MemoPierLocalization.format("Loaded (%lld secret rules, tokenizer OK)", rules) : MemoPierLocalization.string("Missing or corrupt"))
    var info = stat()
    let directory = manager.directory.path
    var mode: String?
    if lstat(directory, &info) == 0 {
      if info.st_mode & S_IFMT != S_IFDIR || access(directory, R_OK | X_OK) != 0 {
        issue("control_directory", "MemoPierControl is unavailable or redirected.",
              "Check the control directory's ownership and permissions.", error: true)
      } else {
        let permissions = String(format: "%04o", info.st_mode & 0o7777)
        mode = permissions
        if permissions != "0700" {
          issue("control_permissions", "MemoPierControl has permissions \(permissions).",
                "Restrict MemoPierControl to its owner with chmod 700.")
        }
      }
    } else if errno != ENOENT {
      issue("control_directory", "Cannot inspect MemoPierControl.", "Check directory permissions.", error: true)
    }
    row(MemoPierLocalization.string("Control Directory"), display(directory) + " (\(mode ?? MemoPierLocalization.string("absent or unavailable")))")
    report["installation"] = .object([
      "binary": .string(display(binary)), "executable": .bool(executable), "stable_symlink": .bool(symlink),
      "bundle": .bool(Resources.bundle != nil), "resources_verified": .bool(intact),
      "secret_rules": .number(Double(rules)), "control_directory": .string(display(directory)),
      "control_mode": mode.map(MemoryJSON.string) ?? .null,
    ])
  }

  private func currentProject(_ selector: String?) {
    let registry: ProjectRegistry
    let boundary: String
    do {
      registry = try manager.locked { try manager.load() }
      if let selected = registry.projects.first(where: { $0.id == selector }) {
        project = selected
        folder = selected.root
        boundary = selected.root
      } else {
        let candidate = Wire.canonical(selector ?? folder)
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate, isDirectory: &directory), directory.boolValue else {
          hasProjectFolder = false
          issue("unknown_project", "No matching folder or registered project ID.",
                "Use memopier project inspect to check registered IDs.", error: true)
          return
        }
        folder = candidate
        let resolved = try manager.locked { try manager.resolve(folder) }
        project = resolved?.0
        boundary = resolved?.1 ?? folder
      }
    } catch MPError.lockBusy {
      if selector != nil { hasProjectFolder = false }
      issue("policy_busy", "The policy lock is busy.", "Retry memopier doctor when setup finishes.")
      return
    } catch {
      if selector != nil { hasProjectFolder = false }
      issue("registry", "The project registry is unreadable or corrupt.",
            "Check MemoPierControl/projects.json and restore a known good backup.", error: true)
      return
    }
    lines.append("\n" + MemoPierLocalization.format("Current Folder (%@)", display(folder)))
    var result: [String: MemoryJSON] = ["folder": .string(display(folder)), "registered": .bool(project != nil)]
    defer { report["project"] = .object(result) }
    do {
      guard let project else {
        row(MemoPierLocalization.string("Project Memory"), MemoPierLocalization.string("Unregistered"))
        issue("unregistered", MemoPierLocalization.string("Project Memory is not configured here."), MemoPierLocalization.string("Run memopier init in this folder."))
        var walk = RepositoryWalk()
        if let repo = walk.repository(folder) {
          try ProjectManager.checkTracked(repo.top, requireGit: true)
          if repo.top != folder { try ProjectManager.checkTracked(folder, requireGit: true) }
        }
        result["tracked_artifacts"] = .bool(false)
        return
      }
      let id = display(project.id)
      result["id"] = .string(id)
      result["enabled"] = .bool(project.enabled)
      row(MemoPierLocalization.string("Project Memory"), "\(project.enabled ? MemoPierLocalization.string("Enabled") : MemoPierLocalization.string("Disabled")) (\(id))")
      if !project.enabled {
        issue("project_disabled", MemoPierLocalization.string("Project Memory is disabled."), MemoPierLocalization.string("To enable it, run memopier init in this folder."))
      }
      // Validate a disabled registration without enabling it. A newly registered,
      // never-enabled project legitimately has a manifest but no database yet.
      var check = project
      check.enabled = true
      try manager.validate(check, path: boundary, creating: !project.enabled && !project.initialized)
      result["binding"] = .string("valid")
      result["tracked_artifacts"] = .bool(false)
      row(MemoPierLocalization.string("Git Safety"), MemoPierLocalization.string("No tracked memory artifacts"))
      let includes = try manager.includeStatus(project, in: registry).array ?? []
      // includeStatus checks folder, store and manifest identity. Also verify
      // each admitted SQLite store before counting it as readable.
      var readable = 0, disabled = 0
      for item in includes {
        guard let member = registry.projects.first(where: { $0.id == item["id"]?.string }) else { continue }
        if !member.enabled { disabled += 1 }
        else if item["readable"] == .bool(true), (try? checkedStore(member)) != nil { readable += 1 }
      }
      result["included"] = .number(Double(includes.count))
      result["readable"] = .number(Double(readable))
      if !includes.isEmpty { row(MemoPierLocalization.string("Included projects"), MemoPierLocalization.format("%lld of %lld readable", readable, includes.count)) }
      if readable < includes.count {
        issue("includes", "An included project is disabled or unavailable.", "Review includes with memopier project inspect.",
              error: readable + disabled < includes.count)
      }
      if !project.initialized { return }
      let file = display(project.store + "/memopier.sqlite")
      result["store"] = .string(file)
      row(MemoPierLocalization.string("Canonical Store"), file)
      let (db, schema) = try checkedStore(project)
      result["quick_check"] = .string("ok")
      result["schema"] = .number(Double(schema))
      guard schema == Store.currentSchema else {
        issue("schema", "Project Memory uses an older schema.", "Open an enabled project session to upgrade the store.")
        return
      }
      result["memories"] = try memoryCounts(db, id: project.id, path: boundary)
      let since = max(project.enabledAt ?? 0, (try? manager.connectionAppliedAt(.codex)) ?? 0)
      codexBriefObserved = try db.run("""
        SELECT 1 FROM memory_audit WHERE workspace_id=? AND json_extract(json,'$.operation')='brief.delivered'
          AND json_extract(json,'$.actor')='codex' AND json_extract(json,'$.detail.format')='codex-hook'
          AND json_extract(json,'$.timestamp')>=CAST(? AS REAL) LIMIT 1
        """, [project.id, String(since)]).first != nil
    } catch let e as MemoryAPIError where e.code == "tracked_artifacts" {
      result["tracked_artifacts"] = .bool(true)
      issue("tracked_artifacts", "Git tracks .memopier or other private memory artifacts.",
            "Review git ls-files -- .memopier Herdway/Memory Herdway/.memopier-managed and untrack those files.", error: true)
    } catch {
      let code = (error as? MemoryAPIError)?.code ?? "store"
      if result["binding"] == nil { result["binding"] = .string(code) }
      issue(code, "Project binding or canonical SQLite store failed validation.",
            "Review memopier project inspect and preview memopier project recover before making changes.", error: true)
    }
  }

  private func checkedStore(_ project: ManagedProject) throws -> (Database, Int) {
    let store = URL(fileURLWithPath: project.store)
    guard try DataDirectory.hasValidMarker(Locations(home: locations.home, data: store)) else {
      throw MemoryAPIError("identity_conflict", "Missing ownership marker")
    }
    let db = try Database(store.appendingPathComponent("memopier.sqlite"), readOnly: true, managementInspection: true)
    try db.run("PRAGMA busy_timeout=250")
    try quickCheck(db)
    guard try db.run("SELECT 1 FROM workspaces WHERE id=? AND kind='managed'", [project.id]).first != nil,
      let schema = try db.run("PRAGMA user_version").first?["user_version"].flatMap(Int.init),
      (1...Store.currentSchema).contains(schema)
    else { throw MPError.invalid("Unsupported project store") }
    return (db, schema)
  }

  func quickCheck(_ db: Database) throws {
    guard try db.run("PRAGMA quick_check(1)").first?.values.first == "ok" else {
      throw MPError.invalid("SQLite quick check failed")
    }
  }

  private func memoryCounts(_ db: Database, id: String, path: String) throws -> MemoryJSON {
    let branch = Run.git(path, ["symbolic-ref", "--quiet", "--short", "HEAD"])
    let identities = [Wire.persistentIdentity(path), Wire.fileIdentity(path)].compactMap { $0 }
    let (scope, values) = MemoryService.applicabilitySQL(branch: branch, identities: identities)
    let counts = try db.run("""
      SELECT COUNT(*) AS live, COUNT(*) FILTER (WHERE json_extract(r.json,'$.reviewedBy')='user'
        AND coalesce(json_extract(r.json,'$.startupAllowed'),1)=1) AS startup
      FROM records r JOIN memory_search s ON r.id=s.id AND r.workspace_id=s.workspace
      WHERE r.workspace_id=? AND r.status='active' AND json_extract(r.json,'$.handoff') IS NULL
        AND (json_extract(r.json,'$.expiresAt') IS NULL OR json_extract(r.json,'$.expiresAt')>CAST(? AS REAL))
      """ + scope, [id, String(Date().timeIntervalSince1970)] + values).first
    let live = Int(counts?["live"] ?? "") ?? 0
    let startup = Int(counts?["startup"] ?? "") ?? 0
    let drafts = try db.run("SELECT COUNT(*) AS n FROM records WHERE workspace_id=? AND status='candidate'", [id])
      .first?["n"].flatMap(Int.init) ?? 0
    row(MemoPierLocalization.string("Memories"), MemoPierLocalization.format("%lld startup, %lld recall-only, %lld drafts", startup, live - startup, drafts))
    return .object(["active": .number(Double(live)), "startup": .number(Double(startup)),
                    "recall_only": .number(Double(live - startup)), "drafts": .number(Double(drafts))])
  }
}
