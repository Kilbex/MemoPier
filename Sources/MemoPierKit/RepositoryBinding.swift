import Foundation
import MemoPierWire

struct RepositoryBinding: Codable {
  var schema: Int
  var id: String
  static let filename = "memopier-identity.json"

  static func loadOrCreate(_ common: String) throws -> RepositoryBinding {
    let directory = URL(fileURLWithPath: common)
    let file = directory.appendingPathComponent(filename)
    if try IO.existing(file) == nil {
      let proposed = RepositoryBinding(schema: 1, id: UUID().uuidString)
      _ = try AnchoredDirectory(directory).createIfAbsent(Wire.encode(proposed), name: filename)
    }
    do {
      let result = try IO.decode(Self.self, file, limit: 4096)
      guard result.schema == 1, UUID(uuidString: result.id) != nil else {
        throw MPError.invalid("Invalid identity")
      }
      return result
    } catch {
      throw MemoryAPIError(
        "repository_binding_invalid",
        "Repository identity is unreadable or corrupt; it was not replaced")
    }
  }
}
