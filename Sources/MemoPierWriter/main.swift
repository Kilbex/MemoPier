import Darwin
import Foundation
import MemoPierWriterKit

signal(SIGPIPE, SIG_IGN)
exit(WriterCommand.run(Array(CommandLine.arguments.dropFirst())))
