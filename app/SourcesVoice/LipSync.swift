import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Vision
import AudioToolbox

/// 离线改嘴：源视频画面按源时间轴逐帧重编码（时长/帧时间线不动），
/// 用 Wav2Lip 96 ONNX（CPU）按驱动音频改嘴，驱动音频按源视频长度裁/补后合回画面。
///
/// 最关键的一条约束：**成片时长永远跟源视频画面轨一样**。
/// 驱动音频长了就截到画面长度，短了就末尾补静音；画面时间戳从源轨起点归零，
/// 每帧按源帧间隔原样写时间，不为了迁就音频拉长/剪短画面。
enum LipSync {

    struct Result {
        var outURL: URL
        var frames: Int
        var edited: Int
        var faceMisses: Int
        var sourceVideoSecs: Double
        var outVideoSecs: Double
        var outContainerSecs: Double
        var drivingSecs: Double
        var fittedAudioSecs: Double
        var muxCfg: String
        var bytes: Int64
        var wall: Double
    }

    static func run(video: URL, drivingAudio: URL, modelURL: URL, output: URL,
                    onStage: @escaping (String) -> Void) throws -> Result {
        let t0 = Date()
        let fm = FileManager.default

        let asset = AVURLAsset(url: video)
        guard let vt = asset.tracks(withMediaType: .video).first else {
            throw ChainError.input("\(video.lastPathComponent) 里没有画面轨")
        }
        let videoSecs = secs(vt.timeRange.duration)
        let sourceStart = secs(vt.timeRange.start)
        guard videoSecs > 0.02 else {
            throw ChainError.input(String(format: "源视频画面轨只有 %.3f s，太短了", videoSecs))
        }
        let natural = vt.naturalSize
        let rawW = Int(natural.width.rounded())
        let rawH = Int(natural.height.rounded())
        guard rawW > 0, rawH > 0 else {
            throw ChainError.input("源视频画面尺寸读不出来（\(natural.width)×\(natural.height)）")
        }
        let transform = vt.preferredTransform
        guard let rotation = rotationMode(transform) else {
            throw ChainError.input(String(format: "这个视频的旋转/镜像方向不是常见的 0/90/180/270 度"
                                                + "（a=%.4f b=%.4f c=%.4f d=%.4f），"
                                                + "先用别的软件另存成普通方向的视频再改嘴",
                                           Double(transform.a), Double(transform.b),
                                           Double(transform.c), Double(transform.d)))
        }
        let renderW = rotation.swapsAxes ? rawH : rawW
        let renderH = rotation.swapsAxes ? rawW : rawH
        guard renderW % 2 == 0, renderH % 2 == 0 else {
            throw ChainError.input("源视频画面 \(renderW)×\(renderH) 有奇数边，H.264 编码器不收；先转成偶数尺寸")
        }
        onStage(String(format: "读源视频：%.2f s／%d×%d%@",
                       videoSecs, renderW, renderH, rotation == .none ? "" : "（已按旋转方向摆正）"))
        VoiceJournal.line(String(format: "改嘴开始：源视频 %.2f s（起点 %.3f s／%d×%d／%@）",
                                 videoSecs, sourceStart, renderW, renderH, rotation.label))

        // 驱动音频可能是普通音频文件，也可能直接指回源视频（用原声）：视频容器走音轨解出，
        // 音频文件走原来的 loadWAV16K。视频页没有处理前语速设定，这里整条读进来后统一
        // 用 WSOLA 拉到源视频长度（只改时长、音高不动），避免驱动比视频长时把尾巴截掉。
        let drivingAsset = AVURLAsset(url: drivingAudio)
        let rawLoaded: [Float]
        if drivingAsset.tracks(withMediaType: .video).first != nil {
            rawLoaded = try VideoClip.extractAudio(drivingAudio,
                                                   say: { VoiceJournal.line("改嘴驱动音轨：" + $0) })
        } else {
            rawLoaded = try AudioProcessor.loadWAV16K(drivingAudio)
        }
        guard !rawLoaded.isEmpty else {
            throw ChainError.input("\(drivingAudio.lastPathComponent) 解出来是空音频")
        }
        let videoFrames = Int((videoSecs * Double(AudioProcessor.sampleRate)).rounded())
        guard videoFrames > 0 else {
            throw ChainError.input("源视频太短，算不出音频样本数")
        }
        // 成片音轨比画面轨短 0.1 s：AAC 编码尾帧可能带几十毫秒补齐，
        // 留出这 0.1 s 才不会把容器时长顶到源视频时长之外。
        let audioTarget = videoFrames > 1600 ? videoFrames - 1600 : videoFrames
        let drivingSourceSecs = Double(rawLoaded.count) / Double(AudioProcessor.sampleRate)
        let fitRate = Double(rawLoaded.count) / Double(max(1, audioTarget))
        var fitted = rawLoaded
        if rawLoaded.count != audioTarget {
            if fitRate > 0.05 && fitRate < 20 {
                fitted = PostProcessor.timeStretch(rawLoaded, rate: fitRate)
            }
            if fitted.count > audioTarget {
                fitted.removeLast(fitted.count - audioTarget)
            } else if fitted.count < audioTarget {
                fitted.append(contentsOf: [Float](repeating: 0, count: audioTarget - fitted.count))
            }
        }
        let driving = fitted
        let fittedSecs = Double(driving.count) / Double(AudioProcessor.sampleRate)
        onStage(String(format: "驱动音频：%.2f s → 对齐源视频 %.2f s（倍率 %.4f×，音高不变）",
                       drivingSourceSecs, fittedSecs, fitRate))
        VoiceJournal.line(String(format: "改嘴驱动音频 %@：%.2f s → 自动对齐源视频 %.2f s（倍率 %.4f×，音高不变）",
                                 drivingAudio.lastPathComponent, drivingSourceSecs, fittedSecs, fitRate))

        onStage("算 Wav2Lip mel…")
        let mel = Wav2LipMel.mel(driving)
        let melFrames = mel.count / Wav2LipMel.nMels
        guard melFrames > 0 else {
            throw ChainError.input("驱动音频算不出 mel 帧")
        }

        let tmpDir = fm.temporaryDirectory
        let tag = UUID().uuidString
        let renderURL = tmpDir.appendingPathComponent("lip_render_\(tag).mp4")
        let wavURL = tmpDir.appendingPathComponent("lip_audio_\(tag).wav")
        defer {
            try? fm.removeItem(at: renderURL)
            try? fm.removeItem(at: wavURL)
        }

        do {
            try? fm.removeItem(at: output)
            try writeFittedWAV(driving: driving, targetFrames: audioTarget, to: wavURL)
            onStage("加载嘴唇模型（约 145 MB）…")
            let runtime = try OrtRuntime(intraThreads: 4)
            let graph = try runtime.graph(at: modelURL)
            defer { graph.close() }
            guard graph.takes("mel"), graph.takes("vid") else {
                throw ChainError.input("嘴唇模型输入名不对：\(graph.inputNames.joined(separator: ","))")
            }
            let outName = graph.outputNames.contains("gen") ? "gen" : (graph.outputNames.first ?? "")
            guard !outName.isEmpty else {
                throw ChainError.input("嘴唇模型没有输出")
            }

            let rendered = try renderVideo(asset: asset, videoTrack: vt,
                                           videoSecs: videoSecs, rotation: rotation,
                                           renderW: renderW, renderH: renderH,
                                           renderURL: renderURL,
                                           graph: graph, outName: outName,
                                           mel: mel, melFrames: melFrames,
                                           audioEnd: fittedSecs,
                                           onStage: onStage)
            graph.close()
            onStage(String(format: "画面改完：%d 帧／改嘴 %d 帧／人脸漏检 %d 次｜开始合音轨…",
                           rendered.frames, rendered.edited, rendered.misses))

            var lastErr: Error?
            var muxRes: VideoClip.MuxResult?
            var chosenOut = output
            for cfg in VideoClip.candidates {
                let outURL = output.deletingPathExtension().appendingPathExtension(cfg.ext)
                do {
                    let r = try VideoClip.mux(video: renderURL, audioWav: wavURL, out: outURL,
                                              cfg: cfg, say: { txt in
                        VoiceJournal.line("改嘴合轨：" + txt)
                        onStage("合轨：" + txt)
                    })
                    muxRes = r
                    chosenOut = outURL
                    lastErr = nil
                    break
                } catch {
                    lastErr = error
                    VoiceJournal.line("改嘴合轨失败［\(cfg.name)］：\(error.localizedDescription)")
                    try? fm.removeItem(at: outURL)
                }
            }
            guard let mux = muxRes else {
                throw lastErr ?? ChainError.input("所有合轨口径都失败")
            }
            // 没选中的扩展名清掉，免得界面误拿旧文件
            for ext in ["mp4", "mov"] {
                let u = output.deletingPathExtension().appendingPathExtension(ext)
                if u != chosenOut { try? fm.removeItem(at: u) }
            }

            let outProbe = VideoClip.probe(chosenOut)
            if let ot = AVURLAsset(url: chosenOut).tracks(withMediaType: .video).first {
                let t = ot.preferredTransform
                VoiceJournal.line(String(format: "改嘴成片方向：%d×%d／a=%.4f b=%.4f c=%.4f d=%.4f",
                                         Int(ot.naturalSize.width.rounded()),
                                         Int(ot.naturalSize.height.rounded()),
                                         Double(t.a), Double(t.b), Double(t.c), Double(t.d)))
            }
            let bytes = ((try? fm.attributesOfItem(atPath: chosenOut.path))?[.size] as? NSNumber)?.int64Value ?? 0
            let wall = Date().timeIntervalSince(t0)
            let res = Result(outURL: chosenOut,
                             frames: rendered.frames,
                             edited: rendered.edited,
                             faceMisses: rendered.misses,
                             sourceVideoSecs: videoSecs,
                             outVideoSecs: outProbe.videoSecs,
                             outContainerSecs: outProbe.containerSecs,
                             drivingSecs: drivingSourceSecs,
                             fittedAudioSecs: fittedSecs,
                             muxCfg: mux.cfgName,
                             bytes: bytes,
                             wall: wall)
            VoiceJournal.line(String(format: "改嘴完成：源视频 %.2f s → 成片画面 %.2f s／容器 %.2f s／音轨 %.2f s｜驱动 %.2f s→合轨音轨 %.2f s｜%d 帧（改嘴 %d／漏检 %d）｜%@｜%.1f MB｜%.1f s",
                                     videoSecs, outProbe.videoSecs, outProbe.containerSecs,
                                     outProbe.audioSecs, drivingSourceSecs, fittedSecs,
                                     rendered.frames, rendered.edited, rendered.misses,
                                     mux.cfgName, Double(bytes) / 1_048_576, wall))
            return res
        } catch {
            try? fm.removeItem(at: output)
            try? fm.removeItem(at: output.deletingPathExtension().appendingPathExtension("mov"))
            try? fm.removeItem(at: renderURL)
            try? fm.removeItem(at: wavURL)
            throw error
        }
    }

    private static func writeFittedWAV(driving: [Float], targetFrames: Int, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let w = try AudioProcessor.WAVWriter(url: url)
        let take = min(driving.count, targetFrames)
        if take > 0 {
            try w.append(Array(driving[0..<take]))
        }
        var left = targetFrames - take
        while left > 0 {
            let n = min(left, 160_000)
            try w.append([Float](repeating: 0, count: n))
            left -= n
        }
        try w.finish()
    }

    private static func secs(_ t: CMTime) -> Double {
        let s = CMTimeGetSeconds(t)
        return s.isFinite ? s : 0
    }

    private static func rotationMode(_ t: CGAffineTransform) -> VideoRotation? {
        let a = t.a, b = t.b, c = t.c, d = t.d
        // 相册导出有时会在方向矩阵里带上缩放，两列各自归一化后按方向认。
        let k1 = sqrt(a * a + b * b), k2 = sqrt(c * c + d * d)
        guard k1 > 1e-6, k2 > 1e-6 else { return nil }
        let na = a / k1, nb = b / k1, nc = c / k2, nd = d / k2
        let eps: CGFloat = 0.02
        func near(_ x: CGFloat, _ v: CGFloat) -> Bool { abs(x - v) <= eps }
        // 返回类型是 Optional：这里写 .none 会被当成 nil，必须显式写 VideoRotation.none
        if near(na, 1) && near(nb, 0) && near(nc, 0) && near(nd, 1) { return VideoRotation.none }
        if near(na, 0) && near(nb, 1) && near(nc, -1) && near(nd, 0) { return .cw90 }
        if near(na, 0) && near(nb, -1) && near(nc, 1) && near(nd, 0) { return .ccw90 }
        if near(na, -1) && near(nb, 0) && near(nc, 0) && near(nd, -1) { return .half }
        if near(na, -1) && near(nb, 0) && near(nc, 0) && near(nd, 1) { return .mirror }
        if near(na, 1) && near(nb, 0) && near(nc, 0) && near(nd, -1) { return .mirrorHalf }
        if near(na, 0) && near(nb, 1) && near(nc, 1) && near(nd, 0) { return .mirrorCW90 }
        if near(na, 0) && near(nb, -1) && near(nc, -1) && near(nd, 0) { return .mirrorCCW90 }
        return nil
    }

    private static func renderVideo(asset: AVURLAsset, videoTrack vt: AVAssetTrack,
                                    videoSecs: Double,
                                    rotation: VideoRotation,
                                    renderW: Int, renderH: Int,
                                    renderURL: URL,
                                    graph: OrtGraph, outName: String,
                                    mel: [Float], melFrames: Int,
                                    audioEnd: Double,
                                    onStage: @escaping (String) -> Void) throws -> (frames: Int, edited: Int, misses: Int) {
        let fm = FileManager.default
        try? fm.removeItem(at: renderURL)
        guard let reader = try? AVAssetReader(asset: asset) else {
            throw ChainError.input("读源视频画面的 AVAssetReader 建不起来")
        }
        let readSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        guard let vOut0 = try? AVAssetReaderTrackOutput(track: vt, outputSettings: readSettings) else {
            throw ChainError.input("画面解码输出建不出来")
        }
        let vOut = vOut0
        reader.add(vOut)

        guard let writer = try? AVAssetWriter(outputURL: renderURL, fileType: .mp4) else {
            throw ChainError.input("画面编码器建不起来（\(renderURL.lastPathComponent)）")
        }
        let bitrate = max(1_500_000, min(12_000_000, renderW * renderH * 3))
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoMaxKeyFrameIntervalKey: 60,
        ]
        let encSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: renderW,
            AVVideoHeightKey: renderH,
            AVVideoCompressionPropertiesKey: compression,
        ]
        let vin = AVAssetWriterInput(mediaType: .video, outputSettings: encSettings)
        vin.expectsMediaDataInRealTime = false
        guard writer.canAdd(vin) else {
            throw ChainError.input("H.264 编码器不收 \(renderW)×\(renderH) 这条画面")
        }
        writer.add(vin)
        do {
            try writer.startWriting()
        } catch {
            throw ChainError.input("画面编码 startWriting 失败：\(error.localizedDescription)")
        }
        writer.startSession(atSourceTime: .zero)

        guard reader.startReading() else {
            writer.cancelWriting()
            throw ChainError.input("源视频画面 startReading 失败：\(reader.error?.localizedDescription ?? "-")")
        }

        let frameWriter = LipFrameWriter(writer: writer, input: vin,
                                         renderW: renderW, renderH: renderH,
                                         rotation: rotation,
                                         mel: mel, melFrames: melFrames,
                                         audioEnd: audioEnd,
                                         graph: graph, outName: outName)
        var basePTS: CMTime?
        var pending: (sb: CMSampleBuffer, rel: Double)?
        var emitted = 0
        do {
            while true {
                guard let sb = vOut.copyNextSampleBuffer() else { break }
                let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                if basePTS == nil { basePTS = pts }
                let rel = max(0.0, secs(pts) - secs(basePTS!))
                if let p = pending {
                    let dur = rel - p.rel
                    if dur <= 1e-6 { continue }
                    try autoreleasepool {
                        try frameWriter.emit(p.sb, rel: p.rel, duration: dur)
                    }
                    emitted += 1
                    if emitted % 15 == 0 {
                        onStage(String(format: "改嘴中 %d 帧：%.1f / %.1f s（改嘴 %d／漏检 %d）",
                                       emitted, p.rel, videoSecs, frameWriter.edited,
                                       frameWriter.tracker.misses))
                    }
                }
                pending = (sb, rel)
            }
            guard reader.status.rawValue != 4 else {
                throw ChainError.input("源画面解到一半报错：\(reader.error?.localizedDescription ?? "-")")
            }
            guard let p = pending else {
                throw ChainError.input("源视频没有解出任何画面")
            }
            let lastDur = max(videoSecs - p.rel, 1.0 / 600.0)
            try autoreleasepool {
                try frameWriter.emit(p.sb, rel: p.rel, duration: lastDur)
            }
            emitted += 1
            guard frameWriter.tracker.foundOnce else {
                throw ChainError.input("整条视频没找到人脸，改不了嘴")
            }
        } catch {
            if reader.status.rawValue == 1 { reader.cancelReading() }
            if writer.status.rawValue == 1 { writer.cancelWriting() }
            throw error
        }
        if reader.status.rawValue == 1 { reader.cancelReading() }
        vin.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status.rawValue == 2 else {
            let ns = writer.error as NSError?
            let detail = ns.map { "\($0.domain)#\($0.code)｜\($0.localizedDescription)" } ?? "无 error"
            throw ChainError.input("画面编码没收尾：\(detail)")
        }
        onStage(String(format: "画面编码完成：%d 帧", emitted))
        return (emitted, frameWriter.edited, frameWriter.tracker.misses)
    }
}

private enum VideoRotation {
    case none, cw90, ccw90, half
    case mirror, mirrorHalf, mirrorCW90, mirrorCCW90

    var swapsAxes: Bool {
        switch self {
        case .cw90, .ccw90, .mirrorCW90, .mirrorCCW90: return true
        case .none, .half, .mirror, .mirrorHalf: return false
        }
    }

    var degrees: Int {
        switch self {
        case .none, .mirror: return 0
        case .cw90, .mirrorCW90: return 90
        case .half, .mirrorHalf: return 180
        case .ccw90, .mirrorCCW90: return 270
        }
    }

    var label: String {
        switch self {
        case .none: return "0°"
        case .cw90: return "90°"
        case .ccw90: return "270°"
        case .half: return "180°"
        case .mirror: return "0°+镜像"
        case .mirrorHalf: return "180°+镜像"
        case .mirrorCW90: return "90°+镜像"
        case .mirrorCCW90: return "270°+镜像"
        }
    }
}

private final class LipFaceTracker {
    private let request = VNDetectFaceRectanglesRequest()
    private var lastBox: CGRect?
    private(set) var foundOnce = false
    private(set) var misses = 0

    func box(for pb: CVPixelBuffer, frameIndex: Int, relTime: Double, needDetect: Bool) -> CGRect? {
        if !needDetect { return lastBox }
        let shouldDetect = lastBox == nil || !foundOnce || frameIndex % 8 == 0
        if !shouldDetect { return lastBox }

        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            misses += 1
            return lastBox
        }
        let results = request.results ?? []
        var best: CGRect?
        var bestArea: CGFloat = 0
        for obs in results {
            let bb = obs.boundingBox
            let area = bb.width * bb.height
            if area > bestArea {
                bestArea = area
                best = bb
            }
        }
        guard let bb = best else {
            misses += 1
            return lastBox
        }
        let w = CGFloat(CVPixelBufferGetWidth(pb))
        let h = CGFloat(CVPixelBufferGetHeight(pb))
        guard w > 2, h > 2 else { return lastBox }
        let bw0 = bb.width * w
        let bh0 = bb.height * h
        // Vision bbox 原点在左下；像素缓冲原点在左上。底边多给 10% 把下巴/嘴包全，左右各 5%。
        let px0 = bb.minX * w - bw0 * 0.05
        let px1 = bb.maxX * w + bw0 * 0.05
        let py0 = (1.0 - bb.maxY) * h
        let py1 = (1.0 - bb.minY) * h + bh0 * 0.10
        let x0 = max(0, min(w - 1, px0))
        let x1 = max(x0 + 1, min(w, px1))
        let y0 = max(0, min(h - 1, py0))
        let y1 = max(y0 + 1, min(h, py1))
        let box = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        guard box.width >= 8, box.height >= 8 else {
            misses += 1
            return lastBox
        }
        if let prev = lastBox {
            let dx = box.midX - prev.midX
            let dy = box.midY - prev.midY
            let jump = hypot(dx, dy) / max(1.0, max(prev.width, prev.height))
            if jump > 0.6 {
                lastBox = box
            } else {
                let a: CGFloat = 0.35
                let nx = prev.minX + (box.minX - prev.minX) * a
                let ny = prev.minY + (box.minY - prev.minY) * a
                let nw = prev.width + (box.width - prev.width) * a
                let nh = prev.height + (box.height - prev.height) * a
                lastBox = CGRect(x: nx, y: ny, width: nw, height: nh)
            }
        } else {
            lastBox = box
        }
        foundOnce = true
        return lastBox
    }
}

private final class LipFrameWriter {
    let tracker = LipFaceTracker()
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let renderW: Int
    private let renderH: Int
    private let rotation: VideoRotation
    private let mel: [Float]
    private let melFrames: Int
    private let audioEnd: Double
    private let graph: OrtGraph
    private let outName: String

    private var vidInput = [Float](repeating: 0, count: 6 * 96 * 96)
    private var melInput = [Float](repeating: 0, count: Wav2LipMel.nMels * 16)
    private(set) var frames = 0
    private(set) var edited = 0
    private let outTimescale: CMTimeScale = 60000

    init(writer: AVAssetWriter, input: AVAssetWriterInput,
         renderW: Int, renderH: Int, rotation: VideoRotation,
         mel: [Float], melFrames: Int, audioEnd: Double,
         graph: OrtGraph, outName: String) {
        self.writer = writer
        self.input = input
        self.renderW = renderW
        self.renderH = renderH
        self.rotation = rotation
        self.mel = mel
        self.melFrames = melFrames
        self.audioEnd = audioEnd
        self.graph = graph
        self.outName = outName
    }

    func emit(_ sb: CMSampleBuffer, rel: Double, duration: Double) throws {
        guard let srcPB = CMSampleBufferGetImageBuffer(sb) else {
            throw ChainError.input("源视频第 \(frames + 1) 帧没有像素缓冲")
        }
        // 统一拷进自己建的 IOSurface 缓冲：有些机型的 VideoToolbox 编码器拒收裸
        // CVPixelBufferCreate 出来的画面（第 1 帧 append 就报 The operation could not be completed）。
        let pb = try rotate(srcPB)
        guard CVPixelBufferGetWidth(pb) == renderW, CVPixelBufferGetHeight(pb) == renderH else {
            throw ChainError.input("画面尺寸变了：第 \(frames + 1) 帧是 \(CVPixelBufferGetWidth(pb))×\(CVPixelBufferGetHeight(pb))，期望 \(renderW)×\(renderH)")
        }

        let inAudio = rel < audioEnd - 0.0001
        let needDetect = inAudio || !tracker.foundOnce
        let box = tracker.box(for: pb, frameIndex: frames, relTime: rel, needDetect: needDetect)
        if let box = box {
            if inAudio {
                try rewrite(pb: pb, box: box, rel: rel)
                edited += 1
            }
        } else if !tracker.foundOnce && rel > 3.0 {
            throw ChainError.input("视频前 3 秒没找到人脸（画面里得有一张认得出来的正脸才能改嘴）")
        }

        try append(pb: pb, pts: rel, duration: duration)
        frames += 1
    }

    private func rewrite(pb: CVPixelBuffer, box: CGRect, rel: Double) throws {
        try fillModelInput(pb: pb, box: box)
        let startFrame = Int(rel * 80.0)
        melInput = Wav2LipMel.chunk(mel: mel, frames: melFrames, startFrame: startFrame)
        let feeds = [
            OrtNamedFeed(name: "mel", value: .f32(dims: [1, 1, Wav2LipMel.nMels, 16], data: melInput)),
            OrtNamedFeed(name: "vid", value: .f32(dims: [1, 6, 96, 96], data: vidInput)),
        ]
        let outs = try graph.run(feeds, wants: [outName])
        guard let t = outs.first else {
            throw ChainError.shape("Wav2Lip 没有输出")
        }
        guard case .f32(_, let data) = t, data.count >= 3 * 96 * 96 else {
            throw ChainError.shape("Wav2Lip 输出形状不对：\(t.dims)")
        }
        try composite(gen: data, pb: pb, box: box)
    }

    private func fillModelInput(pb: CVPixelBuffer, box: CGRect) throws {
        let pw = CVPixelBufferGetWidth(pb)
        let ph = CVPixelBufferGetHeight(pb)
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else {
            throw ChainError.input("拿不到画面基址")
        }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let px = base.assumingMemoryBound(to: UInt8.self)
        let inv255: Float = 1.0 / 255.0
        let plane = 96 * 96

        func pixel(_ x: Int, _ y: Int) -> (Float, Float, Float) {
            let off = y * bpr + x * 4
            return (Float(px[off]) * inv255, Float(px[off + 1]) * inv255, Float(px[off + 2]) * inv255)
        }

        let bx0 = Float(box.minX)
        let by0 = Float(box.minY)
        let sxStep = Float(box.width) / 96.0
        let syStep = Float(box.height) / 96.0

        for sy in 0..<96 {
            let fy = by0 + (Float(sy) + 0.5) * syStep - 0.5
            let y0f = floor(fy)
            let ty = fy - y0f
            var y0 = Int(y0f)
            var y1 = y0 + 1
            y0 = max(0, min(ph - 1, y0))
            y1 = max(0, min(ph - 1, y1))
            let maskedRow = sy >= 48
            for sx in 0..<96 {
                let fx = bx0 + (Float(sx) + 0.5) * sxStep - 0.5
                let x0f = floor(fx)
                let tx = fx - x0f
                var x0 = Int(x0f)
                var x1 = x0 + 1
                x0 = max(0, min(pw - 1, x0))
                x1 = max(0, min(pw - 1, x1))
                let p00 = pixel(x0, y0)
                let p10 = pixel(x1, y0)
                let p01 = pixel(x0, y1)
                let p11 = pixel(x1, y1)
                let w00 = (1.0 - tx) * (1.0 - ty)
                let w10 = tx * (1.0 - ty)
                let w01 = (1.0 - tx) * ty
                let w11 = tx * ty
                let b = p00.0 * w00 + p10.0 * w10 + p01.0 * w01 + p11.0 * w11
                let g = p00.1 * w00 + p10.1 * w10 + p01.1 * w01 + p11.1 * w11
                let r = p00.2 * w00 + p10.2 * w10 + p01.2 * w01 + p11.2 * w11
                let idx = sy * 96 + sx
                if maskedRow {
                    // 下半张脸（嘴和下巴）在 masked 输入里清零，交给模型按音频补
                    vidInput[idx] = 0
                    vidInput[plane + idx] = 0
                    vidInput[2 * plane + idx] = 0
                } else {
                    vidInput[idx] = b
                    vidInput[plane + idx] = g
                    vidInput[2 * plane + idx] = r
                }
                vidInput[3 * plane + idx] = b
                vidInput[4 * plane + idx] = g
                vidInput[5 * plane + idx] = r
            }
        }
    }

    private func composite(gen: [Float], pb: CVPixelBuffer, box: CGRect) throws {
        let pw = CVPixelBufferGetWidth(pb)
        let ph = CVPixelBufferGetHeight(pb)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else {
            throw ChainError.input("合成时拿不到画面基址")
        }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let px = base.assumingMemoryBound(to: UInt8.self)
        let plane = 96 * 96
        let xStart = max(0, Int(floor(box.minX)))
        let xEnd = min(pw, Int(ceil(box.maxX)))
        let yStart = max(0, Int(floor(box.minY)))
        let yEnd = min(ph, Int(ceil(box.maxY)))
        guard xStart < xEnd, yStart < yEnd else { return }
        let bx0 = Float(box.minX)
        let by0 = Float(box.minY)
        let invW = 96.0 / Float(box.width)
        let invH = 96.0 / Float(box.height)

        for y in yStart..<yEnd {
            let v = (Float(y) + 0.5 - by0) * invH - 0.5
            if v <= 42.0 { continue }
            let alpha = max(0.0, min(1.0, (v - 42.0) / 8.0))
            let vc = max(0.0, min(95.0, v))
            let y0 = Int(vc)
            let y1 = min(95, y0 + 1)
            let ty = vc - Float(y0)
            let iy00 = y0 * 96
            let iy10 = y1 * 96
            for x in xStart..<xEnd {
                let u = (Float(x) + 0.5 - bx0) * invW - 0.5
                let uc = max(0.0, min(95.0, u))
                let x0 = Int(uc)
                let x1 = min(95, x0 + 1)
                let tx = uc - Float(x0)
                let i00 = iy00 + x0
                let i10 = iy00 + x1
                let i01 = iy10 + x0
                let i11 = iy10 + x1
                let w00 = (1.0 - tx) * (1.0 - ty)
                let w10 = tx * (1.0 - ty)
                let w01 = (1.0 - tx) * ty
                let w11 = tx * ty
                var gb = gen[i00] * w00 + gen[i10] * w10 + gen[i01] * w01 + gen[i11] * w11
                var gg = gen[plane + i00] * w00 + gen[plane + i10] * w10 + gen[plane + i01] * w01 + gen[plane + i11] * w11
                var gr = gen[2 * plane + i00] * w00 + gen[2 * plane + i10] * w10 + gen[2 * plane + i01] * w01 + gen[2 * plane + i11] * w11
                gb = max(0, min(1, gb)) * 255.0
                gg = max(0, min(1, gg)) * 255.0
                gr = max(0, min(1, gr)) * 255.0
                let off = y * bpr + x * 4
                let ob = Float(px[off])
                let og = Float(px[off + 1])
                let or = Float(px[off + 2])
                let nb = ob + (gb - ob) * alpha
                let ng = og + (gg - og) * alpha
                let nr = or + (gr - or) * alpha
                px[off] = UInt8(max(0, min(255, Int(nb.rounded()))))
                px[off + 1] = UInt8(max(0, min(255, Int(ng.rounded()))))
                px[off + 2] = UInt8(max(0, min(255, Int(nr.rounded()))))
            }
        }
    }

    private func append(pb: CVPixelBuffer, pts: Double, duration: Double) throws {
        var spins = 0
        while !input.isReadyForMoreMediaData {
            guard writer.status.rawValue == 1 else {
                throw ChainError.input("画面编码器已停：status=\(writer.status.rawValue)｜\(writer.error?.localizedDescription ?? "-")")
            }
            spins += 1
            if spins > 6000 {
                throw ChainError.input("画面编码队列 30 秒不收第 \(frames + 1) 帧")
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        guard writer.status.rawValue == 1 else {
            throw ChainError.input("画面编码器已停：status=\(writer.status.rawValue)｜\(writer.error?.localizedDescription ?? "-")")
        }
        var fmt: CMFormatDescription?
        let rc1 = CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                              imageBuffer: pb,
                                                              formatDescriptionOut: &fmt)
        guard rc1 == 0, let fd = fmt else {
            throw ChainError.input("建画面帧格式描述失败 rc=\(rc1)")
        }
        var timing = CMSampleTimingInfo(
            duration: CMTimeMakeWithSeconds(max(duration, 1.0 / 600.0), preferredTimescale: outTimescale),
            presentationTimeStamp: CMTimeMakeWithSeconds(pts, preferredTimescale: outTimescale),
            decodeTimeStamp: .invalid)
        var outSB: CMSampleBuffer?
        let rc2 = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                          imageBuffer: pb,
                                                          formatDescription: fd,
                                                          sampleTiming: &timing,
                                                          sampleBufferOut: &outSB)
        guard rc2 == 0, let sb = outSB else {
            throw ChainError.input("建画面 sample buffer 失败 rc=\(rc2)")
        }
        guard input.append(sb) else {
            let ns = writer.error as NSError?
            let detail = ns.map { "\($0.domain)#\($0.code)｜\($0.localizedDescription)" } ?? "-"
            throw ChainError.input("画面编码器拒收第 \(frames + 1) 帧：\(detail)（\(renderW)×\(renderH) BGRA）")
        }
    }

    private func rotate(_ src: CVPixelBuffer) throws -> CVPixelBuffer {
        guard CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_32BGRA else {
            throw ChainError.input("画面解码格式不是 BGRA（\(CVPixelBufferGetPixelFormatType(src))）")
        }
        let sw = CVPixelBufferGetWidth(src)
        let sh = CVPixelBufferGetHeight(src)
        let dw = rotation.swapsAxes ? sh : sw
        let dh = rotation.swapsAxes ? sw : sh
        var dst: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: dw,
            kCVPixelBufferHeightKey as String: dh,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let rc = CVPixelBufferCreate(kCFAllocatorDefault, dw, dh,
                                     kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dst)
        guard rc == 0, let out = dst else {
            throw ChainError.input("建画面缓冲失败 rc=\(rc)")
        }
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(out, [])
        defer {
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
            CVPixelBufferUnlockBaseAddress(out, [])
        }
        guard let sBase = CVPixelBufferGetBaseAddress(src),
              let dBase = CVPixelBufferGetBaseAddress(out) else {
            throw ChainError.input("旋转画面拿不到基址")
        }
        let sStride = CVPixelBufferGetBytesPerRow(src) / 4
        let dStride = CVPixelBufferGetBytesPerRow(out) / 4
        let sp = sBase.assumingMemoryBound(to: UInt32.self)
        let dp = dBase.assumingMemoryBound(to: UInt32.self)
        for y in 0..<sh {
            let srow = y * sStride
            switch rotation {
            case .none:
                for x in 0..<sw { dp[y * dStride + x] = sp[srow + x] }
            case .cw90:
                let dx = sh - 1 - y
                for x in 0..<sw {
                    dp[x * dStride + dx] = sp[srow + x]
                }
            case .ccw90:
                for x in 0..<sw {
                    dp[(sw - 1 - x) * dStride + y] = sp[srow + x]
                }
            case .half:
                let dy = sh - 1 - y
                let drow = dy * dStride
                for x in 0..<sw {
                    dp[drow + (sw - 1 - x)] = sp[srow + x]
                }
            case .mirror:
                for x in 0..<sw {
                    dp[y * dStride + (sw - 1 - x)] = sp[srow + x]
                }
            case .mirrorHalf:
                let dy = sh - 1 - y
                let drow = dy * dStride
                for x in 0..<sw {
                    dp[drow + x] = sp[srow + x]
                }
            case .mirrorCW90:
                for x in 0..<sw {
                    dp[x * dStride + y] = sp[srow + x]
                }
            case .mirrorCCW90:
                let dx = sh - 1 - y
                let dy = sw - 1
                for x in 0..<sw {
                    dp[(dy - x) * dStride + dx] = sp[srow + x]
                }
            }
        }
        return out
    }
}
