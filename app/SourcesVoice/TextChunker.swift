import Foundation

enum TextChunker {
    static let defaultOverlap = 100

    struct Budget {
        let rewrite: Int
        let read: Int
    }

    struct Piece: Identifiable {
        var id: Int { index }
        let index: Int
        let total: Int
        let text: String
        let context: String
    }

    /// 按上下文大小给两类任务的字数预算（给输出留够空间）。
    static func budget(nCtx: Int) -> Budget {
        if nCtx >= 8192 {
            return Budget(rewrite: 3200, read: 5600)
        }
        if nCtx >= 4096 {
            return Budget(rewrite: 1500, read: 2800)
        }
        return Budget(rewrite: 600, read: 1200)
    }

    private struct Atom {
        let text: String
        let prefix: String
    }

    /// 优先按空行段落 → 换行 → 句末标点（。！？!?；;）切，超长无标点段硬切，再合并到不超过 budget。
    static func split(_ text: String, budget: Int) -> [String] {
        let limit = max(80, budget)
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
                              .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var atoms: [Atom] = []
        var paraLines: [String] = []
        var firstPara = true

        func flushPara() {
            guard !paraLines.isEmpty else { return }
            let pfx = firstPara ? "" : "\n\n"
            atoms.append(contentsOf: paragraphAtoms(paraLines, budget: limit, firstPrefix: pfx))
            paraLines = []
            firstPara = false
        }

        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                flushPara()
            } else {
                paraLines.append(line)
            }
        }
        flushPara()

        guard !atoms.isEmpty else { return [] }
        var chunks: [String] = []
        var cur = ""
        for a in atoms {
            if a.text.isEmpty { continue }
            if cur.isEmpty {
                cur = a.text
            } else {
                let cand = cur + a.prefix + a.text
                if cand.count <= limit {
                    cur = cand
                } else {
                    chunks.append(cur)
                    cur = a.text
                }
            }
        }
        if !cur.isEmpty { chunks.append(cur) }
        return chunks
    }

    private static func paragraphAtoms(_ lines: [String], budget: Int, firstPrefix: String) -> [Atom] {
        let joined = lines.joined(separator: "\n")
        if joined.count <= budget {
            return [Atom(text: joined, prefix: firstPrefix)]
        }
        var out: [Atom] = []
        for line in lines {
            let pfx = out.isEmpty ? firstPrefix : "\n"
            out.append(contentsOf: lineAtoms(line, budget: budget, firstPrefix: pfx))
        }
        return out
    }

    private static func lineAtoms(_ line: String, budget: Int, firstPrefix: String) -> [Atom] {
        if line.count <= budget {
            return [Atom(text: line, prefix: firstPrefix)]
        }
        let sentences = splitSentences(line)
        var out: [Atom] = []
        for s in sentences {
            if s.count <= budget {
                out.append(Atom(text: s, prefix: out.isEmpty ? firstPrefix : ""))
            } else {
                let pieces = hardCut(s, budget: budget)
                for (j, p) in pieces.enumerated() {
                    out.append(Atom(text: p, prefix: (out.isEmpty && j == 0) ? firstPrefix : ""))
                }
            }
        }
        if out.isEmpty {
            return [Atom(text: line, prefix: firstPrefix)]
        }
        return out
    }

    private static func splitSentences(_ line: String) -> [String] {
        let chars = Array(line)
        let stops: Set<Character> = ["。", "！", "？", "!", "?", "；", ";"]
        let closers: Set<Character> = ["”", "’", "」", "』", "）", ")", "》", "\"", "'"]
        var out: [String] = []
        var cur: [Character] = []
        cur.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            cur.append(chars[i])
            if stops.contains(chars[i]) {
                var j = i + 1
                while j < chars.count && closers.contains(chars[j]) {
                    cur.append(chars[j])
                    j += 1
                }
                out.append(String(cur))
                cur.removeAll(keepingCapacity: true)
                i = j
            } else {
                i += 1
            }
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }

    private static func hardCut(_ s: String, budget: Int) -> [String] {
        let chars = Array(s)
        guard chars.count > budget else { return [s] }
        var out: [String] = []
        var i = 0
        while i < chars.count {
            let end = min(i + budget, chars.count)
            out.append(String(chars[i..<end]))
            i = end
        }
        return out
    }

    /// 切块并给每块带上「上一块结尾约 overlap 字」作为上文（改写/阅读都用它衔接）。
    static func pieces(_ text: String, budget: Int, overlap: Int = TextChunker.defaultOverlap) -> [Piece] {
        let chunks = split(text, budget: budget)
        guard !chunks.isEmpty else { return [] }
        let ov = min(150, max(80, overlap))
        var out: [Piece] = []
        for (i, c) in chunks.enumerated() {
            var ctx = ""
            if i > 0 {
                ctx = String(chunks[i - 1].suffix(ov))
            }
            out.append(Piece(index: i, total: chunks.count, text: c, context: ctx))
        }
        return out
    }
}
