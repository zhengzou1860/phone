import Foundation
import os

struct RestoreMath {
    static func evenSize(width: Int, height: Int) -> (width: Int, height: Int) {
        (max(2, width & ~1), max(2, height & ~1))
    }

    static func fittedSize(width: Int, height: Int, scale: Double, maxLongEdge: Int) -> (width: Int, height: Int) {
        let safeWidth = max(1, width)
        let safeHeight = max(1, height)
        let sourceLong = max(safeWidth, safeHeight)
        let capScale = Double(maxLongEdge) / Double(sourceLong)
        let actualScale = min(max(1, scale), capScale)
        let result = evenSize(
            width: Int((Double(safeWidth) * actualScale).rounded()),
            height: Int((Double(safeHeight) * actualScale).rounded())
        )
        let correctedLong = max(result.width, result.height)
        if correctedLong <= maxLongEdge || sourceLong == 0 { return result }
        let ratio = Double(maxLongEdge) / Double(correctedLong)
        return evenSize(
            width: Int((Double(result.width) * ratio).rounded()),
            height: Int((Double(result.height) * ratio).rounded())
        )
    }

    static func actualScale(width: Int, height: Int, requested: Double, maxLongEdge: Int) -> Double {
        let size = fittedSize(width: width, height: height, scale: requested, maxLongEdge: maxLongEdge)
        return Double(max(size.width, size.height)) / Double(max(width, height, 1))
    }

    static func estimatedMemoryMB(width: Int, height: Int) -> Double {
        Double(max(0, width) * max(0, height) * 8) / 1_048_576
    }

    static func nativeVideoProcessingSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let safeWidth = max(1, width)
        let safeHeight = max(1, height)
        let scale = min(1, min(1440.0 / Double(safeWidth), 1080.0 / Double(safeHeight)))
        let scaledWidth = Double(safeWidth) * scale
        let scaledHeight = Double(safeHeight) * scale
        let displayWidth = max(2, Int((scaledWidth / 2).rounded()) * 2)
        let displayHeight = max(2, Int((scaledHeight / 2).rounded()) * 2)
        return displayWidth >= displayHeight
            ? (displayWidth, displayHeight)
            : (displayHeight, displayWidth)
    }

    /// 苹果视频超分只接受设备声明的倍率档位，例如 iPhone 11 仅提供 4×。
    static func nativeVideoScaleFactor(requested: Int, supported: [Int]) -> Int? {
        let usable = supported.filter { $0 >= 2 }.sorted()
        guard !usable.isEmpty else { return nil }
        if let exact = usable.first(where: { $0 == requested }) { return exact }
        if let larger = usable.first(where: { $0 > requested }) { return larger }
        return usable.last
    }

    /// 按倍率倒推处理分辨率，保证超分结果不超过 `maxNativeOutputLongEdge`。
    static func nativeVideoProcessingSize(
        width: Int,
        height: Int,
        scaleFactor: Int,
        maxNativeOutputLongEdge: Int
    ) -> (width: Int, height: Int) {
        let base = nativeVideoProcessingSize(width: width, height: height)
        let factor = max(1, scaleFactor)
        let limit = max(2, maxNativeOutputLongEdge / factor)
        let longEdge = max(base.width, base.height)
        guard longEdge > limit else { return base }
        let ratio = Double(limit) / Double(longEdge)
        let scaledWidth = Double(base.width) * ratio
        let scaledHeight = Double(base.height) * ratio
        let displayWidth = max(2, Int((scaledWidth / 2).rounded()) * 2)
        let displayHeight = max(2, Int((scaledHeight / 2).rounded()) * 2)
        return displayWidth >= displayHeight
            ? (displayWidth, displayHeight)
            : (displayHeight, displayWidth)
    }

    static func videoFaceRequiredMemoryBytes(sourceWidth: Int, sourceHeight: Int, outputWidth: Int, outputHeight: Int) -> UInt64 {
        let input = nativeVideoProcessingSize(width: sourceWidth, height: sourceHeight)
        return videoFaceRequiredMemoryBytes(
            inputWidth: input.width,
            inputHeight: input.height,
            nativeOutputWidth: input.width * 2,
            nativeOutputHeight: input.height * 2,
            outputWidth: outputWidth,
            outputHeight: outputHeight
        )
    }

    static func videoFaceRequiredMemoryBytes(
        inputWidth: Int,
        inputHeight: Int,
        nativeOutputWidth: Int,
        nativeOutputHeight: Int,
        outputWidth: Int,
        outputHeight: Int
    ) -> UInt64 {
        let reserve: UInt64 = 896 * 1024 * 1024
        let inputBytes = alignedRGBAStride(width: inputWidth, height: inputHeight)
        let nativeBytes = alignedRGBAStride(width: nativeOutputWidth, height: nativeOutputHeight)
        let outputBytes = alignedRGBAStride(width: max(0, outputWidth), height: max(0, outputHeight))
        let nativeTotal = nativeBytes > UInt64.max / 3 ? UInt64.max : nativeBytes * 3
        let inputTotal = inputBytes > UInt64.max / 2 ? UInt64.max : inputBytes * 2
        let sum = reserve &+ nativeTotal
        guard sum >= reserve else { return UInt64.max }
        let withInput = sum &+ inputTotal
        guard withInput >= sum else { return UInt64.max }
        let withOutput = withInput &+ outputBytes
        return withOutput >= withInput ? withOutput : UInt64.max
    }

    static func videoFaceMemoryIsSufficient(availableBytes: UInt64, sourceWidth: Int, sourceHeight: Int, outputWidth: Int, outputHeight: Int) -> Bool {
        availableBytes >= videoFaceRequiredMemoryBytes(
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            outputWidth: outputWidth,
            outputHeight: outputHeight
        )
    }

    static func availableMemoryBytes() -> UInt64 {
        #if os(iOS) || os(tvos) || os(watchOS)
        UInt64(max(0, os_proc_available_memory()))
        #else
        0
        #endif
    }

    private static func alignedRGBAStride(width: Int, height: Int) -> UInt64 {
        guard width > 0, height > 0 else { return 0 }
        let wideWidth = UInt64(width)
        guard wideWidth <= UInt64.max / 4 else { return UInt64.max }
        let bytes = wideWidth &* 4
        let expanded = bytes &+ 15
        guard expanded >= bytes else { return UInt64.max }
        let row = (expanded / 16) * 16
        let wideHeight = UInt64(height)
        guard wideHeight <= UInt64.max / row else { return UInt64.max }
        let padded = row &* wideHeight
        return padded
    }

    static func formatBytes(_ bytes: Int) -> String {
        formatBytes(Int64(bytes))
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        return formatter.string(fromByteCount: bytes)
    }

    static func formatSpeed(_ bytesPerSecond: Double) -> String {
        let speed = max(0, bytesPerSecond)
        if speed < 1024 { return String(format: "%.0f B/s", speed) }
        if speed < 1024 * 1024 { return String(format: "%.1f KB/s", speed / 1024) }
        return String(format: "%.1f MB/s", speed / (1024 * 1024))
    }

    static func downloadDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total) 秒" }
        if total < 3600 { return "\(total / 60)分\(total % 60)秒" }
        return "\(total / 3600)小时\(total % 3600 / 60)分"
    }

    static func timestampName(prefix: String, ext: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return "\(prefix)_\(formatter.string(from: Date())).\(ext)"
    }
}

enum RestoreDownloadPhase: Equatable {
    case connecting
    case downloading
    case verifying

    var title: String {
        switch self {
        case .connecting: return "连接中"
        case .downloading: return "下载中"
        case .verifying: return "校验中"
        }
    }
}

struct RestoreDownloadProgress: Equatable {
    let phase: RestoreDownloadPhase
    let receivedBytes: Int64
    let totalBytes: Int64
    let bytesPerSecond: Double
    let elapsedSeconds: TimeInterval
    let idleSeconds: TimeInterval
    let remainingSeconds: TimeInterval?
    let sourceHost: String

    static let waiting = RestoreDownloadProgress(
        phase: .connecting,
        receivedBytes: 0,
        totalBytes: 0,
        bytesPerSecond: 0,
        elapsedSeconds: 0,
        idleSeconds: 0,
        remainingSeconds: nil,
        sourceHost: ""
    )

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(receivedBytes) / Double(totalBytes)))
    }

    var summary: String {
        let host = sourceHost.isEmpty ? "模型服务器" : sourceHost
        switch phase {
        case .connecting:
            return "正在连接 \(host) · 已等待 \(RestoreMath.downloadDuration(elapsedSeconds))"
        case .downloading:
            var details = "\(host) · \(RestoreMath.formatBytes(receivedBytes))/\(RestoreMath.formatBytes(totalBytes)) · 平均 \(RestoreMath.formatSpeed(bytesPerSecond)) · 已用 \(RestoreMath.downloadDuration(elapsedSeconds))"
            if idleSeconds >= 5 {
                details += " · \(Int(idleSeconds.rounded())) 秒无数据"
            } else if let remainingSeconds {
                details += " · 约剩 \(RestoreMath.downloadDuration(remainingSeconds))"
            }
            return details
        case .verifying:
            return "\(host) · 已收 \(RestoreMath.formatBytes(totalBytes))，正在校验文件"
        }
    }
}

enum RestorePreflight {
    static let maximumVideoDuration: TimeInterval = 15 * 60
    static let maximumVideoLongEdge = 4096
    static let maximumVideoPixels = 12_000_000
    static let maximumImageLongEdge = 16_384
    static let maximumImagePixels = 100_000_000
    static let safetyBytes: Int64 = 512 * 1024 * 1024

    static func validate(width: Int, height: Int, duration: Double, isVideo: Bool) throws {
        guard width > 0, height > 0 else { throw RestorePreflightError.invalidDimensions }
        let longEdge = max(width, height)
        let pixels = Double(width) * Double(height)
        if isVideo {
            guard duration.isFinite, duration > 0 else { throw RestorePreflightError.invalidDuration }
            guard duration <= maximumVideoDuration else { throw RestorePreflightError.videoTooLong }
            guard longEdge <= maximumVideoLongEdge, pixels <= Double(maximumVideoPixels) else {
                throw RestorePreflightError.resolutionTooLarge(isVideo: true)
            }
        } else if longEdge > maximumImageLongEdge || pixels > Double(maximumImagePixels) {
            throw RestorePreflightError.resolutionTooLarge(isVideo: false)
        }
    }

    static func estimatedOutputBytes(
        sourceBytes: Int64,
        sourceWidth: Int,
        sourceHeight: Int,
        outputWidth: Int,
        outputHeight: Int
    ) -> Int64 {
        let sourcePixels = Double(max(1, sourceWidth)) * Double(max(1, sourceHeight))
        let outputPixels = Double(max(1, outputWidth)) * Double(max(1, outputHeight))
        let pixelRatio = outputPixels / sourcePixels
        let estimate = ceil(Double(max(1, sourceBytes)) * pixelRatio * 1.25)
        let maximum = Int64.max / 2
        guard estimate.isFinite, estimate < Double(maximum) else { return maximum }
        return Int64(estimate)
    }

    static func requiredImportBytes(sourceBytes: Int64) -> Int64 {
        withSafetyMargin(max(0, sourceBytes))
    }

    static func requiredExportBytes(
        sourceBytes: Int64,
        sourceWidth: Int,
        sourceHeight: Int,
        outputWidth: Int,
        outputHeight: Int
    ) -> Int64 {
        withSafetyMargin(estimatedOutputBytes(
            sourceBytes: sourceBytes,
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            outputWidth: outputWidth,
            outputHeight: outputHeight
        ))
    }

    static func validateSpace(required: Int64, available: Int64) throws {
        guard available >= required else { throw RestorePreflightError.insufficientSpace(required: required, available: available) }
    }

    private static func withSafetyMargin(_ bytes: Int64) -> Int64 {
        let maximum = Int64.max - safetyBytes
        return bytes > maximum ? Int64.max : bytes + safetyBytes
    }
}
