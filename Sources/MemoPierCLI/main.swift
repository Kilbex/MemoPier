import Darwin
import Foundation
import MemoPierKit
import MemoPierWire

// Command implementations live in MemoPierKit so fixture tests exercise the same
// preview/apply paths as the installed CLI.
signal(SIGPIPE, SIG_IGN)
do { try Command.run(Array(CommandLine.arguments.dropFirst())) } catch let error
  as MemoryCommandExit
{ exit(error.code) } catch let error as MPError {
  try? FileHandle.standardError.write(contentsOf: Data(("memopier: \(error)\n").utf8))
  exit(error.exitCode)
} catch {
  try? FileHandle.standardError.write(contentsOf: Data(("memopier: \(error)\n").utf8))
  exit(1)
}
