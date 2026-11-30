import Foundation
import CoreGraphics
import CoreML
import Vision

enum RestoreFaceRestorationRunner {
    private struct FaceAlignment {
        let sourceFive: [CGPoint]
        let transform: RestoreFaceTransform
    }

    static let maximumFaces = 8
    private static let photoRestorationStrength = 1.35
    private static let videoRestorationStrength = 0.75
    private static let minimumAvailableMemory: UInt64 = 896 * 1024 * 1024

    actor Session {
        private let modelURL: URL
        private let spec: RestoreModelSpec
        private var loadedModel: RestoreLoadedModel?
        private var temporalTracker = RestoreFaceTemporalTracker()

        init(modelURL: URL, spec: RestoreModelSpec) {
            self.modelURL = modelURL
            self.spec = spec
        }

        func beginFrame() {
            temporalTracker.beginFrame()
        }

        func stabilizeFace(
            contour: [CGPoint],
            outputTransform: RestoreFaceTransform,
            sourceCenter: CGPoint,
            faceSize: CGFloat
        ) -> RestoreFaceTemporalSample {
            temporalTracker.sample(
                contour: contour,
                outputTransform: outputTransform,
                sourceCenter: sourceCenter,
                faceSize: faceSize
            )
        }

        func prepare(detailedLogging: Bool = true) throws {
            try Task.checkCancellation()
            try loadIfNeeded(detailedLogging: detailedLogging)
        }

        func predict(_ image: CGImage, stage: String, detailedLogging: Bool) throws -> CGImage {
            try Task.checkCancellation()
            try loadIfNeeded(detailedLogging: detailedLogging)
            try RestoreFaceRestorationRunner.requireMemory("\(stage)推理前", detailedLogging: detailedLogging)
            guard let loadedModel else { throw RestoreError.modelLoadFailed("人脸模型未加载") }
            let restored = try RestoreInferenceCore.predictImage(loadedModel, image: image, spec: spec)
            if detailedLogging { RestoreFaceRestorationRunner.logMemory("\(stage)推理后") }
            return restored
        }

        private func loadIfNeeded(detailedLogging: Bool) throws {
            guard loadedModel == nil else { return }
            try RestoreFaceRestorationRunner.requireMemory("模型加载前", detailedLogging: detailedLogging)
            do {
                loadedModel = try RestoreInferenceCore.loadModel(modelURL, spec: spec)
            } catch {
                RestoreJournal.line("人脸补全模型不可用：\(RestoreInferenceCore.diagnostic(for: error))")
                throw error
            }
        }
    }

    static func restore(
        canvas: RestorePixelCanvas,
        source: CGImage,
        modelURL: URL,
        spec: RestoreModelSpec,
        progress: @escaping @Sendable (Double, String) async -> Void
    ) async throws -> Int {
        try await restore(
            canvas: canvas,
            source: source,
            session: Session(modelURL: modelURL, spec: spec),
            spec: spec,
            strength: photoRestorationStrength,
            useSourceContour: false,
            detailedLogging: true,
            progress: progress
        )
    }

    static func restore(
        canvas: RestorePixelCanvas,
        source: CGImage,
        session: Session,
        spec: RestoreModelSpec,
        detailedLogging: Bool,
        progress: (@Sendable (Double, String) async -> Void)? = nil
    ) async throws -> Int {
        try await restore(
            canvas: canvas,
            source: source,
            session: session,
            spec: spec,
            strength: videoRestorationStrength,
            useSourceContour: true,
            detailedLogging: detailedLogging,
            progress: progress
        )
    }

    private static func restore(
        canvas: RestorePixelCanvas,
        source: CGImage,
        session: Session,
        spec: RestoreModelSpec,
        strength: Double,
        useSourceContour: Bool,
        detailedLogging: Bool,
        progress: (@Sendable (Double, String) async -> Void)?
    ) async throws -> Int {
        try Task.checkCancellation()
        if useSourceContour { await session.beginFrame() }
        let scan = try detectedObservations(in: source)
        let observations = scan.observations
        guard !observations.isEmpty else {
            if detailedLogging {
                RestoreJournal.line("人脸补全：Vision 检出 \(scan.detected) 张、可用 0 张 · \(pixelStats(source))")
            }
            await progress?(0.94, "未检测到人脸，保留超分结果")
            return 0
        }
        let selected = Array(observations.prefix(maximumFaces))
        try await session.prepare(detailedLogging: detailedLogging)
        if detailedLogging {
            logMemory("模型加载后")
            if observations.count > selected.count {
                RestoreJournal.line("人脸补全：检测到 \(observations.count) 张脸，本轮处理前 \(selected.count) 张")
            }
        }
        var completed = 0
        for (index, observation) in selected.enumerated() {
            try Task.checkCancellation()
            guard let alignment = alignment(for: observation, source: source) else {
                if detailedLogging { RestoreJournal.line("人脸补全：跳过五官 landmarks 不完整的脸 \(index + 1)") }
                continue
            }
            if detailedLogging {
                RestoreJournal.line("原图人脸五点：\(describe(alignment.sourceFive))")
                RestoreJournal.line(String(
                    format: "人脸对齐：缩放 %.3f，旋转 %.1f°，平移 (%.1f, %.1f)",
                    alignment.transform.scale,
                    atan2(alignment.transform.matrix.b, alignment.transform.matrix.a) * 180 / Double.pi,
                    alignment.transform.matrix.tx,
                    alignment.transform.matrix.ty
                ))
            }
            guard let aligned = try? RestoreFaceMath.alignedImage(source: source, transform: alignment.transform, size: spec.tileSize) else {
                throw RestoreError.inferenceFailed("无法对齐人脸")
            }
            let restored: CGImage
            do {
                restored = try await session.predict(aligned, stage: "第 \(index + 1) 张脸", detailedLogging: detailedLogging)
            } catch {
                if detailedLogging {
                    RestoreJournal.line("人脸补全推理失败：第 \(index + 1) 张脸 · \(RestoreInferenceCore.diagnostic(for: error))")
                }
                throw error
            }
            if detailedLogging {
                let modelDifference = try imageDifference(aligned, restored)
                RestoreJournal.line(String(
                    format: "GFPGAN 输出变化：平均 RGB 差 %.2f/255，变化 %d 个像素",
                    modelDifference.mean, modelDifference.changedPixels
                ))
            }
            let enhanced = try RestoreFaceMath.blendedRestoration(
                restored: restored,
                aligned: aligned,
                strength: strength
            )
            if detailedLogging {
                let enhancedDifference = try imageDifference(aligned, enhanced)
                RestoreJournal.line(String(
                    format: "GFPGAN 增强融合：强度 %.2f，平均 RGB 差 %.2f/255，变化 %d 个像素",
                    strength, enhancedDifference.mean, enhancedDifference.changedPixels
                ))
            }
            let restoredObservations: [VNFaceObservation]
            do {
                restoredObservations = try detectedObservations(in: enhanced).observations
            } catch {
                if detailedLogging {
                    RestoreJournal.line("人脸补全：跳过第 \(index + 1) 张脸，修复输出 landmarks 检测失败 · \(error.localizedDescription)")
                }
                continue
            }
            guard let restoredObservation = restoredObservations.first,
                  let restoredFive = fivePoints(for: restoredObservation, imageSize: CGSize(width: enhanced.width, height: enhanced.height)) else {
                if detailedLogging { RestoreJournal.line("人脸补全：跳过第 \(index + 1) 张脸，修复输出五官 landmarks 不完整") }
                continue
            }
            guard let outputToSource = RestoreFaceMath.similarityTransform(from: restoredFive, to: alignment.sourceFive) else {
                if detailedLogging { RestoreJournal.line("人脸补全：跳过第 \(index + 1) 张脸，无法计算输出到原图的五点变换") }
                continue
            }
            var pasteTransform = outputToSource
            let residual = zip(restoredFive, alignment.sourceFive).map { pair -> Double in
                let mapped = outputToSource.apply(pair.0)
                let deltaX = Double(mapped.x - pair.1.x)
                let deltaY = Double(mapped.y - pair.1.y)
                return (deltaX * deltaX + deltaY * deltaY).squareRoot()
            }.max() ?? .infinity
            let faceSize = max(
                observation.boundingBox.width * CGFloat(source.width),
                observation.boundingBox.height * CGFloat(source.height)
            )
            guard residual <= max(8, Double(faceSize) * 0.08) else {
                if detailedLogging {
                    RestoreJournal.line(String(
                        format: "人脸补全：跳过第 %d 张脸，五点重映射残差过大 %.2f px",
                        index + 1, residual
                    ))
                }
                continue
            }
            let sourceToPatch = RestoreFaceTransform(
                matrix: pasteTransform.matrix.inverted(),
                scale: 1 / pasteTransform.scale
            )
            let mask: CGImage
            if useSourceContour,
               let sourceContour = landmarkPoints(
                observation.landmarks?.faceContour,
                observation: observation,
                imageSize: CGSize(width: source.width, height: source.height)
               ),
               !sourceContour.isEmpty,
               let outputToCanonical = RestoreFaceMath.similarityTransform(from: restoredFive) {
                let canonicalContour = sourceContour.map { alignment.transform.apply($0) }
                let sample = await session.stabilizeFace(
                    contour: canonicalContour,
                    outputTransform: outputToCanonical,
                    sourceCenter: average(alignment.sourceFive),
                    faceSize: faceSize
                )
                let stabilizedRestoredFive = RestoreFaceMath.template.map { sample.outputTransform.apply($0) }
                if let stabilizedPaste = RestoreFaceMath.similarityTransform(
                    from: stabilizedRestoredFive,
                    to: alignment.sourceFive
                ) {
                    pasteTransform = stabilizedPaste
                }
                let patchContour = sample.contour.map { sample.outputTransform.matrix.inverted().applying($0) }
                mask = try RestoreFaceMath.contourMask(
                    size: spec.tileSize,
                    contour: patchContour,
                    transform: RestoreFaceTransform(matrix: .identity, scale: 1)
                )
                if detailedLogging {
                    RestoreJournal.line("视频人脸遮罩：整脸应用 GFPGAN，标准脸型轮廓跨帧平滑后连续羽化")
                    RestoreJournal.line(String(
                        format: "视频人脸稳定：%@，轮廓修正 %.2f px，贴回变换修正 %.2f px",
                        sample.matched ? "已匹配" : "首帧",
                        sample.contourCorrection,
                        sample.transformCorrection
                    ))
                }
            } else if let contour = landmarkPoints(
                restoredObservation.landmarks?.faceContour,
                observation: restoredObservation,
                imageSize: CGSize(width: enhanced.width, height: enhanced.height)
            ), !contour.isEmpty {
                mask = try RestoreFaceMath.contourMask(
                    size: spec.tileSize,
                    contour: contour,
                    transform: RestoreFaceTransform(matrix: .identity, scale: 1)
                )
                if detailedLogging { RestoreJournal.line("人脸遮罩：使用 GFPGAN 输出轮廓，颈部和胸口边缘柔和羽化") }
            } else if let contour = landmarkPoints(
                observation.landmarks?.faceContour,
                observation: observation,
                imageSize: CGSize(width: source.width, height: source.height)
            ), !contour.isEmpty {
                mask = try RestoreFaceMath.contourMask(
                    size: spec.tileSize,
                    contour: contour,
                    transform: sourceToPatch
                )
                if detailedLogging { RestoreJournal.line("人脸遮罩：输出轮廓不可用，使用扩展后的原图轮廓") }
            } else {
                mask = try RestoreFaceMath.featherMask(size: spec.tileSize)
                if detailedLogging { RestoreJournal.line("人脸遮罩：输出与原图轮廓均不可用，使用羽化遮罩") }
            }
            if detailedLogging {
                RestoreJournal.line("GFPGAN 输出五点：\(describe(restoredFive))")
                RestoreJournal.line(String(
                    format: "人脸贴回：缩放 %.3f，旋转 %.1f°，平移 (%.1f, %.1f)，五点最大残差 %.4f px",
                    pasteTransform.scale,
                    atan2(pasteTransform.matrix.b, pasteTransform.matrix.a) * 180 / Double.pi,
                    pasteTransform.matrix.tx,
                    pasteTransform.matrix.ty,
                    residual
                ))
            }
            guard let masked = maskedPatch(image: enhanced, mask: mask) else {
                throw RestoreError.inferenceFailed("无法生成人脸融合图像")
            }
            let patch = masked
            if detailedLogging && useSourceContour {
                RestoreJournal.line("视频人脸修复：眼睛、嘴唇、鼻子和脸颊均使用 GFPGAN 整脸增强结果")
            }
            let before = detailedLogging ? canvas.data.mutableCopy() as? NSMutableData : nil
            if detailedLogging && before == nil { throw RestoreError.inferenceFailed("无法比对人脸补全结果") }
            RestoreFaceMath.paste(patch: patch, transform: pasteTransform, source: source, canvas: canvas)
            if detailedLogging, let before {
                let canvasDifference = difference(before: before, after: canvas.data, width: canvas.width, height: canvas.height, bytesPerRow: canvas.bytesPerRow)
                guard canvasDifference.changedPixels > 0 else {
                    throw RestoreError.inferenceFailed("人脸补全结果没有写入图像")
                }
                RestoreJournal.line(String(
                    format: "人脸贴回：变化 %d 个像素，平均 RGB 差 %.2f/255，最大差 %d",
                    canvasDifference.changedPixels, canvasDifference.mean, canvasDifference.maximum
                ))
            }
            completed += 1
            let value = 0.80 + Double(index + 1) / Double(selected.count) * 0.16
            await progress?(value, "人脸细节补全 \(index + 1)/\(selected.count)")
        }
        if detailedLogging { RestoreJournal.line("人脸补全：完成 \(completed) 张脸，\(spec.technicalSummary)") }
        if completed == 0 {
            await progress?(0.94, "人脸特征不足，保留超分结果")
        }
        return completed
    }

    fileprivate static func requireMemory(_ stage: String, detailedLogging: Bool = true) throws {
        let available = RestoreMath.availableMemoryBytes()
        if detailedLogging { RestoreJournal.line("人脸补全内存：\(stage) · 可用 \(RestoreMath.formatBytes(Int64(available)))") }
        guard available >= minimumAvailableMemory else {
            throw RestoreError.inferenceFailed("可用内存不足，已保留超分结果；请关闭其他应用后重试人脸补全")
        }
    }

    fileprivate static func logMemory(_ stage: String) {
        RestoreJournal.line("人脸补全内存：\(stage) · 可用 \(RestoreMath.formatBytes(Int64(RestoreMath.availableMemoryBytes())))")
    }

    /// Vision 原始检出数与过滤后的可用数分开记录，否则「没脸」分不清是检测不到还是被尺寸门槛滤掉。
    private struct FaceScan {
        let detected: Int
        let observations: [VNFaceObservation]
    }

    private static func detectedObservations(in image: CGImage) throws -> FaceScan {
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        try handler.perform([request])
        let found = (request.results as? [VNFaceObservation]) ?? []
        return FaceScan(
            detected: found.count,
            observations: found
                .filter { $0.boundingBox.width * CGFloat(image.width) >= 24 && $0.boundingBox.height * CGFloat(image.height) >= 24 }
                .sorted { $0.boundingBox.width * $0.boundingBox.height > $1.boundingBox.width * $1.boundingBox.height }
        )
    }

    /// 真机上没法直接看中间帧，用缩略采样的亮度判断送进人脸管线的到底是不是黑帧。
    private static func pixelStats(_ image: CGImage) -> String {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let probe = CGContext(
            data: &pixels,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return "无法取样" }
        probe.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var total = 0.0
        var brightest = 0.0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let luma = 0.2126 * Double(pixels[offset]) + 0.7152 * Double(pixels[offset + 1]) + 0.0722 * Double(pixels[offset + 2])
            total += luma
            brightest = max(brightest, luma)
        }
        return String(format: "画面 %d×%d，平均亮度 %.1f/255，最亮 %.0f/255", image.width, image.height, total / Double(side * side), brightest)
    }

    private static func alignment(for observation: VNFaceObservation, source: CGImage) -> FaceAlignment? {
        let imageSize = CGSize(width: source.width, height: source.height)
        guard let sourceFive = fivePoints(for: observation, imageSize: imageSize),
              let transform = RestoreFaceMath.similarityTransform(from: sourceFive) else { return nil }
        let faceWidth = observation.boundingBox.width * CGFloat(source.width)
        let faceHeight = observation.boundingBox.height * CGFloat(source.height)
        guard min(faceWidth, faceHeight) * transform.scale >= 32 else { return nil }
        return FaceAlignment(sourceFive: sourceFive, transform: transform)
    }

    private static func fivePoints(for observation: VNFaceObservation, imageSize: CGSize) -> [CGPoint]? {
        guard let landmarks = observation.landmarks,
              let firstEye = center(landmarks.leftEye, observation: observation, imageSize: imageSize),
              let secondEye = center(landmarks.rightEye, observation: observation, imageSize: imageSize),
              let nose = noseTip(landmarks.nose, observation: observation, imageSize: imageSize),
              let mouth = mouthCorners(landmarks.outerLips, observation: observation, imageSize: imageSize) else { return nil }
        let eyes = [firstEye, secondEye].sorted { $0.x < $1.x }
        return [eyes[0], eyes[1], nose, mouth.left, mouth.right]
    }

    private static func center(_ region: VNFaceLandmarkRegion2D?, observation: VNFaceObservation, imageSize: CGSize) -> CGPoint? {
        guard let points = landmarkPoints(region, observation: observation, imageSize: imageSize), !points.isEmpty else { return nil }
        return average(points)
    }

    private static func noseTip(_ region: VNFaceLandmarkRegion2D?, observation: VNFaceObservation, imageSize: CGSize) -> CGPoint? {
        guard let points = landmarkPoints(region, observation: observation, imageSize: imageSize), !points.isEmpty else { return nil }
        let lowest = points.map { $0.y }.max() ?? 0
        return average(points.filter { $0.y >= lowest - imageSize.height * 0.008 })
    }

    private static func mouthCorners(_ region: VNFaceLandmarkRegion2D?, observation: VNFaceObservation, imageSize: CGSize) -> (left: CGPoint, right: CGPoint)? {
        guard let points = landmarkPoints(region, observation: observation, imageSize: imageSize), points.count >= 4 else { return nil }
        let minimumX = points.map { $0.x }.min() ?? 0
        let maximumX = points.map { $0.x }.max() ?? 0
        let span = maximumX - minimumX
        guard span > 1 else { return nil }
        let edge = span * 0.18
        return (average(points.filter { $0.x <= minimumX + edge }), average(points.filter { $0.x >= maximumX - edge }))
    }

    private static func landmarkPoints(_ region: VNFaceLandmarkRegion2D?, observation: VNFaceObservation, imageSize: CGSize) -> [CGPoint]? {
        guard let points = region?.normalizedPoints, !points.isEmpty else { return nil }
        return points.map { RestoreFaceMath.imagePoint($0, faceBox: observation.boundingBox, imageSize: imageSize) }
    }

    private static func average(_ points: [CGPoint]) -> CGPoint {
        CGPoint(
            x: points.reduce(0) { $0 + $1.x } / CGFloat(points.count),
            y: points.reduce(0) { $0 + $1.y } / CGFloat(points.count)
        )
    }

    private static func describe(_ points: [CGPoint]) -> String {
        points.map { String(format: "(%.1f, %.1f)", $0.x, $0.y) }.joined(separator: " ")
    }

    private static func maskedPatch(image: CGImage, mask: CGImage) -> CGImage? {
        guard image.width == mask.width, image.height == mask.height else { return nil }
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: rect)
        context.setBlendMode(.destinationIn)
        context.draw(mask, in: rect)
        return context.makeImage()
    }

    private static func imageDifference(_ first: CGImage, _ second: CGImage) throws -> (mean: Double, changedPixels: Int, maximum: Int) {
        guard first.width == second.width, first.height == second.height else {
            throw RestoreError.inferenceFailed("人脸模型输入输出尺寸不一致")
        }
        let firstCanvas = try RestorePixelCanvas(width: first.width, height: first.height, source: first)
        let secondCanvas = try RestorePixelCanvas(width: second.width, height: second.height, source: second)
        return difference(
            before: firstCanvas.data,
            after: secondCanvas.data,
            width: first.width,
            height: first.height,
            bytesPerRow: firstCanvas.bytesPerRow
        )
    }

    private static func difference(
        before: NSMutableData,
        after: NSMutableData,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> (mean: Double, changedPixels: Int, maximum: Int) {
        let first = before.mutableBytes.assumingMemoryBound(to: UInt8.self)
        let second = after.mutableBytes.assumingMemoryBound(to: UInt8.self)
        var total = 0
        var maximum = 0
        var changedPixels = 0
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * bytesPerRow + x * 4
                var changed = false
                for channel in 0..<3 {
                    let delta = abs(Int(first[offset + channel]) - Int(second[offset + channel]))
                    total += delta
                    maximum = max(maximum, delta)
                    if delta > 0 { changed = true }
                }
                if changed { changedPixels += 1 }
            }
        }
        return (Double(total) / Double(width * height * 3), changedPixels, maximum)
    }
}
