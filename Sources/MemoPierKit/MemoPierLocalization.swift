import Foundation

/// Supported display languages for MemoPier CLI output and owner-facing diagnostics.
public enum MemoPierLanguage: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case en = "en"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case ja = "ja"
    case ko = "ko"
    case es = "es"
    case fr = "fr"
    case de = "de"

    public var id: String { rawValue }

    public var nativeName: String {
        switch self {
        case .en: "English"
        case .zhHans: "简体中文"
        case .zhHant: "繁體中文"
        case .ja: "日本語"
        case .ko: "한국어"
        case .es: "Español"
        case .fr: "Français"
        case .de: "Deutsch"
        }
    }

    public var locale: Locale { Locale(identifier: rawValue) }

    /// Parses a BCP-47 tag, POSIX locale (e.g. `zh_CN.UTF-8`, `ja_JP`), or shorthand alias (`zh`, `jp`, `kr`).
    public static func parse(_ raw: String) -> MemoPierLanguage? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let base = trimmed
            .split(separator: ".", maxSplits: 1).first.map(String.init) ?? trimmed
        let withoutModifier = base
            .split(separator: "@", maxSplits: 1).first.map(String.init) ?? base
        let normalized = withoutModifier.replacingOccurrences(of: "_", with: "-").lowercased()
        if normalized == "c" || normalized == "posix" { return .en }
        if let exact = MemoPierLanguage.allCases.first(where: { $0.rawValue.lowercased() == normalized }) {
            return exact
        }
        let parts = normalized.split(separator: "-").map(String.init)
        guard let primary = parts.first else { return nil }
        switch primary {
        case "en":
            return .en
        case "zh":
            if parts.contains("hant") || parts.contains("tw") || parts.contains("hk") || parts.contains("mo") {
                return .zhHant
            }
            return .zhHans
        case "ja", "jp":
            return .ja
        case "ko", "kr":
            return .ko
        case "es":
            return .es
        case "fr":
            return .fr
        case "de":
            return .de
        default:
            return nil
        }
    }

    /// Resolves the effective display language from an explicit override, environment variables, and system preferences.
    public static func resolve(
        explicit: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> MemoPierLanguage {
        if let explicit, let parsed = parse(explicit) { return parsed }
        for key in ["MEMOPIER_LANG", "LC_ALL", "LC_MESSAGES", "LANG"] {
            if let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                let lower = value.split(separator: ".").first?.lowercased() ?? value.lowercased()
                if lower == "c" || lower == "posix" { return .en }
                if let parsed = parse(value) { return parsed }
            }
        }
        for preferred in preferredLanguages {
            if let parsed = parse(preferred) { return parsed }
        }
        return .en
    }
}

/// Thread-safe localization runtime for MemoPierKit and MemoPierCLI.
public enum MemoPierLocalization {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var _overrideLanguage: MemoPierLanguage?
    @TaskLocal private static var scopedLanguage: MemoPierLanguage?

    private static var isRunningTests: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || env["SWIFT_TESTING_ENABLED"] != nil
            || ProcessInfo.processInfo.processName.hasSuffix("xctest")
            || ProcessInfo.processInfo.arguments.first?.contains("PackageTests") == true
    }

    /// Programmatic process-wide override (used by CLI `--lang` and desktop host apps such as Herdway).
    public static var overrideLanguage: MemoPierLanguage? {
        get { lock.withLock { _overrideLanguage } }
        set { lock.withLock { _overrideLanguage = newValue } }
    }

    /// Active language for owner-facing CLI display formatting.
    public static var current: MemoPierLanguage {
        if let scoped = scopedLanguage { return scoped }
        if let explicit = overrideLanguage { return explicit }
        let env = ProcessInfo.processInfo.environment
        if let explicitEnv = env["MEMOPIER_LANG"], let parsed = MemoPierLanguage.parse(explicitEnv) {
            return parsed
        }
        if isRunningTests { return .en }
        return MemoPierLanguage.resolve(environment: env, preferredLanguages: Locale.preferredLanguages)
    }

    /// Executes `body` with a task-isolated language override (safe under parallel tests).
    public static func withLanguage<T>(_ language: MemoPierLanguage?, _ body: () throws -> T) rethrows -> T {
        try $scopedLanguage.withValue(language, operation: body)
    }

    /// Looks up a localized string by its English source key.
    public static func string(_ key: String, language: MemoPierLanguage? = nil) -> String {
        let lang = language ?? current
        if let value = MemoPierL10nCatalog.tables[lang]?[key] { return value }
        if let fallback = MemoPierL10nCatalog.tables[.en]?[key] { return fallback }
        return key
    }

    /// Formats a localized template string using printf-style positional or sequential arguments.
    public static func format(_ key: String, language: MemoPierLanguage? = nil, _ arguments: CVarArg...) -> String {
        let lang = language ?? current
        let template = string(key, language: lang)
        return String(format: template, locale: lang.locale, arguments: arguments)
    }

    /// Approximate terminal display column width (1 for ASCII/Latin, 2 for East Asian wide/fullwidth glyphs).
    public static func displayWidth(_ text: String) -> Int {
        var width = 0
        for scalar in text.unicodeScalars {
            width += scalarWidth(scalar)
        }
        return width
    }

    /// Pads `text` on the right to at least `minWidth` display columns (always adding at least `minGap` spaces).
    public static func padColumn(_ text: String, minWidth: Int, minGap: Int = 2) -> String {
        let w = displayWidth(text)
        let padCount = max(minGap, minWidth - w)
        return text + String(repeating: " ", count: padCount)
    }

    private static func scalarWidth(_ scalar: Unicode.Scalar) -> Int {
        let v = scalar.value
        if v == 0 { return 0 }
        if (0x0300...0x036F).contains(v)
            || (0x1AB0...0x1AFF).contains(v)
            || (0x1DC0...0x1DFF).contains(v)
            || (0x20D0...0x20FF).contains(v)
            || (0xFE00...0xFE0F).contains(v)
            || (0xFE20...0xFE2F).contains(v)
            || v == 0x200D
        {
            return 0
        }
        if (0x1100...0x115F).contains(v)
            || (0x2329...0x232A).contains(v)
            || (0x2E80...0x303E).contains(v)
            || (0x3040...0x33FF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x4E00...0xA4CF).contains(v)
            || (0xA960...0xA97F).contains(v)
            || (0xAC00...0xD7A3).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFE10...0xFE19).contains(v)
            || (0xFE30...0xFE6F).contains(v)
            || (0xFF00...0xFF60).contains(v)
            || (0xFFE0...0xFFE6).contains(v)
            || (0x1F300...0x1FAFF).contains(v)
            || (0x20000...0x3FFFD).contains(v)
        {
            return 2
        }
        return 1
    }
}
