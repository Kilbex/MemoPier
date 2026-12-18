import Foundation
import MemoPierWire

/// SwiftPM's generated Bundle.module traps when a bundle is missing. An optional
/// lookup lets the CLI explain how to repair a relocated installation instead.
enum Resources {
  static let bundleName = Wire.bundleName
  static let bundle = Wire.resourceBundle()
  static func locate(in directories: [URL?]) -> Bundle? {
    Wire.resourceBundle(in: directories)
  }
  static func url(_ name: String, _ ext: String, subdirectory: String? = nil) -> URL? {
    bundle?.url(forResource: name, withExtension: ext, subdirectory: subdirectory)
  }

  static func requireSecretRules() throws {
    guard TextSafety.hasBundledSecretRules else {
      throw MPError.invalid("Missing or corrupt secret-rules.json. Reinstall MemoPier.")
    }
  }

  /// Check the shipped bytes even when the bundle is present but stale or truncated.
  /// Update these digests alongside any change to the compiled BPE tables.
  static func verifyIntegrity() throws {
    guard bundle != nil else {
      throw MPError.invalid("Missing \(bundleName). Reinstall MemoPier.")
    }
    try requireSecretRules()
    let inputs = [
      ("TokenizerResources", "cl100k_base", "bpe", "9f3b479e79fdaf0ea9ce11142e234358011b2baef8d3d123db83a83f4aa02425"),
      ("TokenizerResources", "o200k_base", "bpe", "fcdcd493ee804c289d5983f421c6dac1675f6a2e5b5c92a4ed5ebf813507eea9"),
    ]
    for (directory, name, ext, expected) in inputs {
      guard let file = url(name, ext, subdirectory: directory),
        let data = try? IO.read(file), IO.hash(data) == expected
      else { throw MPError.invalid("Missing or corrupt \(name).\(ext). Reinstall MemoPier.") }
    }
    let example = "npm_" + String(repeating: "a", count: 36)
    guard TextSafety.addedSecretMatches(example).contains("npm-access-token"), TextSafety.secret(example)
    else { throw MPError.invalid("MemoPier could not load the bundled secret rules.") }
  }

  /// Offline installation test. No settings, project registry or memory store is opened.
  static func verify() throws -> [String: Any] {
    try verifyIntegrity()
    let counts = try TokenCounter().counts("缓存复用与发布验证 😀")
    guard counts == [9, 7] else { throw MPError.invalid("Tokenizer self-check failed.") }
    return ["bundle": bundleName, "secret_rules": TextSafety.addedSecretRuleCount, "tokenizer_counts": counts]
  }
}
