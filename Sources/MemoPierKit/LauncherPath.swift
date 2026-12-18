import Darwin
import Foundation
import MemoPierWire

/// Keep the stable entry point the owner actually launched, without trusting
/// an arbitrary symlink in a checkout or an unrelated executable on PATH.
enum LauncherPath {
  static var stableDirectories: [String] {
    var directories = [
      "/opt/homebrew/bin", "/usr/local/bin", "/opt/homebrew/opt/memopier/bin",
      "/usr/local/opt/memopier/bin",
      NSHomeDirectory() + "/.local/bin",
    ]
    let canonicalHomeBin = Locations.currentUserHome + "/.local/bin"
    if !directories.contains(canonicalHomeBin) { directories.append(canonicalHomeBin) }
    return directories
  }

  static func executable(
    named name: String, path: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
  ) -> String? {
    guard !name.isEmpty, !name.contains("/") else { return nil }
    for directory in path.split(separator: ":") where directory.hasPrefix("/") {
      let candidate = URL(fileURLWithPath: String(directory), isDirectory: true)
        .appendingPathComponent(name).path
      if isExecutable(candidate) { return candidate }
    }
    return nil
  }

  static func isExecutable(_ file: String) -> Bool {
    var info = stat()
    return !file.contains("\0") && stat(file, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
      && FileManager.default.isExecutableFile(atPath: file)
  }

  static func preferred(
    argv0: String = CommandLine.arguments[0], executableURL: URL? = Bundle.main.executableURL,
    path: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
    stableDirectories: [String] = stableDirectories
  ) -> String {
    guard let executableURL else { return "" }
    let target = executableURL.resolvingSymlinksInPath().path
    let spelling = argv0.contains("/") ? argv0 : executable(named: argv0, path: path)
    guard let spelling else { return target }
    let candidate = URL(fileURLWithPath: spelling).standardizedFileURL
    guard candidate.lastPathComponent == "memopier",
      stableDirectories.contains(candidate.deletingLastPathComponent().path),
      (try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path)) != nil,
      isExecutable(candidate.path),
      candidate.resolvingSymlinksInPath().path == target
    else { return target }
    return candidate.path
  }
}
