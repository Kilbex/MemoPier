import Darwin
import Foundation
import MemoPierKit
import MemoPierWire

package enum WriterCommand {
  private static let usage = "memopier-writer capture --agent claude-code|codex|antigravity | watch | scan [--since 72h] [--dry-run] [--json]"

  package static func run(_ arguments: [String]) -> Int32 {
    let host = arguments.count == 3 && arguments[1] == "--agent" ? AgentHost(rawValue: arguments[2]) : nil
    switch arguments.first {
    case "--version" where arguments.count == 1:
      print(BuildInfo.version)
      return 0
    case "--help" where arguments.count == 1, "-h" where arguments.count == 1:
      print(usage)
      return 0
    case "capture":
      WriterHooks.capture(host)
      return 0
    case "_capture":
      // One worker processes only this event. Bound its lifetime independently
      // of the host and leave no open hook pipes or long-lived helper process.
      // A second Stop can wait out one 60-second rewrite interval.
      alarm(95)
      if let host, let event = ProjectManager.writerHookInput() {
        _ = try? engine().capture(host: host, event: event)
      }
      return 0
    case "watch" where arguments.count == 1:
      watch(engine())
      return 0
    case "scan":
      return scan(Array(arguments.dropFirst()))
    default:
      try? FileHandle.standardError.write(contentsOf: Data((usage + "\n").utf8))
      return 1
    }
  }

  private static func engine() -> WriterEngine {
    WriterEngine(manager: ProjectManager(locations: AgentDetector.cliLocations()))
  }

  private static func scan(_ arguments: [String]) -> Int32 {
    var hours: Int?, dryRun = false, json = false
    var args = arguments.makeIterator()
    func fail(_ code: String, _ message: String) -> Int32 {
      if arguments.contains("--json") {
        emit(.object(["api_version": .number(1), "ok": .bool(false), "error": .object(["code": .string(code), "message": .string(message)])]))
      } else { try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8)) }
      return 1
    }
    while let arg = args.next() {
      switch arg {
      case "--help", "-h":
        print(usage)
        return 0
      case "--dry-run" where !dryRun: dryRun = true
      case "--json" where !json: json = true
      case "--since" where hours == nil:
        guard let value = args.next(), value.hasSuffix("h"), let n = Int(value.dropLast()), (1...72).contains(n) else {
          return fail("invalid_request", "Choose a scan window from 1h to 72h.")
        }
        hours = n
      default: return fail("invalid_request", usage)
      }
    }
    do {
      let report = try engine().scan(hours: hours ?? 72, dryRun: dryRun)
      if json { emit(.object(["api_version": .number(1), "ok": .bool(true), "result": report.json])) }
      else {
        switch report.status {
        case "disabled": print("The writer is disabled. Run memopier writer enable to review setup.")
        case "off": print("Work notes are off.")
        case "yielded": print("Another note writer is active.")
        default:
          let count = dryRun ? "\(report.planned) notes would be written" : "\(report.written) notes written"
          print("\(report.inspected) sessions inspected. \(count). \(report.deferred) deferred. \(report.failures) failed.")
        }
      }
      return 0
    } catch MPError.refused where !TextSafety.hasBundledSecretRules {
      return fail("missing_rules", "Secret screening rules are unavailable. Reinstall MemoPier.")
    } catch {
      return fail("writer_unavailable", "The scan could not verify writer policy or open the note store.")
    }
  }

  private static func emit(_ value: MemoryJSON) {
    if let data = try? Wire.encode(value) { print(String(decoding: data, as: UTF8.self)) }
  }

  private static func watch(_ engine: WriterEngine) {
    let stopped = DispatchSemaphore(value: 0)
    let signals = [SIGINT, SIGTERM].map { number in
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler { stopped.signal() }
      source.resume()
      return source
    }
    var admitted = false
    defer {
      for source in signals { source.cancel() }
      engine.manager.lockWait = 0.2
      if admitted { try? engine.manager.noteWriterStopped(reason: .other) }
    }
    while engine.manager.standaloneWriterMode() == "daemon" {
      let report = autoreleasepool { try? engine.scan(watch: true) }
      if report?.status == "scanned" { admitted = true }
      if stopped.wait(timeout: .now() + 30) == .success { return }
    }
  }
}
