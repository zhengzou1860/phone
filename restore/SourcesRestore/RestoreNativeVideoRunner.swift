import Foundation
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import VideoToolbox

@available(iOS 26.0, *)
enum RestoreNativeVideoRunner {
    private static let requestedScaleFactor = 2

    static func restore(
        from url: URL,
        outputWidth: Int,
        outputHeight: Int,
        faceModelURL: URL? = nil,
        denoise: Double = 0,
        sharpen: Double = 0,
        color: Double = 0,
        progress: @escaping @Sendable (Double, String) async -> Void,
        onStarted: @escaping @Sendable (@escaping @Sendable () -> Void) async -> Void
    ) async throws -> URL {
        let state = CancellationState()
        do {
            return try await withTaskCancellationHandler {
                try await run(
                    from: url,
                    outputWidth: outputWidth,
                    outputHeight: outputHeight,
                    faceModelURL: faceModelURL,
                    denoise: denoise,
                    sharpen: sharpen,
                    color: color,
                    progress: progress,
                    onStarted: onStarted,
                    state: state
                )
            } onCancel: {
                state.cancel()
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                RestoreJournal.line("系统 AI 视频超分已停止")
            } else {
                RestoreJournal.line("系统 AI 视频超分失败：\(error.localizedDescription)")
            }
            throw error
        }
    }

    private static func run(
        from url: URL,
        outputWidth: Int,
        outputHeight: Int,
        faceModelURL: URL?,
        denoise: Double,
        sharpen: Double,
        color: Double,
        progress: @escaping @Sendable (Double, String) async -> Void,
        onStarted: @escaping @Sendable (@escaping @Sendable () -> Void) async -> Void,
        state: CancellationState
    ) async throws -> URL {
        try Task.checkCancellation()
        guard outputWidth > 0, outputHeight > 0 else {
            throw RestoreError.exportFailed("输出视频尺寸无效")
        }
        await progress(0, "读取视频轨道")
        let asset = AVURLAsset(url: url)
        let geometry: VideoGeometry
        do {
            geometry = try await VideoGeometry.load(url)
        } catch {
            try state.checkCancellation()
            throw exportError("无法读取视频信息", error)
        }
        guard geometry.width > 0, geometry.height > 0 else {
            throw RestoreError.exportFailed("视频画面尺寸无效")
        }
        let videoTracks: [AVAssetTrack]
        let videoTrack: AVAssetTrack
        let audioTracks: [AVAssetTrack]
        let preferredTransform: CGAffineTransform
        do {
            videoTracks = try await asset.loadTracks(withMediaType: .video)
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard let track = videoTracks.first else {
                throw RestoreError.exportFailed("视频里没有可处理的画面")
            }
            videoTrack = track
            preferredTransform = try await videoTrack.load(.preferredTransform)
        } catch {
            try state.checkCancellation()
            throw exportError("无法读取视频或音频轨道", error)
        }
        RestoreJournal.line(String(
            format: "视频轨道变换：旋转 %.1f°，矩阵 (%.3f, %.3f, %.3f, %.3f, %.1f, %.1f)",
            atan2(preferredTransform.b, preferredTransform.a) * 180 / Double.pi,
            preferredTransform.a,
            preferredTransform.b,
            preferredTransform.c,
            preferredTransform.d,
            preferredTransform.tx,
            preferredTransform.ty
        ))
        let probing = makePlan(sourceWidth: geometry.width, sourceHeight: geometry.height)
        let outputSize = CGSize(width: outputWidth, height: outputHeight)
        RestoreJournal.line(
            probing.plan.map {
                "苹果视频超分试探：命中 \(probing.notes.joined(separator: "，"))；选定 \($0.inputWidth)×\($0.inputHeight)@\($0.scaleFactor)×，原生帧 \($0.inputWidth * $0.scaleFactor)×\($0.inputHeight * $0.scaleFactor)，选用像素格式 \(pixelFormatCode(preferredPixelFormat($0.configuration.supportedPixelFormats)))（设备支持 \(describePixelFormats($0.configuration.supportedPixelFormats))）"
            }
                ?? "苹果视频超分试探：无可用配置（\(probing.notes.joined(separator: "，"))）"
        )
        guard probing.plan != nil || faceModelURL != nil else {
            throw RestoreError.inferenceFailed("当前设备不支持苹果视频超分：\(probing.notes.joined(separator: "，"))")
        }
        var configuration = probing.plan?.configuration
        var rotatesInputForProcessing = configuration != nil && geometry.height > geometry.width
        let inputSize = probing.plan.map { (width: $0.inputWidth, height: $0.inputHeight) }
            ?? RestoreMath.evenSize(width: geometry.width, height: geometry.height)
        var inputWidth = inputSize.width
        var inputHeight = inputSize.height
        var nativeScale = max(1, probing.plan?.scaleFactor ?? 1)
        let sourceFormat = configuration.map { preferredPixelFormat($0.supportedPixelFormats) }
            ?? kCVPixelFormatType_32BGRA
        let destinationFormat = sourceFormat
        if let configuration {
            RestoreJournal.line("苹果视频超分：模型已就绪，准备启动会话（可用内存 \(RestoreMath.formatBytes(Int64(RestoreMath.availableMemoryBytes())))）")
            try await prepare(configuration, progress: progress)
            try state.checkCancellation()
        }

        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            RestoreMath.timestampName(prefix: "native_video_\(UUID().uuidString.prefix(8))", ext: "mov")
        )
        try? FileManager.default.removeItem(at: outputURL)
        var completed = false
        defer {
            if !completed { try? FileManager.default.removeItem(at: outputURL) }
        }

        RestoreJournal.line("视频装配：原片 \(geometry.width)×\(geometry.height)，输出 \(outputWidth)×\(outputHeight) · 可用内存 \(RestoreMath.formatBytes(Int64(RestoreMath.availableMemoryBytes())))")
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw exportError("无法创建视频读取器", error)
        }
        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
        )
        guard reader.canAdd(videoOutput) else {
            throw RestoreError.exportFailed("无法读取 BGRA 视频帧")
        }
        reader.add(videoOutput)
        RestoreJournal.line("视频装配 1/5：读取器与画面解码轨道已接入")

        let rawFrameRate = geometry.frameDuration.value > 0
            ? Double(geometry.frameDuration.timescale) / Double(geometry.frameDuration.value)
            : 30
        let frameRate = rawFrameRate.isFinite ? min(120, max(1, rawFrameRate)) : 30
        let bitRate = estimatedBitRate(width: outputWidth, height: outputHeight, frameRate: frameRate)
        RestoreJournal.line("视频装配：写入器规格 HEVC \(outputWidth)×\(outputHeight) · \(Int(frameRate.rounded())) 帧 · 码率 \(RestoreMath.formatBytes(Int64(bitRate / 8)))/秒")
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: outputWidth,
                AVVideoHeightKey: outputHeight,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitRate,
                    AVVideoExpectedSourceFrameRateKey: Int(frameRate.rounded())
                ]
            ]
        )
        videoInput.transform = CGAffineTransform.identity
        guard writer.canAdd(videoInput) else {
            throw RestoreError.exportFailed("无法创建视频输出轨道")
        }
        writer.add(videoInput)
        let videoAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        RestoreJournal.line("视频装配 2/5：写入器与画面输出轨道已接入")

        RestoreJournal.line(
            "视频装配 3/5：\(audioTracks.isEmpty ? "原片没有音频轨道" : "原片音频留到封装阶段合并，避免音画轨道互相等待")"
        )

        state.install(reader: reader, writer: writer)
        await onStarted { state.cancel() }
        try state.checkCancellation()

        var processor: VTFrameProcessor? = configuration == nil ? nil : VTFrameProcessor()
        var sessionStarted = false
        defer {
            if sessionStarted { processor?.endSession() }
            reader.cancelReading()
            if !completed { writer.cancelWriting() }
        }
        RestoreJournal.line("视频装配 4/5：启动写入")
        do {
            try writer.startWriting()
            writer.startSession(atSourceTime: .zero)
            RestoreJournal.line("视频装配 5/5：视频输出写入已启动")
        } catch {
            throw exportError("无法开始写入视频", error)
        }
        if let configuration, let processor {
            do {
                try processor.startSession(configuration: configuration)
                sessionStarted = true
                RestoreJournal.line("苹果视频超分会话已启动（可用内存 \(RestoreMath.formatBytes(Int64(RestoreMath.availableMemoryBytes())))）")
            } catch {
                throw inferenceError("苹果视频超分会话启动失败", error)
            }
        }
        guard reader.startReading() else {
            throw exportError("无法开始读取视频", reader.error)
        }
        RestoreJournal.line(
            configuration == nil
                ? "苹果视频超分不可用（\(probing.notes.joined(separator: "，"))），改用内置增强逐帧处理：原片 \(geometry.width)×\(geometry.height)，输出 \(outputWidth)×\(outputHeight)，音频 \(audioTracks.isEmpty ? "无" : "封装时合并")"
                : "系统 AI 视频超分：原片 \(geometry.width)×\(geometry.height)，原生输入 \(inputWidth)×\(inputHeight)·\(nativeScale)×\(rotatesInputForProcessing ? "（旋转处理）" : "")，输出 \(outputWidth)×\(outputHeight)，音频 \(audioTracks.isEmpty ? "无" : "封装时合并")"
        )
        var facePipeline: (session: RestoreFaceRestorationRunner.Session, spec: RestoreModelSpec)?
        if let faceModelURL, let faceSpec = RestoreModelCatalog.spec(for: .gfpgan) {
            let requiredMemory = RestoreMath.videoFaceRequiredMemoryBytes(
                inputWidth: inputWidth,
                inputHeight: inputHeight,
                nativeOutputWidth: configuration == nil ? inputWidth : inputWidth * nativeScale,
                nativeOutputHeight: configuration == nil ? inputHeight : inputHeight * nativeScale,
                outputWidth: outputWidth,
                outputHeight: outputHeight
            )
            let availableMemory = RestoreMath.availableMemoryBytes()
            RestoreJournal.line("视频人脸补全内存预检：需要 \(RestoreMath.formatBytes(Int64(requiredMemory)))，可用 \(RestoreMath.formatBytes(Int64(availableMemory)))")
            if availableMemory >= requiredMemory {
                let session = RestoreFaceRestorationRunner.Session(modelURL: faceModelURL, spec: faceSpec)
                do {
                    try await session.prepare(detailedLogging: false)
                    facePipeline = (session, faceSpec)
                    RestoreJournal.line("视频人脸补全：GFPGAN 已加载，每帧独立检测；脸型与贴回变换跨帧稳定；融合强度 0.75")
                } catch {
                    try state.checkCancellation()
                    RestoreJournal.line("视频人脸补全模型不可用，继续普通视频处理：\(RestoreInferenceCore.diagnostic(for: error))")
                }
            } else {
                RestoreJournal.line("视频人脸补全内存不足，继续普通视频处理")
            }
        }
        await progress(
            0.08,
            facePipeline == nil
                ? (configuration == nil ? "内置视频增强已启动" : "苹果 AI 视频超分已启动")
                : (configuration == nil ? "内置视频增强与人脸补全已启动" : "苹果 AI 视频超分与人脸补全已启动")
        )

        let context = CIContext(options: [
            .cacheIntermediates: false,
            .workingColorSpace: CGColorSpaceCreateDeviceRGB()
        ])
        let estimatedFrameCount = max(0, geometry.duration) * frameRate
        guard estimatedFrameCount.isFinite, estimatedFrameCount < Double(Int.max) else {
            throw RestoreError.exportFailed("视频时长或帧率无效")
        }
        let estimatedFrames = max(1, Int(estimatedFrameCount.rounded(.up)))
        var previousFrame: VTFrameProcessorFrame?
        var previousOutputFrame: VTFrameProcessorFrame?
        var processedFrames = 0
        var faceRestoredFrames = 0
        var loggedFrameMilestone = false
        var lastFrameAt = Date()

        while reader.status == .reading {
            try state.checkCancellation()
            if let sampleBuffer = videoOutput.copyNextSampleBuffer() {
                let frameStart = Date()
                let presentationTimeStamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                if processedFrames == 0, let decoded = CMSampleBufferGetImageBuffer(sampleBuffer) {
                    RestoreJournal.line("视频首帧解码像素亮度：\(lumaText(meanLumaBGRA(decoded)))")
                }
                var workingImage = try normalizedImage(
                    from: sampleBuffer,
                    geometry: geometry,
                    preferredTransform: preferredTransform,
                    rotatesInputForProcessing: rotatesInputForProcessing
                )
                var nativeOutput: CVPixelBuffer
                var sourceFrame: VTFrameProcessorFrame?
                var outputFrame: VTFrameProcessorFrame?
                if processedFrames == 0 {
                    RestoreJournal.line(
                        configuration == nil
                            ? "视频帧 1：已解码，送入内置增强 \(inputWidth)×\(inputHeight)"
                            : "视频帧 1：已解码，送入苹果超分 \(inputWidth)×\(inputHeight)·\(nativeScale)×·格式 \(pixelFormatCode(sourceFormat))"
                    )
                }
                var usedNative = false
                if let nativeConfig = configuration, let nativeProcessor = processor {
                    let inputBuffer = try renderedBuffer(
                        aspectFit(workingImage, in: CGSize(width: inputWidth, height: inputHeight)),
                        width: inputWidth,
                        height: inputHeight,
                        format: sourceFormat,
                        attributes: nativeConfig.sourcePixelBufferAttributes,
                        context: context
                    )
                    let result = try await process(
                        processor: nativeProcessor,
                        configuration: nativeConfig,
                        scaleFactor: nativeScale,
                        input: inputBuffer,
                        presentationTimeStamp: presentationTimeStamp,
                        previousFrame: previousFrame,
                        previousOutputFrame: previousOutputFrame,
                        destinationFormat: destinationFormat,
                        state: state
                    )
                    nativeOutput = result.output
                    sourceFrame = result.sourceFrame
                    outputFrame = result.outputFrame
                    usedNative = true
                } else {
                    nativeOutput = try enhancedBuffer(
                        aspectFit(workingImage, in: CGSize(width: inputWidth, height: inputHeight)),
                        width: inputWidth,
                        height: inputHeight,
                        denoise: denoise,
                        sharpen: sharpen,
                        color: color,
                        context: context
                    )
                }
                // 有些机型的苹果超分只收半浮点缓冲，CoreImage 渲不进去，输出的就是一帧纯黑。
                // 首帧量一次亮度，黑了就当场关掉超分，这一帧重走内置增强，后面的帧不再碰它。
                if usedNative, processedFrames == 0 {
                    let nativeInputSize = CGSize(width: inputWidth, height: inputHeight)
                    let nativeOutputSize = CGSize(
                        width: CVPixelBufferGetWidth(nativeOutput),
                        height: CVPixelBufferGetHeight(nativeOutput)
                    )
                    let inputLuma = try meanLuma(of: aspectFit(workingImage, in: nativeInputSize), size: nativeInputSize, context: context)
                    let outputLuma = try meanLuma(of: CIImage(cvPixelBuffer: nativeOutput), size: nativeOutputSize, context: context)
                    RestoreJournal.line("苹果超分首帧亮度：喂进去 \(lumaText(inputLuma))，超分出来 \(lumaText(outputLuma))")
                    if outputLuma >= 0, outputLuma < 2, inputLuma > 4 {
                        RestoreJournal.line("苹果超分输出为黑帧，本次改用内置增强逐帧处理")
                        if sessionStarted { processor?.endSession() }
                        sessionStarted = false
                        configuration = nil
                        processor = nil
                        rotatesInputForProcessing = false
                        let even = RestoreMath.evenSize(width: geometry.width, height: geometry.height)
                        inputWidth = even.width
                        inputHeight = even.height
                        nativeScale = 1
                        workingImage = try normalizedImage(
                            from: sampleBuffer,
                            geometry: geometry,
                            preferredTransform: preferredTransform,
                            rotatesInputForProcessing: false
                        )
                        nativeOutput = try enhancedBuffer(
                            aspectFit(workingImage, in: CGSize(width: inputWidth, height: inputHeight)),
                            width: inputWidth,
                            height: inputHeight,
                            denoise: denoise,
                            sharpen: sharpen,
                            color: color,
                            context: context
                        )
                    }
                }
                if processedFrames == 0 {
                    RestoreJournal.line("视频首帧输出像素亮度：\(lumaText(meanLumaBGRA(nativeOutput)))")
                }
                let renderDone = Date()
                var faceRestoredCanvas: RestorePixelCanvas?
                if !loggedFrameMilestone || processedFrames % 30 == 0 {
                    loggedFrameMilestone = true
                    RestoreJournal.line(
                        "视频帧 \(processedFrames + 1)：\(configuration == nil ? "内置增强" : "苹果超分")输出 \(CVPixelBufferGetWidth(nativeOutput))×\(CVPixelBufferGetHeight(nativeOutput))·格式 \(pixelFormatCode(CVPixelBufferGetPixelFormatType(nativeOutput)))，已补人脸 \(faceRestoredFrames) 帧，可用内存 \(RestoreMath.formatBytes(Int64(RestoreMath.availableMemoryBytes())))"
                    )
                }
                if let activeFacePipeline = facePipeline {
                    do {
                        let nativeImage = try image(
                            from: nativeOutput,
                            rotatesInputForProcessing: rotatesInputForProcessing,
                            context: context
                        )
                        if processedFrames == 0 {
                            let bufferSize = CGSize(
                                width: CVPixelBufferGetWidth(nativeOutput),
                                height: CVPixelBufferGetHeight(nativeOutput)
                            )
                            let bufferLuma = try meanLuma(of: CIImage(cvPixelBuffer: nativeOutput), size: bufferSize, context: context)
                            let imageLuma = try meanLuma(
                                of: CIImage(cgImage: nativeImage),
                                size: CGSize(width: nativeImage.width, height: nativeImage.height),
                                context: context
                            )
                            RestoreJournal.line("视频人脸补全首帧输入：像素缓冲 \(lumaText(bufferLuma))，CGImage \(lumaText(imageLuma))")
                        }
                        let canvas = try RestorePixelCanvas(width: nativeImage.width, height: nativeImage.height, source: nativeImage)
                        let restoredFaces = try await RestoreFaceRestorationRunner.restore(
                            canvas: canvas,
                            source: nativeImage,
                            session: activeFacePipeline.session,
                            spec: activeFacePipeline.spec,
                            detailedLogging: processedFrames == 0
                        )
                        if restoredFaces > 0 {
                            faceRestoredCanvas = canvas
                            faceRestoredFrames += 1
                            RestoreJournal.line("视频人脸补全：第 \(processedFrames + 1) 帧贴回 \(restoredFaces) 张脸，帧尺寸 \(canvas.width)×\(canvas.height)")
                        }
                    } catch {
                        try state.checkCancellation()
                        facePipeline = nil
                        RestoreJournal.line("视频人脸补全在第 \(processedFrames + 1) 帧失败，后续保留超分结果：\(RestoreInferenceCore.diagnostic(for: error))")
                    }
                }
                let faceDone = Date()
                let writerBuffer = try exportPixelBuffer(
                    from: nativeOutput,
                    faceRestoredCanvas: faceRestoredCanvas,
                    rotatesInputForProcessing: rotatesInputForProcessing,
                    outputSize: outputSize,
                    pool: videoAdaptor.pixelBufferPool,
                    context: context
                )
                try await appendVideo(
                    writerBuffer,
                    at: presentationTimeStamp,
                    through: videoAdaptor,
                    input: videoInput,
                    writer: writer,
                    state: state
                )
                let writeDone = Date()
                lastFrameAt = writeDone
                // 卡住时最缺的就是「慢在哪一段」，超过 5 秒的帧把三段耗时写进日志。
                if writeDone.timeIntervalSince(frameStart) > 5 {
                    RestoreJournal.line(
                        "视频帧 \(processedFrames + 1) 偏慢：处理 \(seconds(renderDone, frameStart)) 秒，"
                            + "人脸补全 \(seconds(faceDone, renderDone)) 秒，写入 \(seconds(writeDone, faceDone)) 秒"
                    )
                }
                previousFrame = sourceFrame
                previousOutputFrame = outputFrame
                processedFrames += 1
                let value = min(0.98, 0.08 + Double(processedFrames) / Double(estimatedFrames) * 0.90)
                let stage = configuration == nil ? "内置增强" : "苹果 AI 超分"
                let detail = faceRestoredFrames > 0
                    ? "\(stage) · 人脸补全 \(processedFrames)/\(estimatedFrames) 帧"
                    : "\(stage) \(processedFrames)/\(estimatedFrames) 帧"
                await progress(value, detail)
            } else {
                switch reader.status {
                case .completed:
                    break
                case .failed:
                    throw exportError("视频读取失败", reader.error)
                case .cancelled:
                    throw CancellationError()
                default:
                    if Date().timeIntervalSince(lastFrameAt) > 60 {
                        throw RestoreError.exportFailed(
                            "解码器连续 60 秒没有给出新帧（已处理 \(processedFrames)/\(estimatedFrames) 帧，读取状态 \(reader.status.rawValue)）"
                        )
                    }
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
            }
        }
        guard reader.status == .completed else {
            if reader.status == .failed { throw exportError("视频读取失败", reader.error) }
            throw CancellationError()
        }
        try state.checkCancellation()
        guard processedFrames > 0 else {
            throw RestoreError.exportFailed("没有解码到可处理的视频帧")
        }
        if faceRestoredFrames > 0 {
            RestoreJournal.line(
                configuration == nil
                    ? "视频人脸补全：完成 \(faceRestoredFrames)/\(processedFrames) 帧（内置增强）"
                    : "视频人脸补全：完成 \(faceRestoredFrames)/\(processedFrames) 帧；光流始终使用未经人脸修改的超分输出"
            )
        }
        facePipeline = nil
        videoInput.markAsFinished()
        await writer.finishWriting()
        try state.checkCancellation()
        guard writer.status == .completed else {
            if writer.status == .cancelled { throw CancellationError() }
            throw exportError("视频导出未完成", writer.error)
        }
        var finalURL = outputURL
        if let audioTrack = audioTracks.first {
            await progress(0.99, "合并原片音频")
            finalURL = try await muxAudio(from: audioTrack, into: outputURL)
        }
        await progress(1, "视频修复完成")
        try state.checkCancellation()
        completed = true
        return finalURL
    }

    private static func muxAudio(from audioTrack: AVAssetTrack, into videoURL: URL) async throws -> URL {
        let videoAsset = AVURLAsset(url: videoURL)
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else {
            throw RestoreError.exportFailed("封装音频时找不到刚生成的视频轨道")
        }
        let videoRange = try await videoTrack.load(.timeRange)
        let audioRange = try await audioTrack.load(.timeRange)
        let duration = CMTimeCompare(videoRange.duration, audioRange.duration) < 0 ? videoRange.duration : audioRange.duration
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw RestoreError.exportFailed("无法创建音画封装轨道")
        }
        let range = CMTimeRange(start: .zero, duration: duration)
        try await video.insertTimeRange(range, of: videoTrack, at: .zero)
        try await audio.insertTimeRange(range, of: audioTrack, at: .zero)
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            RestoreMath.timestampName(prefix: "native_video_mux_\(UUID().uuidString.prefix(8))", ext: "mov")
        )
        try? FileManager.default.removeItem(at: outputURL)
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw RestoreError.exportFailed("无法创建音频封装器")
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mov
        exporter.shouldOptimizeForNetworkUse = true
        await exporter.export()
        guard exporter.status == .completed else {
            let detail = exporter.error.map { RestoreInferenceCore.diagnostic(for: $0) } ?? "未知错误"
            try? FileManager.default.removeItem(at: outputURL)
            throw RestoreError.exportFailed("合并原片音频失败：\(detail)")
        }
        try? FileManager.default.removeItem(at: videoURL)
        return outputURL
    }

    private struct Plan {
        let scaleFactor: Int
        let inputWidth: Int
        let inputHeight: Int
        let configuration: VTSuperResolutionScalerConfiguration
    }

    /// 逐档试探：先按设备支持的倍率，再从大到小试处理分辨率，取第一个能建出来的配置。
    private static func makePlan(sourceWidth: Int, sourceHeight: Int) -> (plan: Plan?, notes: [String]) {
        guard VTSuperResolutionScalerConfiguration.isSupported else {
            return (nil, ["设备未声明支持苹果超分"])
        }
        let supported = Array(VTSuperResolutionScalerConfiguration.supportedScaleFactors).sorted()
        guard let scaleFactor = RestoreMath.nativeVideoScaleFactor(
            requested: requestedScaleFactor,
            supported: supported
        ) else {
            return (nil, ["设备倍率 \(supported) 里没有可用档"])
        }
        var notes: [String] = []
        if scaleFactor != requestedScaleFactor {
            notes.append("设备只支持倍率 \(supported)，改用 \(scaleFactor)×")
        }
        var tried = Set<String>()
        for cap in [2560, 1920, 1280] {
            let size = RestoreMath.nativeVideoProcessingSize(
                width: sourceWidth,
                height: sourceHeight,
                scaleFactor: scaleFactor,
                maxNativeOutputLongEdge: cap
            )
            let key = "\(size.width)×\(size.height)"
            guard tried.insert(key).inserted else { continue }
            guard let configuration = VTSuperResolutionScalerConfiguration(
                frameWidth: size.width,
                frameHeight: size.height,
                scaleFactor: scaleFactor,
                inputType: .video,
                usePrecomputedFlow: false,
                qualityPrioritization: .normal,
                revision: VTSuperResolutionScalerConfiguration.defaultRevision
            ) else {
                notes.append("\(key)@\(scaleFactor)× 配置被拒")
                continue
            }
            guard !configuration.supportedPixelFormats.isEmpty else {
                notes.append("\(key)@\(scaleFactor)× 无可用像素格式")
                continue
            }
            // 解码出来的是 BGRA 帧；只接受半浮点之类的设备（如 iPhone 11 的 RGhA）
            // CoreImage 渲不进去，喂给超分的等于黑帧，不如直接走内置增强。
            guard configuration.supportedPixelFormats.contains(kCVPixelFormatType_32BGRA) else {
                notes.append("\(key)@\(scaleFactor)× 只接受 \(describePixelFormats(configuration.supportedPixelFormats))，喂不进 BGRA 帧")
                continue
            }
            // 模型没在机上时 downloadConfigurationModel() 会把 App 直接带走，这里先绕开。
            guard configuration.configurationModelStatus == .ready else {
                notes.append("\(key)@\(scaleFactor)× 模型状态 \(configuration.configurationModelStatus)")
                continue
            }
            return (
                Plan(scaleFactor: scaleFactor, inputWidth: size.width, inputHeight: size.height, configuration: configuration),
                notes
            )
        }
        return (nil, notes)
    }

    private static func prepare(
        _ configuration: VTSuperResolutionScalerConfiguration,
        progress: @escaping @Sendable (Double, String) async -> Void
    ) async throws {
        switch configuration.configurationModelStatus {
        case .ready:
            return
        case .downloadRequired:
            await progress(0.01, "准备下载苹果视频超分模型")
            async let download: Void = configuration.downloadConfigurationModel()
            var reported = false
            while configuration.configurationModelStatus == .downloading || !reported {
                reported = true
                try Task.checkCancellation()
                await reportDownload(configuration, progress: progress)
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            do {
                try await download
            } catch {
                try Task.checkCancellation()
                throw inferenceError("苹果视频超分模型下载失败", error)
            }
        case .downloading:
            while configuration.configurationModelStatus == .downloading {
                try Task.checkCancellation()
                await reportDownload(configuration, progress: progress)
                try await Task.sleep(nanoseconds: 250_000_000)
            }
        @unknown default:
            throw RestoreError.inferenceFailed("苹果视频超分模型状态未知")
        }
        guard configuration.configurationModelStatus == .ready else {
            throw RestoreError.inferenceFailed("苹果视频超分模型尚未就绪")
        }
    }

    private static func reportDownload(
        _ configuration: VTSuperResolutionScalerConfiguration,
        progress: @escaping @Sendable (Double, String) async -> Void
    ) async {
        let fraction = max(0, min(1, configuration.configurationModelPercentageAvailable))
        let percentage = Int((fraction * 100).rounded(.down))
        await progress(0.01 + Double(percentage) / 100 * 0.05, "下载苹果视频超分模型 \(percentage)%")
    }

    private static func process(
        processor: VTFrameProcessor,
        configuration: VTSuperResolutionScalerConfiguration,
        scaleFactor: Int,
        input: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        previousFrame: VTFrameProcessorFrame?,
        previousOutputFrame: VTFrameProcessorFrame?,
        destinationFormat: OSType,
        state: CancellationState
    ) async throws -> (sourceFrame: VTFrameProcessorFrame, output: CVPixelBuffer, outputFrame: VTFrameProcessorFrame) {
        try state.checkCancellation()
        let destination = try pixelBuffer(
            width: configuration.frameWidth * scaleFactor,
            height: configuration.frameHeight * scaleFactor,
            format: destinationFormat,
            attributes: configuration.destinationPixelBufferAttributes,
            forExport: false
        )
        guard let sourceFrame = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: presentationTimeStamp),
              let destinationFrame = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: presentationTimeStamp),
              let parameters = VTSuperResolutionScalerParameters(
                sourceFrame: sourceFrame,
                previousFrame: previousFrame,
                previousOutputFrame: previousOutputFrame,
                opticalFlow: nil,
                submissionMode: previousFrame == nil ? .random : .sequential,
                destinationFrame: destinationFrame
              ) else {
            throw RestoreError.inferenceFailed("无法创建苹果视频超分帧参数")
        }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = SingleResume(continuation)
                processor.process(parameters: parameters, completionHandler: { _, error in
                    if let error { once.fail(error) } else { once.succeed() }
                })
                DispatchQueue.global().asyncAfter(deadline: .now() + 90) {
                    once.fail(RestoreError.inferenceFailed("苹果视频超分单帧 90 秒没有回传结果"))
                }
            }
        } catch {
            try state.checkCancellation()
            throw inferenceError("苹果视频超分逐帧处理失败", error)
        }
        try state.checkCancellation()
        return (sourceFrame, destination, destinationFrame)
    }

    private static func normalizedImage(
        from sampleBuffer: CMSampleBuffer,
        geometry: VideoGeometry,
        preferredTransform: CGAffineTransform,
        rotatesInputForProcessing: Bool
    ) throws -> CIImage {
        guard let decoded = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            throw RestoreError.exportFailed("视频帧没有图像缓冲")
        }
        let status = CVPixelBufferLockBaseAddress(decoded, .readOnly)
        guard status == noErr else {
            throw RestoreError.exportFailed("无法读取视频像素缓冲（\(status)）")
        }
        defer { CVPixelBufferUnlockBaseAddress(decoded, .readOnly) }
        let source = CIImage(cvPixelBuffer: decoded)
        // CoreImage 与轨道变换的坐标方向相反，线性部分要求逆，平移随后由 extent 归一化消除。
        let linearTransform = CGAffineTransform(
            a: preferredTransform.a,
            b: preferredTransform.b,
            c: preferredTransform.c,
            d: preferredTransform.d,
            tx: 0,
            ty: 0
        )
        let transformed = source.transformed(by: linearTransform.inverted())
        var normalized = transformed.transformed(by: CGAffineTransform(
            translationX: -transformed.extent.minX,
            y: -transformed.extent.minY
        )).cropped(to: CGRect(x: 0, y: 0, width: geometry.width, height: geometry.height))
        if rotatesInputForProcessing {
            normalized = normalized.oriented(.right)
        }
        return normalized
    }

    private static func renderedBuffer(
        _ image: CIImage,
        width: Int,
        height: Int,
        format: OSType,
        attributes: [String: any Sendable]?,
        context: CIContext
    ) throws -> CVPixelBuffer {
        let buffer = try pixelBuffer(
            width: width,
            height: height,
            format: format,
            attributes: attributes,
            forExport: false
        )
        try render(image, to: buffer, context: context, forExport: false)
        return buffer
    }

    private static func enhancedBuffer(
        _ image: CIImage,
        width: Int,
        height: Int,
        denoise: Double,
        sharpen: Double,
        color: Double,
        context: CIContext
    ) throws -> CVPixelBuffer {
        try renderedBuffer(
            RestoreEngine.enhance(image, denoise: denoise, sharpen: sharpen, color: color),
            width: width,
            height: height,
            format: kCVPixelFormatType_32BGRA,
            attributes: nil,
            context: context
        )
    }

    /// 把画面缩到 32×32 量平均亮度。CoreImage 对不认识的像素格式是「渲染成功但其实没写」，
    /// 只有把像素读回来才看得出喂进去/吐出来的是不是全黑。返回 -1 表示读不回来。
    private static func meanLuma(of image: CIImage, size: CGSize, context: CIContext) throws -> Double {
        let side = 32
        guard size.width > 0, size.height > 0 else { return -1 }
        let scaled = aspectFit(image, in: size).transformed(by: CGAffineTransform(
            scaleX: CGFloat(side) / size.width,
            y: CGFloat(side) / size.height
        ))
        let probe = try pixelBuffer(
            width: side,
            height: side,
            format: kCVPixelFormatType_32BGRA,
            attributes: nil,
            forExport: false
        )
        try render(scaled, to: probe, context: context, forExport: false)
        let status = CVPixelBufferLockBaseAddress(probe, .readOnly)
        guard status == noErr, let base = CVPixelBufferGetBaseAddress(probe) else { return -1 }
        defer { CVPixelBufferUnlockBaseAddress(probe, .readOnly) }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(probe)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var total = 0.0
        for y in 0..<side {
            for x in 0..<side {
                let offset = y * bytesPerRow + x * 4
                total += 0.114 * Double(pixels[offset]) + 0.587 * Double(pixels[offset + 1]) + 0.299 * Double(pixels[offset + 2])
            }
        }
        return total / Double(side * side)
    }

    private static func lumaText(_ value: Double) -> String {
        value < 0 ? "读不到" : String(format: "%.1f/255", value)
    }

    /// 直接读 BGRA 字节，绕开 CoreImage；用来判断是渲染出来就黑，还是 CoreImage 读不回来。
    private static func meanLumaBGRA(_ buffer: CVPixelBuffer) -> Double {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return -1 }
        let status = CVPixelBufferLockBaseAddress(buffer, .readOnly)
        guard status == noErr, let base = CVPixelBufferGetBaseAddress(buffer) else { return -1 }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let stepX = max(1, width / 32)
        let stepY = max(1, height / 32)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var total = 0.0
        var count = 0
        for y in stride(from: 0, to: height, by: stepY) {
            for x in stride(from: 0, to: width, by: stepX) {
                let offset = y * bytesPerRow + x * 4
                total += 0.114 * Double(pixels[offset]) + 0.587 * Double(pixels[offset + 1]) + 0.299 * Double(pixels[offset + 2])
                count += 1
            }
        }
        return count > 0 ? total / Double(count) : -1
    }

    private static func seconds(_ end: Date, _ start: Date) -> String {
        String(format: "%.1f", max(0, end.timeIntervalSince(start)))
    }

    private static func image(
        from buffer: CVPixelBuffer,
        rotatesInputForProcessing: Bool,
        context: CIContext
    ) throws -> CGImage {
        var source = CIImage(cvPixelBuffer: buffer)
        if rotatesInputForProcessing {
            source = source.oriented(.left)
        }
        guard let image = context.createCGImage(
            source,
            from: source.extent,
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        ) else {
            throw RestoreError.inferenceFailed("无法读取人脸补全输入帧")
        }
        return image
    }

    private static func exportPixelBuffer(
        from nativeOutput: CVPixelBuffer,
        faceRestoredCanvas: RestorePixelCanvas?,
        rotatesInputForProcessing: Bool,
        outputSize: CGSize,
        pool: CVPixelBufferPool?,
        context: CIContext
    ) throws -> CVPixelBuffer {
        let output: CVPixelBuffer
        if let pool {
            var dequeued: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dequeued)
            guard status == noErr, let dequeued else {
                throw RestoreError.exportFailed("无法从写入器缓冲池取画面（\(status)）")
            }
            output = dequeued
        } else {
            output = try pixelBuffer(
                width: Int(outputSize.width),
                height: Int(outputSize.height),
                format: kCVPixelFormatType_32BGRA,
                attributes: nil,
                forExport: true
            )
        }
        if let faceRestoredCanvas {
            let restoredImage = try faceRestoredCanvas.makeImage()
            try render(
                aspectFit(CIImage(cgImage: restoredImage), in: outputSize),
                to: output,
                context: context,
                forExport: true
            )
        } else {
            let status = CVPixelBufferLockBaseAddress(nativeOutput, .readOnly)
            guard status == noErr else {
                throw RestoreError.inferenceFailed("无法读取超分结果（\(status)）")
            }
            defer { CVPixelBufferUnlockBaseAddress(nativeOutput, .readOnly) }
            var nativeImage = CIImage(cvPixelBuffer: nativeOutput)
            if rotatesInputForProcessing {
                nativeImage = nativeImage.oriented(.left)
            }
            try render(
                aspectFit(nativeImage, in: outputSize),
                to: output,
                context: context,
                forExport: true
            )
        }
        return output
    }

    /// 直接用 AVAssetWriterInputPixelBufferAdaptor 追加画面，
    /// 样本时长交给写入器自己算，避免手搭 CMSampleBuffer 时首帧就被拒。
    private static func appendVideo(
        _ buffer: CVPixelBuffer,
        at presentationTimeStamp: CMTime,
        through adaptor: AVAssetWriterInputPixelBufferAdaptor,
        input: AVAssetWriterInput,
        writer: AVAssetWriter,
        state: CancellationState
    ) async throws {
        try await waitUntilReady(input: input, writer: writer, state: state, track: "画面")
        try state.checkCancellation()
        guard adaptor.append(buffer, withPresentationTime: presentationTimeStamp) else {
            let detail = writer.error.map { RestoreInferenceCore.diagnostic(for: $0) } ?? "写入器未给出错误"
            throw RestoreError.exportFailed("无法追加媒体样本：\(detail)")
        }
    }

    /// 写入器一旦不再收货，无限等下去只会让进度条僵在那里没有任何说明。
    private static func waitUntilReady(
        input: AVAssetWriterInput,
        writer: AVAssetWriter,
        state: CancellationState,
        track: String
    ) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !input.isReadyForMoreMediaData {
            try state.checkCancellation()
            guard writer.status == .writing else {
                throw exportError("\(track)输出轨道不可用", writer.error)
            }
            guard Date() < deadline else {
                let detail = writer.error.map { RestoreInferenceCore.diagnostic(for: $0) } ?? "写入器未给出错误"
                throw RestoreError.exportFailed("\(track)输出轨道连续 30 秒不收货：\(detail)")
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private static func aspectFit(_ image: CIImage, in size: CGSize) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0,
              extent.width.isFinite, extent.height.isFinite else {
            return CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
        }
        let scale = min(size.width / extent.width, size.height / extent.height)
        var scaled = image
        if abs(scale - 1) > 0.0001 {
            scaled = image.applyingFilter(
                "CILanczosScaleTransform",
                parameters: ["inputScale": scale, "inputAspectRatio": 1.0]
            )
        }
        let fittedSize = CGSize(width: extent.width * scale, height: extent.height * scale)
        let normalized = scaled
            .cropped(to: CGRect(origin: scaled.extent.origin, size: fittedSize))
            .transformed(by: CGAffineTransform(translationX: -scaled.extent.minX, y: -scaled.extent.minY))
            .transformed(by: CGAffineTransform(
                translationX: (size.width - fittedSize.width) / 2,
                y: (size.height - fittedSize.height) / 2
            ))
        let canvas = CGRect(origin: .zero, size: size)
        return normalized.cropped(to: canvas).composited(over: CIImage(color: .black).cropped(to: canvas))
    }

    private static func render(
        _ image: CIImage,
        to buffer: CVPixelBuffer,
        context: CIContext,
        forExport: Bool
    ) throws {
        let status = CVPixelBufferLockBaseAddress(buffer, [])
        guard status == noErr else {
            let message = "无法锁定\(forExport ? "输出" : "超分")像素缓冲（\(status)）"
            if forExport { throw RestoreError.exportFailed(message) }
            throw RestoreError.inferenceFailed(message)
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        context.render(
            image,
            to: buffer,
            bounds: CGRect(
                origin: .zero,
                size: CGSize(
                    width: CVPixelBufferGetWidth(buffer),
                    height: CVPixelBufferGetHeight(buffer)
                )
            ),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
    }

    private static func preferredPixelFormat(_ formats: [OSType]) -> OSType {
        formats.contains(kCVPixelFormatType_32BGRA) ? kCVPixelFormatType_32BGRA : formats[0]
    }

    /// 苹果超分给出的像素格式不一定是 BGRA，日志里用四字符码才能看清设备到底要什么。
    private static func pixelFormatCode(_ format: OSType) -> String {
        var code = format
        var littleEndianBytes = [UInt8]()
        for _ in 0..<4 {
            littleEndianBytes.append(UInt8(code & 0xFF))
            code >>= 8
        }
        return String(bytes: littleEndianBytes.reversed(), encoding: .ascii) ?? "\(format)"
    }

    private static func describePixelFormats(_ formats: [OSType]) -> String {
        formats.prefix(5).map { pixelFormatCode($0) }.joined(separator: "/")
    }

    private static func pixelBuffer(
        width: Int,
        height: Int,
        format: OSType,
        attributes: [String: any Sendable]?,
        forExport: Bool
    ) throws -> CVPixelBuffer {
        var values = attributes ?? [:]
        values[kCVPixelBufferWidthKey as String] = width
        values[kCVPixelBufferHeightKey as String] = height
        values[kCVPixelBufferPixelFormatTypeKey as String] = NSNumber(value: format)
        values[kCVPixelBufferCGImageCompatibilityKey as String] = true
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, values as CFDictionary, &buffer)
        guard status == noErr, let buffer else {
            let message = "无法分配\(forExport ? "输出" : "超分")像素缓冲（\(status)）"
            if forExport { throw RestoreError.exportFailed(message) }
            throw RestoreError.inferenceFailed(message)
        }
        return buffer
    }

    private static func estimatedBitRate(width: Int, height: Int, frameRate: Double) -> Int {
        let bitsPerSecond = Double(width) * Double(height) * max(1, frameRate) * 0.15
        guard bitsPerSecond < Double(40_000_000) else { return 40_000_000 }
        return max(4_000_000, Int(bitsPerSecond))
    }

    private static func exportError(_ message: String, _ error: Error?) -> RestoreError {
        RestoreError.exportFailed(error.map { "\(message)：\(RestoreInferenceCore.diagnostic(for: $0))" } ?? message)
    }

    private static func inferenceError(_ message: String, _ error: Error) -> RestoreError {
        RestoreError.inferenceFailed("\(message)：\(error.localizedDescription)")
    }

    /// VT 的完成回调不一定回来（build 34 跑到三十几帧就再没有输出），
    /// 只能兑现一次的续体容器让超时和真结果互不覆盖。
    private final class SingleResume: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?

        init(_ continuation: CheckedContinuation<Void, Error>) {
            self.continuation = continuation
        }

        func succeed() {
            claim()?.resume()
        }

        func fail(_ error: Error) {
            claim()?.resume(throwing: error)
        }

        private func claim() -> CheckedContinuation<Void, Error>? {
            lock.lock()
            defer { lock.unlock() }
            let value = continuation
            continuation = nil
            return value
        }
    }

    private final class CancellationState: @unchecked Sendable {
        private let lock = NSLock()
        private var isCancelled = false
        private var reader: AVAssetReader?
        private var writer: AVAssetWriter?

        func install(reader: AVAssetReader, writer: AVAssetWriter) {
            lock.lock()
            self.reader = reader
            self.writer = writer
            let cancelled = isCancelled
            lock.unlock()
            if cancelled {
                reader.cancelReading()
                writer.cancelWriting()
            }
        }

        func cancel() {
            lock.lock()
            isCancelled = true
            let reader = reader
            let writer = writer
            lock.unlock()
            reader?.cancelReading()
            writer?.cancelWriting()
        }

        func checkCancellation() throws {
            try Task.checkCancellation()
            lock.lock()
            let cancelled = isCancelled
            lock.unlock()
            if cancelled { throw CancellationError() }
        }
    }
}
