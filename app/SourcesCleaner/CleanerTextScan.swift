import Foundation

// 在 LiveContainer 的文本文件里搜敏感词，只负责「告诉你哪个文件、哪个词、第几行、上下文是什么」，
// 不删任何东西——删由人在媒体／垃圾清单里自己勾。

struct SensitiveHit: Identifiable, Sendable {
    let id: String
    let url: URL
    let displayPath: String
    let appName: String
    let containerName: String
    let word: String
    let line: Int
    let snippet: String
    let bytes: Int64
}

struct TextScanResult: Sendable {
    var hits: [SensitiveHit] = []
    var filesScanned = 0
    var scannedBytes: Int64 = 0
    var notes: [String] = []
}

enum SensitiveWordStore {
    static let defaultsKey = "cleaner.sensitive.words.v1"

    // 默认词只是起手式，app 里能改；真正要盯的词由你自己加。
    static let builtin: [String] = [
        "身份证", "银行卡", "支付密码", "登录密码", "验证码", "手机号", "家庭住址", "定位", "聊天记录", "私密",
    ]

    static func normalized(_ words: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in words {
            let w = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !w.isEmpty else { continue }
            if seen.insert(w.lowercased()).inserted { out.append(w) }
        }
        return out
    }

    static func load(_ d: UserDefaults = .standard) -> [String] {
        guard let stored = d.array(forKey: defaultsKey) as? [String] else { return builtin }
        let words = normalized(stored)
        return words.isEmpty ? builtin : words
    }

    static func save(_ words: [String], _ d: UserDefaults = .standard) {
        let cleaned = normalized(words)
        // 跟默认一致就清掉存档，以后改默认词能跟着生效。
        if cleaned.isEmpty || cleaned == normalized(builtin) {
            d.removeObject(forKey: defaultsKey)
        } else {
            d.set(cleaned, forKey: defaultsKey)
        }
    }

    static func isDefault(_ words: [String]) -> Bool {
        normalized(words) == normalized(builtin)
    }
}

final class TextScanner {
    private let env: CleanerEnv
    private let maxFileBytes: Int
    private let maxHitsPerFile: Int
    private let maxTotalHits: Int
    private let timeBudget: TimeInterval

    private let textExts: Set<String> = [
        "txt", "log", "json", "jsonl", "md", "csv", "tsv", "xml", "yaml", "yml",
        "html", "htm", "plist", "ini", "conf", "properties", "srt", "vtt",
    ]
    private let skipDirs: Set<String> = [
        "Frameworks", "venv", "node_modules", ".git", "CloudKit", "Mail", "XCPDDocumentLocation",
    ]
    private let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey,
    ]

    init(
        env: CleanerEnv,
        maxFileBytes: Int = 2_000_000,
        maxHitsPerFile: Int = 20,
        maxTotalHits: Int = 500,
        timeBudget: TimeInterval = 25
    ) {
        self.env = env
        self.maxFileBytes = maxFileBytes
        self.maxHitsPerFile = maxHitsPerFile
        self.maxTotalHits = maxTotalHits
        self.timeBudget = timeBudget
    }

    func scan(words rawWords: [String]) -> TextScanResult {
        let words = SensitiveWordStore.normalized(rawWords)
        var out = TextScanResult()
        guard !words.isEmpty else {
            out.notes.append("敏感词表是空的，先加几个词再搜")
            return out
        }
        let containers = LCContainerEnumerator.all(env: env)
        guard !containers.isEmpty else {
            out.notes.append("没找到 LiveContainer 的容器目录，没东西可搜")
            return out
        }

        // 长词排前面：先试「支付密码」，别让「密码」把命中抢走。
        let needles = words.map { (raw: $0, lower: $0.lowercased()) }
            .sorted { $0.lower.count > $1.lower.count }

        let deadline = Date().addingTimeInterval(timeBudget)
        var fallbackDecoded = 0
        var stoppedEarly = false

        outer: for container in containers {
            guard let walk = FileManager.default.enumerator(
                at: container.url,
                includingPropertiesForKeys: Array(keys),
                options: [],
                errorHandler: { _, _ in true }
            ) else { continue }

            for case let url as URL in walk {
                if Date() >= deadline { stoppedEarly = true; break outer }
                guard let v = try? url.resourceValues(forKeys: keys) else { continue }
                if v.isSymbolicLink == true {
                    walk.skipDescendants()
                    continue
                }
                if v.isDirectory == true {
                    if shouldSkipDir(url.lastPathComponent) { walk.skipDescendants() }
                    continue
                }
                let size = v.fileSize ?? 0
                guard v.isRegularFile == true, isTextCandidate(url, size: size) else { continue }
                guard let text = decode(url, fallbackUsed: &fallbackDecoded) else { continue }

                out.filesScanned += 1
                out.scannedBytes += Int64(size)
                let lines = text.components(separatedBy: .newlines)
                var hitsHere = 0
                for (index, line) in lines.enumerated() {
                    guard let word = firstMatch(in: line, needles: needles) else { continue }
                    guard hitsHere < maxHitsPerFile else { break }
                    hitsHere += 1
                    out.hits.append(SensitiveHit(
                        id: "\(url.standardizedFileURL.path)#\(index + 1)",
                        url: url,
                        displayPath: "[\(String(container.name.prefix(8)))] \(relative(url, in: container.url))",
                        appName: container.appName,
                        containerName: container.name,
                        word: word,
                        line: index + 1,
                        snippet: snippet(lines, at: index, word: word),
                        bytes: Int64(size)
                    ))
                    if out.hits.count >= maxTotalHits { stoppedEarly = true; break outer }
                }
            }
        }

        out.hits.sort { a, b in
            if a.appName != b.appName { return a.appName < b.appName }
            if a.displayPath != b.displayPath { return a.displayPath < b.displayPath }
            return a.line < b.line
        }
        out.notes.append("搜了 \(out.filesScanned) 个文本文件（\(CleanFormat.bytes(out.scannedBytes))），命中 \(out.hits.count) 处")
        if fallbackDecoded > 0 {
            out.notes.append("\(fallbackDecoded) 个文件不是 UTF-8，按 Latin-1 读的，中文词可能搜不到")
        }
        if stoppedEarly {
            out.notes.append("先到上限就停了（命中 \(maxTotalHits) 处或超时 \(Int(timeBudget)) 秒），后面可能还有没搜的")
        }
        return out
    }

    private func shouldSkipDir(_ name: String) -> Bool {
        skipDirs.contains(name)
            || name.hasSuffix(".mlpackage")
            || name.hasSuffix(".mlmodelc")
            || name.hasSuffix(".app")
            || name.hasPrefix("com.apple.")
    }

    // 后缀白名单优先；没后缀的小文件也试一下，日志和导出物经常不带后缀。
    private func isTextCandidate(_ url: URL, size: Int) -> Bool {
        guard size <= maxFileBytes else { return false }
        let ext = url.pathExtension.lowercased()
        if textExts.contains(ext) { return true }
        if ext.isEmpty, size <= 256 * 1024 { return looksTextual(url) }
        return false
    }

    private func looksTextual(_ url: URL) -> Bool {
        guard let head = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        return !head.prefix(8192).contains(0)
    }

    private func decode(_ url: URL, fallbackUsed: inout Int) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        if data.prefix(8192).contains(0) { return nil }
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        fallbackUsed += 1
        return String(data: data, encoding: .isoLatin1)
    }

    // 命中判定在小写副本上做，只回原词；行号对应的原文另找位置，不跨字符串用 index。
    private func firstMatch(in line: String, needles: [(raw: String, lower: String)]) -> String? {
        let lower = line.lowercased()
        for needle in needles {
            guard let r = lower.range(of: needle.lower) else { continue }
            // 纯 ASCII 的词要求整词，免得搜 id 命中 video；中文按包含算。
            if needle.lower.allSatisfy({ $0.isASCII }) {
                let beforeOK = r.lowerBound == lower.startIndex
                    || !blocksBoundary(lower[lower.index(before: r.lowerBound)])
                let afterOK = r.upperBound == lower.endIndex
                    || !blocksBoundary(lower[r.upperBound])
                if !(beforeOK && afterOK) { continue }
            }
            return needle.raw
        }
        return nil
    }

    // 只有英文数字才算词的一部分：中文夹在两边不算，「身份证id」里的 id 照样命中。
    private func blocksBoundary(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber)
    }

    // 命中行 + 前后各一行压成一行，命中的词用【】圈出来。
    private func snippet(_ lines: [String], at index: Int, word: String) -> String {
        let marked = lines[index].replacingOccurrences(
            of: word, with: "【\(word)】", options: .caseInsensitive
        )
        var parts: [String] = []
        if index > 0 { parts.append(cleanLine(lines[index - 1])) }
        parts.append(cleanLine(marked))
        if index + 1 < lines.count { parts.append(cleanLine(lines[index + 1])) }
        let joined = parts.filter { !$0.isEmpty }.joined(separator: " ⏎ ")
        return joined.count > 160 ? String(joined.prefix(160)) + "…" : joined
    }

    // 控制字符（含 ANSI 转义）压成空格，长空白并成一个，不然片段全是噪音。
    private func cleanLine(_ s: String) -> String {
        var kept = ""
        for scalar in s.unicodeScalars where scalar.value >= 32 || scalar.value == 9 {
            kept.unicodeScalars.append(scalar)
        }
        let collapsed = kept.split(whereSeparator: { $0 == " " || $0 == "\t" })
            .joined(separator: " ")
        return collapsed.trimmingCharacters(in: .whitespaces)
    }

    private func relative(_ url: URL, in root: URL) -> String {
        let base = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path.hasPrefix(base + "/") { return String(path.dropFirst(base.count + 1)) }
        return url.lastPathComponent
    }
}
