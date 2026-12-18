// Vendored from Kilbex/Herdway/Herdway/Core/Parsing/TOML.swift; see tools/check-herdway-drift.sh.
import Foundation

/// TOML value model. Datetimes are kept as strings.
indirect enum TOMLValue: Equatable, Sendable, Hashable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case datetime(String)
    case array([TOMLValue])
    case table([String: TOMLValue])

    var string: String? { if case .string(let s) = self { return s } else if case .datetime(let d) = self { return d } else { return nil } }
    var int: Int? {
        switch self {
        case .int(let i): return Int(i)
        case .double(let d): return d.isFinite && abs(d) < 9e18 ? Int(d) : nil
        default: return nil
        }
    }
    var double: Double? {
        switch self { case .double(let d): return d; case .int(let i): return Double(i); default: return nil }
    }
    var bool: Bool? { if case .bool(let b) = self { return b } else { return nil } }
    var array: [TOMLValue]? { if case .array(let a) = self { return a } else { return nil } }
    var table: [String: TOMLValue]? { if case .table(let t) = self { return t } else { return nil } }
    var stringArray: [String]? { array?.compactMap(\.string) }

    subscript(_ key: String) -> TOMLValue? { table?[key] }

    func value(at path: [String]) -> TOMLValue? {
        var cur: TOMLValue? = self
        for p in path { cur = cur?[p]; if cur == nil { return nil } }
        return cur
    }

    /// Display string for scalars.
    var displayString: String {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        case .datetime(let d): return d
        case .array(let a): return "[" + a.map(\.displayString).joined(separator: ", ") + "]"
        case .table(let t): return "{" + t.keys.sorted().joined(separator: ", ") + "}"
        }
    }
}

struct TOMLHeader: Sendable, Equatable {
    let path: [String]
    let line: Int      // 1-based line of the header
    let isArray: Bool
}

/// Source positions of real assignments, excluding text inside multiline strings and arrays.
/// Lines are 1-based and columns count Unicode scalars from zero, after CRLF normalization.
struct TOMLAssignment: Sendable {
    let path: [String]
    let line: Int
    let valueLine: Int
    let valueColumn: Int
    let endLine: Int
    let endColumn: Int
    let value: TOMLValue
}

struct TOMLDocument: Sendable {
    var root: [String: TOMLValue] = [:]
    var headers: [TOMLHeader] = []
    var assignments: [TOMLAssignment] = []
    /// `[table]` headers that name a table already defined — by an earlier header, an inline table or dotted
    /// keys. Herdway's own parser merges them, but TOML forbids it and the `toml` crate Codex uses rejects
    /// the whole file, so an editor that would produce one has to refuse.
    var redefinedTables: [String] = []
    /// Headers that reach into a table or array written inline — `[[skills.config]]` under `skills = { … }`, or
    /// under a `config = [ … ]` in `[skills]`. TOML closes an inline table or a static array where it is
    /// written, and Codex refuses the whole file ("cannot extend value of type inline table"), while Herdway's
    /// own parser merged them; an editor that appends such a header has to refuse instead.
    var inlineExtendedTables: [String] = []
    var error: String?

    subscript(_ key: String) -> TOMLValue? { root[key] }
    func value(at path: [String]) -> TOMLValue? { TOMLValue.table(root).value(at: path) }
}

/// A tolerant TOML 1.0 parser covering everything the agents' config files use.
struct TOMLParser {
    struct Err: Error, CustomStringConvertible { let message: String; let line: Int; var description: String { "line \(line): \(message)" } }

    private let chars: [Character]
    private var pos = 0
    private var line = 1
    private var column = 0
    private var doc = TOMLDocument()
    private var currentPath: [String] = []
    /// How deep an array, an inline table or a dotted key may go. Nothing real nests past a handful of levels, and each
    /// level is a call on the stack: a file of a few thousand `[` — in a project's own `.codex/config.toml`, which a scan
    /// reads on a thread with a small stack — ended the app. Past this the file is refused as invalid, like any other
    /// file that is not TOML.
    private static let maxDepth = 32
    private var depth = 0
    /// A fault Codex's parser refuses the whole file for, which this one reads past so the rest of the file is
    /// still shown: an unquoted string, a key given twice. Reported as `doc.error` once the parse is done.
    private var deferredError: String?

    static func parse(_ text: String) -> TOMLDocument {
        var p = TOMLParser(text: text)
        do { try p.run() } catch let e as Err { p.doc.error = e.description } catch { p.doc.error = "\(error)" }
        // A carriage return that does not begin a CRLF is not TOML anywhere in a file, and Codex refuses the whole
        // file over one ("carriage return must be followed by newline") — including inside a comment, where the
        // comment skip above swallowed it, so an edit that left one passed `CodexConfigEditor.validate` and was
        // written. Reported after the parse rather than in place of it: what the file says is still read.
        if p.doc.error == nil, let i = p.chars.firstIndex(of: "\r") {
            p.doc.error = Err(message: "carriage return must be followed by newline", line: p.chars[..<i].count { $0 == "\n" } + 1).description
        }
        // These raw controls are forbidden everywhere, including comments and all four string forms.
        // Escaped controls remain valid: the source contains the escape's printable characters instead.
        if p.doc.error == nil, let i = p.chars.firstIndex(where: {
            let scalar = $0.unicodeScalars.first!.value
            return scalar < 0x20 && scalar != 0x09 && scalar != 0x0A || scalar == 0x7F
        }) {
            p.doc.error = Err(message: "unescaped control character", line: p.chars[..<i].count { $0 == "\n" } + 1).description
        }
        if p.doc.error == nil, let deferred = p.deferredError { p.doc.error = deferred }
        return p.doc
    }

    /// Tables defined explicitly so far: by a `[header]`, or by a dotted key / inline table on the value side.
    private var definedTables: Set<[String]> = []
    /// The tables a `[header]` made — its own and the ones above it that it implied — which dotted keys may not add to.
    /// `env.B = "2"` under `[mcp_servers.foo]` after `[mcp_servers.foo.env]`, or `b.d = 1` under `[a]` after `[a.b.c]`, is
    /// a file Codex 0.163 refuses whole ("duplicate key"), as its `toml` crate does.
    private var headerTables: Set<[String]> = []
    /// Paths given an inline table or an array by an assignment: closed to every header, at any depth.
    private var inlineValues: Set<[String]> = []

    private init(text: String) {
        var t = text
        if t.hasPrefix("\u{FEFF}") { t.removeFirst() }
        // One element per scalar, not per `Character`. Swift joins "\r\n" into one Character, so the bare CR in
        // "\r\r\n" — a "\r\n" once the pair is replaced — read as neither a newline nor a carriage return: a
        // comment before it ran on through the next line, silently dropping its key, and the bare-CR check in
        // `parse` never saw it. A quote followed by a combining mark is one Character too.
        chars = t.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.map(Character.init)
    }

    private var atEnd: Bool { pos >= chars.count }
    private func peek(_ offset: Int = 0) -> Character? { pos + offset < chars.count ? chars[pos + offset] : nil }
    private mutating func advance() {
        if let c = peek() {
            if c == "\n" { line += 1; column = 0 } else { column += 1 }
            pos += 1
        }
    }

    private mutating func skipWS() { while let c = peek(), c == " " || c == "\t" { advance() } }
    private mutating func skipComment() { if peek() == "#" { while let c = peek(), c != "\n" { advance() } } }
    private mutating func skipWSAndNewlinesAndComments() {
        while true {
            skipWS(); skipComment()
            if peek() == "\n" { advance() } else { break }
        }
    }

    private mutating func run() throws {
        while true {
            skipWSAndNewlinesAndComments()
            guard let c = peek() else { break }
            if c == "[" {
                try parseHeader()
                skipWS(); skipComment()
                if let n = peek(), n != "\n" { throw Err(message: "unexpected character '\(n)' after table header", line: line) }
            } else {
                let assignmentLine = line
                let keys = try parseKeyPath()
                skipWS()
                guard peek() == "=" else { throw Err(message: "expected '=' after key \(keys.joined(separator: "."))", line: line) }
                advance(); skipWS()
                let (valueLine, valueColumn) = (line, column)
                let value = try parseValue()
                if let named = (1..<keys.count).map({ currentPath + keys.prefix($0) }).first(where: headerTables.contains), deferredError == nil {
                    deferredError = Err(message: "cannot add to table '\(named.joined(separator: "."))' with dotted keys; a header defines it", line: assignmentLine).description
                }
                try insert(value, at: currentPath + keys)
                let trailingSpaces = chars[..<pos].reversed().prefix { $0 == " " || $0 == "\t" }.count
                doc.assignments.append(TOMLAssignment(path: currentPath + keys, line: assignmentLine,
                    valueLine: valueLine, valueColumn: valueColumn, endLine: line,
                    endColumn: column - trailingSpaces, value: value))
                // `a.b = 1` defines `a` (under the current table); `x = { … }` defines `x`.
                for n in 1..<keys.count { definedTables.insert(currentPath + keys.prefix(n)) }
                if value.table != nil { definedTables.insert(currentPath + keys) }
                if value.table != nil || value.array != nil { inlineValues.insert(currentPath + keys) }
                skipWS(); skipComment()
                if let n = peek(), n != "\n" { throw Err(message: "unexpected character '\(n)' after value", line: line) }
            }
        }
    }

    private mutating func parseHeader() throws {
        let headerLine = line
        advance()
        let isArray = peek() == "["
        if isArray { advance() }
        skipWS()
        let keys = try parseKeyPath()
        skipWS()
        guard peek() == "]" else { throw Err(message: "expected ']' in table header", line: line) }
        advance()
        if isArray { guard peek() == "]" else { throw Err(message: "expected ']]'", line: line) }; advance() }
        doc.headers.append(TOMLHeader(path: keys, line: headerLine, isArray: isArray))
        if (1...keys.count).contains(where: { inlineValues.contains(Array(keys.prefix($0))) }) {
            doc.inlineExtendedTables.append(keys.joined(separator: "."))
            // Recorded for the editor's own refusal, and an error as well: Codex refuses the whole file, so every
            // entry in it reads as configured to Herdway and as nothing to Codex unless the inventory says so.
            if deferredError == nil {
                deferredError = Err(message: "cannot extend inline table or array '\(keys.joined(separator: "."))'", line: headerLine).description
            }
        }
        if isArray {
            // A new element starts with nothing defined inside it: `[x.meta]` under the second `[[x]]` is that
            // element's own table, not a second definition of the first element's. Keeping the first element's
            // definitions flagged valid files — which Codex loads — as defining a table twice, and every edit
            // and every undo to them was refused.
            definedTables = definedTables.filter { !($0.count > keys.count && $0.starts(with: keys)) }
            headerTables = headerTables.filter { !($0.count > keys.count && $0.starts(with: keys)) }
            inlineValues = inlineValues.filter { !($0.count > keys.count && $0.starts(with: keys)) }
            for n in 1...keys.count { headerTables.insert(Array(keys.prefix(n))) }
            // append a new table to the array at keys
            var parentPath = keys; let last = parentPath.removeLast()
            // A header may append to an array of tables, but cannot turn a scalar or an existing table
            // (including an implicitly defined parent) into one. Keep reading for inventory, with an error
            // that prevents the editor from writing the invalid document.
            var invalid = false
            try Self.updateTable(in: &doc.root, path: parentPath[...], line: line) { parent in
                var existing = parent.removeValue(forKey: last)
                invalid = existing != nil && existing?.array == nil
                var array = existing?.array ?? []
                existing = nil
                array.append(.table([:]))
                parent[last] = .array(array)
            }
            if invalid, deferredError == nil {
                deferredError = Err(message: "cannot redefine '\(keys.joined(separator: "."))' as an array of tables", line: headerLine).description
            }
            currentPath = keys
        } else {
            let wasArray = try tableAt(Array(keys.dropLast()), create: true)[keys.last!]?.array != nil
            if definedTables.contains(keys) || wasArray {
                doc.redefinedTables.append(keys.joined(separator: "."))
                if deferredError == nil {
                    deferredError = Err(message: "table '\(keys.joined(separator: "."))' is defined twice", line: headerLine).description
                }
            }
            definedTables.insert(keys)
            for n in 1...keys.count { headerTables.insert(Array(keys.prefix(n))) }
            // A header declares its table whether or not anything follows it, and the table has to be written
            // back or it is not in the document at all. Discarding it dropped every table whose keys are
            // commented out — `[mcp_servers.foo]` above a commented `command`, a `[projects."/x"]` with no
            // `trust_level` — out of `CodexConfig.mcpServers`, `.plugins`, `.allProjects` and `.customAgents`,
            // so such a server had no inventory row and such a project was never scanned for its own skills,
            // hooks or instruction files.
            try setTable(try tableAt(keys, create: true), at: keys)
            currentPath = keys
        }
    }

    /// Fetches (creating when asked) the table at `path`, descending into the last element of arrays-of-tables.
    private func tableAt(_ path: [String], create: Bool) throws -> [String: TOMLValue] {
        var cur = doc.root
        for p in path {
            if let existing = cur[p] {
                if let t = existing.table { cur = t }
                else if let arr = existing.array, let lastT = arr.last?.table { cur = lastT }
                else { throw Err(message: "key '\(p)' is not a table", line: line) }
            } else if create { cur = [:] } else { throw Err(message: "missing table \(path.joined(separator: "."))", line: line) }
        }
        return cur
    }

    /// Temporarily detach each child while it is edited. Keeping the original dictionary in `doc.root`
    /// and mutating a copy cloned every sibling on every assignment, making ordinary wide tables quadratic.
    private static func updateTable(in container: inout [String: TOMLValue], path: ArraySlice<String>, line: Int,
                                    replacingScalar: Bool = false,
                                    _ body: (inout [String: TOMLValue]) throws -> Void) throws {
        guard let first = path.first else { try body(&container); return }
        var value = container.removeValue(forKey: first)
        if var child = value?.table {
            value = nil
            defer { container[first] = .table(child) }
            try updateTable(in: &child, path: path.dropFirst(), line: line, replacingScalar: replacingScalar, body)
        } else if var array = value?.array, array.last?.table != nil {
            value = nil
            var last: TOMLValue? = array.removeLast()
            var child = last!.table!
            last = nil
            defer { array.append(.table(child)); container[first] = .array(array) }
            try updateTable(in: &child, path: path.dropFirst(), line: line, replacingScalar: replacingScalar, body)
        } else if value == nil || replacingScalar {
            var child: [String: TOMLValue] = [:]
            defer { container[first] = .table(child) }
            try updateTable(in: &child, path: path.dropFirst(), line: line, replacingScalar: replacingScalar, body)
        } else {
            container[first] = value
            throw Err(message: "key '\(first)' is not a table", line: line)
        }
    }

    /// Writes a declared table back, descending into the current element of arrays of tables.
    private mutating func setTable(_ table: [String: TOMLValue], at path: [String]) throws {
        try Self.updateTable(in: &doc.root, path: path[...], line: line) { $0 = table }
    }

    private mutating func insert(_ value: TOMLValue, at path: [String]) throws {
        // Inline tables and static arrays are closed to dotted assignments as well as headers. Otherwise
        // `env = { A = 'one' }` followed by `env.B = 'two'` passes the configuration write gate.
        if let closed = (1..<path.count).map({ Array(path.prefix($0)) }).first(where: { inlineValues.contains($0) }),
           deferredError == nil {
            deferredError = Err(message: "cannot extend inline table or array '\(closed.joined(separator: "."))'", line: line).description
        }
        let last = path.last!
        var duplicate = false
        try Self.updateTable(in: &doc.root, path: path.dropLast(), line: line) { parent in
            duplicate = parent[last] != nil
            parent[last] = value
        }
        // Retain the later value for inventory, but refuse a write of a file the agent rejects.
        if duplicate, deferredError == nil {
            deferredError = Err(message: "duplicate key '\(path.joined(separator: "."))'", line: line).description
        }
    }

    private mutating func parseKeyPath() throws -> [String] {
        var keys: [String] = []
        while true {
            skipWS()
            keys.append(try parseSimpleKey())
            if keys.count > Self.maxDepth { throw Err(message: "key has more than \(Self.maxDepth) parts", line: line) }
            skipWS()
            if peek() == "." { advance(); continue }
            break
        }
        return keys
    }

    private mutating func parseSimpleKey() throws -> String {
        guard let c = peek() else { throw Err(message: "expected key", line: line) }
        if c == "\"" { return try parseBasicString() }
        if c == "'" { return try parseLiteralString() }
        var key = ""
        while let ch = peek(), ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") { key.append(ch); advance() }
        if key.isEmpty { throw Err(message: "invalid key character '\(c)'", line: line) }
        return key
    }

    private mutating func parseValue() throws -> TOMLValue {
        guard let c = peek() else { throw Err(message: "expected value", line: line) }
        switch c {
        case "\"":
            if peek(1) == "\"" && peek(2) == "\"" { return .string(try parseMultilineBasic()) }
            return .string(try parseBasicString())
        case "'":
            if peek(1) == "'" && peek(2) == "'" { return .string(try parseMultilineLiteral()) }
            return .string(try parseLiteralString())
        case "[": return .array(try parseArray())
        case "{": return .table(try parseInlineTable())
        default: return try parseScalar()
        }
    }

    private mutating func parseBasicString() throws -> String {
        advance() // opening quote
        var out = ""
        while let c = peek() {
            if c == "\"" { advance(); return out }
            if c == "\n" { throw Err(message: "newline in basic string", line: line) }
            if c == "\\" {
                advance()
                guard let e = peek() else { break }
                advance()
                try decodeEscape(e, into: &out)
                continue
            }
            out.append(c); advance()
        }
        throw Err(message: "unterminated string", line: line)
    }

    /// One escape after its backslash, the same set in a basic string and a multi-line one: TOML 1.0 gives both
    /// `\b \t \n \f \r \" \\ \uXXXX \UXXXXXXXX`. The multi-line reader knew only five of them and kept
    /// `\u00e9` as those six characters.
    ///
    /// And TOML 1.1's two, `\e` and `\xHH`: Codex reads its config with a 1.1 parser (`toml 0.9.11+spec-1.1.0` in
    /// codex-rs at 0.148.0 and 0.159.2), so a file using either loads there and was refused here as invalid — and
    /// with it every edit and undo, which validate the whole file.
    private mutating func decodeEscape(_ e: Character, into out: inout String) throws {
        switch e {
        case "n": out.append("\n"); case "t": out.append("\t"); case "r": out.append("\r")
        case "\"": out.append("\""); case "\\": out.append("\\"); case "b": out.append("\u{8}"); case "f": out.append("\u{c}")
        case "e": out.append("\u{1B}")
        case "u", "U", "x":
            let n = e == "x" ? 2 : e == "u" ? 4 : 8
            var hex = ""
            for _ in 0..<n {
                guard let h = peek(), h.isASCII, h.isHexDigit else {
                    throw Err(message: "invalid Unicode escape; expected \(n) hexadecimal digits", line: line)
                }
                hex.append(h); advance()
            }
            guard let v = UInt32(hex, radix: 16), let sc = Unicode.Scalar(v) else {
                throw Err(message: "Unicode escape is not a scalar value", line: line)
            }
            out.append(Character(sc))
        default: throw Err(message: "invalid escape '\\\(e)'", line: line)
        }
    }

    private mutating func parseLiteralString() throws -> String {
        advance()
        var out = ""
        while let c = peek() {
            if c == "'" { advance(); return out }
            if c == "\n" { throw Err(message: "newline in literal string", line: line) }
            out.append(c); advance()
        }
        throw Err(message: "unterminated literal string", line: line)
    }

    private mutating func parseMultilineBasic() throws -> String {
        advance(); advance(); advance()
        if peek() == "\n" { advance() }
        var out = ""
        while !atEnd {
            if peek() == "\"" && peek(1) == "\"" && peek(2) == "\"" {
                advance(); advance(); advance()
                // up to two extra quotes may belong to the content
                for _ in 0..<2 where peek() == "\"" { out.append("\""); advance() }
                return out
            }
            if peek() == "\\" {
                advance()
                if let e = peek() {
                    if e == "\n" || e == " " || e == "\t" { // line-ending backslash trims whitespace
                        skipWS()
                        guard peek() == "\n" else { throw Err(message: "line-ending backslash must be followed by a newline", line: line) }
                        while let w = peek(), w == " " || w == "\t" || w == "\n" { advance() }
                        continue
                    }
                    advance()
                    try decodeEscape(e, into: &out)
                }
                continue
            }
            out.append(peek()!); advance()
        }
        throw Err(message: "unterminated multiline string", line: line)
    }

    private mutating func parseMultilineLiteral() throws -> String {
        advance(); advance(); advance()
        if peek() == "\n" { advance() }
        var out = ""
        while !atEnd {
            if peek() == "'" && peek(1) == "'" && peek(2) == "'" {
                advance(); advance(); advance()
                for _ in 0..<2 where peek() == "'" { out.append("'"); advance() }
                return out
            }
            out.append(peek()!); advance()
        }
        throw Err(message: "unterminated multiline literal", line: line)
    }

    private mutating func parseArray() throws -> [TOMLValue] {
        depth += 1
        defer { depth -= 1 }
        if depth > Self.maxDepth { throw Err(message: "arrays nested more than \(Self.maxDepth) deep", line: line) }
        advance()
        var items: [TOMLValue] = []
        while true {
            skipWSAndNewlinesAndComments()
            if peek() == "]" { advance(); return items }
            items.append(try parseValue())
            skipWSAndNewlinesAndComments()
            if peek() == "," { advance(); continue }
            if peek() == "]" { advance(); return items }
            throw Err(message: "expected ',' or ']' in array", line: line)
        }
    }

    private mutating func parseInlineTable() throws -> [String: TOMLValue] {
        depth += 1
        defer { depth -= 1 }
        if depth > Self.maxDepth { throw Err(message: "inline tables nested more than \(Self.maxDepth) deep", line: line) }
        advance()
        var table: [String: TOMLValue] = [:]
        var assigned: Set<[String]> = []
        var assignedParents: Set<[String]> = []
        // Newlines and comments first, as before every pair: `env = {⏎}` is the TOML 1.1 Codex 0.163 loads, and refused
        // here it was a parse error over the whole file, with every edit and every undo to it turned away.
        skipWSAndNewlinesAndComments()
        if peek() == "}" { advance(); return table }
        while true {
            skipWSAndNewlinesAndComments()
            let keys = try parseKeyPath()
            skipWS()
            guard peek() == "=" else { throw Err(message: "expected '=' in inline table", line: line) }
            advance(); skipWS()
            let v = try parseValue()
            // Dotted siblings may share their implicit parent (`a.b`, `a.c`); an assigned value cannot
            // be assigned again, replaced by a parent, or extended with children (`a`, then `a.b`).
            if assignedParents.contains(keys) || (1...keys.count).contains(where: { assigned.contains(Array(keys.prefix($0))) }), deferredError == nil {
                deferredError = Err(message: "duplicate or conflicting inline key '\(keys.joined(separator: "."))'", line: line).description
            }
            assigned.insert(keys)
            for n in 1..<keys.count { assignedParents.insert(Array(keys.prefix(n))) }
            try Self.updateTable(in: &table, path: keys.dropLast(), line: line, replacingScalar: true) { $0[keys.last!] = v }
            skipWSAndNewlinesAndComments()
            if peek() == "," {
                advance()
                // A comma may close the last pair: `env = { A = "x", }` is TOML 1.1, which is what Codex parses.
                // Refused, the parse stopped at that line and every table after it was missing from what Herdway showed.
                skipWSAndNewlinesAndComments()
                if peek() == "}" { advance(); return table }
                continue
            }
            if peek() == "}" { advance(); return table }
            throw Err(message: "expected ',' or '}' in inline table", line: line)
        }
    }

    private mutating func parseScalar() throws -> TOMLValue {
        var tok = ""
        while let c = peek(), !(c == "," || c == "]" || c == "}" || c == "\n" || c == "#") {
            tok.append(c); advance()
        }
        // Datetimes may contain a space between date and time; handle "1979-05-27 07:32:00Z".
        let t = tok.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        if t == "true" { return .bool(true) }
        if t == "false" { return .bool(false) }
        if t == "inf" || t == "+inf" { return .double(.infinity) }
        if t == "-inf" { return .double(-.infinity) }
        if t == "nan" || t == "+nan" || t == "-nan" { return .double(.nan) }
        let cleaned = t.replacingOccurrences(of: "_", with: "")
        // Validate the spelling before removing separators or using Swift's more permissive numeric
        // conversions. `1__000`, `01`, `.5` and `1.` used to pass the gate for edits and Undo.
        if t.range(of: #"^0x[0-9A-Fa-f](?:_?[0-9A-Fa-f])*$"#, options: .regularExpression) != nil,
           let v = Int64(cleaned.dropFirst(2), radix: 16) { return .int(v) }
        if t.range(of: #"^0o[0-7](?:_?[0-7])*$"#, options: .regularExpression) != nil,
           let v = Int64(cleaned.dropFirst(2), radix: 8) { return .int(v) }
        if t.range(of: #"^0b[01](?:_?[01])*$"#, options: .regularExpression) != nil,
           let v = Int64(cleaned.dropFirst(2), radix: 2) { return .int(v) }
        let decimal = #"[+-]?(?:0|[1-9](?:_?[0-9])*)"#
        if t.range(of: "^" + decimal + "$", options: .regularExpression) != nil, let i = Int64(cleaned) { return .int(i) }
        let fraction = #"\.[0-9](?:_?[0-9])*"#, exponent = #"[eE][+-]?[0-9](?:_?[0-9])*"#
        if t.range(of: "^" + decimal + "(?:" + fraction + "(?:" + exponent + ")?|" + exponent + ")$", options: .regularExpression) != nil,
           let d = Double(cleaned) { return .double(d) }
        if Self.isDateTime(t) { return .datetime(t) }
        if t.isEmpty { throw Err(message: "empty value", line: line) }
        // Anything with a dash or a colon used to pass for a date, so `sandbox_mode = read-only` and
        // `model = gpt-5-codex` parsed cleanly here while Codex refused the file: "string values must be quoted".
        // Read as the string meant, so the rest of the file is still shown, and reported as the error it is.
        if t.count >= 8, t.contains("-") || t.contains(":") {
            if deferredError == nil { deferredError = Err(message: "string values must be quoted ('\(t)')", line: line).description }
            return .string(t)
        }
        throw Err(message: "invalid value '\(t)'", line: line)
    }

    /// An RFC 3339 date, time or date-time, with TOML 1.1's optional seconds. Shape alone is not
    /// validation: impossible calendar dates and out-of-range times must fail the config write gate too.
    static func isDateTime(_ t: String) -> Bool {
        guard t.range(of: #"^(?:[0-9]{4}-[0-9]{2}-[0-9]{2}([Tt ][0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?([Zz]|[+-][0-9]{2}:[0-9]{2})?)?|[0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?)\z"#,
                      options: .regularExpression) != nil else { return false }
        // The spelling check guarantees ASCII digits at these positions, independent of locale.
        let bytes = Array(t.utf8)
        func pair(_ at: Int) -> Int { Int(bytes[at] - 48) * 10 + Int(bytes[at + 1] - 48) }
        var time = 0
        if bytes[4] == 45 {
            let year = pair(0) * 100 + pair(2), month = pair(5), day = pair(8)
            guard (1...12).contains(month) else { return false }
            let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            guard (1...days[month - 1]).contains(day) else { return false }
            if bytes.count == 10 { return true }
            time = 11
        }
        guard pair(time) < 24, pair(time + 3) < 60 else { return false }
        // RFC 3339 permits 60 for a leap second. The value stays textual; no Date conversion rounds it away.
        if bytes.count > time + 5, bytes[time + 5] == 58, pair(time + 6) > 60 { return false }
        if bytes.count >= 6 {
            let offset = bytes.count - 6
            if bytes[offset] == 43 || bytes[offset] == 45 {
                guard pair(offset + 1) < 24, pair(offset + 4) < 60 else { return false }
            }
        }
        return true
    }
}

/// Line-level TOML editing that preserves comments and formatting for the small set of edits Herdway performs.
enum TOMLEditor {
    /// Match parsed paths, not flattened header text: `"foo.bar"`, `foo.bar`, and `"foo bar"` are distinct.
    /// Source positions let an edit preserve comments and avoid matching examples inside multiline values.
    static func set(key: String, valueLiteral: String, inTable header: String, text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        let doc = TOMLParser.parse(text)
        let target = TOMLParser.parse("[\(header)]").headers.first?.path
        let headerLine = "[\(header)]"
        guard let target, let section = doc.headers.first(where: { !$0.isArray && $0.path == target }) else {
            let nl = newline(in: text)
            var out = text
            if !endsWithNewline(out) && !out.isEmpty { out += nl }
            out += nl + headerLine + nl + "\(key) = \(valueLiteral)" + nl
            return out
        }
        let end = doc.headers.first(where: { $0.line > section.line })?.line ?? (lines.count + 1)
        let assignments = doc.assignments.filter { $0.line > section.line && $0.line < end }
        if let assignment = assignments.first(where: { $0.path == target + [key] }) {
            let first = assignment.valueLine - 1, last = assignment.endLine - 1
            let prefix = lines[first].unicodeScalars.prefix(assignment.valueColumn)
            let suffix = lines[last].unicodeScalars.dropFirst(assignment.endColumn)
            lines.replaceSubrange(first...last, with: [String(prefix) + valueLiteral + String(suffix)])
            return lines.joined(separator: "\n")
        }
        // Insert after a complete value, never into a blank line inside a multiline string or array.
        let insertAt = assignments.last?.endLine ?? section.line
        // The header's own line break, or — when the header is the last line of a file with no final newline, and so
        // has none — the file's: `[features]` at the end of a CRLF file took its new key after a bare "\n".
        let carriageReturn = lines[section.line - 1].hasSuffix("\r") || (section.line == lines.count && text.contains("\r\n")) ? "\r" : ""
        if insertAt == lines.count {
            // After the last line of a file with no final newline. That line carries no carriage return of its
            // own, and the new one's would end the file bare — which Codex refuses ("carriage return must be
            // followed by newline"). The line break goes between the two instead.
            lines[insertAt - 1] += carriageReturn
            lines.append("\(key) = \(valueLiteral)")
        } else {
            lines.insert("\(key) = \(valueLiteral)\(carriageReturn)", at: insertAt)
        }
        return lines.joined(separator: "\n")
    }

    /// Appends an array-of-tables entry, e.g. `[[skills.config]]` with `path = "..."` and `enabled = false`.
    static func appendArrayTable(_ name: String, entries: [(String, String)], text: String) -> String {
        let nl = newline(in: text)
        var out = text
        if !endsWithNewline(out) && !out.isEmpty { out += nl }
        out += nl + "[[\(name)]]" + nl
        for (k, v) in entries { out += "\(k) = \(v)" + nl }
        return out
    }

    /// The line break `text` already uses, so an edit to a CRLF file adds CRLF lines rather than bare LF ones.
    static func newline(in text: String) -> String { text.contains("\r\n") ? "\r\n" : "\n" }

    /// By scalar: Swift reads a CRLF as one `Character`, which `hasSuffix("\n")` does not match, and every edit
    /// to a CRLF file that tested it that way added a blank line.
    static func endsWithNewline(_ text: String) -> Bool { text.unicodeScalars.last == "\n" }

    /// Removes an array-of-tables entry whose `path` matches (used to re-enable a Codex skill).
    static func removeArrayTable(_ name: String, whereKey key: String, equals valueLiteral: String, text: String) -> String {
        guard let expected = TOMLParser.parse("value = \(valueLiteral)")["value"] else { return text }
        return removeArrayTables(name, text: text) { $0[key] == expected }
    }

    /// Removes every array-of-tables entry whose own keys satisfy `matches`, child tables included.
    ///
    /// Comment lines directly above the header that ends an entry stay: they are that section's heading, not
    /// the entry's tail. Cutting to the next header took `# ---- MCP servers ----` with a re-enabled skill.
    ///
    /// One entry at a time, the last first, and the document read again after each. The entries used to be cut in
    /// a single pass over the first parse, later ones first, so every earlier one was measured in line numbers the
    /// removals after it had already shortened: two entries for one skill, the last at the end of a file with no final
    /// newline, indexed past the end of the lines and ended the app; and with a final newline, the earlier entry's cut
    /// took the empty element that stands for it, and the file lost its last newline. Read afresh, each cut is made on
    /// a document that says what it says.
    static func removeArrayTables(_ name: String, text: String, where matches: ([String: TOMLValue]) -> Bool) -> String {
        guard let target = TOMLParser.parse("[[\(name)]]").headers.first?.path else { return text }
        var current = text
        while let shorter = removingLastEntry(of: target, from: current, where: matches) { current = shorter }
        var lines = current.components(separatedBy: "\n")
        // A file with no final newline whose last entry went ends on the line before it, carriage return and all.
        if let last = lines.last, last.hasSuffix("\r") { lines[lines.count - 1] = String(last.dropLast()) }
        return lines.joined(separator: "\n")
    }

    /// `text` without the last entry of the array of tables at `target` that satisfies `matches`, or nil when none does.
    private static func removingLastEntry(of target: [String], from text: String, where matches: ([String: TOMLValue]) -> Bool) -> String? {
        var lines = text.components(separatedBy: "\n")
        let endOfDocument = lines.count + 1
        let doc = TOMLParser.parse(text)
        for section in doc.headers.reversed() where section.isArray && section.path == target {
            // Child tables belong to this entry and must leave with it; the next peer/ancestor ends it.
            let next = doc.headers.first { h in
                h.line > section.line && !(h.path.count > target.count && h.path.starts(with: target))
            }
            // An entry that runs to the end of the file ends before the empty element after its last newline.
            // Taking that element too joined the line above the entry to nothing: its newline went, and in a
            // CRLF file its carriage return was left bare, which Codex refuses and will not start with.
            var end = next?.line ?? (lines.last == "" ? endOfDocument - 1 : endOfDocument)
            let owned = doc.assignments.filter { $0.line > section.line && $0.line < end }
            var entry: [String: TOMLValue] = [:]
            for a in owned where a.path.count == target.count + 1 && Array(a.path.prefix(target.count)) == target {
                entry[a.path[target.count]] = a.value
            }
            guard matches(entry) else { continue }
            // Back over the blank and comment lines between the entry's last value and what ends it — the next header, or the end of
            // the file. From the first comment among them on, they are not the entry's: they head the section that follows, or
            // they are the file's own last words. Only the blank lines before it leave with the entry. Stopping at the first blank
            // line took `# ---- MCP servers ----` whenever an empty line set it off from its header; and for an entry that ended the
            // file the walk was skipped, so a comment after it went too — including one that stood between two entries for the
            // same skill, once the second had been taken out and the first was the last.
            let lastValueLine = owned.map(\.endLine).max() ?? section.line
            var line = end - 1
            var heading: Int?
            while line > lastValueLine {
                let trimmed = lines[line - 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("#") { heading = line } else if !trimmed.isEmpty { break }
                line -= 1
            }
            if let heading { end = heading }
            var start = section.line - 1
            // An entry that ends the file has no blank line after it to take along, and `appendArrayTable` set it off
            // from the text above with one — so the separator was left behind, and every disable-and-enable of a skill
            // added a blank line to the end of `config.toml`: four cycles, four extra lines. One blank line goes with it — unless
            // a comment after the entry stays, which the blank line above then keeps apart from what is above.
            if next == nil, heading == nil, start > 0, lines[start - 1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { start -= 1 }
            guard start < end - 1, end - 1 <= lines.count else { continue }
            lines.removeSubrange(start..<(end - 1))
            return lines.joined(separator: "\n")
        }
        return nil
    }

    /// A TOML basic string. Control characters are escaped too: TOML forbids them raw (tab aside), and Codex's
    /// parser refuses the whole of `config.toml` over one — which a skill path holding one, written here, did.
    static func quote(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\u{8}": out += "\\b"
            case "\t": out += "\\t"
            case "\n": out += "\\n"
            case "\u{C}": out += "\\f"
            case "\r": out += "\\r"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F: out += String(format: "\\u%04X", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
