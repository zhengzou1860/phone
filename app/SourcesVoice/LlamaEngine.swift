import Foundation

typealias LocalChatMessage = (role: String, content: String)

private func cString(_ buf: [CChar]) -> String {
    let bytes = buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

private final class TokenSink {
    var text = ""
    private var pending = Data()
    private let onToken: (String) -> Void

    init(onToken: @escaping (String) -> Void) {
        self.onToken = onToken
    }

    func receive(_ d: Data) {
        pending.append(d)
        drain()
    }

    private func drain() {
        while !pending.isEmpty {
            if let s = String(data: pending, encoding: .utf8) {
                pending.removeAll(keepingCapacity: false)
                if !s.isEmpty {
                    text += s
                    onToken(s)
                }
                return
            }
            if pending.count > 4 {
                pending.removeFirst()
                continue
            }
            return
        }
    }

    func flush() {
        guard !pending.isEmpty else { return }
        let s = String(decoding: pending, as: UTF8.self)
        pending.removeAll(keepingCapacity: false)
        if !s.isEmpty {
            text += s
            onToken(s)
        }
    }
}

private let llamaTokenCallback: LcTokenCallback = { (userData, bytes, len) in
    guard let ud = userData, let bytes = bytes, len > 0 else { return }
    let sink = Unmanaged<TokenSink>.fromOpaque(ud).takeUnretainedValue()
    sink.receive(Data(bytes: UnsafeRawPointer(bytes), count: Int(len)))
}

/// 进程内 llama.cpp 推理：懒加载、串行队列一次只跑一个请求、取消能中断 decode。
/// 绝不碰变声/转写用的 ONNX 引擎（那些必须一直保持加载）。
final class LlamaEngine {
    static let shared = LlamaEngine()

    struct Reply {
        var text = ""
        var cancelled = false
        var hitContextLimit = false
        var promptTokens = 0
        var genTokens = 0
        var promptTooLong = 0
        var error = ""
    }

    private let queue = DispatchQueue(label: "voice.llama.serial", qos: .userInitiated)
    private let stateLock = NSLock()
    private var ptr: UnsafeMutableRawPointer?
    private var loadedPath = ""
    private var loadedCtx = 0
    private var loadedActualCtx = 0
    private var loadedSize: Int64 = 0
    private var loadedMtime: Double = 0
    private var generating = false
    private var unloadRequested = false

    private init() {}

    var isLoaded: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return ptr != nil
    }

    func isGeneratingNow() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generating
    }

    func loadedInfo() -> (name: String, nCtx: Int)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard ptr != nil else { return nil }
        return ((loadedPath as NSString).lastPathComponent, loadedActualCtx > 0 ? loadedActualCtx : loadedCtx)
    }

    func unload() {
        cancelCurrent()
        queue.async { [weak self] in
            self?.unloadSync()
        }
    }

    func unloadIfNotGenerating() {
        stateLock.lock()
        let busy = generating
        if busy { unloadRequested = true }
        stateLock.unlock()
        if !busy {
            unload()
            VoiceJournal.line("本机聊天模型已卸载（不在生成时）")
        } else {
            cancelCurrent()
            VoiceJournal.line("内存警告：正在生成，先标记生成完再卸载本机模型")
        }
    }

    func cancelCurrent() {
        stateLock.lock()
        let p = ptr
        stateLock.unlock()
        if let p = p {
            lc_cancel(p)
        }
    }

    func respond(modelPath: URL, nCtx: Int, messages: [LocalChatMessage], prefill: String,
                 onStatus: ((String) -> Void)?,
                 onToken: @escaping (String) -> Void) async -> Reply {
        await withCheckedContinuation { (cont: CheckedContinuation<Reply, Never>) in
            queue.async {
                let r = self.respondSync(modelPath: modelPath, nCtx: nCtx, messages: messages,
                                         prefill: prefill, onStatus: onStatus, onToken: onToken)
                self.stateLock.lock()
                let wantUnload = self.unloadRequested
                self.unloadRequested = false
                self.stateLock.unlock()
                if wantUnload {
                    self.unloadSync()
                    VoiceJournal.line("内存警告后：本机模型已让出内存")
                }
                cont.resume(returning: r)
            }
        }
    }

    private func unloadSync() {
        stateLock.lock()
        let p = ptr
        ptr = nil
        loadedPath = ""
        loadedCtx = 0
        loadedActualCtx = 0
        loadedSize = 0
        loadedMtime = 0
        stateLock.unlock()
        if let p = p {
            lc_free(p)
            VoiceJournal.line("本机模型已卸载（余量 \(VoiceFacts.headroomMB()) MB）")
        }
    }

    private func prepareSync(modelPath: String, nCtx: Int, onStatus: ((String) -> Void)?) -> String? {
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: modelPath)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let name = (modelPath as NSString).lastPathComponent

        stateLock.lock()
        let cached = self.ptr != nil && loadedPath == modelPath && loadedCtx == nCtx &&
                     loadedSize == size && loadedMtime == mtime
        stateLock.unlock()
        if cached { return nil }

        unloadSync()
        guard size > 0 else {
            return "本机模型加载失败：文件是空的或读不到（\(name)）。重新导入一次，或换一个 .gguf。"
        }
        let head = VoiceFacts.headroomMB()
        // 每多 2048 上下文多留约 300 MB 给 KV cache；8192 要 1350 MB 余量才放行
        let need = 450 + max(0, (nCtx - 2048) / 2048) * 300
        if head > 0 && head < need {
            let msg = "内存余量只有 \(head) MB，装不下本机模型（约 1.1 GB，上下文 \(nCtx) 至少需要 \(need) MB）。先关掉别的占内存的 App，或把上下文降到 4096/2048，或换更小的模型（如 0.6B Q4），也可以切回「电脑」。"
            VoiceJournal.line("本机模型拒绝加载：\(msg)")
            return msg
        }

        onStatus?("加载中：读取 \(name)（\(LocalChatNet.fmtSize(size))），请稍等…")
        VoiceJournal.line("本机模型开始加载：\(name) \(LocalChatNet.fmtSize(size))／n_ctx \(nCtx)／余量 \(head) MB／足迹 \(VoiceFacts.footprintMB()) MB")
        var err = [CChar](repeating: 0, count: 512)
        var actual: Int32 = 0
        let threads = Int32(max(2, min(4, ProcessInfo.processInfo.activeProcessorCount - 1)))
        let p = modelPath.withCString { path -> UnsafeMutableRawPointer? in
            lc_load(path, Int32(nCtx), 99, threads, &actual, &err, Int32(err.count))
        }
        guard let eng = p else {
            let detail = cString(err)
            let msg = "本机模型加载失败：\(detail.isEmpty ? "llama.cpp 返回空" : detail)。文件可能损坏/不是 GGUF；也可以换更小的模型（如 0.6B Q4）。"
            VoiceJournal.line(msg)
            return msg
        }

        stateLock.lock()
        ptr = eng
        loadedPath = modelPath
        loadedCtx = nCtx
        loadedActualCtx = Int(actual)
        loadedSize = size
        loadedMtime = mtime
        stateLock.unlock()

        onStatus?("本机模型就绪")
        VoiceJournal.line("本机模型已载入：\(name)／n_ctx 请求 \(nCtx) 实际 \(actual)／线程 \(threads)／足迹 \(VoiceFacts.footprintMB()) MB／余量 \(VoiceFacts.headroomMB()) MB")
        return nil
    }

    private func formatChat(eng: UnsafeMutableRawPointer, messages: [LocalChatMessage]) -> (prompt: String?, error: String) {
        var roles: [UnsafePointer<CChar>?] = []
        var contents: [UnsafePointer<CChar>?] = []
        var allocs: [UnsafeMutablePointer<CChar>] = []
        defer { for a in allocs { free(UnsafeMutableRawPointer(a)) } }
        for m in messages {
            if let r = strdup(m.role), let c = strdup(m.content) {
                allocs.append(r)
                allocs.append(c)
                roles.append(UnsafePointer(r))
                contents.append(UnsafePointer(c))
            }
        }
        guard roles.count == messages.count, contents.count == messages.count else {
            return (nil, "本机生成失败：消息内存分配失败")
        }
        var outBuf: UnsafeMutablePointer<CChar>? = nil
        var outLen: Int32 = 0
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc: Int32 = roles.withUnsafeBufferPointer { rp in
            contents.withUnsafeBufferPointer { cp in
                lc_format_chat(eng, rp.baseAddress, cp.baseAddress, Int32(messages.count), 1,
                               &outBuf, &outLen, &errBuf, Int32(errBuf.count))
            }
        }
        guard rc >= 0, let ob = outBuf else {
            let detail = cString(errBuf)
            return (nil, "本机生成失败：套聊天模板失败（\(detail.isEmpty ? "rc=\(rc)" : detail)）")
        }
        defer { lc_free_buf(ob) }
        let prompt = String(cString: ob)
        return (prompt, "")
    }

    private func respondSync(modelPath: URL, nCtx: Int, messages: [LocalChatMessage], prefill: String,
                             onStatus: ((String) -> Void)?,
                             onToken: @escaping (String) -> Void) -> Reply {
        var out = Reply()
        stateLock.lock()
        generating = true
        stateLock.unlock()
        defer {
            stateLock.lock()
            generating = false
            stateLock.unlock()
        }

        if let err = prepareSync(modelPath: modelPath.path, nCtx: nCtx, onStatus: onStatus) {
            out.error = err
            return out
        }
        stateLock.lock()
        let eng = ptr
        stateLock.unlock()
        guard let e = eng else {
            out.error = "本机模型加载失败：引擎未就绪，请重试一次。"
            return out
        }

        let formatted = formatChat(eng: e, messages: messages)
        guard var prompt = formatted.prompt else {
            out.error = formatted.error
            return out
        }
        prompt += prefill

        let t0 = Date()
        var errBuf = [CChar](repeating: 0, count: 512)
        var promptTok: Int32 = 0
        var genTok: Int32 = 0
        let sink = TokenSink(onToken: onToken)
        let sinkPtr = Unmanaged.passUnretained(sink).toOpaque()
        let rc: Int32 = prompt.withCString { p -> Int32 in
            lc_generate(e, p, Int32(nCtx), llamaTokenCallback, sinkPtr,
                        &promptTok, &genTok, &errBuf, Int32(errBuf.count))
        }
        sink.flush()
        out.text = sink.text
        out.promptTokens = Int(promptTok)
        out.genTokens = Int(genTok)
        let elapsed = Date().timeIntervalSince(t0)

        switch rc {
        case 0:
            let tps = elapsed > 0.05 ? Double(genTok) / elapsed : 0
            VoiceJournal.line(String(format: "本机生成完成：prompt %d tok／输出 %d tok／%.1f s（%.1f tok/s）／余量 %d MB",
                                     promptTok, genTok, elapsed, tps, VoiceFacts.headroomMB()))
        case 1:
            out.cancelled = true
            VoiceJournal.line("本机生成已取消：prompt \(promptTok) tok／输出 \(genTok) tok")
        case 2:
            out.promptTooLong = Int(promptTok)
            VoiceJournal.line("本机生成：输入太长（需要 \(promptTok) tok，上限 \(nCtx)）")
        case 3:
            out.hitContextLimit = true
            VoiceJournal.line("本机生成：上下文满，停在 \(genTok) tok")
        default:
            let detail = cString(errBuf)
            out.error = "本机生成失败：\(detail.isEmpty ? "llama.cpp 返回 \(rc)" : detail)"
            VoiceJournal.line(out.error)
        }
        return out
    }
}
