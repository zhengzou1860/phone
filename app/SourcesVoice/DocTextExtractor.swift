import Foundation
import PDFKit
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

struct DocExtractResult {
    var text = ""
    var truncated = false
    var error = ""
    var label = "文档"
}

/// 从本机文档里把正文抽成纯文本，交给附件那条「文本」通道。
/// PDF 走 PDFKit；DOCX/ODT/PPTX/XLSX 是 ZIP 里装 XML，只解需要的几份；
/// RTF 交给系统解析。全部在手机内存里完成，不落中间文件、不出网。
enum DocTextExtractor {
    private static let maxEntryBytes = 32_000_000

    static func handles(name: String, head: Data) -> Bool {
        if isPDF(head) { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf", "docx", "docm", "odt", "pptx", "pptm", "xlsx", "xlsm", "rtf",
             "doc", "wps", "pages", "numbers", "key", "rtfd":
            return true
        default:
            return false
        }
    }

    private static func isPDF(_ head: Data) -> Bool {
        guard head.count >= 5 else { return false }
        return Data(head.prefix(5)) == Data("%PDF-".utf8)
    }

    static func extract(url: URL, name: String, head: Data, maxChars: Int) -> DocExtractResult {
        let ext = (name as NSString).pathExtension.lowercased()
        if isPDF(head) || ext == "pdf" {
            return extractPDF(url: url, name: name, maxChars: maxChars)
        }
        switch ext {
        case "docx", "docm":
            return extractZipMarkup(url: url, name: name, label: "Word",
                                    entrySuffix: "word/document.xml",
                                    style: .word, maxChars: maxChars,
                                    missing: "\(name)：这个 Word 文档里找不到正文（可能已损坏）",
                                    empty: "\(name)：Word 文档里没读到文字（可能只有图片）")
        case "odt":
            return extractZipMarkup(url: url, name: name, label: "ODT",
                                    entrySuffix: "content.xml",
                                    style: .odt, maxChars: maxChars,
                                    missing: "\(name)：这个 ODT 文档里找不到正文（可能已损坏）",
                                    empty: "\(name)：ODT 文档里没读到文字（可能只有图片）")
        case "pptx", "pptm":
            return extractSlides(url: url, name: name, maxChars: maxChars)
        case "xlsx", "xlsm":
            return extractSheets(url: url, name: name, maxChars: maxChars)
        case "rtf":
            return extractRTF(url: url, name: name, maxChars: maxChars)
        case "doc":
            return fail("\(name)：旧版 Word（.doc）是二进制格式，暂不能直接读；请在 Word/WPS 里另存为 .docx 或 PDF 再选")
        case "wps":
            return fail("\(name)：WPS 文字文档（.wps）暂不能直接读；请另存为 .docx 或 PDF 再选")
        case "pages":
            return fail("\(name)：Pages 文档暂不能直接读；请在 Pages 里导出为 PDF 或 DOCX 再选")
        case "numbers":
            return fail("\(name)：Numbers 表格暂不能直接读；请导出为 XLSX 或 PDF 再选")
        case "key":
            return fail("\(name)：Keynote 演示稿暂不能直接读；请导出为 PPTX 或 PDF 再选")
        case "rtfd":
            return fail("\(name)：RTFD 是文件夹包，先合并/导出成 .rtf 或 PDF 再选")
        default:
            return fail("\(name)：暂不能读这种文档格式；请另存为 .txt / .docx / .pdf 再选")
        }
    }

    private static func fail(_ msg: String) -> DocExtractResult {
        var r = DocExtractResult()
        r.error = msg
        return r
    }

    private static func ok(_ text: String, truncated: Bool, label: String) -> DocExtractResult {
        var r = DocExtractResult()
        r.text = text
        r.truncated = truncated
        r.label = label
        return r
    }

    private static func cleanText(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = t.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            var l = String(line)
            while let last = l.last, last == " " || last == "\t" { l.removeLast() }
            return l
        }
        t = lines.joined(separator: "\n")
        while t.contains("\n\n\n") {
            t = t.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clip(_ s: String, maxChars: Int) -> (String, Bool) {
        if s.count > maxChars {
            return (String(s.prefix(maxChars)), true)
        }
        return (s, false)
    }

    // MARK: - PDF

    private static func extractPDF(url: URL, name: String, maxChars: Int) -> DocExtractResult {
        guard let doc = PDFDocument(url: url) else {
            return fail("\(name)：打不开（可能不是有效的 PDF，或文件已损坏）")
        }
        if doc.isLocked {
            return fail("\(name)：这个 PDF 带密码，先在 PDF 工具里解锁再选")
        }
        if doc.pageCount <= 0 {
            return fail("\(name)：PDF 里没有页面")
        }
        var b = TextBuilder(limit: maxChars)
        for i in 0..<doc.pageCount {
            if b.truncated { break }
            guard let page = doc.page(at: i) else { continue }
            let s = page.string ?? ""
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if !b.text.isEmpty { b.add("\n\n") }
            b.add(trimmed)
        }
        let text = cleanText(b.text)
        if text.isEmpty {
            return fail("\(name)：这个 PDF 里提取不到文字（可能是扫描图片），请先 OCR 或复制文字再选")
        }
        return ok(text, truncated: b.truncated, label: "PDF")
    }

    // MARK: - ZIP 容器文档

    private static func normEntry(_ fn: String) -> String {
        fn.replacingOccurrences(of: "\\", with: "/")
    }

    private static func openZip(_ url: URL, name: String, label: String) -> ([ZipEntry]?, String) {
        do {
            return (try ZipExtractor.readEntries(zipURL: url), "")
        } catch {
            return (nil, "\(name)：打不开（可能不是有效的 \(label) 文件，或已加密/损坏：\(error.localizedDescription)）")
        }
    }

    private static func readEntry(_ url: URL, entry: ZipEntry, name: String) -> (Data?, String) {
        if entry.uncompressedSize > maxEntryBytes {
            let mb = entry.uncompressedSize / 1_048_576
            return (nil, "\(name)：文档正文太大（\(mb) MB），先拆小再选")
        }
        do {
            return (try ZipExtractor.readEntryData(zipURL: url, entry: entry, maxBytes: maxEntryBytes), "")
        } catch {
            return (nil, "\(name)：文档内容读不出来（\(error.localizedDescription)）")
        }
    }

    private static func extractZipMarkup(url: URL, name: String, label: String,
                                         entrySuffix: String, style: MarkupTextParser.Style,
                                         maxChars: Int, missing: String, empty: String) -> DocExtractResult {
        let (opened, openErr) = openZip(url, name: name, label: label)
        if !openErr.isEmpty { return fail(openErr) }
        guard let entries = opened else { return fail("\(name)：打不开这个 \(label) 文件") }
        let target = entrySuffix.lowercased()
        guard let entry = entries.first(where: {
            let fn = normEntry($0.filename).lowercased()
            return fn == target || fn.hasSuffix("/" + target)
        }) else {
            return fail(missing)
        }
        let (data, err) = readEntry(url, entry: entry, name: name)
        if !err.isEmpty { return fail(err) }
        guard let d = data, !d.isEmpty else { return fail("\(name)：文档正文是空的") }
        let p = parseMarkup(d, style: style, maxChars: maxChars)
        if !p.error.isEmpty { return fail("\(name)：\(p.error)") }
        if p.text.isEmpty { return fail(empty) }
        return ok(p.text, truncated: p.truncated, label: label)
    }

    private static func extractSlides(url: URL, name: String, maxChars: Int) -> DocExtractResult {
        let (opened, openErr) = openZip(url, name: name, label: "PPT")
        if !openErr.isEmpty { return fail(openErr) }
        guard let entries = opened else { return fail("\(name)：打不开这个 PPT 文件") }
        let slides = entries.filter { e in
            let fn = normEntry(e.filename).lowercased()
            return fn.hasPrefix("ppt/slides/slide") && fn.hasSuffix(".xml") && !fn.contains("/_rels/")
        }.sorted { a, b in
            slideNumber(a.filename) < slideNumber(b.filename)
        }
        if slides.isEmpty {
            return fail("\(name)：这个 PPT 文档里没找到幻灯片")
        }
        var b = TextBuilder(limit: maxChars)
        for (i, e) in slides.enumerated() {
            if b.truncated { break }
            let (data, err) = readEntry(url, entry: e, name: name)
            if !err.isEmpty { return fail(err) }
            guard let d = data, !d.isEmpty else { continue }
            let p = parseMarkup(d, style: .slides, maxChars: maxChars)
            if p.text.isEmpty { continue }
            if slides.count > 1 {
                b.add("【第 \(i + 1) 页】\n")
            }
            b.add(p.text)
            b.add("\n\n")
            if p.truncated { b.truncated = true }
        }
        let text = cleanText(b.text)
        if text.isEmpty {
            return fail("\(name)：PPT 里没读到文字（可能只有图片）")
        }
        return ok(text, truncated: b.truncated, label: "PPT")
    }

    private static func slideNumber(_ filename: String) -> Int {
        let base = (normEntry(filename) as NSString).lastPathComponent
        let lower = base.lowercased()
        guard lower.hasPrefix("slide"), lower.hasSuffix(".xml") else { return 0 }
        let start = lower.index(lower.startIndex, offsetBy: 5)
        let end = lower.index(lower.endIndex, offsetBy: -4)
        if start >= end { return 0 }
        let digits = lower[start..<end].prefix { $0.isNumber }
        return Int(digits) ?? 0
    }

    private static func sheetNumber(_ filename: String) -> Int {
        let base = (normEntry(filename) as NSString).lastPathComponent
        let lower = base.lowercased()
        guard lower.hasPrefix("sheet"), lower.hasSuffix(".xml") else { return 0 }
        let start = lower.index(lower.startIndex, offsetBy: 5)
        let end = lower.index(lower.endIndex, offsetBy: -4)
        if start >= end { return 0 }
        let digits = lower[start..<end].prefix { $0.isNumber }
        return Int(digits) ?? 0
    }

    private static func extractSheets(url: URL, name: String, maxChars: Int) -> DocExtractResult {
        let (opened, openErr) = openZip(url, name: name, label: "Excel")
        if !openErr.isEmpty { return fail(openErr) }
        guard let entries = opened else { return fail("\(name)：打不开这个 Excel 文件") }
        var shared: [String] = []
        if let e = entries.first(where: { normEntry($0.filename).lowercased().hasSuffix("xl/sharedstrings.xml") }) {
            let (data, err) = readEntry(url, entry: e, name: name)
            if !err.isEmpty { return fail(err) }
            if let d = data, !d.isEmpty {
                shared = parseSharedStrings(d)
            }
        }
        let sheets = entries.filter { e in
            let fn = normEntry(e.filename).lowercased()
            return fn.hasPrefix("xl/worksheets/sheet") && fn.hasSuffix(".xml") && !fn.contains("/_rels/")
        }.sorted { a, b in
            sheetNumber(a.filename) < sheetNumber(b.filename)
        }
        if sheets.isEmpty {
            return fail("\(name)：这个表格里没找到工作表")
        }
        var b = TextBuilder(limit: maxChars)
        for (i, e) in sheets.enumerated() {
            if b.truncated { break }
            let (data, err) = readEntry(url, entry: e, name: name)
            if !err.isEmpty { return fail(err) }
            guard let d = data, !d.isEmpty else { continue }
            let s = parseSheet(d, shared: shared, maxChars: maxChars)
            let t = cleanText(s.text)
            if t.isEmpty { continue }
            if sheets.count > 1 {
                b.add("【工作表 \(i + 1)】\n")
            }
            b.add(t)
            b.add("\n\n")
            if s.truncated { b.truncated = true }
        }
        let text = cleanText(b.text)
        if text.isEmpty {
            return fail("\(name)：表格里没读到文字")
        }
        return ok(text, truncated: b.truncated, label: "Excel")
    }

    // MARK: - RTF

    private static func extractRTF(url: URL, name: String, maxChars: Int) -> DocExtractResult {
        let sz = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        if sz > maxEntryBytes {
            return fail("\(name)：RTF 文件太大（\(sz / 1_048_576) MB），先拆小再选")
        }
        guard let data = try? Data(contentsOf: url) else {
            return fail("\(name)：读不出来")
        }
        if data.isEmpty { return fail("\(name)：读出来是空的") }
        do {
            let attr = try NSAttributedString(data: data,
                                              options: [.documentType: NSAttributedString.DocumentType.rtf],
                                              documentAttributes: nil)
            let t = cleanText(attr.string)
            if t.isEmpty { return fail("\(name)：RTF 里没读到文字") }
            let (cut, trunc) = clip(t, maxChars: maxChars)
            return ok(cut, truncated: trunc, label: "RTF")
        } catch {
            return fail("\(name)：RTF 读不出来（\(error.localizedDescription)）")
        }
    }

    // MARK: - XML 解析

    private static func makeXMLParser(_ data: Data, delegate: XMLParserDelegate) -> XMLParser {
        let p = XMLParser(data: data)
        p.delegate = delegate
        p.shouldProcessNamespaces = false
        p.shouldResolveExternalEntities = false
        return p
    }

    private static func parseMarkup(_ data: Data, style: MarkupTextParser.Style,
                                    maxChars: Int) -> (text: String, truncated: Bool, error: String) {
        let del = MarkupTextParser(style: style, limit: maxChars)
        let p = makeXMLParser(data, delegate: del)
        let ok = p.parse()
        let text = cleanText(del.builder.text)
        if text.isEmpty {
            if !ok, let e = p.parserError {
                return ("", false, "XML 解析失败（\(e.localizedDescription)）")
            }
            return ("", false, "")
        }
        return (text, del.builder.truncated, "")
    }

    private static func parseSharedStrings(_ data: Data) -> [String] {
        let del = SharedStringsParser()
        let p = makeXMLParser(data, delegate: del)
        _ = p.parse()
        return del.items
    }

    private static func parseSheet(_ data: Data, shared: [String],
                                   maxChars: Int) -> (text: String, truncated: Bool) {
        let del = SheetParser(shared: shared, limit: maxChars)
        let p = makeXMLParser(data, delegate: del)
        _ = p.parse()
        return (del.builder.text, del.builder.truncated)
    }
}

private struct TextBuilder {
    let limit: Int
    var text = ""
    var used = 0
    var truncated = false

    init(limit: Int) {
        self.limit = max(0, limit)
    }

    mutating func add(_ s: String) {
        if s.isEmpty || truncated { return }
        let n = s.count
        if used + n <= limit {
            text += s
            used += n
        } else {
            let room = max(0, limit - used)
            if room > 0 {
                text += String(s.prefix(room))
                used = limit
            }
            truncated = true
        }
    }
}

private func localXMLName(_ name: String) -> String {
    if let i = name.lastIndex(of: ":") {
        return String(name[name.index(after: i)...])
    }
    return name
}

private final class MarkupTextParser: NSObject, XMLParserDelegate {
    enum Style { case word, odt, slides }

    let style: Style
    var builder: TextBuilder
    private var paragraphDepth = 0
    private var textDepth = 0
    private var skipDepth = 0

    init(style: Style, limit: Int) {
        self.style = style
        self.builder = TextBuilder(limit: limit)
        super.init()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String : String] = [:]) {
        let n = localXMLName(elementName)
        switch style {
        case .word:
            if n == "p" {
                paragraphDepth += 1
            } else if n == "t" {
                textDepth += 1
            } else if n == "tab" {
                builder.add("\t")
            } else if n == "br" || n == "cr" {
                builder.add("\n")
            }
        case .odt:
            if n == "p" || n == "h" {
                paragraphDepth += 1
            } else if n == "annotation" || n == "tracked-changes" {
                skipDepth += 1
            } else if n == "tab" {
                builder.add("\t")
            } else if n == "line-break" {
                builder.add("\n")
            } else if n == "s" {
                let raw = attributeDict["text:c"] ?? attributeDict["c"] ?? "1"
                let c = Int(raw) ?? 1
                builder.add(String(repeating: " ", count: min(max(c, 1), 200)))
            }
        case .slides:
            if n == "p" {
                paragraphDepth += 1
                if !builder.text.isEmpty && !builder.text.hasSuffix("\n") {
                    builder.add("\n")
                }
            } else if n == "t" {
                textDepth += 1
            } else if n == "br" {
                builder.add("\n")
            } else if n == "tab" {
                builder.add("\t")
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        switch style {
        case .word, .slides:
            if textDepth > 0 { builder.add(string) }
        case .odt:
            if paragraphDepth > 0 && skipDepth == 0 { builder.add(string) }
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let n = localXMLName(elementName)
        switch style {
        case .word:
            if n == "p" {
                paragraphDepth = max(0, paragraphDepth - 1)
                if paragraphDepth == 0 { builder.add("\n") }
            } else if n == "t" {
                textDepth = max(0, textDepth - 1)
            }
        case .odt:
            if n == "annotation" || n == "tracked-changes" {
                skipDepth = max(0, skipDepth - 1)
            } else if n == "p" || n == "h" {
                paragraphDepth = max(0, paragraphDepth - 1)
                if paragraphDepth == 0 { builder.add("\n") }
            }
        case .slides:
            if n == "p" {
                paragraphDepth = max(0, paragraphDepth - 1)
                if paragraphDepth == 0 { builder.add("\n") }
            } else if n == "t" {
                textDepth = max(0, textDepth - 1)
            }
        }
    }
}

private final class SharedStringsParser: NSObject, XMLParserDelegate {
    private let maxItems = 200_000
    private let maxItemChars = 200_000
    var items: [String] = []
    private var current = ""
    private var inSI = false
    private var inT = false
    private var skipDepth = 0

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String : String] = [:]) {
        let n = localXMLName(elementName)
        if n == "si" {
            inSI = true
            current = ""
        } else if n == "rPh" || n == "phoneticPr" {
            skipDepth += 1
        } else if n == "t" && inSI && skipDepth == 0 {
            inT = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inT && inSI && skipDepth == 0 && current.count < maxItemChars {
            current += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let n = localXMLName(elementName)
        if n == "t" {
            inT = false
        } else if n == "rPh" || n == "phoneticPr" {
            skipDepth = max(0, skipDepth - 1)
        } else if n == "si" {
            inSI = false
            inT = false
            if items.count < maxItems {
                items.append(current)
            }
        }
    }
}

private final class SheetParser: NSObject, XMLParserDelegate {
    var builder: TextBuilder
    private let shared: [String]
    private var rowCells: [String] = []
    private var inCell = false
    private var cellType = ""
    private var rawValue = ""
    private var inlineText = ""
    private var inValue = false
    private var inInlineText = false
    private var nextCol = 1
    private var pendingCol = 1

    init(shared: [String], limit: Int) {
        self.shared = shared
        self.builder = TextBuilder(limit: limit)
        super.init()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String : String] = [:]) {
        let n = localXMLName(elementName)
        if n == "row" {
            rowCells = []
            nextCol = 1
        } else if n == "c" {
            inCell = true
            cellType = (attributeDict["t"] ?? "").lowercased()
            rawValue = ""
            inlineText = ""
            inValue = false
            inInlineText = false
            if let ref = attributeDict["r"], let col = colIndex(ref) {
                pendingCol = col
            } else {
                pendingCol = nextCol
            }
        } else if n == "v" && inCell {
            inValue = true
        } else if n == "t" && inCell {
            inInlineText = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inValue {
            rawValue += string
        } else if inInlineText && inlineText.count < 500_000 {
            inlineText += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let n = localXMLName(elementName)
        if n == "v" {
            inValue = false
        } else if n == "t" {
            inInlineText = false
        } else if n == "c" && inCell {
            inCell = false
            inValue = false
            inInlineText = false
            let val = resolveCell()
            let target = max(pendingCol, nextCol)
            if target > nextCol {
                rowCells.append(contentsOf: Array(repeating: "", count: target - nextCol))
            }
            rowCells.append(val)
            nextCol = target + 1
        } else if n == "row" {
            while rowCells.last == "" { rowCells.removeLast() }
            if !rowCells.isEmpty {
                builder.add(rowCells.joined(separator: " | "))
                builder.add("\n")
                if builder.truncated { parser.abortParsing() }
            }
        }
    }

    private func resolveCell() -> String {
        switch cellType {
        case "s":
            let t = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let i = Int(t), shared.indices.contains(i) { return shared[i] }
            return rawValue
        case "inlinestr":
            return inlineText
        case "b":
            let t = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if t == "1" { return "TRUE" }
            if t == "0" { return "FALSE" }
            return t
        default:
            return rawValue
        }
    }

    private func colIndex(_ ref: String) -> Int? {
        var v = 0
        var any = false
        for ch in ref.uppercased() {
            guard let a = ch.asciiValue, a >= 65 && a <= 90 else { break }
            v = v * 26 + Int(a - 64)
            any = true
        }
        if !any || v <= 0 || v > 100_000 { return nil }
        return v
    }
}
