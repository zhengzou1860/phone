import Foundation
import Combine

struct RewriteProgress: Codable {
    var v = 1
    var sourceName = ""
    var sourceHash = ""
    var total = 0
    var done = 0
    var nCtx = 2048
}

@MainActor
final class LocalRewriteRunner: ObservableObject {
    @Published var active = false
    @Published var running = false
    @Published var sourceName = ""
    @Published var total = 0
    @Published var done = 0
    @Published var note = ""
    @Published var outputName = ""
    @Published var lastPieceText = ""

    private var modelPath: URL?
    private var nCtx = 2048
    private var pieces: [TextChunker.Piece] = []
    private var stopRequested = false
    private var runToken = 0
    private var progress: RewriteProgress?

    static func outputBaseName(_ name: String) -> String {
        let base = (name as NSString).deletingPathExtension
        let clean = base.isEmpty ? "text" : base
        let safe = clean.replacingOccurrences(of: "/", with: "_")
                        .replacingOccurrences(of: ":", with: "_")
                        .replacingOccurrences(of: "\\", with: "_")
        return "rewrite_\(safe).txt"
    }

    static func outputURL(for name: String) -> URL {
        LocalChatNet.documentsDir().appendingPathComponent(outputBaseName(name))
    }

    static func progressURL(for name: String) -> URL {
        LocalChatNet.documentsDir().appendingPathComponent(outputBaseName(name) + ".progress.json")
    }

    static func hash(_ text: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in text.utf8 {
            h ^= UInt64(b)
            h = h &* 1099511628211
        }
        return String(h, radix: 16)
    }

    func start(text: String, sourceName: String, modelPath: URL, nCtx: Int, force: Bool = false) {
        guard !running else { return }
        let budget = TextChunker.budget(nCtx: nCtx).rewrite
        let ps = TextChunker.pieces(text, budget: budget, overlap: TextChunker.defaultOverlap)
        guard !ps.isEmpty else {
            active = false
            running = false
            note = "这份文本是空的，没法改写。"
            return
        }
        let h = Self.hash(text)
        let out = Self.outputURL(for: sourceName)
        let progURL = Self.progressURL(for: sourceName)
        var doneCount = 0
        var resumed = false
        if !force,
           let data = try? Data(contentsOf: progURL),
           let p = try? JSONDecoder().decode(RewriteProgress.self, from: data),
           p.sourceHash == h, p.total == ps.count, p.nCtx == nCtx,
           p.done > 0, p.done <= ps.count,
           FileManager.default.fileExists(atPath: out.path) {
            doneCount = p.done
            resumed = true
        } else {
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.removeItem(at: progURL)
        }

        self.sourceName = sourceName
        self.modelPath = modelPath
        self.nCtx = nCtx
        self.pieces = ps
        self.total = ps.count
        self.done = doneCount
        self.outputName = out.lastPathComponent
        var pr = RewriteProgress()
        pr.sourceName = sourceName
        pr.sourceHash = h
        pr.total = ps.count
        pr.done = doneCount
        pr.nCtx = nCtx
        self.progress = pr
        self.active = true
        self.stopRequested = false
        self.lastPieceText = ""
        self.runToken += 1

        if doneCount >= ps.count {
            running = false
            note = "上次已全部改写完（\(ps.count)/\(ps.count) 段）→ \(outputName)（Documents 根目录）。要重来点「重新改写」。"
            VoiceJournal.line("本机改写：\(sourceName) 已完成过 \(doneCount)/\(ps.count) 段，不重复跑")
            return
        }
        if resumed {
            note = "接上次进度：从第 \(doneCount + 1)/\(ps.count) 段继续改写。"
            VoiceJournal.line("本机改写续跑：\(sourceName) 从第 \(doneCount + 1)/\(ps.count) 段（预算 \(budget) 字/段，n_ctx \(nCtx)）")
        } else {
            note = ""
            VoiceJournal.line("本机改写开始：\(sourceName) \(text.count) 字 → \(ps.count) 段（预算 \(budget) 字/段，n_ctx \(nCtx)）→ \(outputName)")
        }
        running = true
        let tok = runToken
        Task { await self.runLoop(tok) }
    }

    func stop() {
        guard running else { return }
        stopRequested = true
        LocalChatNet.cancelCurrent()
        note = "正在停止改写（当前这一段不会写入文件）…"
        VoiceJournal.line("本机改写：收到停止（第 \(min(done + 1, max(1, total)))/\(max(1, total)) 段）")
    }

    func resume() {
        guard active, !running, done < total, modelPath != nil, !pieces.isEmpty else { return }
        stopRequested = false
        running = true
        runToken += 1
        note = ""
        let tok = runToken
        VoiceJournal.line("本机改写继续：\(sourceName) 从第 \(done + 1)/\(total) 段")
        Task { await self.runLoop(tok) }
    }

    private func runLoop(_ tok: Int) async {
        while done < total {
            if stopRequested || tok != runToken {
                running = false
                note = "已停在 第 \(done)/\(total) 段；已完成的段都在 \(outputName)，点「继续改写」从第 \(done + 1) 段接着来。"
                VoiceJournal.line("本机改写已停止：\(sourceName) 完成 \(done)/\(total) 段")
                return
            }
            guard let mp = modelPath else {
                running = false
                note = "模型路径丢了，重新选模型再试。"
                return
            }
            let idx = done
            guard idx < pieces.count else { break }
            let piece = pieces[idx]
            note = "第 \(idx + 1)/\(total) 段改写中…"
            let msgs = LocalChatNet.rewriteMessages(piece: piece, sourceName: sourceName)
            let r = await LocalChatNet.oneShot(modelPath: mp, nCtx: nCtx, messages: msgs,
                                               onStatus: { status in
                if !status.isEmpty {
                    Task { @MainActor in
                        guard tok == self.runToken, self.running, self.done == idx else { return }
                        self.note = "第 \(idx + 1)/\(self.total) 段：\(status)"
                    }
                }
            })
            if tok != runToken { return }
            if r.cancelled || stopRequested {
                running = false
                note = "已停在 第 \(done)/\(total) 段；当前段没写入，点「继续改写」从第 \(done + 1) 段接着来。"
                VoiceJournal.line("本机改写中途停止：\(sourceName) 完成 \(done)/\(total) 段")
                return
            }
            if !r.error.isEmpty {
                running = false
                note = "第 \(idx + 1)/\(total) 段失败：\(r.error)（前 \(done) 段已写入 \(outputName)；点「继续改写」会重试这一段）"
                VoiceJournal.line("本机改写失败：\(sourceName) 第 \(idx + 1)/\(total) 段：\(r.error)")
                return
            }
            let cleaned = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty {
                running = false
                note = "第 \(idx + 1)/\(total) 段模型没输出正文（可能上下文太短/被截断）；点「继续改写」重试这一段，或把上下文调到 4096/8192。"
                VoiceJournal.line("本机改写空输出：\(sourceName) 第 \(idx + 1)/\(total) 段")
                return
            }
            let outURL = Self.outputURL(for: sourceName)
            if !append(cleaned + "\n\n", to: outURL) {
                running = false
                note = "写结果文件失败（Documents 空间不够？）：\(outputName)。前 \(done) 段还在。"
                VoiceJournal.line("本机改写写文件失败：\(outputName)")
                return
            }
            done = idx + 1
            progress?.done = done
            saveProgress()
            lastPieceText = cleaned
            VoiceJournal.line("本机改写：\(sourceName) 第 \(done)/\(total) 段完成（\(cleaned.count) 字）→ \(outputName)")
        }
        running = false
        note = "改写完成：\(total) 段 → \(outputName)（Documents 根目录；在「文件」App → Voice 里可看/导出）"
        VoiceJournal.line("本机改写全部完成：\(sourceName) \(total)/\(total) 段 → \(outputName)")
    }

    private func append(_ text: String, to url: URL) -> Bool {
        guard let data = text.data(using: .utf8) else { return false }
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            return fm.createFile(atPath: url.path, contents: data)
        }
        do {
            let fh = try FileHandle(forWritingTo: url)
            defer { try? fh.close() }
            try fh.seekToEnd()
            try fh.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    private func saveProgress() {
        guard let p = progress else { return }
        if let data = try? JSONEncoder().encode(p) {
            try? data.write(to: Self.progressURL(for: sourceName))
        }
    }
}
