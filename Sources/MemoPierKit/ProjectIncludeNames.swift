import Foundation
import MemoPierWire

/// The same validation is used by the owner CLI and Herdway's sources editor.
public enum ProjectIncludeNames {
  public static let validationMessage = "Use 1–16 letters, digits or ._-; short names must be unique in this project."
  public static func valid(_ name: String) -> Bool {
    let normalized = name.precomposedStringWithCanonicalMapping
    return TextSafety.hidden(normalized).isEmpty && !normalized.unicodeScalars.contains(where: { $0.properties.isDefaultIgnorableCodePoint })
      && (1...16).contains(normalized.unicodeScalars.count) && normalized.unicodeScalars.allSatisfy(allowed)
  }
  private static func allowed(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber: return true
    default: return scalar == "." || scalar == "_" || scalar == "-"
    }
  }
  static func base(_ root: String) -> String {
    label(URL(fileURLWithPath: root).lastPathComponent)
  }
  static func label(_ name: String) -> String {
    let clean = TextSafety.clean(name).precomposedStringWithCanonicalMapping
    let visible = clean.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint && allowed($0) }.prefix(16)
    let value = String(String.UnicodeScalarView(visible))
    return value.isEmpty ? "project" : value
  }
  static func key(_ name: String) -> String {
    name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")).precomposedStringWithCanonicalMapping
  }
  public static func resolve(_ project: ManagedProject, projects: [ManagedProject]) throws -> [String: String] {
    let members = project.includes ?? []
    let explicit = project.includeNames ?? [:]
    guard Set(explicit.keys).isSubset(of: Set(members)) else { throw MemoryAPIError("invalid_request", validationMessage) }
    let own = base(project.root)
    var result = [project.id: own], used = Set([key(own)])
    // Reserve explicit choices first; automatically generated names take a suffix.
    for id in members where explicit[id] != nil {
      let value = explicit[id]!.precomposedStringWithCanonicalMapping
      guard valid(value), used.insert(key(value)).inserted else { throw MemoryAPIError("invalid_request", validationMessage) }
      result[id] = value
    }
    for id in members where result[id] == nil {
      let stem = projects.first(where: { $0.id == id }).map { base($0.root) } ?? "project"
      var value = stem, number = 1
      while used.contains(key(value)) {
        number += 1
        let suffix = "-\(number)"
        value = String(String.UnicodeScalarView(stem.unicodeScalars.prefix(16 - suffix.count))) + suffix
      }
      used.insert(key(value)); result[id] = value
    }
    return result
  }
}
