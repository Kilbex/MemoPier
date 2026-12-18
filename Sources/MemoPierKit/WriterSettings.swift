import Foundation
import MemoPierWire

/// Owner consent is separate from the transient lease, which Herdway may preempt.
struct WriterSettings: Codable, Equatable {
  let mode: String
  let agents: [AgentHost]
  let binary: String
  var environment: [String: String]? = nil
}

extension ProjectManager {
  var writerSettingsFile: URL { directory.appendingPathComponent("writer-settings.json") }

  func writerSettings() throws -> WriterSettings? {
    guard let data = try IO.existing(writerSettingsFile, limit: 16 << 10) else { return nil }
    let settings = try JSONDecoder().decode(WriterSettings.self, from: data)
    guard ["hooks", "daemon"].contains(settings.mode), !settings.agents.isEmpty,
          settings.binary.hasPrefix("/"), !settings.binary.contains("\0") else {
      throw MPError.invalid("Invalid writer settings")
    }
    return settings
  }

  package func standaloneWriterMode() -> String? { try? writerSettings()?.mode }
  package func standaloneWriterHosts() -> Set<AgentHost> { Set((try? writerSettings()?.agents) ?? []) }
}
