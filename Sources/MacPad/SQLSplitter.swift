import Foundation

/// Splits SQL text into statements, like DBeaver: a statement ends at `;` or at a blank line.
/// Semicolons inside quotes, comments and `$tag$ … $tag$` bodies don't count.
enum SQLSplitter {
    struct Statement {
        /// The statement text range, trimmed (no surrounding whitespace, no trailing `;`).
        let range: NSRange
        /// Where its segment starts and ends (from after the previous delimiter through its own delimiter).
        let segment: NSRange
    }

    static func statements(in text: NSString, range: NSRange? = nil) -> [Statement] {
        let whole = range ?? NSRange(location: 0, length: text.length)
        let length = NSMaxRange(whole)
        var result: [Statement] = []
        var segStart = whole.location
        var codeStart = -1          // first non-space, non-comment character
        var codeEnd = -1            // end of last code character
        var i = whole.location
        var lineBlank = true        // nothing but spaces on the current line so far

        func ch(_ k: Int) -> unichar { k < length ? text.character(at: k) : 0 }
        func isIdent(_ c: unichar) -> Bool {
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c > 0x7F
        }
        func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0C }
        func markCode(_ from: Int, _ to: Int) {
            if codeStart < 0 { codeStart = from }
            codeEnd = to
            lineBlank = false
        }
        func finish(segmentEnd: Int) {
            if codeStart >= 0 {
                result.append(Statement(range: NSRange(location: codeStart, length: codeEnd - codeStart),
                                        segment: NSRange(location: segStart, length: segmentEnd - segStart)))
            }
            segStart = segmentEnd
            codeStart = -1
            codeEnd = -1
        }

        while i < length {
            let c = text.character(at: i)
            switch c {
            case 0x2D where ch(i + 1) == 0x2D: // -- comment
                while i < length && text.character(at: i) != 0x0A { i += 1 }
                lineBlank = false
                continue
            case 0x2F where ch(i + 1) == 0x2A: // /* comment */ (nestable in PostgreSQL)
                var depth = 0
                while i < length {
                    if text.character(at: i) == 0x2F && ch(i + 1) == 0x2A { depth += 1; i += 2; continue }
                    if text.character(at: i) == 0x2A && ch(i + 1) == 0x2F { depth -= 1; i += 2; if depth == 0 { break }; continue }
                    i += 1
                }
                lineBlank = false
                continue
            case 0x27: // 'string' ('' escapes; E'…' also allows backslash escapes)
                let start = i
                let escapes = i > 0 && (text.character(at: i - 1) == 0x45 || text.character(at: i - 1) == 0x65)
                    && (i < 2 || !isIdent(text.character(at: i - 2)))
                i += 1
                while i < length {
                    let d = text.character(at: i)
                    if escapes && d == 0x5C { i += 2; continue }
                    if d == 0x27 {
                        if ch(i + 1) == 0x27 { i += 2; continue }
                        break
                    }
                    i += 1
                }
                i = min(i + 1, length)
                markCode(start, i)
                continue
            case 0x22: // "identifier"
                let start = i
                i += 1
                while i < length {
                    if text.character(at: i) == 0x22 {
                        if ch(i + 1) == 0x22 { i += 2; continue }
                        break
                    }
                    i += 1
                }
                i = min(i + 1, length)
                markCode(start, i)
                continue
            case 0x24 where i == 0 || !isIdent(text.character(at: i - 1)): // $tag$ … $tag$
                var j = i + 1
                while j < length && isIdent(text.character(at: j)) && !(j == i + 1 && text.character(at: j) >= 0x30 && text.character(at: j) <= 0x39) { j += 1 }
                if j < length && text.character(at: j) == 0x24 {
                    let tag = text.substring(with: NSRange(location: i, length: j - i + 1))
                    let start = i
                    let close = text.range(of: tag, options: [], range: NSRange(location: j + 1, length: length - j - 1))
                    i = close.location == NSNotFound ? length : NSMaxRange(close)
                    markCode(start, i)
                    continue
                }
                markCode(i, i + 1)
            case 0x3B: // ;
                finish(segmentEnd: i + 1)
                lineBlank = false
            case 0x0A:
                // A blank line after some code ends the statement.
                if lineBlank && codeStart >= 0 { finish(segmentEnd: i) }
                lineBlank = true
            default:
                if !isSpace(c) { markCode(i, i + 1) }
            }
            i += 1
        }
        finish(segmentEnd: length)
        return result
    }

    /// The statement at `location` (the caret): the one containing it, else the one ending earlier
    /// on the same line, else the next one in the same block, else the closest one before.
    static func statement(at location: Int, in text: NSString) -> Statement? {
        let all = statements(in: text)
        if let hit = all.first(where: { location >= $0.range.location && location <= NSMaxRange($0.range) }) { return hit }
        let prev = all.last(where: { NSMaxRange($0.range) <= location })
        let next = all.first(where: { $0.range.location >= location })
        if let prev {
            let gap = text.substring(with: NSRange(location: NSMaxRange(prev.range), length: location - NSMaxRange(prev.range)))
            if !gap.contains("\n") { return prev }
        }
        if let next, location >= next.segment.location { return next }
        return prev ?? next
    }
}
