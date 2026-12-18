// Vendored from Kilbex/Herdway/Herdway/Core/Writes/JSONSplice.swift; see tools/check-herdway-drift.sh.
import Foundation

/// Edits a JSON document as text, touching only the member that changes.
///
/// `OrderedJSON.render` keeps a file's key order, but it still re-renders every line: an object the user
/// wrote inline comes back expanded, a four-space file comes back with two. The diff a preview shows should
/// be the line the user expected, so the common edits — set a key, remove a key, add or remove one string in
/// an array — are made in place, in the file's own indentation, and the rest of the text is left byte for
/// byte as it was. The caller checks the result parses to the object it meant to write and falls back to a
/// full render when it does not, so this can only ever make the diff smaller, never the file wrong.
enum JSONSplice {
    enum Edit {
        /// Set the member at `path` (keys from the root) to `value`, rendered JSON text. Missing parents are
        /// created as objects.
        case set(path: [String], value: Any)
        /// Remove the member at `path`; nothing happens when it is absent.
        case remove(path: [String])
        /// Append `value` to the array at `path`, creating the array when absent.
        case append(path: [String], value: Any)
        /// Remove every element of the array at `path` equal to `value`.
        case removeElement(path: [String], value: Any)
    }

    /// nil when an edit could not be placed — the caller then renders the whole object.
    static func apply(_ edits: [Edit], to text: String) -> String? {
        var out = text
        for edit in edits {
            guard let next = apply(edit, to: out) else { return nil }
            out = next
        }
        return out
    }

    // MARK: - One edit

    private static func apply(_ edit: Edit, to text: String) -> String? {
        switch edit {
        case .set(let path, let value):
            guard let key = path.last else { return nil }
            let parentPath = Array(path.dropLast())
            var doc = text
            if parse(doc)?.object(at: parentPath) == nil {
                // Create the parent as an empty object first, then set into it.
                guard let created = apply(.set(path: parentPath, value: [String: Any]()), to: doc) else { return nil }
                doc = created
            }
            guard let tokens = parse(doc), let parent = tokens.object(at: parentPath) else { return nil }
            let rendered = renderValue(value, indent: tokens.indentUnit, depth: parentPath.count + 1, inline: parent.inline, newline: lineBreak(of: doc))
            if let member = parent.members.first(where: { $0.key == key }) {
                return replace(doc, member.valueRange, with: rendered)
            }
            return insertMember(doc, parent: parent, text: scalar(key) + ": " + rendered, indent: tokens.indentUnit, depth: parentPath.count + 1)
        case .remove(let path):
            guard let key = path.last, let tokens = parse(text), let parent = tokens.object(at: Array(path.dropLast())) else { return text }
            guard let index = parent.members.firstIndex(where: { $0.key == key }) else { return text }
            return removeItem(text, container: parent, index: index)
        case .append(let path, let value):
            var doc = text
            if parse(doc)?.array(at: path) == nil {
                guard let created = apply(.set(path: path, value: [Any]()), to: doc) else { return nil }
                doc = created
            }
            guard let tokens = parse(doc), let array = tokens.array(at: path) else { return nil }
            let rendered = renderValue(value, indent: tokens.indentUnit, depth: path.count + 1, inline: array.inline, newline: lineBreak(of: doc))
            return insertMember(doc, parent: array, text: rendered, indent: tokens.indentUnit, depth: path.count + 1)
        case .removeElement(let path, let value):
            guard let tokens = parse(text), let array = tokens.array(at: path) else { return text }
            let target = scalar(value)
            var doc = text
            // Compare against immutable `text` (whose indices `member.valueRange` belongs to), then delete by
            // index from the end on fresh parses of `doc` so earlier mutations never invalidate `String.Index`.
            for (index, member) in array.members.enumerated().reversed()
                where text[member.valueRange].trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(target.utf8) {
                guard let current = parse(doc)?.array(at: path) else { return nil }
                doc = removeItem(doc, container: current, index: index)
            }
            return doc
        }
    }

    // MARK: - Text surgery

    private static func replace(_ text: String, _ range: Range<String.Index>, with new: String) -> String {
        var out = text
        out.replaceSubrange(range, with: new)
        return out
    }

    /// Adds `text` as the last member of `parent`, in the file's own shape: inline containers stay inline,
    /// expanded ones get a new line at the member indentation.
    private static func insertMember(_ doc: String, parent: Container, text: String, indent: String, depth: Int) -> String {
        var out = doc
        let newline = lineBreak(of: doc)
        if parent.members.isEmpty {
            // An empty container has no style of its own; it takes the document's — expanded when the file
            // is, inline when the whole file is one line.
            let inline = !containsLineBreak(doc[...])
            let inner = inline ? text : newline + String(repeating: indent, count: depth) + text + newline + String(repeating: indent, count: depth - 1)
            out.replaceSubrange(parent.open..<out.index(after: parent.close), with: (parent.isArray ? "[" : "{") + inner + (parent.isArray ? "]" : "}"))
            return out
        }
        let last = parent.members[parent.members.count - 1]
        let insertion = parent.inline ? ", " + text : "," + newline + String(repeating: indent, count: depth) + text
        out.insert(contentsOf: insertion, at: last.valueRange.upperBound)
        return out
    }

    /// `"\r\n"` is one `Character` in Swift, equal to neither `"\r"` nor `"\n"`. Every comparison in this file
    /// that looked for a line break or a space one `Character` at a time missed it in a CRLF file: each line break
    /// became a value of its own, and removing the last real member of a container cut from that phantom
    /// member and left its comma behind — `["alpha",␍⏎    ␍⏎  ]`, which Claude Code's `JSON.parse` rejects,
    /// ignoring every setting in the file. Foundation accepts a trailing comma, so the round-trip check the
    /// caller makes could not see it.
    static func isLineBreak(_ c: Character) -> Bool { c == "\n" || c == "\r\n" || c == "\r" }
    static func isWhitespace(_ c: Character) -> Bool { c == " " || c == "\t" || isLineBreak(c) }
    private static func containsLineBreak(_ s: Substring) -> Bool { s.contains(where: isLineBreak) }
    /// The line break new lines are written with: the file's own.
    private static func lineBreak(of doc: String) -> String { doc.contains("\r\n") ? "\r\n" : "\n" }

    /// Removes member `index` with the separator that belonged to it, leaving the neighbours' lines as they were.
    private static func removeItem(_ doc: String, container: Container, index: Int) -> String {
        var out = doc
        let member = container.members[index]
        if container.members.count == 1 {
            // The only member: the container becomes empty, on one line.
            out.replaceSubrange(container.open..<out.index(after: container.close), with: container.isArray ? "[]" : "{}")
            return out
        }
        if index == container.members.count - 1 {
            // Last member: cut from the end of the previous value (its comma and the whitespace after).
            let previous = container.members[index - 1]
            out.removeSubrange(previous.valueRange.upperBound..<member.valueRange.upperBound)
        } else {
            // Not last: cut from the member's start to the next member's start (comma and whitespace included).
            let next = container.members[index + 1]
            out.removeSubrange(member.start..<next.start)
        }
        return out
    }

    private static func renderValue(_ value: Any, indent: String, depth: Int, inline: Bool, newline: String) -> String {
        if value is [String: Any] || value is [Any] {
            // A nested container is rendered with the file's indentation, then re-indented to its depth.
            let base = OrderedJSON.render(value as? [String: Any] ?? [:], like: nil)
            var rendered = value is [String: Any] ? String(base.dropLast()) : renderArray(value as! [Any])
            if indent != "  " {
                rendered = rendered.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                    var rest = line
                    var levels = 0
                    while rest.hasPrefix("  ") {
                        rest = rest.dropFirst(2)
                        levels += 1
                    }
                    return levels == 0 ? String(line) : String(repeating: indent, count: levels) + String(rest)
                }.joined(separator: "\n")
            }
            let pad = String(repeating: indent, count: depth)
            return rendered.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                .map { $0.offset == 0 ? String($0.element) : pad + String($0.element) }.joined(separator: newline)
        }
        return scalar(value)
    }

    private static func renderArray(_ array: [Any]) -> String {
        guard !array.isEmpty else { return "[]" }
        let items = array.map { element -> String in
            let rendered: String
            if let dict = element as? [String: Any] {
                rendered = String(OrderedJSON.render(dict, like: nil).dropLast())
            } else if let nested = element as? [Any] {
                rendered = renderArray(nested)
            } else {
                rendered = scalar(element)
            }
            return rendered.split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n")
        }
        return "[\n" + items.joined(separator: ",\n") + "\n]"
    }

    private static func scalar(_ value: Any) -> String { OrderedJSON.scalar(value) }

    // MARK: - Tokens

    struct Member {
        var key: String?
        var start: String.Index        // the key's opening quote, or the element's first character
        var valueRange: Range<String.Index>
    }

    struct Container {
        var isArray: Bool
        var open: String.Index
        var close: String.Index
        var members: [Member]
        var inline: Bool
    }

    struct Tokens {
        var containers: [String: Container]   // by path, "" for the root; array elements do not nest further
        var indentUnit: String
        func object(at path: [String]) -> Container? { containers[path.joined(separator: "\u{1}")].flatMap { $0.isArray ? nil : $0 } }
        func array(at path: [String]) -> Container? { containers[path.joined(separator: "\u{1}")].flatMap { $0.isArray ? $0 : nil } }
    }

    /// A single pass over the text, recording where every member of every container begins and ends.
    static func parse(_ text: String) -> Tokens? {
        var containers: [String: Container] = [:]
        struct Frame { var path: [String]; var isArray: Bool; var open: String.Index; var members: [Member]; var pendingKey: String?; var pendingStart: String.Index?; var valueStart: String.Index? }
        var stack: [Frame] = []
        var i = text.startIndex
        var indentUnit: String? = nil
        var lineStart = text.startIndex

        func beginValue(at index: String.Index) {
            guard !stack.isEmpty else { return }
            if stack[stack.count - 1].valueStart == nil { stack[stack.count - 1].valueStart = index }
            if !stack[stack.count - 1].isArray, stack[stack.count - 1].pendingStart == nil { stack[stack.count - 1].pendingStart = index }
        }
        func endValue(at index: String.Index) {
            guard !stack.isEmpty, let start = stack[stack.count - 1].valueStart else { return }
            let frame = stack[stack.count - 1]
            stack[stack.count - 1].members.append(Member(key: frame.isArray ? nil : frame.pendingKey,
                                                         start: frame.isArray ? start : (frame.pendingStart ?? start),
                                                         valueRange: start..<index))
            stack[stack.count - 1].valueStart = nil
            stack[stack.count - 1].pendingKey = nil
            stack[stack.count - 1].pendingStart = nil
        }

        while i < text.endIndex {
            let c = text[i]
            // The file's indentation unit: the leading whitespace of the first indented token of any kind.
            if indentUnit == nil, !isWhitespace(c), i > lineStart {
                let lead = text[lineStart..<i]
                if !lead.isEmpty, lead.allSatisfy({ $0 == " " || $0 == "\t" }) { indentUnit = String(lead) }
            }
            switch c {
            case "\n", "\r\n":
                lineStart = text.index(after: i)
            case "\"":
                let start = i
                var j = text.index(after: i)
                var raw = ""
                while j < text.endIndex, text[j] != "\"" {
                    if text[j] == "\\", text.index(after: j) < text.endIndex { raw.append(text[j]); j = text.index(after: j) }
                    raw.append(text[j]); j = text.index(after: j)
                }
                guard j < text.endIndex else { return nil }
                let end = text.index(after: j)
                // Key or value? A key is followed by a colon.
                var k = end
                while k < text.endIndex, isWhitespace(text[k]) { k = text.index(after: k) }
                if !stack.isEmpty, !stack[stack.count - 1].isArray, k < text.endIndex, text[k] == ":", stack[stack.count - 1].valueStart == nil {
                    stack[stack.count - 1].pendingKey = unescape(raw)
                    stack[stack.count - 1].pendingStart = start
                    i = text.index(after: k)
                    continue
                }
                beginValue(at: start)
                endValue(at: end)
                i = end
                continue
            case "{", "[":
                beginValue(at: i)
                let path = stack.last.map { f in f.isArray ? f.path + ["*"] : f.path + [f.pendingKey ?? ""] } ?? []
                stack.append(Frame(path: path, isArray: c == "[", open: i, members: [], pendingKey: nil, pendingStart: nil, valueStart: nil))
            case "}", "]":
                guard let frame = stack.popLast() else { return nil }
                let inline = !containsLineBreak(text[frame.open..<i])
                containers[frame.path.joined(separator: "\u{1}")] = Container(isArray: frame.isArray, open: frame.open, close: i, members: frame.members, inline: inline)
                // The container is the enclosing frame's current value.
                endValue(at: text.index(after: i))
            case ",":
                break
            case " ", "\t", "\r", ":":
                break
            default:
                // A number, true, false or null.
                if !stack.isEmpty, stack[stack.count - 1].valueStart == nil {
                    let start = i
                    var j = i
                    // A `Set<Character>`, not a `String`: in a string literal "\r\n" is one grapheme, so a
                    // `String.contains` test never matched a bare newline and the last value on a line
                    // swallowed it.
                    while j < text.endIndex, !scalarTerminators.contains(text[j]) { j = text.index(after: j) }
                    beginValue(at: start)
                    endValue(at: j)
                    i = j
                    continue
                }
            }
            i = text.index(after: i)
        }
        guard stack.isEmpty else { return nil }
        return Tokens(containers: containers, indentUnit: indentUnit ?? "  ")
    }

    private static let scalarTerminators: Set<Character> = [",", "}", "]", " ", "\t", "\r", "\n", "\r\n"]

    private static func unescape(_ s: String) -> String {
        guard s.contains("\\"), let data = "\"\(s)\"".data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String else { return s }
        return decoded
    }
}
