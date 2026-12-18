import Darwin
import Foundation
import MemoPierWire

/// Pins both publication and comparison to one directory descriptor. A pathname
/// resolving to the same text is insufficient after a directory has been moved.
final class AnchoredDirectory {
  let descriptor: Int32
  private let requested: URL
  private let canonical: String

  private static func physicalDirectory(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  init(_ directory: URL) throws {
    requested = directory
    canonical = Self.physicalDirectory(directory.path) ?? Wire.canonical(directory.path)
    descriptor = open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else {
      throw MPError.invalid("Cannot open parent: \(directory.path)")
    }
  }
  deinit { close(descriptor) }

  private func validate() throws {
    var pinned = stat()
    var current = stat()
    guard Self.physicalDirectory(requested.path) == canonical,
      fstat(descriptor, &pinned) == 0, lstat(canonical, &current) == 0,
      current.st_mode & S_IFMT == S_IFDIR,
      pinned.st_dev == current.st_dev, pinned.st_ino == current.st_ino
    else { throw MPError.conflict("Parent changed while preparing write: \(requested.path)") }
  }

  private func check(_ name: String, expected: String??, expectedMode: Int16??) throws {
    try validate()
    guard expected != nil || expectedMode != nil else { return }
    let fd = openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    var data: Data?
    var mode: Int16?
    if fd < 0 {
      guard errno == ENOENT else {
        throw MPError.refused("Cannot inspect write target: \(requested.path)/\(name)")
      }
    } else {
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
        throw MPError.refused("Not a regular write target: \(requested.path)/\(name)")
      }
      mode = Int16(info.st_mode & 0o7777)
      data = try IO.read(
        fd, path: requested.appendingPathComponent(name).path,
        limit: IO.maximumWriteFileSize)
    }
    if let expected, data.map(IO.hash) != expected {
      throw MPError.conflict("Changed while preparing write: \(requested.path)/\(name)")
    }
    if let expectedMode, mode != expectedMode {
      throw MPError.conflict("Mode changed while preparing write: \(requested.path)/\(name)")
    }
    try validate()
  }

  func replace(_ temporary: String, target: String, expected: String??, expectedMode: Int16??)
    throws
  {
    try check(target, expected: expected, expectedMode: expectedMode)
    guard renameat(descriptor, temporary, descriptor, target) == 0 else {
      throw MPError.invalid("Atomic rename failed: \(requested.path)/\(target)")
    }
    _ = fsync(descriptor)
  }

  func remove(_ name: String, expected: String?, expectedMode: Int16?) throws {
    try check(name, expected: .some(expected), expectedMode: .some(expectedMode))
    if expected != nil {
      guard unlinkat(descriptor, name, 0) == 0 else {
        throw MPError.invalid("Cannot remove: \(requested.path)/\(name)")
      }
      _ = fsync(descriptor)
    }
  }

  /// Publish a complete private identity file without ever replacing a winner.
  func createIfAbsent(_ data: Data, name: String) throws -> Bool {
    try validate()
    let temporary = ".memopier-identity-" + UUID().uuidString
    let fd = openat(
      descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw MPError.invalid("Cannot prepare repository identity") }
    defer {
      close(fd)
      unlinkat(descriptor, temporary, 0)
    }
    try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
    guard fsync(fd) == 0 else { throw MPError.invalid("Cannot persist repository identity") }
    try validate()
    if linkat(descriptor, temporary, descriptor, name, 0) != 0 {
      if errno == EEXIST { return false }
      throw MPError.invalid("Cannot publish repository identity")
    }
    guard fsync(descriptor) == 0 else {
      throw MPError.invalid("Cannot persist repository identity directory")
    }
    return true
  }
}
