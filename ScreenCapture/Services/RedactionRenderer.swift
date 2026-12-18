import AppKit
import CoreGraphics
import CoreImage

enum MosaicEffect: String, CaseIterable, Equatable, Hashable, Sendable {
    case pixelate
    case blur
    case solidBlack
    case solidWhite

    var title: String {
        switch self {
        case .pixelate: "马赛克"
        case .blur: "模糊"
        case .solidBlack: "涂黑"
        case .solidWhite: "涂白"
        }
    }

    var isSolid: Bool { self == .solidBlack || self == .solidWhite }
}

enum MosaicShape: String, CaseIterable, Equatable, Hashable, Sendable {
    case rectangle
    case brush

    var title: String {
        switch self {
        case .rectangle: "框选"
        case .brush: "涂抹"
        }
    }
}

enum RedactionRenderer {
    static let solidBlackColor = NSColor(srgbRed: 0.09, green: 0.10, blue: 0.13, alpha: 1)
    static let solidWhiteColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    private static let ciContext = CIContext(options: [.cacheIntermediates: false])
    private static let largeImagePixelThreshold = 12_000_000

    static func solidColor(for effect: MosaicEffect) -> NSColor? {
        switch effect {
        case .solidBlack: solidBlackColor
        case .solidWhite: solidWhiteColor
        case .pixelate, .blur: nil
        }
    }

    /// Produces a full-resolution redacted copy of `source` in the same color space (preserving Display P3 / sRGB).
    /// Returns `nil` for solid fill effects because they fill directly without a filtered source bitmap.
    static func redactedImage(
        from source: CGImage,
        effect: MosaicEffect,
        strength: CGFloat,
        pixelScale: CGFloat = 1
    ) -> CGImage? {
        guard !effect.isSolid else { return nil }
        guard source.width > 1, source.height > 1 else { return source }
        let safeScale = pixelScale.isFinite ? max(1, pixelScale) : 1
        let safeStrength = clampedStrength(strength)

        switch effect {
        case .pixelate:
            return pixelate(source, blockPixels: max(2, (safeStrength * safeScale).rounded()))
        case .blur:
            return blur(source, sigmaPixels: max(1, min(80, safeStrength * safeScale * 0.75)))
        case .solidBlack, .solidWhite:
            return nil
        }
    }

    static func clampedStrength(_ value: CGFloat) -> CGFloat {
        min(36, max(4, value.isFinite ? value : AnnotationStyle.defaultMosaicStrength))
    }

    static func clampedBrushWidth(_ value: CGFloat) -> CGFloat {
        min(64, max(8, value.isFinite ? value : AnnotationStyle.defaultMosaicBrushWidth))
    }

    /// Builds the clipping path in canvas coordinates for a `.mosaic` element.
    static func clipPath(for element: AnnotationElement) -> CGPath? {
        guard element.tool == .mosaic else { return nil }
        switch element.style.mosaicShape {
        case .rectangle:
            let rect = element.bounds
            guard rect.width >= 0.5, rect.height >= 0.5 else { return nil }
            let radius = min(3, min(rect.width, rect.height) / 2)
            return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        case .brush:
            let brushWidth = clampedBrushWidth(element.style.mosaicBrushWidth)
            let pts = element.points.isEmpty ? [element.start] : element.points
            if pts.count == 1 {
                let p = pts[0]
                let half = brushWidth / 2
                return CGPath(
                    ellipseIn: CGRect(x: p.x - half, y: p.y - half, width: brushWidth, height: brushWidth),
                    transform: nil
                )
            }
            let path = CGMutablePath()
            path.move(to: pts[0])
            var hasSegment = false
            var prev = pts[0]
            for pt in pts.dropFirst() {
                if hypot(pt.x - prev.x, pt.y - prev.y) >= 0.01 {
                    path.addLine(to: pt)
                    prev = pt
                    hasSegment = true
                }
            }
            if !hasSegment {
                let p = pts[0]
                let half = brushWidth / 2
                return CGPath(
                    ellipseIn: CGRect(x: p.x - half, y: p.y - half, width: brushWidth, height: brushWidth),
                    transform: nil
                )
            }
            return path.copy(
                strokingWithWidth: brushWidth,
                lineCap: .round,
                lineJoin: .round,
                miterLimit: 2
            )
        }
    }

    /// True area-averaged block mosaic: downscales with high-quality area averaging, then upscales with nearest-neighbor.
    private static func pixelate(_ source: CGImage, blockPixels: CGFloat) -> CGImage {
        let width = source.width
        let height = source.height
        let block = max(2.0, Double(blockPixels))
        let downW = max(1, Int((Double(width) / block).rounded()))
        let downH = max(1, Int((Double(height) / block).rounded()))

        guard let downCtx = makeRGBAContext(width: downW, height: downH, preferredSpace: source.colorSpace) else {
            return source
        }
        downCtx.interpolationQuality = .high
        downCtx.draw(source, in: CGRect(x: 0, y: 0, width: downW, height: downH))
        guard let small = downCtx.makeImage() else { return source }

        guard let upCtx = makeRGBAContext(width: width, height: height, preferredSpace: source.colorSpace) else {
            return source
        }
        upCtx.interpolationQuality = .none
        upCtx.draw(small, in: CGRect(x: 0, y: 0, width: width, height: height))
        return upCtx.makeImage() ?? source
    }

    /// Clamped Gaussian blur preserving Display P3 / sRGB with zero dark-edge bleed.
    private static func blur(_ source: CGImage, sigmaPixels: CGFloat) -> CGImage {
        let colorSpace = outputColorSpace(for: source)
        let width = source.width
        let height = source.height
        let pixelCount = width * height

        if pixelCount > largeImagePixelThreshold {
            let halfW = max(1, width / 2)
            let halfH = max(1, height / 2)
            if let downCtx = makeRGBAContext(width: halfW, height: halfH, preferredSpace: colorSpace) {
                downCtx.interpolationQuality = .medium
                downCtx.draw(source, in: CGRect(x: 0, y: 0, width: halfW, height: halfH))
                if let halfImg = downCtx.makeImage(),
                   let blurredHalf = runGaussianBlur(halfImg, sigma: max(1, sigmaPixels * 0.5), colorSpace: colorSpace),
                   let upCtx = makeRGBAContext(width: width, height: height, preferredSpace: colorSpace) {
                    upCtx.interpolationQuality = .high
                    upCtx.draw(blurredHalf, in: CGRect(x: 0, y: 0, width: width, height: height))
                    if let upscaled = upCtx.makeImage() { return upscaled }
                }
            }
        }

        return runGaussianBlur(source, sigma: sigmaPixels, colorSpace: colorSpace) ?? source
    }

    private static func runGaussianBlur(_ source: CGImage, sigma: CGFloat, colorSpace: CGColorSpace) -> CGImage? {
        let input = CIImage(cgImage: source)
        let extent = input.extent
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        filter.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(sigma, forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage?.cropped(to: extent) else { return nil }
        return ciContext.createCGImage(output, from: extent, format: .RGBA8, colorSpace: colorSpace)
    }

    private static func outputColorSpace(for image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb {
            return space
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func makeRGBAContext(width: Int, height: Int, preferredSpace: CGColorSpace?) -> CGContext? {
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        if let preferredSpace, preferredSpace.model == .rgb,
           let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: preferredSpace, bitmapInfo: bitmapInfo) {
            return ctx
        }
        let fallback = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: fallback, bitmapInfo: bitmapInfo)
    }
}
