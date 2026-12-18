import Darwin
import Foundation
import MemoPierKit
import MemoPierWire

enum WriterHooks {
  /// Only the holder of a session lock waits out a cooldown. Later hooks
  /// update one byte in the lock, then exit. The transcript supplies the new
  /// text. The byte preserves the last Antigravity Stop outcome, which can
  /// be absent from that transcript. No event text or error is persisted.
  private static let outcomes = ["NO_TOOL_CALL", "MAX_TOKEN_BUDGET_EXCEEDED", "MAX_INVOCATIONS", "ERROR", "USER_CANCELED"]

  static func notify(_ file: URL, event: MemoryJSON) {
    let fd = open(file.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == geteuid(), info.st_nlink == 1, info.st_size <= 1 else { return }
    var code = UInt8(outcomes.firstIndex(of: event["terminationReason"]?.string ?? "") ?? outcomes.count)
    _ = pwrite(fd, &code, 1, 0)
  }

  static func latest(_ event: MemoryJSON, lock: URL, previous: String?) -> MemoryJSON {
    guard Wire.fileIdentity(lock.path, trackRegularFileChanges: true) != previous,
          var updated = event.object else { return event }
    updated["error"] = nil
    updated["terminationReason"] = nil
    if let code = try? IO.read(lock, limit: 1).first, Int(code) < outcomes.count {
      updated["terminationReason"] = .string(outcomes[Int(code)])
    }
    return .object(updated)
  }

  /// Even a malformed or timed-out event is a successful no-op for the host.
  /// A private pipe keeps hook data out of argv, logs and temporary files.
  static func capture(_ host: AgentHost?) {
    let event = ProjectManager.writerHookInput()
    try? FileHandle.standardOutput.write(contentsOf: Data("{}\n".utf8))
    guard let host, let object = event?.object else { return }
    let allowed: Set<String> = ["hook_event_name", "hookEventName", "session_id", "conversationId",
      "cwd", "workspacePaths", "transcript_path", "transcriptPath", "terminationReason", "error"]
    var envelope = object.filter { allowed.contains($0.key) }
    // An oversized error cannot be cut before secret screening. Omit it.
    if let error = envelope["error"], (try? Wire.encode(error).count) ?? Int.max > 4096 {
      envelope.removeValue(forKey: "error")
    }
    guard let data = try? Wire.encode(envelope), data.count <= 12 << 10,
          let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { return }
    var pipeFD: [Int32] = [0, 0]
    guard pipe(&pipeFD) == 0 else { return }
    defer { close(pipeFD[0]); close(pipeFD[1]) }
    guard fcntl(pipeFD[1], F_SETFL, O_NONBLOCK) == 0,
      data.withUnsafeBytes({ Darwin.write(pipeFD[1], $0.baseAddress, $0.count) }) == data.count else { return }

    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else { return }
    defer { posix_spawn_file_actions_destroy(&actions) }
    guard posix_spawnattr_init(&attributes) == 0 else { return }
    defer { posix_spawnattr_destroy(&attributes) }
    var mask = sigset_t()
    sigemptyset(&mask)
    guard posix_spawn_file_actions_adddup2(&actions, pipeFD[0], STDIN_FILENO) == 0,
      posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
      posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
      posix_spawnattr_setsigmask(&attributes, &mask) == 0,
      posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID)) == 0
    else { return }
    let arguments: [String] = [executable, "_capture", "--agent", host.rawValue]
    let args = arguments.map { strdup($0) }
    let env = ProcessInfo.processInfo.environment.map { strdup($0.key + "=" + $0.value) }
    defer { args.forEach { free($0) }; env.forEach { free($0) } }
    var argv = args + [nil], envp = env + [nil], pid: pid_t = 0
    _ = argv.withUnsafeMutableBufferPointer { a in
      envp.withUnsafeMutableBufferPointer { e in
        posix_spawn(&pid, executable, &actions, &attributes, a.baseAddress!, e.baseAddress!)
      }
    }
  }
}
