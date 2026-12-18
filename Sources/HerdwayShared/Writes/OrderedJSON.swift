// Vendored from Kilbex/Herdway/Herdway/Core/Writes/OrderedJSON.swift; see tools/check-herdway-drift.sh.
import Foundation

/// Serialises a JSON object in the key order the file already had.
///
/// `JSONSerialization` cannot keep an order: without `.sortedKeys` it writes `NSDictionary`'s, which changes
/// between runs, and with it every key comes out alphabetical. `~/.claude/settings.json` on this Mac holds
/// `model, effortLevel, modelSettings, skipDangerousModePermissionPrompt`, in that order, because that is
/// the order Claude Code wrote them; setting one key through the sorted writer moved all four. The diff a
/// preview shows for a one-key change should be one line, and the file after the change should look like
/// the file before it with one line different — which is also what makes `git diff` on a dotfiles repo
/// legible. Keys the file did not have are appended, alphabetically among themselves.
///
/// Two spaces of indentation and `"key": value`, the shape `JSON.stringify(obj, null, 2)` produces and the
/// agents' own writers use. A file that was minified comes out pretty-printed; that is one rewrite, once.
enum OrderedJSON {
    /// The key order of every object in `text`, by path: `""` for the root, `"a/b"` for the object at key
    /// `b` inside key `a`, and `"a/*"` for objects inside the array at `a`. Comments are not expected; the
    /// caller refuses files that carry them before this is reached.
    static func keyOrder(in text: String) -> [String: [String]] {
        var order: [String: [String]] = [:]
        enum Frame { case object(path: String, pendingKey: String?), array(path: String) }
        var stack: [Frame] = []
        var i = text.startIndex
        var lastString: String? = nil
        func currentPath() -> String {
            guard let top = stack.last else { return "" }
            switch top {
            case .object(let path, let key): return key.map { path.isEmpty ? $0 : path + "/" + $0 } ?? path
            case .array(let path): return path.isEmpty ? "*" : path + "/*"
            }
        }
        while i < text.endIndex {
            let c = text[i]
            switch c {
            case "\"":
                var j = text.index(after: i)
                var s = ""
                while j < text.endIndex, text[j] != "\"" {
                    if text[j] == "\\", text.index(after: j) < text.endIndex {
                        s.append(text[j]); j = text.index(after: j)
                    }
                    s.append(text[j]); j = text.index(after: j)
                }
                lastString = unescape(s)
                i = j < text.endIndex ? text.index(after: j) : j
                continue
            case ":":
                if case .object(let path, _) = stack.last, let key = lastString {
                    order[path, default: []].append(key)
                    stack[stack.count - 1] = .object(path: path, pendingKey: key)
                }
            case "{":
                stack.append(.object(path: currentPath(), pendingKey: nil))
            case "[":
                stack.append(.array(path: currentPath()))
            case "}", "]":
                if !stack.isEmpty { stack.removeLast() }
                if case .object(let path, _)? = stack.last { stack[stack.count - 1] = .object(path: path, pendingKey: nil) }
            case ",":
                if case .object(let path, _)? = stack.last { stack[stack.count - 1] = .object(path: path, pendingKey: nil) }
            default:
                break
            }
            i = text.index(after: i)
        }
        return order
    }

    private static func unescape(_ s: String) -> String {
        guard s.contains("\\"), let data = "\"\(s)\"".data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String else { return s }
        return decoded
    }

    /// `object`, rendered in the order `original` had. Always ends in a newline.
    static func render(_ object: [String: Any], like original: String?) -> String {
        let order = original.map(keyOrder(in:)) ?? [:]
        return render(object, order: order, path: "", depth: 0) + "\n"
    }

    private static func render(_ value: Any, order: [String: [String]], path: String, depth: Int) -> String {
        let pad = String(repeating: "  ", count: depth + 1)
        let close = String(repeating: "  ", count: depth)
        if let dict = value as? [String: Any] {
            guard !dict.isEmpty else { return "{}" }
            // Every object inside one array shares one order list (`a/*`), so a key the objects have in common
            // is listed once per object. Taken as it came, two hook matchers wrote each matcher's keys twice, and
            // nested arrays compounded it.
            var seen = Set<String>()
            var keys = (order[path] ?? []).filter { dict[$0] != nil && seen.insert($0).inserted }
            for k in dict.keys.sorted() where seen.insert(k).inserted { keys.append(k) }
            let body = keys.map { k -> String in
                let childPath = path.isEmpty ? k : path + "/" + k
                return pad + scalar(k) + ": " + render(dict[k]!, order: order, path: childPath, depth: depth + 1)
            }
            return "{\n" + body.joined(separator: ",\n") + "\n" + close + "}"
        }
        if let array = value as? [Any] {
            guard !array.isEmpty else { return "[]" }
            let childPath = path.isEmpty ? "*" : path + "/*"
            let body = array.map { pad + render($0, order: order, path: childPath, depth: depth + 1) }
            return "[\n" + body.joined(separator: ",\n") + "\n" + close + "]"
        }
        return scalar(value)
    }

    /// One JSON scalar, escaped the way the system serialiser escapes it, slashes left alone.
    static func scalar(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            // Foundation's parser keeps some seventeen-digit numbers as `NSDecimalNumber`, whose `doubleValue` is not the
            // nearest double: an untouched `0.015185563249572627` came back one unit in the last place off and was
            // written that way. Its decimal text read by `Double`, which rounds correctly, is the number the file holds.
            let exact = (n as? NSDecimalNumber).flatMap { Double($0.stringValue) } ?? n.doubleValue
            // A fraction in the shortest form that reads back as the same number. `JSONSerialization` writes
            // seventeen significant digits on current macOS, so "Raise budget to 4%" wrote
            // `0.040000000000000001`, and a whole-file render turned every `0.1` in the file into
            // `0.10000000000000001` — the same values, and bytes the preview had no reason to move.
            if CFNumberIsFloatType(n as CFNumber), case let d = exact, d.isFinite, d != d.rounded(.towardZero) { return "\(d)" }
            // `-1e999` parses — Foundation reads it as minus infinity — and cannot be written back: `data(withJSONObject:)`
            // raises an Objective-C exception for a number that is not finite, which no `try?` catches, so previewing any
            // change to a file holding one ended the app. Written as the literal that reads back as the same value.
            if CFNumberIsFloatType(n as CFNumber), case let d = exact, !d.isFinite { return d.isNaN ? "null" : d < 0 ? "-1e999" : "1e999" }
            if let d = try? JSONSerialization.data(withJSONObject: n, options: [.fragmentsAllowed]) { return String(decoding: d, as: UTF8.self) }
        }
        if let d = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]) {
            return String(decoding: d, as: UTF8.self)
        }
        return "null"
    }
}
