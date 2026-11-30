import Foundation
import CoreGraphics

func expect(_ condition: Bool, _ message: String) {
    guard condition else {
        print("RESTORE-CASE FAIL \(message)")
        exit(1)
    }
    print("RESTORE-CASE PASS \(message)")
}

func solidImage(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) throws -> CGImage {
    let bytesPerRow = ((width * 4 + 15) / 16) * 16
    guard let data = NSMutableData(length: bytesPerRow * height) else {
        throw RestoreError.fileOperation("无法分配纯色测试图")
    }
    let bytes = data.mutableBytes.assumingMemoryBound(to: UInt8.self)
    for y in 0..<height {
        for x in 0..<width {
            let offset = y * bytesPerRow + x * 4
            bytes[offset] = red
            bytes[offset + 1] = green
            bytes[offset + 2] = blue
            bytes[offset + 3] = 255
        }
    }
    guard let provider = CGDataProvider(data: data as CFData),
          let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
          ) else {
        throw RestoreError.fileOperation("无法创建纯色测试图")
    }
    return image
}

func quadrantImage(width: Int, height: Int) throws -> CGImage {
    let bytesPerRow = ((width * 4 + 15) / 16) * 16
    guard let data = NSMutableData(length: bytesPerRow * height) else {
        throw RestoreError.fileOperation("无法分配方向测试图")
    }
    let bytes = data.mutableBytes.assumingMemoryBound(to: UInt8.self)
    for y in 0..<height {
        for x in 0..<width {
            let color: (UInt8, UInt8, UInt8)
            if x < width / 2 {
                color = y < height / 2 ? (255, 0, 0) : (0, 0, 255)
            } else {
                color = y < height / 2 ? (0, 255, 0) : (255, 255, 0)
            }
            let offset = y * bytesPerRow + x * 4
            bytes[offset] = color.0
            bytes[offset + 1] = color.1
            bytes[offset + 2] = color.2
            bytes[offset + 3] = 255
        }
    }
    guard let provider = CGDataProvider(data: data as CFData),
          let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
          ) else {
        throw RestoreError.fileOperation("无法创建方向测试图")
    }
    return image
}

func canvasPixel(_ canvas: RestorePixelCanvas, x: Int, y: Int) -> (UInt8, UInt8, UInt8, UInt8) {
    let bytes = canvas.data.mutableBytes.assumingMemoryBound(to: UInt8.self)
    let offset = y * canvas.bytesPerRow + x * 4
    return (bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
}

func maskAlpha(_ image: CGImage, x: Int, y: Int) -> UInt8 {
    let provider = image.dataProvider!
    let bytes = (provider.data! as NSData).bytes.assumingMemoryBound(to: UInt8.self)
    return bytes[y * image.bytesPerRow + x * 4 + 3]
}

let capped = RestoreMath.fittedSize(width: 4032, height: 3024, scale: 2, maxLongEdge: 4096)
expect(capped.width == 4096 && capped.height == 3072, "12MP landscape capped at 4096 with aspect ratio")

let portrait = RestoreMath.fittedSize(width: 3024, height: 4032, scale: 2, maxLongEdge: 4096)
expect(portrait.width == 3072 && portrait.height == 4096, "portrait output remains portrait")

let even = RestoreMath.fittedSize(width: 1919, height: 1079, scale: 1, maxLongEdge: 3840)
expect(even.width == 1918 && even.height == 1078, "video dimensions are even")

let actual = RestoreMath.actualScale(width: 4032, height: 3024, requested: 2, maxLongEdge: 4096)
expect(abs(actual - 4096.0 / 4032.0) < 0.00001, "actual scale reflects memory cap")

let memory = RestoreMath.estimatedMemoryMB(width: 4096, height: 3072)
expect(abs(memory - 96) < 0.001, "working memory estimate is deterministic")
let videoFaceInput = RestoreMath.nativeVideoProcessingSize(width: 3840, height: 2160)
expect(videoFaceInput.width == 1440 && videoFaceInput.height == 810, "video GFPGAN uses the same bounded native input as video super-resolution")
let portraitVideoInput = RestoreMath.nativeVideoProcessingSize(width: 1080, height: 1920)
expect(portraitVideoInput.width == 1080 && portraitVideoInput.height == 608, "portrait video is rotated to an even landscape input for native super-resolution")
let oddVideoInput = RestoreMath.nativeVideoProcessingSize(width: 607, height: 800)
expect(oddVideoInput.width == 800 && oddVideoInput.height == 608, "odd portrait video rounds to even dimensions before rotating")
let videoFaceMemory = RestoreMath.videoFaceRequiredMemoryBytes(sourceWidth: 3840, sourceHeight: 2160, outputWidth: 3840, outputHeight: 2160)
expect(videoFaceMemory == 1_038_020_096, "video GFPGAN memory reserve includes model, frame buffers, and safety margin (\(videoFaceMemory) bytes)")
expect(RestoreMath.videoFaceMemoryIsSufficient(availableBytes: videoFaceMemory, sourceWidth: 3840, sourceHeight: 2160, outputWidth: 3840, outputHeight: 2160), "video GFPGAN accepts the exact memory reserve boundary")
expect(!RestoreMath.videoFaceMemoryIsSufficient(availableBytes: videoFaceMemory - 1, sourceWidth: 3840, sourceHeight: 2160, outputWidth: 3840, outputHeight: 2160), "video GFPGAN rejects one byte below the memory reserve")
expect(RestoreMath.videoFaceRequiredMemoryBytes(sourceWidth: 1, sourceHeight: 1, outputWidth: Int.max, outputHeight: Int.max) == UInt64.max, "video GFPGAN memory estimate saturates instead of overflowing")
expect(RestoreMath.nativeVideoScaleFactor(requested: 2, supported: [4]) == 4, "video super-resolution follows the device-only 4x tier instead of the requested 2x")
expect(RestoreMath.nativeVideoScaleFactor(requested: 2, supported: [4, 2]) == 2, "video super-resolution keeps 2x when the device offers it")
expect(RestoreMath.nativeVideoScaleFactor(requested: 4, supported: [2]) == 2, "video super-resolution falls back to the largest usable tier below the request")
expect(RestoreMath.nativeVideoScaleFactor(requested: 2, supported: []) == nil, "video super-resolution reports no usable tier when the device lists none")
let fourXVideoInput = RestoreMath.nativeVideoProcessingSize(width: 1080, height: 1920, scaleFactor: 4, maxNativeOutputLongEdge: 2560)
expect(fourXVideoInput.width == 640 && fourXVideoInput.height == 360, "4x video super-resolution shrinks the input so the native frame stays inside the output cap")
let uncappedVideoInput = RestoreMath.nativeVideoProcessingSize(width: 1080, height: 1920, scaleFactor: 2, maxNativeOutputLongEdge: 4096)
expect(uncappedVideoInput.width == 1080 && uncappedVideoInput.height == 608, "a generous output cap keeps the bounded native input unchanged")
let fourXVideoMemory = RestoreMath.videoFaceRequiredMemoryBytes(
    inputWidth: 640,
    inputHeight: 360,
    nativeOutputWidth: 2560,
    nativeOutputHeight: 1440,
    outputWidth: 2160,
    outputHeight: 3840
)
expect(fourXVideoMemory == 1_018_781_696, "4x video GFPGAN memory reserve uses the probed native frame (\(fourXVideoMemory) bytes)")

func expectPreflightError(_ body: () throws -> Void, _ message: String) {
    do {
        try body()
        expect(false, "preflight should reject \(message)")
    } catch {
        expect(error.localizedDescription.contains(message), "preflight rejection explains \(message)")
    }
}

try RestorePreflight.validate(width: 3840, height: 2160, duration: 900, isVideo: true)
expect(true, "4K video at the 15 minute boundary is accepted")
try RestorePreflight.validate(width: 4000, height: 3000, duration: 60, isVideo: true)
expect(true, "video at the exact 12MP boundary is accepted")
expectPreflightError({ try RestorePreflight.validate(width: 0, height: 1080, duration: 60, isVideo: true) }, "尺寸无效")
expectPreflightError({ try RestorePreflight.validate(width: 1920, height: 1080, duration: 901, isVideo: true) }, "15 分钟")
expectPreflightError({ try RestorePreflight.validate(width: 4097, height: 2160, duration: 60, isVideo: true) }, "4K")
expectPreflightError({ try RestorePreflight.validate(width: 4000, height: 3001, duration: 60, isVideo: true) }, "4K")
expectPreflightError({ try RestorePreflight.validate(width: 1920, height: 1080, duration: .nan, isVideo: true) }, "时长")

let megabyte: Int64 = 1024 * 1024
let upscaleEstimate = RestorePreflight.estimatedOutputBytes(
    sourceBytes: 100 * megabyte,
    sourceWidth: 1920,
    sourceHeight: 1080,
    outputWidth: 3840,
    outputHeight: 2160
)
expect(upscaleEstimate == 500 * megabyte, "4K output estimate scales source bytes by pixel ratio and headroom")
let upscaleRequired = RestorePreflight.requiredExportBytes(
    sourceBytes: 100 * megabyte,
    sourceWidth: 1920,
    sourceHeight: 1080,
    outputWidth: 3840,
    outputHeight: 2160
)
expect(upscaleRequired == 1012 * megabyte, "export preflight reserves 512 MB safety space")
let downscaleEstimate = RestorePreflight.estimatedOutputBytes(
    sourceBytes: 100 * megabyte,
    sourceWidth: 4096,
    sourceHeight: 2160,
    outputWidth: 3840,
    outputHeight: 2160
)
expect(downscaleEstimate == 122_880_000, "downscaled output estimate uses the actual pixel ratio")
expect(RestorePreflight.estimatedOutputBytes(
    sourceBytes: Int64.max,
    sourceWidth: 1,
    sourceHeight: 1,
    outputWidth: 4096,
    outputHeight: 4096
) == Int64.max / 2, "output estimate saturates instead of overflowing")
expect(RestorePreflight.requiredImportBytes(sourceBytes: Int64.max) == Int64.max, "required space saturates instead of overflowing")
try RestorePreflight.validateSpace(required: upscaleRequired, available: upscaleRequired)
expectPreflightError({ try RestorePreflight.validateSpace(required: upscaleRequired, available: upscaleRequired - 1) }, "可用空间不足")
expect(RestorePreflight.requiredImportBytes(sourceBytes: 1024 * megabyte) == 1536 * megabyte, "import preflight includes source copy and safety space")

let small = RestoreMath.fittedSize(width: 640, height: 480, scale: 1.5, maxLongEdge: 3840)
expect(small.width == 960 && small.height == 720, "1.5x upscale keeps exact aspect ratio")

let pcEndpoint = "192.168.1.8:8719/report"
expect(RestorePCTransport.normalizedEndpoint(pcEndpoint) == "http://192.168.1.8:8719/report", "PC endpoint gets an HTTP scheme automatically")
expect(RestorePCTransport.route("/ping", endpoint: pcEndpoint)?.path == "/ping", "connection test uses the ping route")
expect(RestorePCTransport.route("/upload", endpoint: "https://pc.local:8719/report?old=1")?.scheme == "https", "explicit HTTPS endpoint is preserved")
expect(RestorePCTransport.normalizedEndpoint("ftp://192.168.1.8:8719/report") == nil, "unsupported PC endpoint scheme is rejected")
let encodedName = RestorePCTransport.encodedFilename("../../my clip.mov")
expect(!encodedName.contains("/") && encodedName.contains("%20"), "upload filename header cannot introduce path separators")
let timeoutMessage = RestorePCTransport.userMessage(for: URLError(.timedOut))
expect(timeoutMessage.contains("同一 Wi-Fi") && timeoutMessage.contains("start_hirestore.bat"), "timeout diagnostic explains receiver and firewall checks")
let authMessage = RestorePCTransport.userMessage(for: RestorePCError.http(401, "unauthorized"))
expect(authMessage.contains("上传密钥不一致"), "unauthorized diagnostic explains token mismatch")

let waitingDownload = RestoreDownloadProgress.waiting
expect(waitingDownload.fraction == 0 && waitingDownload.summary.contains("正在连接"), "waiting model download is distinct from zero-byte transfer")
let stalledDownload = RestoreDownloadProgress(
    phase: .downloading,
    receivedBytes: 3 * megabyte,
    totalBytes: 100 * megabyte,
    bytesPerSecond: 35 * 1024,
    elapsedSeconds: 90,
    idleSeconds: 12,
    remainingSeconds: nil,
    sourceHost: "gh-proxy.com"
)
expect(stalledDownload.summary.contains("gh-proxy.com") && stalledDownload.summary.contains("12 秒无数据"), "stalled model download reports source and idle time")
expect(!stalledDownload.summary.contains("约剩"), "stalled model download does not show a stale completion estimate")
let movingDownload = RestoreDownloadProgress(
    phase: .downloading,
    receivedBytes: 50 * megabyte,
    totalBytes: 100 * megabyte,
    bytesPerSecond: Double(megabyte) / 2,
    elapsedSeconds: 100,
    idleSeconds: 0,
    remainingSeconds: 100,
    sourceHost: "ghfast.top"
)
expect(movingDownload.fraction == 0.5 && movingDownload.summary.contains("约剩 1分40秒"), "moving model download reports progress and remaining time")
let verifyingDownload = RestoreDownloadProgress(
    phase: .verifying,
    receivedBytes: 100 * megabyte,
    totalBytes: 100 * megabyte,
    bytesPerSecond: Double(megabyte),
    elapsedSeconds: 100,
    idleSeconds: 0,
    remainingSeconds: nil,
    sourceHost: "github.com"
)
expect(verifyingDownload.fraction == 1 && verifyingDownload.summary.contains("正在校验"), "completed model transfer enters verification without claiming installation")
expect(RestoreMath.formatSpeed(1024) == "1.0 KB/s" && RestoreMath.downloadDuration(90) == "1分30秒", "download diagnostics format speed and duration consistently")

let manyLines = (0..<1005).map { "line \($0)" }
expect(RestoreJournal.compact(manyLines).count == 1000, "runtime journal keeps only the latest 1000 lines")
let largeLines = (0..<1000).map { _ in String(repeating: "x", count: 1000) }
let compacted = RestoreJournal.compact(largeLines)
expect(compacted.joined(separator: "\n").utf8.count <= 512 * 1024, "runtime journal respects its byte cap")
let exportedLog = try RestoreJournal.exportSnapshot(details: "selftest device")
expect(exportedLog.lastPathComponent.hasPrefix("HiRestore-runtime-") && exportedLog.pathExtension == "log", "runtime journal exports a recognizable local log file")
expect(try String(contentsOf: exportedLog, encoding: .utf8).contains("selftest device"), "exported log includes device diagnostics")
try? FileManager.default.removeItem(at: exportedLog)

let singleAITile = RestoreAIMath.tilePlan(width: 300, height: 200, tileSize: 384, overlap: 8, outputScale: 1)
expect(singleAITile.count == 1 && singleAITile[0].originX == 0 && singleAITile[0].originY == 0, "small AI image uses one padded tile")
let edgeAITiles = RestoreAIMath.tilePlan(width: 384, height: 384, tileSize: 384, overlap: 8, outputScale: 1)
expect(edgeAITiles.count == 1 && edgeAITiles[0].originX == 0, "exact-size AI image does not create empty edge tiles")
let phoneAITiles = RestoreAIMath.tilePlan(width: 585, height: 790, tileSize: 384, overlap: 8, outputScale: 2)
expect(phoneAITiles.count == 6, "585x790 AI image uses a complete 2x3 tile grid")
expect(Set(phoneAITiles.map { $0.originX }) == Set([0, 201]), "AI columns do not add a redundant overlapping tile")
expect(Set(phoneAITiles.map { $0.originY }) == Set([0, 368, 406]), "AI rows cover the full photo height")
expect(phoneAITiles.contains { $0.originX == 0 && $0.originY == 0 }, "AI tile grid starts at the top-left photo boundary")
expect(phoneAITiles.contains { $0.originX == 201 && $0.originY == 406 }, "AI edge tiles stay anchored to the right and bottom photo boundaries")
expect(phoneAITiles.allSatisfy { $0.originX >= 0 && $0.originX + 384 <= 585 && $0.originY >= 0 && $0.originY + 384 <= 790 }, "AI tiles never extend beyond the source photo")
let firstPhoneTile = phoneAITiles.first { $0.originX == 0 && $0.originY == 0 }!
let rightPhoneTile = phoneAITiles.first { $0.originX == 201 && $0.originY == 0 }!
let lowerPhoneTile = phoneAITiles.first { $0.originX == 0 && $0.originY == 368 }!
let bottomPhoneTile = phoneAITiles.first { $0.originX == 0 && $0.originY == 406 }!
expect(firstPhoneTile.overlapRight == 183 && rightPhoneTile.overlapLeft == 183, "edge anchoring records the actual 183px horizontal overlap")
expect(lowerPhoneTile.overlapBottom == 346 && bottomPhoneTile.overlapTop == 346, "edge anchoring records the actual 346px vertical overlap")
let largeOverlapWeightsSum = (201..<384).allSatisfy { pixel in
    let first = RestoreAIMath.featherWeight(pixel: pixel, origin: 0, size: 384, sourceOrigin: 0, sourceSize: 384, sourceImageSize: 585, halo: Double(firstPhoneTile.overlapRight))
    let second = RestoreAIMath.featherWeight(pixel: pixel, origin: 201, size: 384, sourceOrigin: 201, sourceSize: 384, sourceImageSize: 585, halo: Double(rightPhoneTile.overlapLeft))
    return abs(first + second - 1) < 0.00001
}
expect(largeOverlapWeightsSum, "actual large-overlap feather weights remain complementary without darkening")
expect(RestoreAIMath.featherWeight(pixel: 184, origin: 0, size: 384, sourceOrigin: 0, sourceSize: 384, sourceImageSize: 585, halo: Double(firstPhoneTile.overlapRight)) == 1, "large-overlap feathering does not dim pixels before the overlap begins")
let wideAITiles = RestoreAIMath.tilePlan(width: 800, height: 100, tileSize: 384, overlap: 8, outputScale: 1)
expect(wideAITiles.map { $0.originX } == [0, 368, 416], "wide AI images anchor the final column after regular overlap")
expect(RestoreAIMath.featherWeight(pixel: 0, origin: 0, size: 384, sourceOrigin: 0, sourceSize: 384, sourceImageSize: 585, halo: 8) == 1, "AI source left edge keeps full tile weight")
expect(RestoreAIMath.featherWeight(pixel: 383, origin: 201, size: 384, sourceOrigin: 201, sourceSize: 384, sourceImageSize: 585, halo: 8) == 1, "AI source right edge keeps full tile weight")
let overlapWeightsSum = (368..<384).allSatisfy { pixel in
    let first = RestoreAIMath.featherWeight(pixel: pixel, origin: 0, size: 384, sourceOrigin: 0, sourceSize: 384, sourceImageSize: 800, halo: 16)
    let second = RestoreAIMath.featherWeight(pixel: pixel, origin: 368, size: 384, sourceOrigin: 368, sourceSize: 384, sourceImageSize: 800, halo: 16)
    return abs(first + second - 1) < 0.00001
}
expect(overlapWeightsSum, "AI feather weights span the full overlap and sum to one")
let cappedEdgeWeight = RestoreAIMath.featherWeight(pixel: 6263, origin: 5880, size: 384, sourceOrigin: 5880, sourceSize: 384, sourceImageSize: 8192, halo: 16)
expect(abs(cappedEdgeWeight - 1.0 / 16) < 0.00001, "AI feather edge detection uses source dimensions after output capping")
let sourceEdgeWeight = RestoreAIMath.featherWeight(pixel: 8191, origin: 7908, size: 384, sourceOrigin: 7908, sourceSize: 384, sourceImageSize: 8192, halo: 16)
expect(sourceEdgeWeight == 1, "AI source boundary keeps full tile weight")
expect(RestoreAIMath.tilePlan(width: 100, height: 100, tileSize: 16, overlap: 8, outputScale: 1).isEmpty, "invalid AI tile geometry is rejected")
expect(RestoreAIMath.tilePlan(width: 100, height: 100, tileSize: 384, overlap: 8, outputScale: 0).isEmpty, "invalid AI output scale is rejected")
try RestoreAIMath.validateSource(width: 8192, height: 4882)
expect(true, "AI source accepts the documented geometry boundary")
expectPreflightError({ try RestoreAIMath.validateSource(width: 8193, height: 100) }, "8192")
expectPreflightError({ try RestoreAIMath.validateOutput(width: 8000, height: 4001) }, "32MP")
try RestoreAIMath.validateOutput(width: 8000, height: 4000)
expect(true, "AI super-resolution accepts a 32MP output")

let srSpec = RestoreModelCatalog.spec(for: .localSRFast)!
let realSpec = RestoreModelCatalog.spec(for: .realESRGAN)!
expect(realSpec.isBundled && realSpec.totalByteCount == 33580688 && realSpec.artifacts.isEmpty, "RealESRGAN is packaged offline at its verified size")
expect(realSpec.inputName == "image" && realSpec.outputName == "out", "RealESRGAN tensor names match the verified model")
expect(realSpec.inputShape == [1, 3, 384, 384] && realSpec.outputShape == [1, 3, 768, 768], "RealESRGAN tensor shapes match the verified model")
expect(realSpec.dataType == .float32 && realSpec.compute == .gpu && realSpec.overlap == 32, "RealESRGAN uses its verified FP32 tensor interface with GPU tiling")
expect(realSpec.upscaleFactor == 2 && srSpec.upscaleFactor == 4, "super-resolution summaries distinguish 2x and 4x models")
expect(RestoreModelCatalog.all.count == 3, "model catalog includes RealESRGAN, LocalSR Fast, and GFPGAN")
let faceSpec = RestoreModelCatalog.spec(for: .gfpgan)!
expect(faceSpec.version == "1.3.0" && faceSpec.dataType == .float32 && faceSpec.interface == .image && faceSpec.inputName == "x_1" && faceSpec.outputName == "activation_out", "GFPGAN uses its verified FP32 image feature names")
expect(faceSpec.compute == .cpu, "GFPGAN avoids GPU weight expansion on 4 GB iPhones")
expect(faceSpec.tileSize == 512 && faceSpec.totalByteCount == 64270667, "GFPGAN uses a verified 512px interface and pinned precompiled package size")
expect(faceSpec.bundleRelativePath == "gfpgan.mlmodelc" && faceSpec.artifacts[0].isArchive, "GFPGAN installs the precompiled ML Program without device compilation")
expect(RestoreModelCatalog.all.allSatisfy({ RestoreModelStorage.compiledURL(root: URL(fileURLWithPath: "/models"), spec: $0).pathExtension.lowercased() == "mlmodelc" }), "every installed model path preserves the Core ML bundle extension")
let modelStorageRoot = FileManager.default.temporaryDirectory.appendingPathComponent("HiRestore-model-storage-\(UUID().uuidString)", isDirectory: true)
defer { try? FileManager.default.removeItem(at: modelStorageRoot) }
let legacyFaceURL = RestoreModelStorage.legacyCompiledURL(root: modelStorageRoot, spec: faceSpec)
try FileManager.default.createDirectory(at: legacyFaceURL, withIntermediateDirectories: true)
try Data("compiled-model".utf8).write(to: legacyFaceURL.appendingPathComponent("model.espresso.net"))
let migratedFaceURL = try RestoreModelStorage.resolveCompiledModel(root: modelStorageRoot, spec: faceSpec)
expect(migratedFaceURL == RestoreModelStorage.compiledURL(root: modelStorageRoot, spec: faceSpec) && migratedFaceURL.pathExtension == "mlmodelc", "legacy GFPGAN migrates to a versioned mlmodelc bundle")
let migratedContents = try Data(contentsOf: migratedFaceURL.appendingPathComponent("model.espresso.net"))
expect(!FileManager.default.fileExists(atPath: legacyFaceURL.path) && migratedContents == Data("compiled-model".utf8), "legacy model migration preserves compiled files without copying or downloading")
expect(try RestoreModelStorage.resolveCompiledModel(root: modelStorageRoot, spec: faceSpec) == migratedFaceURL, "model path resolution is stable after migration")
expect(faceSpec.artifacts[0].sha256 == "86be14dff1d5a9f24e4634c9fc8206641a332b289b200702e36e7a608dae25b8", "GFPGAN verifies the published precompiled package with SHA-256")
expect(faceSpec.artifacts[0].downloadURLs.allSatisfy { URL(string: $0)?.scheme == "https" }, "GFPGAN downloads only over HTTPS")
let faceSources = faceSpec.artifacts[0].downloadURLs
expect(faceSources.count == 3 && faceSources[0].contains("gh-proxy.com/") && faceSources[1].contains("ghfast.top/") && faceSources[2].contains("github.com/"), "GFPGAN prefers accelerated mirrors and keeps the official fallback")
expect(faceSources.allSatisfy { $0.hasSuffix("/gfpgan-mlprogram.zip") }, "GFPGAN mirrors serve the same pinned precompiled package")
let landmarkCenter = RestoreFaceMath.imagePoint(CGPoint(x: 0.5, y: 0.5), faceBox: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), imageSize: CGSize(width: 1000, height: 800))
expect(abs(landmarkCenter.x - 500) < 0.0001 && abs(landmarkCenter.y - 400) < 0.0001, "Vision landmarks map into upper-left image coordinates")
let landmarkOffset = RestoreFaceMath.imagePoint(CGPoint(x: 0.6, y: 0.7), faceBox: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), imageSize: CGSize(width: 1000, height: 800))
expect(abs(landmarkOffset.x - 550) < 0.0001 && abs(landmarkOffset.y - 320) < 0.0001, "Vision landmark offsets are normalized within the face bounding box")
let identityFace = RestoreFaceMath.similarityTransform(from: RestoreFaceMath.template)!
expect(abs(identityFace.matrix.a - 1) < 0.000001 && abs(identityFace.matrix.d - 1) < 0.000001 && abs(identityFace.matrix.tx) < 0.000001 && abs(identityFace.matrix.ty) < 0.000001, "face alignment identity transform preserves the 512px template")
let scaledFaceSource = RestoreFaceMath.template.map { CGPoint(x: $0.x * 0.4 + 300, y: $0.y * 0.4 - 80) }
let scaledFace = RestoreFaceMath.similarityTransform(from: scaledFaceSource)!
expect((0..<5).allSatisfy { index in
    let point = scaledFace.apply(scaledFaceSource[index])
    let expected = RestoreFaceMath.template[index]
    return abs(point.x - expected.x) < 0.0001 && abs(point.y - expected.y) < 0.0001
}, "face alignment recovers scale and translation without drift")
let angle = 0.3
let rotatedFaceSource = RestoreFaceMath.template.map { point in
    CGPoint(x: cos(angle) * point.x - sin(angle) * point.y, y: sin(angle) * point.x + cos(angle) * point.y)
}
let rotatedFace = RestoreFaceMath.similarityTransform(from: rotatedFaceSource)!
expect((0..<5).allSatisfy { index in
    let point = rotatedFace.apply(rotatedFaceSource[index])
    let expected = RestoreFaceMath.template[index]
    return abs(point.x - expected.x) < 0.0001 && abs(point.y - expected.y) < 0.0001
}, "face alignment removes in-plane face rotation")
expect(RestoreFaceMath.similarityTransform(from: Array(repeating: CGPoint(x: 10, y: 10), count: 5)) == nil, "face alignment rejects degenerate landmarks")
let uploadedSourceFive = [
    CGPoint(x: 275.0, y: 382.1667), CGPoint(x: 348.3333, y: 364.6667),
    CGPoint(x: 321.0, y: 431.0), CGPoint(x: 296.0, y: 453.0), CGPoint(x: 366.0, y: 438.0)
]
let uploadedInputTransform = RestoreFaceMath.similarityTransform(from: uploadedSourceFive)!
let restoredFiveSample = [
    CGPoint(x: 194.0, y: 238.5), CGPoint(x: 319.3333, y: 239.0),
    CGPoint(x: 255.3333, y: 335.3333), CGPoint(x: 200.0, y: 360.0), CGPoint(x: 319.0, y: 362.0)
]
let outputToSource = RestoreFaceMath.similarityTransform(from: restoredFiveSample, to: uploadedSourceFive)!
let outputRemapResidual = zip(restoredFiveSample, uploadedSourceFive).map { point -> Double in
    let mapped = outputToSource.apply(point.0)
    let deltaX = Double(mapped.x - point.1.x)
    let deltaY = Double(mapped.y - point.1.y)
    return (deltaX * deltaX + deltaY * deltaY).squareRoot()
}.max() ?? .infinity
let oldRoundTripResidual = zip(restoredFiveSample, uploadedSourceFive).map { point -> Double in
    let mapped = point.0.applying(uploadedInputTransform.matrix.inverted())
    let deltaX = Double(mapped.x - point.1.x)
    let deltaY = Double(mapped.y - point.1.y)
    return (deltaX * deltaX + deltaY * deltaY).squareRoot()
}.max() ?? .infinity
expect(outputRemapResidual < 5, "real GFPGAN output five points realign to the uploaded source face within source-pixel accuracy (\(outputRemapResidual)px)")
expect(oldRoundTripResidual > outputRemapResidual + 0.25, "direct output-to-source mapping improves on reusing the input inverse transform (\(oldRoundTripResidual)px versus \(outputRemapResidual)px)")
let alignmentTransform = RestoreFaceTransform(
    matrix: CGAffineTransform(a: 2, b: 0, c: 0, d: 2, tx: 8, ty: 12),
    scale: 2
)
let alignmentSource = try quadrantImage(width: 64, height: 64)
let alignedImage = try RestoreFaceMath.alignedImage(source: alignmentSource, transform: alignmentTransform, size: 128)
let alignedCanvas = try RestorePixelCanvas(width: 128, height: 128, source: alignedImage)
let alignedTopLeft = canvasPixel(alignedCanvas, x: 40, y: 44)
let alignedTopRight = canvasPixel(alignedCanvas, x: 104, y: 44)
let alignedBottomLeft = canvasPixel(alignedCanvas, x: 40, y: 108)
let alignedBottomRight = canvasPixel(alignedCanvas, x: 104, y: 108)
expect(alignedTopLeft.0 > 240 && alignedTopLeft.1 == 0 && alignedTopLeft.2 == 0, "aligned face preserves the upper-left source quadrant (\(alignedTopLeft))")
expect(alignedTopRight.0 == 0 && alignedTopRight.1 > 240 && alignedTopRight.2 == 0, "aligned face preserves the upper-right source quadrant (\(alignedTopRight))")
expect(alignedBottomLeft.0 == 0 && alignedBottomLeft.1 == 0 && alignedBottomLeft.2 > 240, "aligned face preserves the lower-left source quadrant (\(alignedBottomLeft))")
expect(alignedBottomRight.0 > 240 && alignedBottomRight.1 > 240 && alignedBottomRight.2 == 0, "aligned face preserves the lower-right source quadrant (\(alignedBottomRight))")
let pasteSource = try solidImage(width: 128, height: 128, red: 255, green: 0, blue: 0)
let pastePatch = try solidImage(width: 64, height: 64, red: 0, green: 255, blue: 0)
let pasteCanvas = try RestorePixelCanvas(width: 256, height: 256, source: pasteSource)
let pasteTemplate = RestoreFaceMath.template.map { CGPoint(x: $0.x / 8, y: $0.y / 8) }
let pasteTransform = RestoreFaceMath.similarityTransform(
    from: pasteTemplate,
    to: pasteTemplate.map { CGPoint(x: $0.x * 0.5 + 20, y: $0.y * 0.5 + 20) }
)!
RestoreFaceMath.paste(patch: pastePatch, transform: pasteTransform, source: pasteSource, canvas: pasteCanvas)
let transformedPatchPoint = CGPoint(x: 32, y: 32)
let transformedSourcePoint = transformedPatchPoint.applying(pasteTransform.matrix)
let transformedCanvasPoint = CGPoint(
    x: transformedSourcePoint.x * Double(pasteCanvas.width) / Double(pasteSource.width),
    y: transformedSourcePoint.y * Double(pasteCanvas.height) / Double(pasteSource.height)
)
let pastedPixel = canvasPixel(pasteCanvas, x: Int(transformedCanvasPoint.x), y: Int(transformedCanvasPoint.y))
expect(pastedPixel.0 == 0 && pastedPixel.1 > 240 && pastedPixel.2 == 0, "face patch is drawn at the transformed image location without vertical mirroring")
let identityCanvas = try RestorePixelCanvas(width: 128, height: 128, source: pasteSource)
let orientationSource = try quadrantImage(width: 64, height: 64)
let orientationPatch = try RestorePixelCanvas(width: 64, height: 64, source: orientationSource).makeImage()
let identityOutsideBefore = canvasPixel(identityCanvas, x: 120, y: 120)
RestoreFaceMath.paste(
    patch: orientationPatch,
    transform: RestoreFaceMath.similarityTransform(from: RestoreFaceMath.template)!,
    source: pasteSource,
    canvas: identityCanvas
)
let identityTopLeft = canvasPixel(identityCanvas, x: 16, y: 20)
let identityTopRight = canvasPixel(identityCanvas, x: 48, y: 20)
let identityBottomLeft = canvasPixel(identityCanvas, x: 16, y: 48)
let identityBottomRight = canvasPixel(identityCanvas, x: 48, y: 48)
let identityOutside = canvasPixel(identityCanvas, x: 120, y: 120)
expect(identityTopLeft.0 > 240 && identityTopLeft.1 == 0 && identityTopLeft.2 == 0, "identity face patch preserves the top-left quadrant (\(identityTopLeft))")
expect(identityTopRight.0 == 0 && identityTopRight.1 > 240 && identityTopRight.2 == 0, "identity face patch preserves the top-right quadrant (\(identityTopRight))")
expect(identityBottomLeft.0 == 0 && identityBottomLeft.1 == 0 && identityBottomLeft.2 > 240, "identity face patch preserves the bottom-left quadrant (\(identityBottomLeft))")
expect(identityBottomRight.0 > 240 && identityBottomRight.1 > 240 && identityBottomRight.2 == 0, "identity face patch preserves the bottom-right quadrant (\(identityBottomRight))")
expect(identityOutside == identityOutsideBefore, "identity face patch leaves the lower image area unchanged (before=\(identityOutsideBefore), after=\(identityOutside))")
expect(RestoreFaceMath.featherAlpha(pixelX: 256, pixelY: 281, size: 512) == 1, "face feather keeps the central facial area fully opaque")
expect(RestoreFaceMath.featherAlpha(pixelX: 0, pixelY: 0, size: 512) == 0, "face feather leaves the aligned crop border transparent")
expect(RestoreFaceMath.featherAlpha(pixelX: 256, pixelY: 470, size: 512) == 1, "face feather covers the upper chest below the chin")
expect(RestoreFaceMath.featherAlpha(pixelX: 256, pixelY: 1, size: 512) < 1, "face feather fades at the aligned crop border")
expect(RestoreFaceMath.featherAlpha(pixelX: 256, pixelY: 10, size: 512) < RestoreFaceMath.featherAlpha(pixelX: 256, pixelY: 80, size: 512), "face feather fades continuously toward the forehead")
let faceMask = try RestoreFaceMath.featherMask(size: 64)
expect(faceMask.width == 64 && faceMask.height == 64, "face feather mask matches the inference patch dimensions")
let amplificationBase = try solidImage(width: 8, height: 8, red: 0, green: 0, blue: 0)
let amplificationModel = try solidImage(width: 8, height: 8, red: 100, green: 50, blue: 25)
let amplified = try RestoreFaceMath.blendedRestoration(restored: amplificationModel, aligned: amplificationBase, strength: 1.35)
let amplifiedCanvas = try RestorePixelCanvas(width: 8, height: 8, source: amplified)
let amplifiedPixel = canvasPixel(amplifiedCanvas, x: 4, y: 4)
expect(amplifiedPixel.0 == 135 && amplifiedPixel.1 == 68 && amplifiedPixel.2 == 34, "photo restoration strength amplifies the GFPGAN detail delta (\(amplifiedPixel))")
let videoBlended = try RestoreFaceMath.blendedRestoration(restored: amplificationModel, aligned: amplificationBase, strength: 0.75)
let videoBlendedCanvas = try RestorePixelCanvas(width: 8, height: 8, source: videoBlended)
let videoBlendedPixel = canvasPixel(videoBlendedCanvas, x: 4, y: 4)
expect(videoBlendedPixel.0 == 75 && videoBlendedPixel.1 == 38 && videoBlendedPixel.2 == 19, "video restoration applies the stronger GFPGAN delta across the full face (\(videoBlendedPixel))")
let sourceMaskPoint = uploadedSourceFive[0]
let sourceMaskInPatch = sourceMaskPoint.applying(outputToSource.matrix.inverted())
let maskRoundTrip = sourceMaskInPatch.applying(outputToSource.matrix)
let maskRoundTripError = hypot(maskRoundTrip.x - sourceMaskPoint.x, maskRoundTrip.y - sourceMaskPoint.y)
expect(maskRoundTripError < 0.0001, "video face boundary maps source landmarks through the paste inverse without drifting (\(maskRoundTripError)px)")
let alignedMaskPoint = uploadedInputTransform.apply(sourceMaskPoint)
let legacyMaskPosition = alignedMaskPoint.applying(outputToSource.matrix)
let legacyMaskError = hypot(legacyMaskPosition.x - sourceMaskPoint.x, legacyMaskPosition.y - sourceMaskPoint.y)
expect(legacyMaskError > 0.1, "reusing input-aligned coordinates would drift the face boundary (\(legacyMaskError)px)")
let loggedInputTransform = RestoreFaceTransform(
    matrix: CGAffineTransform(a: 0.417264248, b: -0.024790064, c: 0.024790064, d: 0.417264248, tx: -11.2, ty: -105.2),
    scale: 0.418
)
let loggedPasteTransform = CGAffineTransform(a: 2.373554074, b: 0.107782460, c: -0.107782460, d: 2.373554074, tx: 4.6, ty: 260.8)
let loggedSourceBoundary = CGPoint(x: 734.0, y: 854.7)
let loggedLegacyBoundary = loggedInputTransform.apply(loggedSourceBoundary).applying(loggedPasteTransform)
let loggedLegacyBoundaryError = hypot(loggedLegacyBoundary.x - loggedSourceBoundary.x, loggedLegacyBoundary.y - loggedSourceBoundary.y)
expect(loggedLegacyBoundaryError > 5, "build 42 real transforms displaced the face boundary by more than 5 source pixels (\(loggedLegacyBoundaryError)px)")
let contourTransform = RestoreFaceTransform(
    matrix: CGAffineTransform(a: 2, b: 0, c: 0, d: 2, tx: 8, ty: 12),
    scale: 2
)
let faceContour = [
    CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 10),
    CGPoint(x: 30, y: 30), CGPoint(x: 10, y: 30)
]
let contourMask = try RestoreFaceMath.contourMask(size: 128, contour: faceContour, transform: contourTransform)
let contourCenterAlpha = maskAlpha(contourMask, x: 48, y: 48)
expect(contourCenterAlpha >= 250, "face contour keeps the aligned facial interior opaque (\(contourCenterAlpha))")
expect(maskAlpha(contourMask, x: 40, y: 40) == 255 && maskAlpha(contourMask, x: 56, y: 56) == 255, "full-face contour mask leaves eye and lip areas opaque without protection holes")
expect(maskAlpha(contourMask, x: 110, y: 110) == 0, "face contour excludes forehead and background outside the transformed polygon")
let contourOutsideEdge = maskAlpha(contourMask, x: 24, y: 48)
expect(contourOutsideEdge > 0 && contourOutsideEdge < 255, "face contour fades inward outside its transformed edge")
let contourInsideEdge = maskAlpha(contourMask, x: 30, y: 48)
expect(contourInsideEdge > contourOutsideEdge, "face contour follows the transformed face geometry instead of a fixed ellipse")
let restoredContourMask = try RestoreFaceMath.contourMask(
    size: 128,
    contour: faceContour,
    transform: RestoreFaceTransform(matrix: .identity, scale: 1)
)
let restoredContourCenterAlpha = maskAlpha(restoredContourMask, x: 20, y: 20)
expect(restoredContourCenterAlpha >= 230, "restored-output contour mask stays in the GFPGAN output coordinate space (\(restoredContourCenterAlpha))")
let belowChinAlpha = maskAlpha(contourMask, x: 48, y: 120)
expect(belowChinAlpha == 0, "face contour mask does not add a separate rectangular neck or chest region (\(belowChinAlpha))")
expect((0..<128).allSatisfy({ maskAlpha(contourMask, x: $0, y: 127) == 0 }), "face contour mask leaves the entire crop bottom transparent without a rectangular frame")
expect((0..<128).allSatisfy({ maskAlpha(contourMask, x: 127, y: $0) == 0 }), "face contour mask leaves the entire crop right edge transparent without a rectangular frame")
let lowerContourSamples = [73, 76, 79, 82].map { Double(maskAlpha(contourMask, x: 48, y: $0)) }
expect(zip(lowerContourSamples, lowerContourSamples.dropFirst()).allSatisfy({ $0 > $1 }), "face contour lower boundary falls off continuously instead of reaching a rectangular plateau (\(lowerContourSamples))")
let sideContourSamples = [69, 72, 75, 78].map { Double(maskAlpha(contourMask, x: $0, y: 48)) }
expect(zip(sideContourSamples, sideContourSamples.dropFirst()).allSatisfy({ $0 > $1 }), "face contour side boundary falls off continuously instead of forming a vertical frame (\(sideContourSamples))")

func testContourRMS(_ first: [CGPoint], _ second: [CGPoint]) -> Double {
    guard first.count == second.count, !first.isEmpty else { return 0 }
    let total = zip(first, second).reduce(0.0) { sum, pair in
        let deltaX = Double(pair.0.x - pair.1.x)
        let deltaY = Double(pair.0.y - pair.1.y)
        return sum + deltaX * deltaX + deltaY * deltaY
    }
    return (total / Double(first.count)).squareRoot()
}

let temporalContour = (0..<16).map { index -> CGPoint in
    let angle = Double(index) / 16 * 2 * Double.pi
    return CGPoint(x: 256 + cos(angle) * 100, y: 256 + sin(angle) * 120)
}
let temporalJitter = temporalContour.map { CGPoint(x: $0.x + 8, y: $0.y - 3) }
let temporalIdentity = RestoreFaceTransform(matrix: .identity, scale: 1)
let temporalShifted = RestoreFaceTransform(
    matrix: CGAffineTransform(a: 1, b: 0, c: 0, d: 1, tx: 12, ty: -4),
    scale: 1
)
var temporalTracker = RestoreFaceTemporalTracker()
temporalTracker.beginFrame()
let temporalFirst = temporalTracker.sample(
    contour: temporalContour,
    outputTransform: temporalIdentity,
    sourceCenter: CGPoint(x: 300, y: 300),
    faceSize: 240
)
expect(!temporalFirst.matched && temporalFirst.contour.count == 64, "first video face establishes a normalized temporal track")
temporalTracker.beginFrame()
let temporalSecond = temporalTracker.sample(
    contour: temporalJitter,
    outputTransform: temporalShifted,
    sourceCenter: CGPoint(x: 301, y: 299),
    faceSize: 240
)
let temporalSmoothedContourDelta = zip(temporalFirst.contour, temporalSecond.contour).map {
    hypot(Double($0.x - $1.x), Double($0.y - $1.y))
}.reduce(0, +) / Double(temporalFirst.contour.count)
expect(temporalSecond.matched && temporalSecond.contourCorrection > 7 && temporalSecond.contourCorrection < 9, "matched video face reports real contour jitter (\(temporalSecond.contourCorrection)px)")
expect(temporalSmoothedContourDelta > 1 && temporalSmoothedContourDelta < 7, "temporal contour smoothing reduces frame-to-frame boundary motion (\(temporalSmoothedContourDelta)px)")
expect(temporalSecond.transformCorrection > 10, "matched video face reports output-transform jitter (\(temporalSecond.transformCorrection)px)")
let temporalSmoothedTransformDelta = testContourRMS(
    RestoreFaceMath.template.map(temporalSecond.outputTransform.apply),
    RestoreFaceMath.template.map(temporalShifted.apply)
)
let temporalRawTransformDelta = testContourRMS(
    RestoreFaceMath.template.map(temporalIdentity.apply),
    RestoreFaceMath.template.map(temporalShifted.apply)
)
expect(temporalSmoothedTransformDelta > 0.1 && temporalSmoothedTransformDelta < temporalRawTransformDelta * 0.8, "temporal transform smoothing pulls GFPGAN paste geometry toward the stable track (\(temporalSmoothedTransformDelta)px)")

var cyclicTracker = RestoreFaceTemporalTracker()
cyclicTracker.beginFrame()
let cyclicFirst = cyclicTracker.sample(
    contour: temporalContour,
    outputTransform: temporalIdentity,
    sourceCenter: CGPoint(x: 300, y: 300),
    faceSize: 240
)
cyclicTracker.beginFrame()
let shiftedContour = Array(cyclicFirst.contour.dropFirst(7)) + Array(cyclicFirst.contour.prefix(7))
let cyclicSecond = cyclicTracker.sample(
    contour: shiftedContour,
    outputTransform: temporalIdentity,
    sourceCenter: CGPoint(x: 300, y: 300),
    faceSize: 240
)
let cyclicUnalignedError = testContourRMS(cyclicFirst.contour, shiftedContour)
expect(cyclicSecond.matched && cyclicUnalignedError > 50 && cyclicSecond.contourCorrection < 5, "temporal contour alignment absorbs cyclic landmark starting-point changes (\(cyclicUnalignedError)px to \(cyclicSecond.contourCorrection)px)")

var separateTracker = RestoreFaceTemporalTracker()
separateTracker.beginFrame()
_ = separateTracker.sample(contour: temporalContour, outputTransform: temporalIdentity, sourceCenter: CGPoint(x: 100, y: 200), faceSize: 240)
let secondFaceContour = temporalContour.map { CGPoint(x: $0.x + 400, y: $0.y) }
_ = separateTracker.sample(contour: secondFaceContour, outputTransform: temporalIdentity, sourceCenter: CGPoint(x: 700, y: 200), faceSize: 240)
separateTracker.beginFrame()
let separateFirstFace = separateTracker.sample(contour: temporalJitter, outputTransform: temporalShifted, sourceCenter: CGPoint(x: 101, y: 199), faceSize: 240)
let separateSecondFace = separateTracker.sample(contour: secondFaceContour, outputTransform: temporalIdentity, sourceCenter: CGPoint(x: 701, y: 199), faceSize: 240)
expect(separateFirstFace.matched && separateFirstFace.contourCorrection > 7 && separateFirstFace.contourCorrection < 9, "nearby faces keep independent temporal tracks")
expect(separateSecondFace.matched && separateSecondFace.contourCorrection < 0.001 && separateSecondFace.transformCorrection < 0.001, "second nearby face does not inherit the first face's jitter")

var expiringTracker = RestoreFaceTemporalTracker()
expiringTracker.beginFrame()
_ = expiringTracker.sample(contour: temporalContour, outputTransform: temporalIdentity, sourceCenter: CGPoint(x: 300, y: 300), faceSize: 240)
for _ in 0..<12 { expiringTracker.beginFrame() }
let retainedTrack = expiringTracker.sample(contour: temporalContour, outputTransform: temporalIdentity, sourceCenter: CGPoint(x: 300, y: 300), faceSize: 240)
for _ in 0..<13 { expiringTracker.beginFrame() }
let expiredTrack = expiringTracker.sample(contour: temporalContour, outputTransform: temporalIdentity, sourceCenter: CGPoint(x: 300, y: 300), faceSize: 240)
expect(retainedTrack.matched, "face temporal track survives the documented missed-frame window")
expect(!expiredTrack.matched, "face temporal track expires instead of stabilizing a returning stranger")

func rotationTransform(_ angle: Double) -> RestoreFaceTransform {
    RestoreFaceTransform(
        matrix: CGAffineTransform(
            a: cos(angle), b: sin(angle),
            c: -sin(angle), d: cos(angle),
            tx: 0, ty: 0
        ),
        scale: 1
    )
}
var rotationTracker = RestoreFaceTemporalTracker()
rotationTracker.beginFrame()
_ = rotationTracker.sample(contour: temporalContour, outputTransform: rotationTransform(170 * Double.pi / 180), sourceCenter: CGPoint(x: 300, y: 300), faceSize: 240)
rotationTracker.beginFrame()
let wrappedRotation = rotationTracker.sample(contour: temporalContour, outputTransform: rotationTransform(-170 * Double.pi / 180), sourceCenter: CGPoint(x: 300, y: 300), faceSize: 240)
let wrappedAngle = atan2(wrappedRotation.outputTransform.matrix.b, wrappedRotation.outputTransform.matrix.a)
expect(wrappedRotation.matched && abs(wrappedAngle) > 2.9, "temporal rotation interpolation takes the short path across the angle boundary")

let encodedModelID = try JSONEncoder().encode(RestoreModelID.realESRGAN)
let decodedModelID = try JSONDecoder().decode(RestoreModelID.self, from: encodedModelID)
expect(decodedModelID == .realESRGAN, "selected super-resolution model survives Codable settings round trips")

expect(srSpec.inputName == "image" && srSpec.outputName == "out", "LocalSR tensor names match the verified model")
expect(srSpec.inputShape == [1, 3, 384, 384] && srSpec.outputShape == [1, 3, 1536, 1536], "LocalSR tensor shapes match the verified model")
let localSRHashes = [
    "analytics/coremldata.bin": "9b6fc17c23f6b4e8330528fb4d014f0df1bded922b697ce911c293576861b738",
    "coremldata.bin": "350271dcda9bbd7e6f09da636e182536629707d230bb3a8b358fa1130c2ce589",
    "metadata.json": "33c6b596410829f25736947cac469f578277a6d39261180a67367e04ce60f915",
    "model.mil": "b5aaef64302fa4d12134880bd40f08e1408b45bf4b8a24d4088e76fda6f5f321",
    "weights/weight.bin": "00d5b0fd5d96cdfa5d87b466704dedbe4b51dcc291f4dd853308ac7b3378fb73"
]
expect(srSpec.totalByteCount == 350670, "LocalSR artifact sizes are pinned")
expect(srSpec.artifacts.allSatisfy { localSRHashes[String($0.relativePath.dropFirst(srSpec.bundleRelativePath.count + 1))] == $0.sha256 }, "LocalSR verifies every downloaded file with SHA-256")
expect(srSpec.artifacts.allSatisfy { $0.relativePath.hasPrefix(srSpec.bundleRelativePath + "/") }, "LocalSR bundle path contains every downloaded artifact")
expect(srSpec.artifacts.allSatisfy { $0.downloadURLs.count == 4 && $0.downloadURLs.allSatisfy { URL(string: $0)?.scheme == "https" } }, "LocalSR artifacts include HTTPS mirror and API fallbacks")
expect(srSpec.artifacts.allSatisfy { $0.downloadURLs.contains { $0.contains("fastly.jsdelivr.net") } && $0.downloadURLs.contains { $0.contains("api.github.com") } }, "LocalSR bypasses an unavailable raw GitHub route")
expect(srSpec.artifacts.allSatisfy { $0.downloadURLs.first?.contains("jsdelivr.net") == true }, "LocalSR tries working mirrors before the raw GitHub route")

let nativeSingle = RestoreNativeMath.tilePlan(width: 1000, height: 800, maximumWidth: 1920, maximumHeight: 1080, overlap: 64)
expect(nativeSingle.count == 1 && nativeSingle[0].validWidth == 1000 && nativeSingle[0].validHeight == 800, "small photos use one unpadded native super-resolution tile")
let nativeTiles = RestoreNativeMath.tilePlan(width: 4032, height: 3024, maximumWidth: 1920, maximumHeight: 1080, overlap: 64)
expect(nativeTiles.count == 9 && nativeTiles.allSatisfy { $0.width == 1920 && $0.height == 1080 }, "12MP photos use the iOS image model dimension limit")
expect(nativeTiles.contains { $0.originX == 2112 && $0.originY == 1944 && $0.validWidth == 1920 && $0.validHeight == 1080 }, "native tiles anchor the final column and row to the photo edges")
expect(nativeTiles.allSatisfy { $0.originX >= 0 && $0.originY >= 0 && $0.originX + $0.validWidth <= 4032 && $0.originY + $0.validHeight <= 3024 }, "native tiles never extend beyond the source photo")
expect((0..<4032).allSatisfy { x in nativeTiles.contains { x >= $0.originX && x < $0.originX + $0.validWidth } }, "native horizontal tiles cover every source column")
expect((0..<3024).allSatisfy { y in nativeTiles.contains { y >= $0.originY && y < $0.originY + $0.validHeight } }, "native vertical tiles cover every source row")
expect(RestoreNativeMath.tilePlan(width: 100, height: 100, maximumWidth: 0, maximumHeight: 1080, overlap: 64).isEmpty, "invalid native tile limits are rejected")
var systemSettings = RestorationSettings(mode: .systemSuperResolution, restoreFaces: false)
expect(systemSettings.model == nil && systemSettings.mode.usesCoreMLFallback && !systemSettings.mode.isAI, "system super-resolution keeps the bundled Core ML model as a fallback")
let systemData = try JSONEncoder().encode(systemSettings.mode)
expect(try JSONDecoder().decode(RestoreProcessingMode.self, from: systemData) == .systemSuperResolution, "system super-resolution selection survives Codable round trips")
expect(!RestorePreset.smart.settings(scale: 2).restoreFaces, "face restoration is opt-in instead of blocking the native path")
print("RESTORE-VERDICT PASS")
