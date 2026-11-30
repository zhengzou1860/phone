import Foundation
import CoreGraphics

struct RestoreFaceTransform {
    let matrix: CGAffineTransform
    let scale: Double

    func apply(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: matrix.a * point.x + matrix.c * point.y + matrix.tx,
            y: matrix.b * point.x + matrix.d * point.y + matrix.ty
        )
    }
}

enum RestoreFaceMath {
    static let template: [CGPoint] = [
        CGPoint(x: 192.98138, y: 239.94708),
        CGPoint(x: 318.90277, y: 240.19360),
        CGPoint(x: 256.63416, y: 314.01935),
        CGPoint(x: 201.26117, y: 371.41043),
        CGPoint(x: 313.08905, y: 371.15118)
    ]

    static func similarityTransform(from source: [CGPoint], to destination: [CGPoint] = template) -> RestoreFaceTransform? {
        guard source.count == 5, destination.count == 5,
              source.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              destination.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let sourceCenter = center(of: source)
        let destinationCenter = center(of: destination)
        var covarianceXX = 0.0
        var covarianceXY = 0.0
        var covarianceYX = 0.0
        var covarianceYY = 0.0
        var variance = 0.0
        for index in 0..<5 {
            let x = source[index].x - sourceCenter.x
            let y = source[index].y - sourceCenter.y
            let targetX = destination[index].x - destinationCenter.x
            let targetY = destination[index].y - destinationCenter.y
            covarianceXX += x * targetX
            covarianceXY += x * targetY
            covarianceYX += y * targetX
            covarianceYY += y * targetY
            variance += x * x + y * y
        }
        guard variance > 0.000001 else { return nil }
        let cosinePart = covarianceXX + covarianceYY
        let sinePart = covarianceXY - covarianceYX
        let norm = (cosinePart * cosinePart + sinePart * sinePart).squareRoot()
        guard norm > 0.000001 else { return nil }
        let cosine = cosinePart / norm
        let sine = sinePart / norm
        let scale = norm / variance
        guard scale.isFinite, scale > 0.000001, scale < 1000 else { return nil }
        let tx = destinationCenter.x - scale * (cosine * sourceCenter.x - sine * sourceCenter.y)
        let ty = destinationCenter.y - scale * (sine * sourceCenter.x + cosine * sourceCenter.y)
        return RestoreFaceTransform(
            matrix: CGAffineTransform(a: scale * cosine, b: scale * sine, c: -scale * sine, d: scale * cosine, tx: tx, ty: ty),
            scale: scale
        )
    }

    static func imagePoint(_ normalized: CGPoint, faceBox: CGRect, imageSize: CGSize) -> CGPoint {
        CGPoint(
            x: (faceBox.minX + normalized.x * faceBox.width) * imageSize.width,
            y: (1 - (faceBox.minY + normalized.y * faceBox.height)) * imageSize.height
        )
    }

    static func alignedImage(source: CGImage, transform: RestoreFaceTransform, size: Int) throws -> CGImage {
        let sourceCanvas = try RestorePixelCanvas(width: source.width, height: source.height, source: source)
        let bytesPerRow = ((size * 4 + 15) / 16) * 16
        guard let data = NSMutableData(length: bytesPerRow * size) else {
            throw RestoreError.inferenceFailed("无法分配人脸对齐图像")
        }
        let sourceBytes = sourceCanvas.data.mutableBytes.assumingMemoryBound(to: UInt8.self)
        let outputBytes = data.mutableBytes.assumingMemoryBound(to: UInt8.self)
        let inverse = transform.matrix.inverted()
        for y in 0..<size {
            for x in 0..<size {
                let point = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5).applying(inverse)
                let sample = bilinearSample(
                    sourceBytes,
                    bytesPerRow: sourceCanvas.bytesPerRow,
                    width: sourceCanvas.width,
                    height: sourceCanvas.height,
                    x: point.x - 0.5,
                    y: point.y - 0.5
                )
                let offset = y * bytesPerRow + x * 4
                outputBytes[offset] = UInt8(sample.red)
                outputBytes[offset + 1] = UInt8(sample.green)
                outputBytes[offset + 2] = UInt8(sample.blue)
                outputBytes[offset + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(
                width: size,
                height: size,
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
            throw RestoreError.inferenceFailed("无法创建对齐人脸图像")
        }
        return image
    }

    static func blendedRestoration(restored: CGImage, aligned: CGImage, strength: Double) throws -> CGImage {
        guard restored.width == aligned.width, restored.height == aligned.height,
              strength.isFinite, strength >= 0, strength <= 2 else { throw RestoreError.invalidDimensions }
        let alignedCanvas = try RestorePixelCanvas(width: aligned.width, height: aligned.height, source: aligned)
        let restoredCanvas = try RestorePixelCanvas(width: restored.width, height: restored.height, source: restored)
        let width = restored.width
        let height = restored.height
        let bytesPerRow = ((width * 4 + 15) / 16) * 16
        guard let data = NSMutableData(length: bytesPerRow * height) else {
            throw RestoreError.fileOperation("无法创建人脸增强图像")
        }
        let alignedBytes = alignedCanvas.data.mutableBytes.assumingMemoryBound(to: UInt8.self)
        let restoredBytes = restoredCanvas.data.mutableBytes.assumingMemoryBound(to: UInt8.self)
        let outputBytes = data.mutableBytes.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let inputOffset = y * alignedCanvas.bytesPerRow + x * 4
                let restoredOffset = y * restoredCanvas.bytesPerRow + x * 4
                let outputOffset = y * bytesPerRow + x * 4
                for channel in 0..<3 {
                    let base = Double(alignedBytes[inputOffset + channel])
                    let delta = Double(restoredBytes[restoredOffset + channel]) - base
                    outputBytes[outputOffset + channel] = UInt8(max(0, min(255, (base + delta * strength).rounded())))
                }
                outputBytes[outputOffset + 3] = 255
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
            throw RestoreError.fileOperation("无法创建人脸增强图像")
        }
        return image
    }

    static func paste(patch: CGImage, transform: RestoreFaceTransform, source: CGImage, canvas: RestorePixelCanvas) {
        guard patch.bitsPerComponent == 8, patch.bitsPerPixel == 32,
              patch.bytesPerRow >= patch.width * 4,
              let provider = patch.dataProvider,
              let providerData = provider.data as Data?,
              providerData.count >= patch.bytesPerRow * patch.height else { return }
        let patchBytes = (providerData as NSData).bytes.assumingMemoryBound(to: UInt8.self)
        let canvasBytes = canvas.data.mutableBytes.assumingMemoryBound(to: UInt8.self)
        let inverse = transform.matrix.inverted()
        let scaleX = Double(canvas.width) / Double(source.width)
        let scaleY = Double(canvas.height) / Double(source.height)
        let corners = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: patch.width, y: 0),
            CGPoint(x: 0, y: patch.height),
            CGPoint(x: patch.width, y: patch.height)
        ].map { $0.applying(transform.matrix) }
        guard corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return }
        let minimumX = corners.map { $0.x * scaleX }.min() ?? 0
        let maximumX = corners.map { $0.x * scaleX }.max() ?? 0
        let minimumY = corners.map { $0.y * scaleY }.min() ?? 0
        let maximumY = corners.map { $0.y * scaleY }.max() ?? 0
        let startX = max(0, Int(minimumX.rounded(.down)))
        let endX = min(canvas.width, Int(maximumX.rounded(.up)))
        let startY = max(0, Int(minimumY.rounded(.down)))
        let endY = min(canvas.height, Int(maximumY.rounded(.up)))
        guard startX < endX, startY < endY else { return }
        for y in startY..<endY {
            let sourceY = (Double(y) + 0.5) / scaleY
            for x in startX..<endX {
                let sourceX = (Double(x) + 0.5) / scaleX
                let point = CGPoint(x: sourceX, y: sourceY).applying(inverse)
                let sample = bilinearSample(
                    patchBytes,
                    bytesPerRow: patch.bytesPerRow,
                    width: patch.width,
                    height: patch.height,
                    x: point.x - 0.5,
                    y: point.y - 0.5
                )
                guard sample.alpha > 0 else { continue }
                let remainingAlpha = 255 - sample.alpha
                let offset = y * canvas.bytesPerRow + x * 4
                canvasBytes[offset] = UInt8(max(0, min(255, sample.red + Int(canvasBytes[offset]) * remainingAlpha / 255)))
                canvasBytes[offset + 1] = UInt8(max(0, min(255, sample.green + Int(canvasBytes[offset + 1]) * remainingAlpha / 255)))
                canvasBytes[offset + 2] = UInt8(max(0, min(255, sample.blue + Int(canvasBytes[offset + 2]) * remainingAlpha / 255)))
                canvasBytes[offset + 3] = 255
            }
        }
    }

    static func bilinearSample(
        _ bytes: UnsafePointer<UInt8>,
        bytesPerRow: Int,
        width: Int,
        height: Int,
        x: Double,
        y: Double
    ) -> (red: Int, green: Int, blue: Int, alpha: Int) {
        guard x >= 0, y >= 0, x < Double(width - 1), y < Double(height - 1) else {
            return (0, 0, 0, 0)
        }
        let x0 = Int(x.rounded(.down))
        let y0 = Int(y.rounded(.down))
        let x1 = min(width - 1, x0 + 1)
        let y1 = min(height - 1, y0 + 1)
        let fractionX = x - Double(x0)
        let fractionY = y - Double(y0)
        let topWeight = 1 - fractionY
        let bottomWeight = fractionY
        let leftWeight = 1 - fractionX
        let rightWeight = fractionX
        func pixel(_ pixelX: Int, _ pixelY: Int) -> (Int, Int, Int, Int) {
            let offset = pixelY * bytesPerRow + pixelX * 4
            return (Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2]), Int(bytes[offset + 3]))
        }
        let topLeft = pixel(x0, y0)
        let topRight = pixel(x1, y0)
        let bottomLeft = pixel(x0, y1)
        let bottomRight = pixel(x1, y1)
        func channel(_ topLeftValue: Int, _ topRightValue: Int, _ bottomLeftValue: Int, _ bottomRightValue: Int) -> Int {
            let value = Double(topLeftValue) * topWeight * leftWeight
                + Double(topRightValue) * topWeight * rightWeight
                + Double(bottomLeftValue) * bottomWeight * leftWeight
                + Double(bottomRightValue) * bottomWeight * rightWeight
            return Int(value.rounded())
        }
        return (
            channel(topLeft.0, topRight.0, bottomLeft.0, bottomRight.0),
            channel(topLeft.1, topRight.1, bottomLeft.1, bottomRight.1),
            channel(topLeft.2, topRight.2, bottomLeft.2, bottomRight.2),
            channel(topLeft.3, topRight.3, bottomLeft.3, bottomRight.3)
        )
    }

    static func featherAlpha(pixelX: Int, pixelY: Int, size: Int) -> Double {
        guard size > 0 else { return 0 }
        let centerX = Double(size - 1) / 2
        let centerY = Double(size - 1) * 0.55
        let normalizedX = (Double(pixelX) - centerX) / (Double(size) * 0.46)
        let normalizedY = (Double(pixelY) - centerY) / (Double(size) * 0.72)
        let radius = (normalizedX * normalizedX + normalizedY * normalizedY).squareRoot()
        guard radius < 1 else { return 0 }
        let value = radius > 0.72 ? (1 - radius) / 0.28 : 1
        let edge = min(
            Double(pixelX) / (Double(size) * 0.06),
            Double(size - 1 - pixelX) / (Double(size) * 0.06),
            Double(pixelY) / (Double(size) * 0.06),
            Double(size - 1 - pixelY) / (Double(size) * 0.06)
        )
        let edgeValue = max(0, min(1, edge))
        return value * value * (3 - 2 * value) * edgeValue * edgeValue * (3 - 2 * edgeValue)
    }

    static func featherMask(size: Int) throws -> CGImage {
        guard size > 0, size <= 2048 else { throw RestoreError.invalidDimensions }
        let bytesPerRow = ((size * 4 + 15) / 16) * 16
        guard let data = NSMutableData(length: bytesPerRow * size) else {
            throw RestoreError.fileOperation("无法创建人脸融合蒙版")
        }
        let bytes = data.mutableBytes.assumingMemoryBound(to: UInt8.self)
        for y in 0..<size {
            for x in 0..<size {
                let alpha = UInt8((featherAlpha(pixelX: x, pixelY: y, size: size) * 255).rounded())
                let offset = y * bytesPerRow + x * 4
                bytes[offset] = alpha
                bytes[offset + 1] = alpha
                bytes[offset + 2] = alpha
                bytes[offset + 3] = alpha
            }
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(
                width: size,
                height: size,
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
            throw RestoreError.fileOperation("无法创建人脸融合蒙版")
        }
        return image
    }

    static func contourMask(size: Int, contour: [CGPoint], transform: RestoreFaceTransform) throws -> CGImage {
        guard size > 0, size <= 2048, contour.count >= 3 else { throw RestoreError.invalidDimensions }
        let polygon = contour
            .filter { $0.x.isFinite && $0.y.isFinite }
            .map { transform.apply($0) }
        guard polygon.count >= 3, polygon.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            throw RestoreError.invalidDimensions
        }
        var minimumX = polygon[0].x
        var maximumX = polygon[0].x
        var minimumY = polygon[0].y
        var maximumY = polygon[0].y
        for point in polygon.dropFirst() {
            minimumX = min(minimumX, point.x)
            maximumX = max(maximumX, point.x)
            minimumY = min(minimumY, point.y)
            maximumY = max(maximumY, point.y)
        }
        guard maximumX > minimumX, maximumY > minimumY else { throw RestoreError.invalidDimensions }
        let expansion = Double(size) * 0.04
        let feather = Double(size) * 0.04
        let startX = max(0, Int((minimumX - expansion - feather).rounded(.down)))
        let endX = min(size, Int((maximumX + expansion + feather).rounded(.up)) + 1)
        let startY = max(0, Int((minimumY - expansion - feather).rounded(.down)))
        let endY = min(size, Int((maximumY + expansion + feather).rounded(.up)) + 1)
        let bytesPerRow = ((size * 4 + 15) / 16) * 16
        guard let data = NSMutableData(length: bytesPerRow * size) else {
            throw RestoreError.fileOperation("无法创建人脸轮廓蒙版")
        }
        let bytes = data.mutableBytes.assumingMemoryBound(to: UInt8.self)
        for y in startY..<endY {
            for x in startX..<endX {
                let point = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                let distance = signedPolygonDistance(point, polygon: polygon)
                let alpha = smoothAlpha(distance - expansion, feather: feather)
                let value = UInt8((alpha * 255).rounded())
                let offset = y * bytesPerRow + x * 4
                bytes[offset] = value
                bytes[offset + 1] = value
                bytes[offset + 2] = value
                bytes[offset + 3] = value
            }
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(
                width: size,
                height: size,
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
            throw RestoreError.fileOperation("无法创建人脸轮廓蒙版")
        }
        return image
    }

    private static func smoothAlpha(_ distance: Double, feather: Double) -> Double {
        guard feather > 0 else { return distance <= 0 ? 1 : 0 }
        let value = max(0, min(1, (feather - distance) / (2 * feather)))
        return value * value * (3 - 2 * value)
    }

    private static func signedPolygonDistance(_ point: CGPoint, polygon: [CGPoint]) -> Double {
        var inside = false
        var minimumDistance = Double.greatestFiniteMagnitude
        for index in 0..<polygon.count {
            let first = polygon[index]
            let second = polygon[(index + 1) % polygon.count]
            let deltaX = second.x - first.x
            let deltaY = second.y - first.y
            let lengthSquared = deltaX * deltaX + deltaY * deltaY
            let projection = lengthSquared > 0
                ? max(0, min(1, ((point.x - first.x) * deltaX + (point.y - first.y) * deltaY) / lengthSquared))
                : 0
            let nearestX = first.x + projection * deltaX
            let nearestY = first.y + projection * deltaY
            minimumDistance = min(minimumDistance, hypot(point.x - nearestX, point.y - nearestY))
            if (first.y > point.y) != (second.y > point.y) {
                let crossingX = first.x + (point.y - first.y) * deltaX / deltaY
                if point.x < crossingX { inside.toggle() }
            }
        }
        return minimumDistance * (inside ? -1 : 1)
    }

    private static func center(of points: [CGPoint]) -> CGPoint {
        CGPoint(
            x: points.reduce(0) { $0 + $1.x } / Double(points.count),
            y: points.reduce(0) { $0 + $1.y } / Double(points.count)
        )
    }
}

struct RestoreFaceTemporalSample {
    let contour: [CGPoint]
    let outputTransform: RestoreFaceTransform
    let contourCorrection: Double
    let transformCorrection: Double
    let matched: Bool
}

struct RestoreFaceTemporalTracker {
    private struct Track {
        var contour: [CGPoint]
        var outputTransform: RestoreFaceTransform
        var sourceCenter: CGPoint
        var lastFrame: Int
    }

    private var tracks: [Track] = []
    private var frameIndex = 0
    private let contourPointCount = 64
    private let maximumMissedFrames = 12

    mutating func beginFrame() {
        frameIndex += 1
        tracks.removeAll { frameIndex - $0.lastFrame > maximumMissedFrames }
    }

    mutating func sample(
        contour: [CGPoint],
        outputTransform: RestoreFaceTransform,
        sourceCenter: CGPoint,
        faceSize: CGFloat
    ) -> RestoreFaceTemporalSample {
        guard let normalized = RestoreFaceMath.normalizedContour(contour, count: contourPointCount) else {
            return RestoreFaceTemporalSample(
                contour: contour,
                outputTransform: outputTransform,
                contourCorrection: 0,
                transformCorrection: 0,
                matched: false
            )
        }
        guard let trackIndex = matchingTrack(sourceCenter: sourceCenter, faceSize: faceSize) else {
            if tracks.count >= 8 { tracks.removeFirst() }
            tracks.append(Track(
                contour: normalized,
                outputTransform: outputTransform,
                sourceCenter: sourceCenter,
                lastFrame: frameIndex
            ))
            return RestoreFaceTemporalSample(
                contour: normalized,
                outputTransform: outputTransform,
                contourCorrection: 0,
                transformCorrection: 0,
                matched: false
            )
        }
        var track = tracks[trackIndex]
        let aligned = RestoreFaceMath.cyclicallyAlignedContour(normalized, to: track.contour)
        let contourCorrection = RestoreFaceMath.contourRMS(aligned, track.contour)
        let transformCorrection = RestoreFaceMath.transformRMS(outputTransform, track.outputTransform)
        let contourWeight = adaptiveWeight(correction: contourCorrection, base: 0.32, threshold: 18)
        let transformWeight = adaptiveWeight(correction: transformCorrection, base: 0.28, threshold: 10)
        let smoothedContour = zip(track.contour, aligned).map { previous, current in
            CGPoint(
                x: previous.x + (current.x - previous.x) * contourWeight,
                y: previous.y + (current.y - previous.y) * contourWeight
            )
        }
        let smoothedTransform = RestoreFaceMath.interpolatedTransform(
            from: track.outputTransform,
            to: outputTransform,
            weight: transformWeight
        )
        track.contour = smoothedContour
        track.outputTransform = smoothedTransform
        track.sourceCenter = sourceCenter
        track.lastFrame = frameIndex
        tracks[trackIndex] = track
        return RestoreFaceTemporalSample(
            contour: smoothedContour,
            outputTransform: smoothedTransform,
            contourCorrection: contourCorrection,
            transformCorrection: transformCorrection,
            matched: true
        )
    }

    private func matchingTrack(sourceCenter: CGPoint, faceSize: CGFloat) -> Int? {
        var bestIndex: Int?
        var bestDistance = Double.greatestFiniteMagnitude
        let maximumDistance = max(32, Double(faceSize) * 0.65)
        for (index, track) in tracks.enumerated() where track.lastFrame != frameIndex {
            let distance = hypot(
                Double(sourceCenter.x - track.sourceCenter.x),
                Double(sourceCenter.y - track.sourceCenter.y)
            )
            if distance <= maximumDistance, distance < bestDistance {
                bestDistance = distance
                bestIndex = index
            }
        }
        return bestIndex
    }

    private func adaptiveWeight(correction: Double, base: Double, threshold: Double) -> CGFloat {
        CGFloat(min(0.85, base + 0.45 * min(1, correction / threshold)))
    }
}

fileprivate extension RestoreFaceMath {
    static func normalizedContour(_ contour: [CGPoint], count: Int) -> [CGPoint]? {
        guard count >= 3 else { return nil }
        var points = contour.filter { $0.x.isFinite && $0.y.isFinite }
        if points.count > 1, points.first == points.last { points.removeLast() }
        guard points.count >= 3 else { return nil }
        let area = points.indices.reduce(0.0) { total, index in
            let first = points[index]
            let second = points[(index + 1) % points.count]
            return total + Double(first.x * second.y - second.x * first.y)
        }
        if area < 0 { points.reverse() }
        var lengths: [Double] = []
        var perimeter = 0.0
        for index in points.indices {
            let first = points[index]
            let second = points[(index + 1) % points.count]
            let length = hypot(Double(second.x - first.x), Double(second.y - first.y))
            lengths.append(length)
            perimeter += length
        }
        guard perimeter > 0.000001 else { return nil }
        var result: [CGPoint] = []
        var segment = 0
        var accumulated = 0.0
        for index in 0..<count {
            let target = perimeter * Double(index) / Double(count)
            while segment < points.count - 1, accumulated + lengths[segment] < target {
                accumulated += lengths[segment]
                segment += 1
            }
            let first = points[segment]
            let second = points[(segment + 1) % points.count]
            let fraction = lengths[segment] > 0 ? (target - accumulated) / lengths[segment] : 0
            result.append(CGPoint(
                x: first.x + (second.x - first.x) * CGFloat(fraction),
                y: first.y + (second.y - first.y) * CGFloat(fraction)
            ))
        }
        return result
    }

    static func cyclicallyAlignedContour(_ contour: [CGPoint], to reference: [CGPoint]) -> [CGPoint] {
        guard !contour.isEmpty, contour.count == reference.count else { return contour }
        var bestShift = 0
        var bestError = Double.greatestFiniteMagnitude
        for shift in 0..<contour.count {
            var error = 0.0
            for index in contour.indices {
                let first = contour[(index + shift) % contour.count]
                let second = reference[index]
                error += Double((first.x - second.x) * (first.x - second.x) + (first.y - second.y) * (first.y - second.y))
            }
            if error < bestError {
                bestError = error
                bestShift = shift
            }
        }
        return contour.indices.map { contour[($0 + bestShift) % contour.count] }
    }

    static func contourRMS(_ first: [CGPoint], _ second: [CGPoint]) -> Double {
        guard first.count == second.count, !first.isEmpty else { return 0 }
        let total = zip(first, second).reduce(0.0) { sum, pair in
            let deltaX = Double(pair.0.x - pair.1.x)
            let deltaY = Double(pair.0.y - pair.1.y)
            return sum + deltaX * deltaX + deltaY * deltaY
        }
        return (total / Double(first.count)).squareRoot()
    }

    static func transformRMS(_ first: RestoreFaceTransform, _ second: RestoreFaceTransform) -> Double {
        contourRMS(template.map(first.apply), template.map(second.apply))
    }

    static func interpolatedTransform(
        from first: RestoreFaceTransform,
        to second: RestoreFaceTransform,
        weight: CGFloat
    ) -> RestoreFaceTransform {
        let amount = max(0, min(1, weight))
        let firstScale = hypot(first.matrix.a, first.matrix.b)
        let secondScale = hypot(second.matrix.a, second.matrix.b)
        let firstAngle = atan2(first.matrix.b, first.matrix.a)
        let secondAngle = atan2(second.matrix.b, second.matrix.a)
        let angleDelta = atan2(sin(secondAngle - firstAngle), cos(secondAngle - firstAngle))
        let scale = firstScale + (secondScale - firstScale) * amount
        let angle = firstAngle + angleDelta * amount
        return RestoreFaceTransform(
            matrix: CGAffineTransform(
                a: scale * cos(angle),
                b: scale * sin(angle),
                c: -scale * sin(angle),
                d: scale * cos(angle),
                tx: first.matrix.tx + (second.matrix.tx - first.matrix.tx) * amount,
                ty: first.matrix.ty + (second.matrix.ty - first.matrix.ty) * amount
            ),
            scale: scale
        )
    }
}
