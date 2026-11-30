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

    static func protectedFeatureMask(size: Int, regions: [[CGPoint]]) throws -> CGImage {
        guard size > 0, size <= 2048, !regions.isEmpty else { throw RestoreError.invalidDimensions }
        let rects: [(rect: CGRect, feather: Double)] = regions.compactMap { region in
            guard !region.isEmpty, region.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
            let minimumX = region.map { $0.x }.min() ?? 0
            let maximumX = region.map { $0.x }.max() ?? 0
            let minimumY = region.map { $0.y }.min() ?? 0
            let maximumY = region.map { $0.y }.max() ?? 0
            let width = maximumX - minimumX
            let height = maximumY - minimumY
            guard width > 0, height > 0 else { return nil }
            let paddingX = max(3, width * 0.22)
            let paddingY = max(10, height * 0.85)
            return (
                CGRect(x: minimumX - paddingX, y: minimumY - paddingY, width: width + paddingX * 2, height: height + paddingY * 2),
                max(3, min(paddingX, paddingY) * 0.5)
            )
        }
        guard !rects.isEmpty else { throw RestoreError.invalidDimensions }
        let bytesPerRow = ((size * 4 + 15) / 16) * 16
        guard let data = NSMutableData(length: bytesPerRow * size) else {
            throw RestoreError.fileOperation("无法创建五官保护蒙版")
        }
        let bytes = data.mutableBytes.assumingMemoryBound(to: UInt8.self)
        for y in 0..<size {
            for x in 0..<size {
                let point = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                let protection = rects.reduce(1.0) { alpha, item in
                    let deltaX = max(item.rect.minX - Double(point.x), Double(point.x) - item.rect.maxX, 0)
                    let deltaY = max(item.rect.minY - Double(point.y), Double(point.y) - item.rect.maxY, 0)
                    return alpha * (1 - smoothAlpha(hypot(deltaX, deltaY) - item.feather, feather: item.feather))
                }
                let value = UInt8((protection * 255).rounded())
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
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            throw RestoreError.fileOperation("无法创建五官保护蒙版")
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
        let faceBox = CGRect(x: minimumX, y: minimumY, width: maximumX - minimumX, height: maximumY - minimumY)
        let expansion = Double(size) * 0.04
        let feather = Double(size) * 0.04
        let faceWidth = Double(faceBox.width)
        let faceHeight = Double(faceBox.height)
        let startX = max(0, Int(min(minimumX - expansion - feather, Double(faceBox.minX) - faceWidth).rounded(.down)))
        let endX = min(size, Int(max(maximumX + expansion + feather, Double(faceBox.maxX) + faceWidth).rounded(.up)) + 1)
        let startY = max(0, Int(min(minimumY - expansion - feather, Double(faceBox.minY) - faceHeight).rounded(.down)))
        let endY = size
        let bytesPerRow = ((size * 4 + 15) / 16) * 16
        guard let data = NSMutableData(length: bytesPerRow * size) else {
            throw RestoreError.fileOperation("无法创建人脸轮廓蒙版")
        }
        let bytes = data.mutableBytes.assumingMemoryBound(to: UInt8.self)
        for y in startY..<endY {
            for x in startX..<endX {
                let point = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                let distance = signedPolygonDistance(point, polygon: polygon)
                let faceAlpha = smoothAlpha(distance - expansion, feather: feather)
                let alpha = max(faceAlpha, chestMaskAlpha(point, faceBox: faceBox, size: size))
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
        return (minimumDistance.squareRoot() * (inside ? -1 : 1))
    }

    private static func chestMaskAlpha(_ point: CGPoint, faceBox: CGRect, size: Int) -> Double {
        let unit = Double(size) / 512
        let centerX = Double(faceBox.midX)
        let faceWidth = Double(faceBox.width)
        let faceHeight = Double(faceBox.height)
        let halfWidth = max(faceWidth * 0.82, 90 * unit)
        let top = Double(faceBox.maxY) - faceHeight * 0.12
        let horizontal = ramp(Double(point.x) - (centerX - halfWidth), length: faceWidth * 0.30)
            * ramp((centerX + halfWidth) - Double(point.x), length: faceWidth * 0.30)
        let vertical = ramp(Double(point.y) - top, length: faceHeight * 0.24)
            * ramp(Double(size) - 1 - Double(point.y), length: max(18 * unit, faceHeight * 0.18))
        return horizontal * vertical * 0.60
    }

    private static func ramp(_ value: Double, length: Double) -> Double {
        guard length > 0 else { return value >= 0 ? 1 : 0 }
        let clamped = max(0, min(1, value / length))
        return clamped * clamped * (3 - 2 * clamped)
    }

    private static func center(of points: [CGPoint]) -> CGPoint {
        CGPoint(
            x: points.reduce(0) { $0 + $1.x } / Double(points.count),
            y: points.reduce(0) { $0 + $1.y } / Double(points.count)
        )
    }
}
