import Foundation
import SwiftUI
import Combine
import CryptoKit

/// 嘴唇模型的固定常量：不挂在 @MainActor 类上，后台下载回调和 detached 校验都要读。
enum LipModelSpec {
    static let releaseTag = "voice-models-wav2lip"
    static let fileName = "wav2lip_gan.onnx"
    static let partialName = "wav2lip_gan.onnx.download"
    static let markerName = ".verified-wav2lip"
    static let repo = "zhengzou1860/phone"
    static let downloadURL = "https://github.com/\(repo)/releases/download/\(releaseTag)/\(fileName)"
    static let expectedBytes: Int64 = 145_175_471
    static let expectedSHA256 = "4e67552e9bb8f981eab6d8a03ab3436fa57c3c450704512969bf51f88ccb2d28"
}

/// Wav2Lip 96 ONNX 权重，独立于主模型包（581 MB）单独下载、单独校验。
/// 文件放在同一个 Documents/voice_models 下，但只用 `.verified-wav2lip` 标记自己。
@MainActor
final class LipModelManager: ObservableObject {
    @Published var state: State = .checking {
        didSet { VoiceJournal.line("嘴唇模型 state→\(describe(state))") }
    }
    @Published var progress: Double = 0
    @Published var progressText: String = ""

    enum State {
        case checking
        case missing
        case downloading
        case ready(URL)
        case failed(String)
    }

    var modelURL: URL? {
        if case .ready(let u) = state { return u }
        return nil
    }

    private func describe(_ s: State) -> String {
        switch s {
        case .checking: return "checking"
        case .missing: return "missing"
        case .downloading: return "downloading \(Int(progress * 100))%"
        case .ready: return "ready"
        case .failed(let m): return "failed: \(m)"
        }
    }

    func check() {
        let dir = ModelManager.modelDirectory()
        let fm = FileManager.default
        let final = dir.appendingPathComponent(LipModelSpec.fileName)
        let marker = dir.appendingPathComponent(LipModelSpec.markerName)
        let partial = dir.appendingPathComponent(LipModelSpec.partialName)
        if fm.fileExists(atPath: final.path), fm.fileExists(atPath: marker.path) {
            state = .ready(final)
            progress = 1.0
            progressText = "嘴唇模型已就绪（\(LipModelSpec.expectedBytes / 1_048_576) MB）"
            return
        }
        if fm.fileExists(atPath: final.path) {
            startVerify(file: final, partial: false, dir: dir)
            return
        }
        if fm.fileExists(atPath: partial.path) {
            startVerify(file: partial, partial: true, dir: dir)
            return
        }
        LipModelDownload.shared.liveDownloadTask { [weak self] live in
            Task { @MainActor in
                guard let self = self else { return }
                guard let t = live else {
                    self.state = .missing
                    self.progress = 0
                    self.progressText = ""
                    return
                }
                self.listen()
                self.state = .downloading
                let total = t.countOfBytesExpectedToReceive
                if total > 0 {
                    self.progress = Double(t.countOfBytesReceived) / Double(total)
                    self.progressText = "接手后台下载 \(t.countOfBytesReceived / 1_048_576) / \(total / 1_048_576) MB"
                } else {
                    self.progressText = "接手后台下载 \(t.countOfBytesReceived / 1_048_576) MB"
                }
                VoiceJournal.line("嘴唇模型 check 接手在跑的任务 state=\(t.state.rawValue)")
            }
        }
    }

    private func startVerify(file: URL, partial: Bool, dir: URL) {
        state = .downloading
        progress = 0
        progressText = "校验嘴唇模型…"
        VoiceJournal.line("嘴唇模型开始校验 \(file.lastPathComponent)（\(partial ? "下载落盘" : "已有文件")）")
        Task {
            let reason = await Task.detached(priority: .userInitiated) {
                Self.verifyFile(file)
            }.value
            if let reason = reason {
                try? FileManager.default.removeItem(at: file)
                VoiceJournal.line("嘴唇模型校验不通过：\(reason)")
                state = .failed("模型文件不对：\(reason)")
                progressText = "坏文件已清掉，需要重新下载"
                return
            }
            let final = dir.appendingPathComponent(LipModelSpec.fileName)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if partial {
                    try? FileManager.default.removeItem(at: final)
                    try FileManager.default.moveItem(at: file, to: final)
                }
                try Data(LipModelSpec.expectedSHA256.utf8)
                    .write(to: dir.appendingPathComponent(LipModelSpec.markerName))
                state = .ready(final)
                progress = 1.0
                progressText = "嘴唇模型已就绪（\(LipModelSpec.expectedBytes / 1_048_576) MB）"
                VoiceJournal.line("嘴唇模型校验通过 \(LipModelSpec.expectedBytes / 1_048_576) MB")
            } catch {
                state = .failed("落盘失败：\(error.localizedDescription)")
                VoiceJournal.line("嘴唇模型落盘失败：\(error.localizedDescription)")
            }
        }
    }

    func download() {
        switch state {
        case .missing, .failed: break
        default: return
        }
        guard let url = URL(string: LipModelSpec.downloadURL) else {
            state = .failed("URL 非法")
            return
        }
        state = .downloading
        progress = 0
        progressText = "正在连接 GitHub…"
        VoiceJournal.line("开始下载嘴唇模型 \(LipModelSpec.downloadURL)")
        listen()
        LipModelDownload.shared.start(url: url)
    }

    private func listen() {
        let d = LipModelDownload.shared
        d.onProgress = { [weak self] received, total in
            Task { @MainActor in
                guard let self = self else { return }
                if total > 0 {
                    self.progress = Double(received) / Double(total)
                    self.progressText = "下载嘴唇模型 \(received / 1_048_576) / \(total / 1_048_576) MB"
                } else {
                    self.progressText = "下载嘴唇模型 \(received / 1_048_576) MB"
                }
            }
        }
        d.onFinish = { [weak self] result in
            Task { @MainActor in
                guard let self = self else { return }
                switch result {
                case .success(let payload):
                    VoiceJournal.line("嘴唇模型下载完成 \(payload.bytes / 1_048_576) MB → \(payload.url.lastPathComponent)")
                    self.startVerify(file: payload.url, partial: true, dir: ModelManager.modelDirectory())
                case .failure(let err):
                    let ns = err as NSError
                    VoiceJournal.line("嘴唇模型下载失败 domain=\(ns.domain) code=\(ns.code) \(err.localizedDescription)")
                    self.state = .failed("下载失败(\(ns.code)): \(err.localizedDescription)")
                    self.progressText = ""
                }
            }
        }
    }

    nonisolated static func verifyFile(_ url: URL) -> String? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            return "读不到文件大小"
        }
        guard size == LipModelSpec.expectedBytes else {
            return "大小 \(size) 字节 ≠ 期望 \(LipModelSpec.expectedBytes)"
        }
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            return "打不开文件"
        }
        defer { try? fh.close() }
        var hasher = SHA256()
        do {
            while true {
                let data = try fh.read(upToCount: 1 << 20) ?? Data()
                if data.isEmpty { break }
                hasher.update(data: data)
            }
        } catch {
            return "读文件失败：\(error.localizedDescription)"
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if digest != LipModelSpec.expectedSHA256 {
            return "sha256 \(digest.prefix(12))… 对不上"
        }
        return nil
    }
}

/// 嘴唇模型自己的后台下载会话；和主模型互不抢 identifier，也不碰主模型落盘逻辑。
final class LipModelDownload: NSObject, URLSessionDownloadDelegate {
    static let shared = LipModelDownload()
    static let identifier = "voice.model.lip"

    var onProgress: ((Int64, Int64) -> Void)?
    var onFinish: ((Result<(url: URL, bytes: Int64), Error>) -> Void)?

    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var pendingCompletion: (() -> Void)?

    private override init() { super.init() }

    private func log(_ text: String) {
        DispatchQueue.main.async { VoiceJournal.line(text) }
    }

    @discardableResult
    func attach() -> URLSession {
        if let s = session { return s }
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        cfg.timeoutIntervalForResource = 3600
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session = s
        log("LipModelDownload session 已建（" + Self.identifier + "）")
        return s
    }

    func start(url: URL) {
        liveDownloadTask { [weak self] live in
            guard let self = self else { return }
            if let t = live {
                self.log("嘴唇模型已有在跑的任务，接手：\(t.countOfBytesReceived) B")
                self.task = t
                if t.state == .suspended { t.resume() }
                return
            }
            let s = self.attach()
            let t = s.downloadTask(with: url)
            t.resume()
            self.task = t
        }
    }

    func liveDownloadTask(_ body: @escaping (URLSessionDownloadTask?) -> Void) {
        attach().getAllTasks { tasks in
            let live = tasks.compactMap { $0 as? URLSessionDownloadTask }
                .first { $0.state == .running || $0.state == .suspended }
            DispatchQueue.main.async { body(live) }
        }
    }

    func takeOver(_ completionHandler: @escaping () -> Void) {
        pendingCompletion = completionHandler
        attach()
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            let done = self.pendingCompletion
            self.pendingCompletion = nil
            done?()
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let destDir = ModelManager.modelDirectory()
        do {
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let dest = destDir.appendingPathComponent(LipModelSpec.partialName)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: location, to: dest)
            try? FileManager.default.removeItem(at: location)
            let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
            let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            onFinish?(.success((url: dest, bytes: bytes)))
        } catch {
            onFinish?(.failure(error))
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let err = error {
            let ns = err as NSError
            log("嘴唇模型下载中断 domain=\(ns.domain) code=\(ns.code) \(err.localizedDescription)")
            onFinish?(.failure(err))
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        onProgress?(totalBytesWritten, totalBytesExpectedToWrite)
    }
}
