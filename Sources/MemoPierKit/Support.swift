import Darwin
import Foundation
import MemoPierWire

public enum MPError: LocalizedError, CustomStringConvertible {
  case invalid(String)
  case refused(String)
  case conflict(String)
  case lockBusy
  public var errorDescription: String? { description }
  public var description: String {
    switch self {
    case .lockBusy: "Another MemoPier writer is active"
    case .invalid(let s), .refused(let s), .conflict(let s): s
    }
  }
  public var exitCode: Int32 {
    switch self {
    case .invalid: 1
    case .refused: 2
    case .conflict, .lockBusy: 3
    }
  }
}
public enum IO {
  public static let maximumWriteFileSize = 64 << 20
  static var temporaryDirectory: URL {
    // Foundation may resolve Darwin's per-user directory instead of TMPDIR.
    // Qualification supplies an owned directory inside its write fence.
    if let path = ProcessInfo.processInfo.environment["TMPDIR"], path.hasPrefix("/") {
      return URL(fileURLWithPath: path, isDirectory: true)
    }
    return FileManager.default.temporaryDirectory
  }
  public static func hash(_ data: Data) -> String { Wire.sha256(data) }
  public static func hash(_ text: String) -> String { hash(Data(text.utf8)) }
  public static func id(_ text: String) -> String { String(hash(text).prefix(24)) }
  public static func read(_ file: URL, limit: Int = 8 << 20) throws -> Data {
    let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw MPError.invalid("Cannot read \(file.path)") }
    defer { close(fd) }
    return try read(fd, path: file.path, limit: limit)
  }
  static func read(_ fd: Int32, path: String, limit: Int) throws -> Data {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else {
      throw MPError.refused("Not a bounded regular file: \(path)")
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    let data = try handle.read(upToCount: limit + 1) ?? Data()
    guard data.count <= limit else { throw MPError.refused("Read limit: \(path)") }
    return data
  }
  public static func existing(_ file: URL, limit: Int = maximumWriteFileSize) throws -> Data? {
    if !FileManager.default.fileExists(atPath: file.path) {
      // Do not turn a dangling symlink into a new file.
      if (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil {
        throw MPError.refused("Dangling symlink: \(file.path)")
      }
      return nil
    }
    return try read(file, limit: limit)
  }
  public static func mkdir(_ url: URL) throws {
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }
  public static func mode(_ file: URL) throws -> Int16? {
    var info = stat()
    guard lstat(file.path, &info) == 0 else {
      if errno == ENOENT { return nil }
      throw MPError.invalid("Cannot inspect mode: \(file.path)")
    }
    guard info.st_mode & S_IFMT == S_IFREG else {
      throw MPError.refused("Not a regular file: \(file.path)")
    }
    return Int16(info.st_mode & 0o7777)
  }
  public static func atomic(
    _ data: Data, to file: URL, mode: Int16 = 0o600, expected: String?? = nil,
    expectedMode: Int16?? = nil
  ) throws {
    try mkdir(file.deletingLastPathComponent())
    let parent = try AnchoredDirectory(file.deletingLastPathComponent())
    let temp = ".memopier-" + UUID().uuidString
    let fd = openat(
      parent.descriptor, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw MPError.invalid("Cannot create temporary file for \(file.path)") }
    defer {
      close(fd)
      unlinkat(parent.descriptor, temp, 0)
    }
    try data.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        let n = write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw MPError.invalid("Write failed: \(file.path)") }
        offset += n
      }
    }
    guard fchmod(fd, mode_t(mode)) == 0, fsync(fd) == 0 else {
      throw MPError.invalid("Cannot persist data and mode: \(file.path)")
    }
    try parent.replace(
      temp, target: file.lastPathComponent,
      expected: expected, expectedMode: expectedMode)
  }
  static func remove(_ file: URL, expected: String?, expectedMode: Int16?) throws {
    let parent = try AnchoredDirectory(file.deletingLastPathComponent())
    guard Wire.canonical(file.path) == file.path else {
      throw MPError.conflict("Changed while preparing removal: \(file.path)")
    }
    try parent.remove(file.lastPathComponent, expected: expected, expectedMode: expectedMode)
  }
  public static func json<T: Encodable>(_ value: T, to file: URL) throws {
    try atomic(Wire.encode(value), to: file)
  }
  public static func decode<T: Decodable>(_ type: T.Type, _ file: URL, limit: Int = 8 << 20) throws
    -> T
  {
    try JSONDecoder().decode(type, from: read(file, limit: limit))
  }
  public static func text(_ file: URL) throws -> String {
    String(decoding: try read(file), as: UTF8.self)
  }
  public static func files(_ directory: URL, suffix: String? = nil) -> [URL] {
    ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
      ?? [])
      .filter { (try? FileManager.default.destinationOfSymbolicLink(atPath: $0.path)) == nil }
      .map { URL(fileURLWithPath: Wire.canonical($0.path)) }.filter {
        suffix == nil || $0.lastPathComponent.hasSuffix(suffix!)
      }.sorted { $0.path < $1.path }
  }
}
public final class FileLock {
  private let fd: Int32
  #if DEBUG
  /// Thread-local so concurrent fixtures and unrelated locks never mix measurements.
  static var holdObserver: ((TimeInterval) -> Void)? {
    get { Thread.current.threadDictionary["MemoPier.FileLock.hold"] as? (TimeInterval) -> Void }
    set { Thread.current.threadDictionary["MemoPier.FileLock.hold"] = newValue }
  }
  private let acquiredAt: UInt64
  #endif
  /// `wait` bounds how long a caller queues behind another holder. Zero keeps the
  /// historical try-once behaviour for builders that skip work while another runs.
  public init(_ file: URL, wait: TimeInterval = 0, maximumPause: useconds_t = 20_000, shared: Bool = false, existingOnly: Bool = false) throws {
    if !existingOnly { try IO.mkdir(file.deletingLastPathComponent()) }
    fd = open(file.path, (existingOnly ? O_RDONLY : O_RDWR | O_CREAT) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw MPError.invalid("Cannot open lock: \(file.path)") }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      close(fd)
      throw MPError.refused("Lock is not a regular file: \(file.path)")
    }
    let clampedWait = wait.isNaN || wait <= 0 ? 0 : (wait.isFinite ? min(wait, 86_400) : 86_400)
    let (sum, overflow) = DispatchTime.now().uptimeNanoseconds.addingReportingOverflow(
      UInt64(clampedWait * 1e9))
    let deadline = overflow ? UInt64.max : sum
    var pause: useconds_t = 1000
    while flock(fd, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) != 0 {
      guard errno == EWOULDBLOCK || errno == EINTR else {
        close(fd)
        throw MPError.invalid("Cannot acquire the lock")
      }
      guard DispatchTime.now().uptimeNanoseconds < deadline else {
        close(fd)
        throw MPError.lockBusy
      }
      usleep(pause)
      pause = min(pause * 2, max(1_000, min(maximumPause, 20_000)))
    }
    #if DEBUG
    acquiredAt = DispatchTime.now().uptimeNanoseconds
    #endif
  }
  deinit {
    #if DEBUG
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - acquiredAt) / 1e9
    #endif
    flock(fd, LOCK_UN)
    close(fd)
    #if DEBUG
    Self.holdObserver?(elapsed)
    #endif
  }
}
public enum Run {
  #if DEBUG
  static var spawnObserver: (() -> Void)? {
    get { Thread.current.threadDictionary["MemoPier.Run.spawn"] as? () -> Void }
    set { Thread.current.threadDictionary["MemoPier.Run.spawn"] = newValue }
  }
  static var gitInvocationCount: Int {
    get { Thread.current.threadDictionary["MemoPier.Run.gitCalls"] as? Int ?? 0 }
    set { Thread.current.threadDictionary["MemoPier.Run.gitCalls"] = newValue }
  }
  #endif
  public struct Result {
    public let status: Int32
    public let output: String
  }
  // Drain a bounded pipe while waiting; neither a verbose child nor a helper
  // that outlives it can hold a builder forever or fill an unbounded temp file.
  public static func command(
    _ executable: String, _ args: [String], timeout: Double = 3, input: Data? = nil,
    outputLimit: Int = 16 << 20, environment suppliedEnvironment: [String: String]? = nil
  ) throws -> Result {
    try command(executable, args, timeout: timeout, input: input, outputLimit: outputLimit,
                environment: suppliedEnvironment, directory: nil, trimWhitespace: true)
  }
  // Change only the child's directory. A concurrent MCP session must never see a demo cwd.
  static func command(
    _ executable: String, _ args: [String], timeout: Double, input: Data? = nil,
    outputLimit: Int, environment suppliedEnvironment: [String: String]?, directory: URL?,
    trimWhitespace: Bool = true
  ) throws -> Result {
    guard timeout.isFinite, timeout > 0, outputLimit >= 0,
      !([executable] + args).contains(where: { $0.utf8.contains(0) })
    else { throw MPError.invalid("Invalid command bounds or arguments") }
    var descriptors: [Int32] = [0, 0]
    guard pipe(&descriptors) == 0 else { throw MPError.invalid("Cannot create command pipe") }
    let reader = descriptors[0]
    var writer = descriptors[1]
    defer {
      close(reader)
      if writer >= 0 { close(writer) }
    }
    guard fcntl(reader, F_SETFD, FD_CLOEXEC) == 0,
      fcntl(writer, F_SETFD, FD_CLOEXEC) == 0,
      fcntl(reader, F_SETFL, O_NONBLOCK) == 0
    else {
      throw MPError.invalid("Cannot configure command pipe")
    }
    let inputFile = IO.temporaryDirectory.appendingPathComponent(
      "memopier-stdin-" + UUID().uuidString)
    var inputHandle: FileHandle?
    var created = false
    defer {
      try? inputHandle?.close()
      if created { try? FileManager.default.removeItem(at: inputFile) }
    }
    if let input, input.count <= 512 {
      // Fits in PIPE_BUF before spawn. A diagnostic probe leaves no stdin file.
      let pipe = Pipe()
      inputHandle = pipe.fileHandleForReading
      try pipe.fileHandleForWriting.write(contentsOf: input)
      try pipe.fileHandleForWriting.close()
    } else if let input {
      try IO.atomic(input, to: inputFile, expected: .some(nil))
      created = true
      inputHandle = try FileHandle(forReadingFrom: inputFile)
    }
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else {
      throw MPError.invalid("Cannot prepare command actions")
    }
    defer { posix_spawn_file_actions_destroy(&actions) }
    if let directory, posix_spawn_file_actions_addchdir_np(&actions, directory.path) != 0 {
      throw MPError.invalid("Cannot set child working directory")
    }
    guard posix_spawnattr_init(&attributes) == 0 else {
      throw MPError.invalid("Cannot prepare command attributes")
    }
    defer { posix_spawnattr_destroy(&attributes) }
    let stdinResult: Int32
    if let inputHandle {
      stdinResult = posix_spawn_file_actions_adddup2(&actions, inputHandle.fileDescriptor, STDIN_FILENO)
    } else {
      stdinResult = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    }
    guard stdinResult == 0,
      posix_spawn_file_actions_adddup2(&actions, writer, STDOUT_FILENO) == 0,
      posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0
    else { throw MPError.invalid("Cannot configure command stdio") }
    var mask = sigset_t()
    sigemptyset(&mask)
    posix_spawnattr_setsigmask(&attributes, &mask)
    posix_spawnattr_setpgroup(&attributes, 0)
    posix_spawnattr_setflags(
      &attributes,
      Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    var environment = suppliedEnvironment ?? ProcessInfo.processInfo.environment
    if URL(fileURLWithPath: executable).lastPathComponent == "git" {
      // Git invoked from a hook may inherit another repository's routing state.
      for key in environment.keys where key.hasPrefix("GIT_") {
        environment.removeValue(forKey: key)
      }
      environment.merge([
        "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0",
        "GIT_PAGER": "cat", "GIT_NO_LAZY_FETCH": "1",
      ]) { _, new in new }
    }
    let strings = ([executable] + args).map { strdup($0) }
    let variables = environment.map { strdup($0.key + "=" + $0.value) }
    defer {
      strings.forEach { free($0) }
      variables.forEach { free($0) }
    }
    var argv = strings + [nil]
    var env = variables + [nil]
    var pid: pid_t = 0
    let spawned = argv.withUnsafeMutableBufferPointer { a in
      env.withUnsafeMutableBufferPointer { e in
        posix_spawn(&pid, executable, &actions, &attributes, a.baseAddress!, e.baseAddress!)
      }
    }
    guard spawned == 0 else { throw MPError.invalid("Cannot launch \(executable): \(spawned)") }
    #if DEBUG
    spawnObserver?()
    #endif
    close(writer)
    writer = -1
    var status: Int32 = 0
    var exited = false
    var reaped = false
    defer {
      // Kill the process group while pid is still un-reaped so the kernel cannot
      // recycle pid before SIGKILL is delivered to any surviving descendants.
      if !reaped {
        kill(-pid, SIGKILL)
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        reaped = true
      }
    }
    let start = DispatchTime.now().uptimeNanoseconds
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 64 << 10)
    var eof = false
    while true {
      let count = buffer.withUnsafeMutableBytes { read(reader, $0.baseAddress, $0.count) }
      if count > 0 {
        guard result.count <= outputLimit - count else {
          throw MPError.refused("Command output limit exceeded")
        }
        result.append(contentsOf: buffer.prefix(count))
      } else if count == 0 {
        eof = true
      } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
        throw MPError.invalid("Cannot read command output")
      }
      if !exited {
        var info = siginfo_t()
        let waited = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        if waited == 0 {
          if info.si_pid == pid { exited = true }
        } else if errno != EINTR {
          throw MPError.invalid("Cannot wait for command")
        }
      }
      if exited && eof { break }
      let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
      if elapsed >= timeout {
        throw MPError.invalid("Command timed out: \(executable)")
      }
      if count <= 0 {
        if eof {
          // A child can close stdout and keep running. Bound that wait without
          // spinning on POLLHUP, which stays ready after the pipe closes.
          usleep(1000)
        } else {
          // Wake when output/EOF arrives instead of adding a coalesced timer sleep
          // to every short Git check. Keep the same output and process deadlines.
          var ready = pollfd(fd: reader, events: Int16(POLLIN | POLLHUP), revents: 0)
          let remaining = Int32(max(1, min(10, ((timeout - elapsed) * 1000).rounded(.up))))
          if poll(&ready, 1, remaining) < 0 && errno != EINTR {
            throw MPError.invalid("Cannot wait for command output")
          }
        }
      }
    }
    // Terminate any lingering helpers in the child's process group before reaping pid.
    kill(-pid, SIGKILL)
    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    reaped = true
    let exitStatus = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    var decoded = String(decoding: result, as: UTF8.self)
    if trimWhitespace {
      decoded = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
      while decoded.last == "\n" || decoded.last == "\r" { decoded.removeLast() }
    }
    return Result(status: exitStatus, output: decoded)
  }
  public static func git(_ path: String, _ args: [String], input: Data? = nil) -> String? {
    #if DEBUG
    gitInvocationCount += 1
    #endif
    guard
      let result = try? command(
        gitExecutable, ["--no-optional-locks", "-c", "core.fsmonitor=false", "-C", path] + args,
        timeout: 3, input: input, outputLimit: 16 << 20, environment: nil, directory: nil,
        trimWhitespace: false),
      result.status == 0
    else { return nil }
    return result.output
  }
  // /usr/bin/git is a developer-tool dispatcher on macOS. Resolve the selected
  // toolchain once per process; repeated authorization checks still execute Git
  // afresh, with the same sanitized environment and requested working directory.
  // Cache only an executable location, never repository state or authorization.
  private static let gitExecutable: String = {
    guard let resolved = try? command("/usr/bin/xcrun", ["--find", "git"]),
      resolved.status == 0, resolved.output.hasPrefix("/"), !resolved.output.contains("\n"),
      URL(fileURLWithPath: resolved.output).lastPathComponent == "git",
      FileManager.default.isExecutableFile(atPath: resolved.output)
    else { return "/usr/bin/git" }
    return resolved.output
  }()
}
