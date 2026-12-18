import Foundation
import MemoPierKit
import MemoPierWire

struct WriterFiling {
  let root: WorkNoteRoot
  var paths: [String] = []
  var incomplete = false

  /// Group before cutting the list so the count is per repository and includes
  /// changes beyond the thirty displayed rows. Nested repos have their own policy.
  static func partition(_ paths: [String], launch: WorkNoteRoot, home: URL,
                        inventory: WriterInventory) -> [WriterFiling] {
    var primary = WriterFiling(root: launch)
    var others: [String: WriterFiling] = [:]
    var folders: [String: WorkNoteRoot?] = [:]
    for path in paths {
      guard WriterTranscriptReader.validPath(path) else {
        primary.incomplete = true
        continue
      }
      if inventory.agentFolder(path) { continue }
      var parent = (path as NSString).deletingLastPathComponent
      // Deleted paths need not have a surviving immediate parent.
      while parent != "/", !FileManager.default.fileExists(atPath: parent) {
        parent = (parent as NSString).deletingLastPathComponent
      }
      if folders[parent] == nil {
        folders.updateValue(try? WorkNoteRoot.resolve(parent, home: home), forKey: parent)
      }
      guard let folder = folders[parent] ?? nil, !inventory.agentFolder(folder.path) else {
        // Edits in temporary, user-home, or agent folders outside any eligible project root
        // are excluded without claiming project file coverage is incomplete.
        continue
      }
      if folder.key.hasPrefix("git_"), folder.key != launch.key {
        if Wire.under(path, folder.path), path != folder.path {
          // Linked worktrees share a key, but never transplant relative paths
          // from one worktree to a different checkout.
          if let other = others[folder.key], other.root.path != folder.path {
            others[folder.key]?.incomplete = true
          } else {
            others[folder.key, default: WriterFiling(root: folder)].paths.append(String(path.dropFirst(folder.path.count + 1)))
          }
        }
      } else if (folder.key == launch.key || !folder.key.hasPrefix("git_")),
        Wire.under(path, launch.path), path != launch.path {
        primary.paths.append(String(path.dropFirst(launch.path.count + 1)))
      }
    }
    return [primary] + others.values.sorted {
      $0.paths.count == $1.paths.count ? $0.root.path < $1.root.path : $0.paths.count > $1.paths.count
    }
  }

  func fields(_ session: TranscriptSession, primary: Bool, catchUp: Bool,
              now: Double, gitBudget: inout Double) -> MemoryJSON {
    var fields = session.fields
    fields["writer"] = .string("memopier-writer")
    fields["observed"] = .number(now)
    fields["catch_up"] = .bool(catchUp)
    fields["filed_as"] = .string(primary ? "started_here" : "changed_files_here")
    if incomplete { fields["files_incomplete"] = .bool(true) }
    fields["files_total"] = .number(Double(paths.count))
    let listed = Array(paths.prefix(30))
    let states = gitStatus(listed, budget: &gitBudget)
    if !states.isEmpty { fields["git_read_at"] = .number(now) }
    fields["files"] = .array(listed.map { path in
      var row: [String: MemoryJSON] = ["path": .string(path)]
      row["git"] = states[path].map(MemoryJSON.string)
      return .object(row)
    })
    return .object(fields)
  }

  /// Git is optional. Limit it to literal listed paths, one three-second
  /// budget across the entire pass, and no inherited repository routing.
  private func gitStatus(_ listed: [String], budget: inout Double) -> [String: String] {
    guard budget > 0, root.key.hasPrefix("git_"), !listed.isEmpty else { return [:] }
    let start = ProcessInfo.processInfo.systemUptime
    defer { budget -= ProcessInfo.processInfo.systemUptime - start }
    let args = ["--no-optional-locks", "--literal-pathspecs", "-c", "core.fsmonitor=false",
      "-c", "core.hooksPath=/dev/null", "-C", root.path, "status", "--porcelain=v1", "-z",
      "--no-renames", "--ignore-submodules=all", "--untracked-files=all", "--"] + listed
    guard let result = try? Run.command("/usr/bin/git", args, timeout: budget, outputLimit: 64 << 10,
      environment: ["HOME": "/var/empty", "PATH": "/usr/bin:/bin", "LC_ALL": "C"]), result.status == 0 else { return [:] }
    var states: [String: String] = [:]
    for row in result.output.split(separator: "\0") {
      // Run.command trims the leading space of the first unstaged entry.
      guard let path = listed.first(where: {
        (2...3).contains(row.count - $0.count) && row.hasSuffix(" " + $0)
      }) else { continue }
      let code = row.dropLast(path.count + 1)
      if code == "??" { states[path] = "untracked" }
      else if code.contains("U") { states[path] = "conflicted" }
      else if code.contains("D") { states[path] = "deleted" }
      else if code.contains("A") { states[path] = "added" }
      else if code.contains("M") { states[path] = "modified" }
    }
    return states
  }
}
