import Foundation

/// Git provenance is generated into the built resource bundle, not tracked
/// source: embedding a commit in its own commit would make every rebuild dirty.
enum BuildMetadata {
  private struct Receipt: Decodable {
    let sourceHash: String
    let commit: String?
    let sourceDirty: Bool
  }
  private static let receipt: Receipt? = {
    guard let file = Resources.url("build-info", "json"),
      let data = try? IO.read(file, limit: 4096),
      let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
      receipt.sourceHash == BuildInfo.sourceHash
    else { return nil }
    return receipt
  }()
  static var commit: String? { receipt?.commit }
  static var sourceDirty: Bool { receipt?.sourceDirty ?? true }
}
