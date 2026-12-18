// Vendored from Kilbex/Herdway/Herdway/Core/Writes/LineDiff.swift; see tools/check-herdway-drift.sh.
import Foundation

/// A line diff of two texts, as hunks: only the lines that change, with a little context on each side.
///
/// Longest-common-subsequence on the changed middle, after trimming matching ends. Its table is bounded:
/// a large replacement is shown as a removed block and an added block instead of allocating quadratically.
struct LineDiff: Sendable, Hashable {
    enum Op: Sendable, Hashable { case same, add, remove }
    enum Ending: String, Sendable, Hashable { case none = "", lf = "\n", crlf = "\r\n", cr = "\r" }

    struct Line: Identifiable, Sendable, Hashable {
        var id: Int
        var op: Op
        var text: String
        var oldNumber: Int?
        var newNumber: Int?
        var ending: Ending = .lf
        var hasNewline: Bool { ending != .none }
        var endingNote: String? {
            if ending == .none { return "\\ No newline at end of file" }
            guard op != .same else { return nil }
            switch ending {
            case .crlf: return "\\ CRLF line ending"
            case .cr: return "\\ CR line ending"
            default: return nil
            }
        }
    }

    struct Hunk: Identifiable, Sendable, Hashable {
        var id: Int
        var lines: [Line]
    }

    var hunks: [Hunk]
    var added: Int
    var removed: Int
    var isEmpty: Bool { added == 0 && removed == 0 }

    static func between(_ old: String, _ new: String, context: Int = 2) -> LineDiff {
        if old.utf8.elementsEqual(new.utf8) { return LineDiff(hunks: [], added: 0, removed: 0) }
        let a = split(old), b = split(new)
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var oldEnd = a.count, newEnd = b.count
        while oldEnd > prefix, newEnd > prefix, a[oldEnd - 1] == b[newEnd - 1] { oldEnd -= 1; newEnd -= 1 }
        let n = oldEnd - prefix, m = newEnd - prefix
        var all: [Line] = []
        var id = 0
        var added = 0, removed = 0
        func push(_ op: Op, _ line: SourceLine, _ o: Int?, _ nn: Int?) {
            all.append(Line(id: id, op: op, text: line.text, oldNumber: o, newNumber: nn, ending: line.ending))
            id += 1
        }
        for i in 0..<prefix { push(.same, a[i], i + 1, i + 1) }

        // At most 8 MB of cells. A 50,000-line file used to need about 20 GB even for a one-line edit,
        // and this runs while SwiftUI draws the preview. Division also avoids overflowing a size product.
        let cellLimit = 1_000_000
        if n > 0, m > 0, n + 1 <= cellLimit / (m + 1) {
            // lcs[i][j] = length of the LCS of the two remaining middles from i and j.
            var lcs = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    lcs[i][j] = a[prefix + i] == b[prefix + j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
                }
            }
            var i = 0, j = 0
            while i < n || j < m {
                if i < n, j < m, a[prefix + i] == b[prefix + j] {
                    push(.same, a[prefix + i], prefix + i + 1, prefix + j + 1); i += 1; j += 1
                } else if i < n, j >= m || lcs[i + 1][j] >= lcs[i][j + 1] {
                    // On a tie the removed line comes first, the way every diff tool prints a changed line.
                    push(.remove, a[prefix + i], prefix + i + 1, nil); i += 1; removed += 1
                } else {
                    push(.add, b[prefix + j], nil, prefix + j + 1); j += 1; added += 1
                }
            }
        } else {
            for i in prefix..<oldEnd { push(.remove, a[i], i + 1, nil); removed += 1 }
            for j in prefix..<newEnd { push(.add, b[j], nil, j + 1); added += 1 }
        }
        for offset in 0..<(a.count - oldEnd) {
            push(.same, a[oldEnd + offset], oldEnd + offset + 1, newEnd + offset + 1)
        }
        // Keep `context` unchanged lines around every change; everything else is elided into hunk breaks.
        // Only unchanged rows need marking here: walking 2*context rows per changed line made a large
        // replacement quadratic again when a caller asked for the whole file as context.
        let context = min(max(context, 0), all.count)
        var keep = [Bool](repeating: false, count: all.count)
        var lastChange: Int?
        for k in all.indices {
            if all[k].op != .same { lastChange = k; keep[k] = true }
            else if let lastChange, k - lastChange <= context { keep[k] = true }
        }
        var nextChange: Int?
        for k in all.indices.reversed() {
            if all[k].op != .same { nextChange = k }
            else if let nextChange, nextChange - k <= context { keep[k] = true }
        }
        var hunks: [Hunk] = []
        var current: [Line] = []
        for (k, line) in all.enumerated() {
            if keep[k] { current.append(line) }
            else if !current.isEmpty { hunks.append(Hunk(id: hunks.count, lines: current)); current = [] }
        }
        if !current.isEmpty { hunks.append(Hunk(id: hunks.count, lines: current)) }
        return LineDiff(hunks: hunks, added: added, removed: removed)
    }

    private struct SourceLine: Equatable {
        var text: String
        var ending: Ending

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.ending == rhs.ending && lhs.text.utf8.elementsEqual(rhs.text.utf8)
        }
    }

    /// A trailing newline does not make an extra empty line, but whether the last line has one is part of
    /// that line. Keep the exact terminator and compare bytes: Swift's canonical text equality and dropping
    /// CRLF both hid edits that Apply would write.
    private static func split(_ s: String) -> [SourceLine] {
        let bytes = Array(s.utf8)
        var lines: [SourceLine] = []
        var start = 0, i = 0
        while i < bytes.count {
            guard bytes[i] == 0x0A || bytes[i] == 0x0D else { i += 1; continue }
            let end = i
            let ending: Ending
            if bytes[i] == 0x0D, i + 1 < bytes.count, bytes[i + 1] == 0x0A { ending = .crlf; i += 2 }
            else { ending = bytes[i] == 0x0A ? .lf : .cr; i += 1 }
            lines.append(SourceLine(text: String(decoding: bytes[start..<end], as: UTF8.self), ending: ending))
            start = i
        }
        if start < bytes.count {
            lines.append(SourceLine(text: String(decoding: bytes[start...], as: UTF8.self), ending: .none))
        }
        return lines
    }
}
