import Darwin
import Foundation

/// A host may stop reading stdout while the policy lock is held through delivery.
/// Bound pipe backpressure so that this client cannot prevent project disablement or
/// all other agents' requests. A failed/partial frame terminates the transport; writing
/// a second JSON error after it would corrupt framing and can block again.
enum MemoryOutput {
  struct Failure: Error {}

  static func write(_ data: Data, descriptor: Int32 = STDOUT_FILENO, timeout: Double = 1) throws {
    let flags = fcntl(descriptor, F_GETFL)
    let noSignal = fcntl(descriptor, F_GETNOSIGPIPE)
    guard flags >= 0, noSignal >= 0,
      fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
    else { throw Failure() }
    defer { _ = fcntl(descriptor, F_SETFL, flags) }
    guard fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0 else { throw Failure() }
    defer { _ = fcntl(descriptor, F_SETNOSIGPIPE, noSignal) }
    let end = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeout) * 1e9)
    try data.withUnsafeBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        guard DispatchTime.now().uptimeNanoseconds < end else { throw Failure() }
        let count = Darwin.write(
          descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
        if count > 0 {
          offset += count
          continue
        }
        if count < 0 && errno == EINTR { continue }
        guard count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) else { throw Failure() }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < end else { throw Failure() }
        var target = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&target, 1, Int32((end - now) / 1_000_000) + 1)
        if ready < 0 && errno == EINTR { continue }
        guard ready > 0, target.revents & Int16(POLLOUT) != 0 else { throw Failure() }
      }
    }
  }
}
