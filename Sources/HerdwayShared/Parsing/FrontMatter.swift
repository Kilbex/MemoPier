// Vendored from Kilbex/Herdway/Herdway/Core/Parsing/FrontMatter.swift; see tools/check-herdway-drift.sh.
import Foundation

/// A small YAML value model sufficient for SKILL.md / agent / rule front matter.
indirect enum YAMLValue: Equatable, Sendable, Hashable {
    case string(String)
    case bool(Bool)
    case number(Double)
    case list([YAMLValue])
    case map([String: YAMLValue])
    case null

    var stringValue: String? {
        switch self {
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .number(let n): return n == n.rounded() && abs(n) < 1e15 ? String(Int64(n)) : String(n)
        case .list(let l): return l.compactMap(\.stringValue).joined(separator: ", ")
        case .map, .null: return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case .bool(let b): return b
        case .string(let s):
            switch s.lowercased() {
            case "true", "yes", "on", "1": return true
            case "false", "no", "off", "0": return false
            default: return nil
            }
        case .number(let n): return n != 0
        default: return nil
        }
    }

    var intValue: Int? {
        switch self {
        case .number(let n): return n.isFinite && abs(n) < 9e18 ? Int(n) : nil
        case .string(let s): return Int(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    /// Lists may be written as YAML lists or as comma/space separated strings (`tools: Read, Grep`).
    var stringList: [String]? {
        switch self {
        case .list(let l): return l.compactMap(\.stringValue)
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return [] }
            if trimmed.contains(",") {
                return trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            return [trimmed]
        case .map(let m): return Array(m.keys).sorted()
        default: return nil
        }
    }

    var mapValue: [String: YAMLValue]? { if case .map(let m) = self { return m } else { return nil } }
    var listValue: [YAMLValue]? { if case .list(let l) = self { return l } else { return nil } }
}

struct FrontMatter: Sendable, Equatable {
    var fields: [String: YAMLValue] = [:]
    var body: String = ""
    var hasFrontMatter = false
    var parseError: String?
    /// Raw front matter block (between the --- markers), useful for hashing/display.
    var raw: String = ""

    subscript(_ key: String) -> YAMLValue? { fields[key] }
    func string(_ key: String) -> String? { fields[key]?.stringValue }
    func bool(_ key: String) -> Bool? { fields[key]?.boolValue }
    func int(_ key: String) -> Int? { fields[key]?.intValue }
    func stringList(_ key: String) -> [String]? { fields[key]?.stringList }

    /// Parses `---\n...\n---` front matter. The opening marker must be on the first line (Claude Code semantics).
    ///
    /// A marker line may end in spaces or tabs: Claude Code's pattern is `^---\s*\n([\s\S]*?)---\s*\n?` and
    /// Codex compares `line.trim()` with `---`. Only a bare `---` counted here, so a `--- ` left by an editor
    /// read as no front matter at all — or as an unterminated block — and the agent file as skipped.
    static func parse(_ text: String) -> FrontMatter {
        var fm = FrontMatter()
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        // Allow a UTF-8 BOM.
        let s = normalized.hasPrefix("\u{FEFF}") ? String(normalized.dropFirst()) : normalized
        let openEnd = s.firstIndex(of: "\n") ?? s.endIndex
        guard isMarker(s[..<openEnd], allowingLeadingSpace: false) else { fm.body = s; return fm }
        let afterOpen = openEnd < s.endIndex ? s.index(after: openEnd) : s.endIndex
        let rest = s[afterOpen...]
        // Find closing marker: a line that is `---` or `...`.
        var block = ""
        var body = ""
        var found = false
        var searchStart = rest.startIndex
        while searchStart < rest.endIndex {
            let lineEnd = rest[searchStart...].firstIndex(of: "\n") ?? rest.endIndex
            let line = rest[searchStart..<lineEnd]
            if isMarker(line, allowingLeadingSpace: true) || line == "..." {
                block = String(rest[rest.startIndex..<searchStart])
                body = lineEnd < rest.endIndex ? String(rest[rest.index(after: lineEnd)...]) : ""
                found = true
                break
            }
            if lineEnd == rest.endIndex { break }
            searchStart = rest.index(after: lineEnd)
        }
        guard found else {
            fm.body = s
            fm.parseError = "Unterminated front matter (missing closing ---)"
            return fm
        }
        fm.hasFrontMatter = true
        fm.raw = block
        fm.body = body
        let parser = MiniYAML(text: block)
        do {
            fm.fields = try parser.parseDocument()
        } catch {
            fm.parseError = "\(error)"
            fm.fields = parser.partialResult
        }
        return fm
    }

    private static func isMarker(_ line: Substring, allowingLeadingSpace: Bool) -> Bool {
        var t = line
        while let last = t.last, last == " " || last == "\t" { t = t.dropLast() }
        if allowingLeadingSpace { while let first = t.first, first == " " || first == "\t" { t = t.dropFirst() } }
        return t == "---"
    }
}

/// Indentation-based YAML subset: maps, lists, flow lists/maps, quoted and plain scalars, block scalars (| >), comments.
final class MiniYAML {
    struct Line { let indent: Int; let text: String; let number: Int }
    struct ParseError: Error, CustomStringConvertible { let message: String; let line: Int; var description: String { "line \(line): \(message)" } }

    private let lines: [Line]
    private(set) var partialResult: [String: YAMLValue] = [:]
    /// How many levels of maps and lists may sit inside one another, and how many brackets in a flow collection. Every
    /// level is a call on the stack, and front matter is read from files a repository supplies, on a scan's own thread:
    /// three thousand nested brackets, or a thousand indented keys, ended the app. Past this the block is refused.
    private static let maxDepth = 32
    private var depth = 0

    init(text: String) {
        var out: [Line] = []
        for (i, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let str = String(raw).replacingOccurrences(of: "\t", with: "  ")
            let indent = str.prefix(while: { $0 == " " }).count
            out.append(Line(indent: indent, text: str, number: i + 1))
        }
        lines = out
    }

    func parseDocument() throws -> [String: YAMLValue] {
        var i = 0
        let (map, _) = try parseMap(from: &i, indent: firstContentIndent(from: 0) ?? 0, topLevel: true)
        // `parseMap` stops when it reaches a sequence or a line outside its indentation. That is how a
        // nested map hands control back to its parent, but a document has no parent to consume the rest.
        // A successful partial parse marked malformed agent files valid and treated a policy from an
        // invalid `agents/openai.yaml` as in force even though Codex rejects the whole file.
        guard i == lines.count else {
            throw ParseError(message: "unexpected content after document mapping", line: lines[i].number)
        }
        return map
    }

    private func isBlankOrComment(_ l: Line) -> Bool {
        let t = l.text.trimmingCharacters(in: .whitespaces)
        return t.isEmpty || t.hasPrefix("#")
    }

    private func firstContentIndent(from index: Int) -> Int? {
        var i = index
        while i < lines.count {
            if !isBlankOrComment(lines[i]) { return lines[i].indent }
            i += 1
        }
        return nil
    }

    /// `topLevel` is the document's own map, the only one `partialResult` records: a nested `name` written there
    /// took the place of the skill's own when a later line failed to parse.
    private func parseMap(from i: inout Int, indent: Int, topLevel: Bool = false) throws -> ([String: YAMLValue], Int) {
        depth += 1
        defer { depth -= 1 }
        if depth > Self.maxDepth { throw ParseError(message: "nested more than \(Self.maxDepth) levels deep", line: i < lines.count ? lines[i].number : lines.count) }
        var map: [String: YAMLValue] = [:]
        // The key whose value was a plain (unquoted, single-line) scalar, so that a more-indented line that
        // follows is its continuation. `description: This is long\n  and continues` is valid YAML that
        // js-yaml — what Claude Code parses front matter with — folds into one string; rejecting it as
        // "unexpected indentation" marked a valid sub-agent invalid and lost every key after it.
        var continuation: String? = nil
        // The value those lines continue, built in place and written back once their run ends. Joined and stored on
        // every line, each line copied the whole value before it: a description continued over 1 MB of short lines
        // took five seconds to parse, on every scan of a repository that carried one.
        var continued: String? = nil
        func settle() {
            guard let key = continuation, let text = continued else { return }
            map[key] = .string(text)
            if topLevel { partialResult[key] = .string(text) }
            continued = nil
        }
        while i < lines.count {
            let l = lines[i]
            if isBlankOrComment(l) { i += 1; continue }
            if l.indent > indent, let key = continuation {
                if continued == nil { continued = map[key]?.stringValue }
                if continued != nil {
                    let more = stripComment(String(l.text.dropFirst(l.indent))).trimmingCharacters(in: .whitespaces)
                    if !more.isEmpty { continued!.append(" "); continued!.append(more) }
                    i += 1; continue
                }
            }
            settle()
            if l.indent < indent { break }
            if l.indent > indent { throw ParseError(message: "unexpected indentation", line: l.number) }
            let content = String(l.text.dropFirst(indent))
            if content.hasPrefix("- ") || content == "-" { break } // list at this level; caller handles
            guard let (key, rest) = splitKey(content) else { throw ParseError(message: "expected `key: value`", line: l.number) }
            i += 1
            let value = try parseValue(rest: rest, after: &i, parentIndent: indent, lineNumber: l.number, inMap: true)
            map[key] = value
            if topLevel { partialResult[key] = value }
            continuation = isPlainScalar(rest) && value != .null ? key : nil
        }
        settle()
        return (map, i)
    }

    /// A value written on the key's own line, unquoted and not a flow or block collection: the only kind a
    /// more-indented following line continues.
    private func isPlainScalar(_ rest: String) -> Bool {
        let t = stripComment(rest).trimmingCharacters(in: .whitespaces)
        guard let f = t.first else { return false }
        return !["|", ">", "[", "{", "\"", "'"].contains(f)
    }

    private func parseList(from i: inout Int, indent: Int) throws -> [YAMLValue] {
        depth += 1
        defer { depth -= 1 }
        if depth > Self.maxDepth { throw ParseError(message: "nested more than \(Self.maxDepth) levels deep", line: i < lines.count ? lines[i].number : lines.count) }
        var list: [YAMLValue] = []
        var lastItemPlain = false
        // Continuation of a plain scalar item, built in place as in the map case.
        var continued: String? = nil
        func settle() {
            guard let text = continued else { return }
            list[list.count - 1] = .string(text)
            continued = nil
        }
        while i < lines.count {
            let l = lines[i]
            if isBlankOrComment(l) { i += 1; continue }
            if l.indent > indent, lastItemPlain {
                if continued == nil, let last = list.last, case .string(let prior) = last { continued = prior }
                if continued != nil {
                    let more = stripComment(String(l.text.dropFirst(l.indent))).trimmingCharacters(in: .whitespaces)
                    if !more.isEmpty { continued!.append(" "); continued!.append(more) }
                    i += 1; continue
                }
            }
            settle()
            if l.indent < indent { break }
            if l.indent > indent { throw ParseError(message: "unexpected indentation in list", line: l.number) }
            let content = String(l.text.dropFirst(indent))
            guard content == "-" || content.hasPrefix("- ") else { break }
            let itemText = content == "-" ? "" : String(content.dropFirst(2))
            i += 1
            lastItemPlain = false
            if let quotedItem = try quotedScalar(itemText, after: &i) {
                list.append(quotedItem)
            } else if let f = itemText.trimmingCharacters(in: .whitespaces).first, ["|", ">", "[", "{"].contains(f) {
                // `- |` block scalars and `- [a, b]` flow collections take the same path as a map value.
                list.append(try parseValue(rest: itemText, after: &i, parentIndent: indent, lineNumber: l.number))
            } else if stripComment(itemText).trimmingCharacters(in: .whitespaces).isEmpty {
                // nested block (map or list) on following lines
                if let nextIndent = firstContentIndent(from: i), nextIndent > indent {
                    let nl = lines[firstNonBlank(from: i)]
                    let nextContent = String(nl.text.dropFirst(nl.indent))
                    if nextContent == "-" || nextContent.hasPrefix("- ") {
                        list.append(.list(try parseList(from: &i, indent: nextIndent)))
                    } else {
                        list.append(.map(try parseMap(from: &i, indent: nextIndent).0))
                    }
                } else {
                    list.append(.null)
                }
            } else if case let pad = itemText.prefix(while: { $0 == " " }).count, case let keyText = String(itemText.dropFirst(pad)),
                      let (k, rest) = splitKey(keyText) {
                // A quoted key (`- "matcher": Bash`) is a key: a quoted item with nothing after it was taken by
                // `quotedScalar` above. Refusing it read the item as a string and failed on the next key's line.
                // `- key: value` possibly followed by more keys in the key's own column — indent + 2, or further
                // for `-   key: value`, whose next keys line up under `key` and were refused as unexpected indentation.
                let keyIndent = indent + 2 + pad
                var m: [String: YAMLValue] = [:]
                m[k] = try parseValue(rest: rest, after: &i, parentIndent: keyIndent, lineNumber: l.number, inMap: true)
                if let nextIndent = firstContentIndent(from: i), nextIndent == keyIndent {
                    let (more, _) = try parseMap(from: &i, indent: keyIndent)
                    for (mk, mv) in more { m[mk] = mv }
                }
                list.append(.map(m))
            } else {
                // Without its comment, as a map value is read. `- Bash   # needed for git log` came back as the
                // tool "Bash   # needed for git log", in `tools`, `allowed-tools`, `paths` and the rule scope label.
                let item = stripComment(itemText).trimmingCharacters(in: .whitespaces)
                list.append(scalar(item))
                // A comment ends a plain scalar; a line below it does not carry it on.
                lastItemPlain = isPlainScalar(itemText) && item == itemText.trimmingCharacters(in: .whitespaces)
            }
        }
        settle()
        return list
    }

    private func firstNonBlank(from index: Int) -> Int {
        var i = index
        while i < lines.count, isBlankOrComment(lines[i]) { i += 1 }
        return min(i, lines.count - 1)
    }

    /// A quoted string is a scalar even when it contains ':'. A URL needs no rule here: `splitKey` wants `: `, which
    /// `https://` does not have, and it already declines a key that holds one. Reading any item containing `://`
    /// as a scalar turned `- url: https://…` into the string "url: https://…" and dropped the item's other keys.
    private func parseValue(rest: String, after i: inout Int, parentIndent: Int, lineNumber: Int, inMap: Bool = false) throws -> YAMLValue {
        let trimmed = stripComment(rest).trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            guard let nextIndent = firstContentIndent(from: i) else { return .null }
            let nl = lines[firstNonBlank(from: i)]
            let c = String(nl.text.dropFirst(nl.indent))
            let isItem = c == "-" || c.hasPrefix("- ")
            // YAML lets a sequence sit at the same indentation as the key that owns it (`tools:\n- Read`).
            // Treating that as a null value and then stopping the map at the `-` line dropped the list and
            // every key after it, silently.
            if nextIndent == parentIndent, inMap, isItem { return .list(try parseList(from: &i, indent: nextIndent)) }
            guard nextIndent > parentIndent else { return .null }
            if isItem { return .list(try parseList(from: &i, indent: nextIndent)) }
            // A value may start on the line below its key: `description:\n  Reviews code…` is a plain scalar, and a
            // quoted string or a flow list can sit there too. Every such line was read as the first key of a
            // nested map and failed with "expected `key: value`", losing the description and every key after it.
            if splitKey(c) == nil {
                let start = firstNonBlank(from: i)
                if let f = c.first, ["\"", "'", "[", "{", "|", ">"].contains(f) {
                    i = start + 1
                    return try parseValue(rest: c, after: &i, parentIndent: parentIndent, lineNumber: nl.number)
                }
                return scalar(plainLines(from: start, after: &i, parentIndent: parentIndent))
            }
            return .map(try parseMap(from: &i, indent: nextIndent).0)
        }
        if let quotedValue = try quotedScalar(rest, after: &i) { return quotedValue }
        // block scalars
        if trimmed.first == "|" || trimmed.first == ">" {
            let folded = trimmed.first == ">"
            let chomp = trimmed.dropFirst().first
            var collected: [String] = []
            var blockIndent: Int? = nil
            while i < lines.count {
                let l = lines[i]
                let isBlank = l.text.trimmingCharacters(in: .whitespaces).isEmpty
                if !isBlank {
                    if l.indent <= parentIndent { break }
                    if blockIndent == nil { blockIndent = l.indent }
                }
                if isBlank { collected.append("") } else { collected.append(String(l.text.dropFirst(min(blockIndent ?? l.indent, l.indent)))) }
                i += 1
            }
            while let last = collected.last, last.isEmpty { collected.removeLast() }
            var text: String
            if folded {
                var paragraphs: [String] = []
                var current: [String] = []
                for line in collected {
                    if line.isEmpty { paragraphs.append(current.joined(separator: " ")); current = [] }
                    else { current.append(line.trimmingCharacters(in: .whitespaces)) }
                }
                paragraphs.append(current.joined(separator: " "))
                text = paragraphs.joined(separator: "\n")
            } else {
                text = collected.joined(separator: "\n")
            }
            if chomp != "-" { text += "\n" }
            if chomp == "-" { text = text.trimmingCharacters(in: .newlines) }
            return .string(text)
        }
        if let open = trimmed.first, open == "[" || open == "{" {
            let close: Character = open == "[" ? "]" : "}"
            var flow = trimmed
            var j = i
            // Balanced as the lines arrive, not by reading the whole collection again after each one: that was quadratic, and
            // a flow list of 32,000 lines kept the scan busy for thirteen seconds.
            var balance = FlowBalance(open: open, close: close)
            balance.feed(flow)
            // A flow collection may run onto more-indented lines. A line back at the key's own indentation is the
            // next key, never part of it — unless it opens with the closing bracket, as a JSON-style list does.
            while !balance.isBalanced, j < lines.count,
                  isBlankOrComment(lines[j]) || lines[j].indent > parentIndent || lines[j].text.trimmingCharacters(in: .whitespaces).first == close {
                let piece = " " + stripComment(lines[j].text).trimmingCharacters(in: .whitespaces)
                flow += piece
                balance.feed(piece)
                j += 1
            }
            // Only a collection that closes, and ends the value, is one. `argument-hint: [pr-number] [priority]` —
            // the form Claude Code's docs show — and `description: [beta] Triage issues` are strings, which is how
            // Claude Code reads them once YAML refuses the line; they came back as the list `["beta"]` and the
            // string "pr-number] [priority". And a bracket that never closes swallowed every key below it, so a
            // sub-agent Claude Code loads read as a file with no `name`.
            if let end = flowEnd(flow, open: open, close: close),
               stripComment(String(flow[flow.index(after: end)...])).trimmingCharacters(in: .whitespaces).isEmpty {
                i = j
                return open == "[" ? .list(parseFlowList(flow, depth: 0)) : .map(parseFlowMap(flow, depth: 0))
            }
            return scalar(trimmed)
        }
        return scalar(trimmed)
    }

    /// Where the bracket that opens `s` is closed, or nil when it is not, by the quoting rule `FlowBalance` uses.
    private func flowEnd(_ s: String, open: Character, close: Character) -> String.Index? {
        var depth = 0; var quoting = FlowQuoting(); var prev: Character? = nil
        for idx in s.indices {
            let ch = s[idx]
            defer { prev = ch }
            if quoting.feed(ch, prev: prev) { continue }
            if ch == open { depth += 1 } else if ch == close { depth -= 1; if depth == 0 { return idx } }
        }
        return nil
    }

    /// A quote opens a string only at the start of a flow token; an apostrophe inside a word (`don't`) is
    /// part of the word, and treating it as an opener swallowed the rest of the document.
    private static func opensQuote(_ ch: Character, prev: Character?) -> Bool {
        (ch == "\"" || ch == "'") && (prev == nil || prev == " " || prev == "," || prev == "[" || prev == "{" || prev == ":")
    }

    /// Where a flow collection is inside a quoted string. YAML ends a double-quoted string at the first `"` no backslash
    /// escapes, and a single-quoted one at the first `'` that is not doubled (`''` is one literal quote): stopping at the
    /// first matching character split `["say \"hi\", ok", b]` and `['it''s, x', b]` at the comma inside the string.
    private struct FlowQuoting {
        private enum State { case outside, double, doubleEscaped, single, singleClosing }
        private var state = State.outside

        /// True when `ch` belongs to a string or is one of its quotes, false when it is structure.
        mutating func feed(_ ch: Character, prev: Character?) -> Bool {
            switch state {
            case .double:
                if ch == "\\" { state = .doubleEscaped } else if ch == "\"" { state = .outside }
                return true
            case .doubleEscaped:
                state = .double
                return true
            case .single:
                if ch == "'" { state = .singleClosing }
                return true
            case .singleClosing:
                // A second quote straight after the first is the escape; anything else means the string had ended.
                if ch == "'" { state = .single; return true }
                state = .outside
            case .outside:
                break
            }
            if MiniYAML.opensQuote(ch, prev: prev) { state = ch == "\"" ? .double : .single; return true }
            return false
        }
    }

    /// The bracket count and quote state of a flow collection, kept between the lines that make it up.
    private struct FlowBalance {
        let open: Character, close: Character
        private var depth = 0
        private var quoting = FlowQuoting()
        private var prev: Character? = nil
        init(open: Character, close: Character) { self.open = open; self.close = close }

        mutating func feed(_ s: String) {
            for ch in s {
                defer { prev = ch }
                if quoting.feed(ch, prev: prev) { continue }
                if ch == open { depth += 1 } else if ch == close { depth -= 1 }
            }
        }
        var isBalanced: Bool { depth <= 0 }
    }

    private func splitFlow(_ inner: String) -> [String] {
        var parts: [String] = []; var current = ""; var depth = 0; var quoting = FlowQuoting(); var prev: Character? = nil
        for ch in inner {
            defer { prev = ch }
            if quoting.feed(ch, prev: prev) { current.append(ch); continue }
            if ch == "[" || ch == "{" { depth += 1 } else if ch == "]" || ch == "}" { depth -= 1 }
            if ch == "," && depth == 0 { parts.append(current); current = "" } else { current.append(ch) }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(current) }
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// `depth` counts the brackets already entered. Past `maxDepth` what is left is a plain string, not another call.
    private func parseFlowList(_ s: String, depth: Int) -> [YAMLValue] {
        guard let open = s.firstIndex(of: "["), let close = s.lastIndex(of: "]"), open < close else { return [] }
        let inner = String(s[s.index(after: open)..<close])
        return splitFlow(inner).map { flowValue($0, depth: depth) }
    }

    private func parseFlowMap(_ s: String, depth: Int) -> [String: YAMLValue] {
        guard let open = s.firstIndex(of: "{"), let close = s.lastIndex(of: "}"), open < close else { return [:] }
        let inner = String(s[s.index(after: open)..<close])
        var m: [String: YAMLValue] = [:]
        for part in splitFlow(inner) {
            if let (k, v) = splitKey(part) {
                m[k] = flowValue(v, depth: depth)
            }
        }
        return m
    }

    /// Map values and list items use the same collection rules. A quoted map key leaves the whitespace
    /// after its colon intact; checking for `[` before trimming made its list a string and hid agent hooks.
    private func flowValue(_ raw: String, depth: Int) -> YAMLValue {
        let value = raw.trimmingCharacters(in: .whitespaces)
        if depth < Self.maxDepth {
            if value.hasPrefix("[") { return .list(parseFlowList(value, depth: depth + 1)) }
            if value.hasPrefix("{") { return .map(parseFlowMap(value, depth: depth + 1)) }
        }
        return scalar(value)
    }

    /// Splits `key: rest`. Keys may be quoted. Returns nil when the line is not a mapping entry.
    private func splitKey(_ content: String) -> (String, String)? {
        if let q = content.first, q == "\"" || q == "'" {
            guard let end = quotedLineEnd(content.dropFirst(), quote: q).close else { return nil }
            let rest = content[content.index(after: end)...].trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix(":") else { return nil }
            guard case .string(let key) = scalar(String(content[...end])) else { return nil }
            return (key, String(rest.dropFirst()))
        }
        // plain key: up to first ": " or trailing ":"
        var i = content.startIndex
        while i < content.endIndex {
            let ch = content[i]
            if ch == ":" {
                let next = content.index(after: i)
                if next == content.endIndex || content[next] == " " {
                    let key = String(content[..<i]).trimmingCharacters(in: .whitespaces)
                    if key.isEmpty || key.contains(" ") && key.contains("://") { return nil }
                    return (key, next == content.endIndex ? "" : String(content[content.index(after: next)...]))
                }
            }
            if ch == "#" && (i == content.startIndex || content[content.index(before: i)] == " ") { return nil }
            i = content.index(after: i)
        }
        return nil
    }

    /// Everything before a comment. A quote's own escapes — `\"` in double quotes, `''` in single ones — do not
    /// close it: taking them for the closing quote cut `"Run \"make # all\""` at the `#`.
    private func stripComment(_ s: String) -> String {
        let chars = Array(s)
        var inQuote: Character? = nil
        var k = 0
        while k < chars.count {
            let ch = chars[k]
            let prev: Character? = k == 0 ? nil : chars[k - 1]
            if let q = inQuote {
                if q == "\"" && ch == "\\" { k += 2; continue }
                if ch == q {
                    if q == "'", k + 1 < chars.count, chars[k + 1] == "'" { k += 2; continue }
                    inQuote = nil
                }
            } else if Self.opensQuote(ch, prev: prev) {
                inQuote = ch
            } else if ch == "#" && (prev == nil || prev == " ") {
                return String(chars[..<k])
            }
            k += 1
        }
        return s
    }

    /// Scan the content after an opening quote (or its continued line), respecting YAML's escapes.
    private func quotedLineEnd(_ line: Substring, quote: Character) -> (close: String.Index?, escapedBreak: Bool) {
        var k = line.startIndex
        while k < line.endIndex {
            let ch = line[k]
            let next = line.index(after: k)
            if quote == "\"", ch == "\\" {
                if next == line.endIndex { return (nil, true) }
                k = line.index(after: next)
            } else if ch == quote {
                if quote == "'", next < line.endIndex, line[next] == "'" {
                    k = line.index(after: next)
                } else {
                    return (k, false)
                }
            } else {
                k = next
            }
        }
        return (nil, false)
    }

    /// A quoted scalar that opens `rest` and closes on its own line or a later one, decoded; nil when `rest` is not
    /// one, or when something other than a comment follows the closing quote (`"key": value` is not a scalar).
    ///
    /// YAML lets a quoted string run across lines — `description: "Reviews code\n  for security"` — folding each
    /// line break to a space, an empty line to a line break, and dropping the indentation of the lines it
    /// continues on; a `\` ending a line inside double quotes joins the next with nothing between. Claude Code
    /// reads front matter with `Bun.YAML.parse`, which does all of that. The second line here was "unexpected
    /// indentation", so a valid agent file was reported as skipped and a skill kept a stray opening quote.
    private func quotedScalar(_ rest: String, after i: inout Int) throws -> YAMLValue? {
        let text = rest.trimmingCharacters(in: .whitespaces)
        guard let q = text.first, q == "\"" || q == "'" else { return nil }
        var pieces: [String] = []
        var joined: [Bool] = []
        var escapedBreak = false
        var line = Substring(text.dropFirst())
        var cursor = i
        while true {
            let (close, trailingBackslash) = quotedLineEnd(line, quote: q)
            var piece = close.map { line[..<$0] } ?? (trailingBackslash ? line.dropLast() : line)
            if !pieces.isEmpty { piece = piece.drop(while: { $0 == " " || $0 == "\t" }) }
            if close == nil, !trailingBackslash { while let last = piece.last, last == " " || last == "\t" { piece = piece.dropLast() } }
            pieces.append(String(piece))
            joined.append(escapedBreak)
            if let close {
                let after = stripComment(String(line[line.index(after: close)...])).trimmingCharacters(in: .whitespaces)
                guard after.isEmpty else { return nil }
                i = cursor
                return scalar(String(q) + fold(pieces, joined: joined) + String(q))
            }
            escapedBreak = trailingBackslash
            guard cursor < lines.count else { throw ParseError(message: "unterminated quoted string", line: lines.last?.number ?? 1) }
            line = Substring(lines[cursor].text)
            cursor += 1
        }
    }

    /// The lines of a multi-line flow scalar joined the way YAML folds them.
    private func fold(_ pieces: [String], joined: [Bool]) -> String {
        var out = pieces.first ?? ""
        var breaks = 0
        for k in pieces.indices.dropFirst() {
            if joined[k] { out += pieces[k]; breaks = 0; continue }
            if pieces[k].isEmpty, k != pieces.count - 1 { breaks += 1; continue }
            out += breaks > 0 ? String(repeating: "\n", count: breaks) : " "
            out += pieces[k]
            breaks = 0
        }
        return out
    }

    /// A plain scalar that starts on the line below its key: every following line indented past the key, folded,
    /// up to a comment or the first line that is not.
    private func plainLines(from start: Int, after i: inout Int, parentIndent: Int) -> String {
        var out = ""
        var breaks = 0
        var k = start
        while k < lines.count {
            let t = lines[k].text.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { if !out.isEmpty { breaks += 1 }; k += 1; continue }
            guard lines[k].indent > parentIndent, !t.hasPrefix("#") else { break }
            let content = stripComment(t).trimmingCharacters(in: .whitespaces)
            if !out.isEmpty { out += breaks > 0 ? String(repeating: "\n", count: breaks) : " " }
            out += content
            breaks = 0
            k += 1
            if content.count < t.count { break }
        }
        i = k
        return out
    }

    private func scalar(_ raw: String) -> YAMLValue {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.isEmpty || s == "~" || s.lowercased() == "null" { return .null }
        if s.hasPrefix("\"") && s.hasSuffix("\"") && s.count >= 2 {
            return .string(unescape(String(s.dropFirst().dropLast())))
        }
        if s.hasPrefix("'") && s.hasSuffix("'") && s.count >= 2 {
            return .string(String(s.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'"))
        }
        switch s.lowercased() {
        case "true", "yes", "on": return .bool(true)
        case "false", "no", "off": return .bool(false)
        default: break
        }
        if let n = Double(s), !s.hasPrefix("+"), s.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789")) != nil, !s.lowercased().hasPrefix("0x") {
            // Keep leading-zero strings (like version "1.10") as numbers only when unambiguous.
            if s.hasPrefix("0") && s.count > 1 && !s.hasPrefix("0.") { return .string(s) }
            return .number(n)
        }
        return .string(s)
    }

    /// YAML's double-quoted escapes. Five were decoded, so `\u00e9`, `\x41` or `\r` stayed in a description as
    /// the characters of the escape.
    private func unescape(_ s: String) -> String {
        let chars = Array(s)
        var out = ""
        var k = 0
        while k < chars.count {
            let ch = chars[k]
            guard ch == "\\", k + 1 < chars.count else { out.append(ch); k += 1; continue }
            let n = chars[k + 1]
            k += 2
            switch n {
            case "0": out.append("\u{0}")
            case "a": out.append("\u{7}")
            case "b": out.append("\u{8}")
            case "t", "\t": out.append("\t")
            case "n": out.append("\n")
            case "v": out.append("\u{B}")
            case "f": out.append("\u{C}")
            case "r": out.append("\r")
            case "e": out.append("\u{1B}")
            case " ": out.append(" ")
            case "\"": out.append("\"")
            case "/": out.append("/")
            case "\\": out.append("\\")
            case "N": out.append("\u{85}")
            case "_": out.append("\u{A0}")
            case "L": out.append("\u{2028}")
            case "P": out.append("\u{2029}")
            case "x", "u", "U":
                let width = n == "x" ? 2 : n == "u" ? 4 : 8
                let hex = String(chars[k..<min(k + width, chars.count)])
                if hex.count == width, let v = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(v) {
                    out.unicodeScalars.append(scalar); k += width
                } else if n == "u", hex.count == 4, let hi = UInt32(hex, radix: 16), (0xD800...0xDBFF).contains(hi),
                          k + 10 <= chars.count, chars[k + 4] == "\\", chars[k + 5] == "u",
                          let lo = UInt32(String(chars[(k + 6)..<(k + 10)]), radix: 16), (0xDC00...0xDFFF).contains(lo),
                          let scalar = Unicode.Scalar(0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)) {
                    // A character outside the BMP written as its UTF-16 pair, `😀`, as JSON writes
                    // it. Neither half is a scalar alone, so each was kept as six literal characters.
                    out.unicodeScalars.append(scalar); k += 10
                } else {
                    out.append("\\"); out.append(n)
                }
            default: out.append("\\"); out.append(n)
            }
        }
        return out
    }
}
