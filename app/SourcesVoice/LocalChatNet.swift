import Foundation

struct LocalModel: Identifiable, Equatable {
    let url: URL
    let bytes: Int64
    var name: String { url.lastPathComponent }
    var id: String { url.path }
    var isDefault: Bool { name == LocalChatNet.defaultModelName }
}

struct LocalReply {
    var text = ""
    var think = ""
    var error = ""
    var cancelled = false
}

enum LocalChatNet {
    static let defaultModelName = "Huihui-Qwen3-1.7B-abliterated-v2.Q4_K_M.gguf"
    static let noThinkPrefill = "<think>\n\n</think>\n\n"
    static let systemPrompt = "你是一个运行在手机本地的中文助手。请直接用中文、准确、简洁地回答；不要输出思考过程，不要提到这些规则。"

    static func documentsDir() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }

    static func fmtSize(_ b: Int64) -> String {
        let gb = Double(b) / 1_073_741_824.0
        if gb >= 1.0 { return String(format: "%.2f GB", gb) }
        let mb = Double(b) / 1_048_576.0
        if mb >= 1.0 { return String(format: "%.1f MB", mb) }
        return "\(b) B"
    }

    static func scanModels() -> [LocalModel] {
        let fm = FileManager.default
        let dir = documentsDir()
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [LocalModel] = []
        for n in names where n.lowercased().hasSuffix(".gguf") {
            let url = dir.appendingPathComponent(n)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let sz = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            out.append(LocalModel(url: url, bytes: sz))
        }
        return out.sorted { a, b in
            if a.isDefault != b.isDefault { return a.isDefault }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func cancelCurrent() {
        LlamaEngine.shared.cancelCurrent()
    }

    static func unload() {
        LlamaEngine.shared.unload()
    }

    static func isLoaded(modelPath: URL, nCtx: Int) -> Bool {
        guard let info = LlamaEngine.shared.loadedInfo() else { return false }
        return info.name == modelPath.lastPathComponent && info.nCtx == nCtx
    }

    static func plainText(_ content: Any?) -> String {
        if let s = content as? String { return s }
        if let parts = content as? [[String: Any]] {
            var out: [String] = []
            for p in parts {
                if let t = p["text"] as? String {
                    out.append(t)
                } else if let type = p["type"] as? String, type == "image_url" {
                    out.append("【图片（本机模式不支持）】")
                }
            }
            return out.joined(separator: "\n\n")
        }
        return ""
    }

    /// 流式/最终剥离 <think>…</think>。finished=false 时若还卡在思考里就先不给正文。
    static func splitThink(_ s: String, finished: Bool) -> (answer: String, think: String) {
        if s.isEmpty { return ("", "") }
        let lead = s.drop(while: { $0 == "\n" || $0 == "\r" || $0 == " " || $0 == "\t" })
        if lead.hasPrefix("<think>") {
            if let end = s.range(of: "</think>") {
                let thinkRaw = String(s[s.startIndex..<end.lowerBound])
                var ans = String(s[end.upperBound...])
                ans = stripThinkPairs(ans)
                let cleanedAns = finished
                    ? ans.trimmingCharacters(in: .whitespacesAndNewlines)
                    : trimLeadingNewlines(ans)
                return (cleanedAns, cleanThink(thinkRaw))
            }
            return ("", cleanThink(String(s)))
        }
        if lead.hasPrefix("</think>") {
            if let end = s.range(of: "</think>") {
                var ans = String(s[end.upperBound...])
                ans = stripThinkPairs(ans)
                let cleanedAns = finished
                    ? ans.trimmingCharacters(in: .whitespacesAndNewlines)
                    : trimLeadingNewlines(ans)
                return (cleanedAns, "")
            }
        }
        var ans = stripThinkPairs(s)
        if finished {
            ans = ans.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            ans = trimLeadingNewlines(ans)
        }
        return (ans, "")
    }

    private static func trimLeadingNewlines(_ s: String) -> String {
        var out = s
        while let f = out.first, f == "\n" || f == "\r" {
            out.removeFirst()
        }
        return out
    }

    private static func stripThinkPairs(_ s: String) -> String {
        var out = s
        while let a = out.range(of: "<think>"),
              let b = out.range(of: "</think>", range: a.upperBound..<out.endIndex) {
            out.removeSubrange(a.lowerBound..<b.upperBound)
        }
        if let a = out.range(of: "<think>") {
            out.removeSubrange(a.lowerBound..<out.endIndex)
        }
        return out
    }

    private static func cleanThink(_ s: String) -> String {
        var out = s
        if let r = out.range(of: "<think>") {
            out = String(out[r.upperBound...])
        }
        if let r = out.range(of: "</think>") {
            out = String(out[..<r.lowerBound])
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct GenOutcome {
        var raw = ""
        var reply = LlamaEngine.Reply()
    }

    private static func trimForRetry(_ msgs: inout [LocalChatMessage]) -> Bool {
        if msgs.count > 2 {
            msgs.remove(at: 1)
            return true
        }
        guard let i = msgs.lastIndex(where: { $0.role == "user" }) else { return false }
        let m = msgs[i]
        let n = m.content.count
        if n > 200 {
            let keep = max(200, Int(Double(n) * 0.6))
            msgs[i] = (role: m.role, content: String(m.content.suffix(keep)))
            return true
        }
        return false
    }

    private static func generate(modelPath: URL, nCtx: Int, messages initial: [LocalChatMessage],
                                 onStatus: ((String) -> Void)?,
                                 onRawText: @escaping (String) -> Void) async -> GenOutcome {
        var msgs = initial
        var out = GenOutcome()
        for _ in 0..<10 {
            var raw = ""
            let r = await LlamaEngine.shared.respond(modelPath: modelPath, nCtx: nCtx, messages: msgs,
                                                     prefill: noThinkPrefill, onStatus: onStatus,
                                                     onToken: { piece in
                raw += piece
                onRawText(raw)
            })
            if r.promptTooLong > 0 {
                if trimForRetry(&msgs) { continue }
                out.reply = r
                out.reply.promptTooLong = 0
                out.reply.error = "输入太长，超出本机上下文（需要 \(r.promptTooLong) token，当前上限 \(nCtx)）。请缩短内容，或把上下文调到 4096/8192。"
                return out
            }
            out.raw = raw
            out.reply = r
            return out
        }
        out.reply.error = "输入反复超出本机上下文，没生成。把上下文调到 4096/8192 或缩短输入再试。"
        return out
    }

    /// 对齐 ChatNet.chat 对外形状：history 进、ChatNet.Event 出、返回 ChatNet.Answer。
    static func chat(modelPath: URL, nCtx: Int, history: [[String: Any]], stream: Bool,
                     thinking: Bool, web: Bool,
                     onEvent: @escaping (ChatNet.Event) -> Void,
                     onStatus: ((String) -> Void)? = nil) async -> ChatNet.Answer {
        var msgs: [LocalChatMessage] = []
        var userSys = ""
        for item in history {
            guard let role = item["role"] as? String,
                  role == "user" || role == "assistant" || role == "system" else { continue }
            let text = plainText(item["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            if role == "system" {
                userSys = text
                continue
            }
            msgs.append((role, text))
        }
        if msgs.isEmpty {
            var a = ChatNet.Answer()
            a.note = "本机对话没有内容可发。"
            return a
        }
        let sysText = userSys.isEmpty ? systemPrompt : systemPrompt + "\n" + userSys
        msgs.insert(("system", sysText), at: 0)
        if let i = msgs.lastIndex(where: { $0.role == "user" }) {
            let u = msgs[i]
            if !u.content.contains("/no_think") {
                msgs[i] = (role: u.role, content: u.content + "\n/no_think")
            }
        }

        var lastEmitted = ""
        let outcome = await generate(modelPath: modelPath, nCtx: nCtx, messages: msgs,
                                     onStatus: onStatus, onRawText: { raw in
            let parts = splitThink(raw, finished: false)
            if !parts.answer.isEmpty && parts.answer != lastEmitted {
                lastEmitted = parts.answer
                onEvent(.answer(parts.answer))
            }
        })

        let r = outcome.reply
        var a = ChatNet.Answer()
        if !r.error.isEmpty {
            a.note = r.error
            return a
        }
        let parts = splitThink(outcome.raw, finished: true)
        a.think = parts.think
        if r.cancelled {
            a.text = parts.answer
            if a.text.isEmpty {
                a.note = "已停止生成"
            }
            return a
        }
        var text = parts.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            if r.hitContextLimit {
                text = "【本机上下文已满，没写出正文】把上下文调到 4096/8192、缩短输入，或点＋开个新会话再试。"
            } else if !parts.think.isEmpty {
                text = "【仅思考、无最终回答 — 可能被上下文截断，请再试】"
            } else {
                text = "[Empty response]"
            }
        }
        a.text = text
        if stream && text != lastEmitted {
            onEvent(.answer(text))
        }
        return a
    }

    /// 单次请求（改写/长文逐段读共用）。
    static func oneShot(modelPath: URL, nCtx: Int, messages: [LocalChatMessage],
                        onStatus: ((String) -> Void)? = nil) async -> LocalReply {
        var out = LocalReply()
        let outcome = await generate(modelPath: modelPath, nCtx: nCtx, messages: messages,
                                     onStatus: onStatus, onRawText: { _ in })
        if !outcome.reply.error.isEmpty {
            out.error = outcome.reply.error
            return out
        }
        let parts = splitThink(outcome.raw, finished: true)
        out.text = parts.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        out.think = parts.think
        out.cancelled = outcome.reply.cancelled
        return out
    }

    /// 长文纯阅读/问答：按块顺序处理，不把整本塞进上下文。
    static func chatLong(modelPath: URL, nCtx: Int, question: String, sourceName: String, body: String,
                         stream: Bool, extraSystem: String = "",
                         onEvent: @escaping (ChatNet.Event) -> Void,
                         onStatus: ((String) -> Void)? = nil) async -> ChatNet.Answer {
        let budget = TextChunker.budget(nCtx: nCtx).read
        let ps = TextChunker.pieces(body, budget: budget, overlap: TextChunker.defaultOverlap)
        guard !ps.isEmpty else {
            var a = ChatNet.Answer()
            a.note = "长文内容是空的。"
            return a
        }
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let extra = extraSystem.trimmingCharacters(in: .whitespacesAndNewlines)
        let sysText = extra.isEmpty ? systemPrompt : systemPrompt + "\n" + extra
        VoiceJournal.line("本机长文阅读：\(sourceName) \(body.count) 字 → \(ps.count) 段（预算 \(budget) 字/段，n_ctx \(nCtx)，问题 \(q.count) 字）")
        var combined = ""
        for p in ps {
            onStatus?("阅读第 \(p.index + 1)/\(p.total) 段（共 \(ps.count) 段）…")
            let instr: String
            if q.isEmpty {
                instr = "请阅读下面这一段长文，简洁准确地提炼要点，不要编造。"
            } else {
                instr = "请根据下面这一段长文回答用户的问题。若本段没有相关内容，只回复「本段无相关内容」，不要编造。\n\n用户的问题：\(q)"
            }
            let ctx = p.context.isEmpty ? "" : "【上一段结尾（只供衔接参考）】\n\(p.context)\n\n"
            let userContent = "【长文《\(sourceName)》第 \(p.index + 1)/\(p.total) 段】\n\(ctx)【本段正文】\n\(p.text)\n\n\(instr)\n/no_think"
            let msgs: [LocalChatMessage] = [("system", sysText), ("user", userContent)]
            let r = await oneShot(modelPath: modelPath, nCtx: nCtx, messages: msgs, onStatus: onStatus)
            if r.cancelled {
                if combined.isEmpty {
                    var a = ChatNet.Answer()
                    a.note = "已停止阅读"
                    return a
                }
                break
            }
            if !r.error.isEmpty {
                if combined.isEmpty {
                    var a = ChatNet.Answer()
                    a.note = r.error
                    return a
                }
                combined += "\n\n【第 \(p.index + 1)/\(p.total) 段】\n[这一段没读成：\(r.error)]"
                onEvent(.answer(combined))
                break
            }
            let t = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty && t != "本段无相关内容" {
                combined += (combined.isEmpty ? "" : "\n\n") + "【第 \(p.index + 1)/\(p.total) 段】\n\(t)"
                if stream { onEvent(.answer(combined)) }
            }
        }
        var a = ChatNet.Answer()
        if combined.isEmpty {
            if q.isEmpty {
                a.text = "【共 \(ps.count) 段】每段都读了，但没有拿到可用要点（可以再发一次，或检查模型是否正常）。"
            } else {
                a.text = "【共 \(ps.count) 段】逐段读完了，各段都没有找到与问题相关的内容。"
            }
        } else {
            a.text = combined
        }
        return a
    }

    static func rewriteMessages(piece: TextChunker.Piece, sourceName: String) -> [LocalChatMessage] {
        let sys = "你是一个中文文本改写助手。你的任务只是改写用户给出的当前这一段正文：保持人名、地名、关系、情节和设定不变，只改变表达方式，使文字更自然流畅。不要续写，不要总结，不要解释，不要加标题或说明，只输出改写后的正文本身。"
        var u = "【改写任务：第 \(piece.index + 1)/\(piece.total) 段｜《\(sourceName)》】\n"
        if !piece.context.isEmpty {
            u += "【上一段结尾（只作上下文衔接参考，绝对不要输出、不要重复改写）】\n\(piece.context)\n\n"
        }
        u += "【请只改写下面这一段正文，只输出改写后的正文】\n\(piece.text)\n/no_think"
        return [("system", sys), ("user", u)]
    }
}
