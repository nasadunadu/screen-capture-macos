import CoreGraphics
import Foundation

struct LongCapturePreviewViewport: Equatable, Sendable {
    let logicalSize: CGSize
    let backingScaleFactor: CGFloat

    init(logicalSize: CGSize, backingScaleFactor: CGFloat) {
        let width = logicalSize.width.isFinite && logicalSize.width > 0 ? logicalSize.width : 0
        let height = logicalSize.height.isFinite && logicalSize.height > 0 ? logicalSize.height : 0
        self.logicalSize = CGSize(width: width, height: height)
        self.backingScaleFactor = backingScaleFactor.isFinite ? max(1, backingScaleFactor) : 1
    }

    /// Physical pixel width required to render the preview container at 1:1 Retina sharpness.
    var targetPixelWidth: Int {
        guard logicalSize.width > 0 else { return 0 }
        return max(1, Int(ceil(logicalSize.width * backingScaleFactor)))
    }

    /// Physical pixel height of the visible preview container.
    var visiblePixelHeight: Int {
        guard logicalSize.height > 0 else { return 0 }
        return max(1, Int(ceil(logicalSize.height * backingScaleFactor)))
    }
}

struct LongCapturePreviewSegment: Sendable {
    let image: CGImage
}

/// Builds bounded, Retina-sharp preview tiles anchored to the preview container's horizontal pixel width.
/// Horizontal resolution never degrades as accumulated scroll height grows; tall strips are sliced into
/// GPU-safe tiles and only the visible rolling bottom window is materialized.
struct LongCapturePreviewBuilder {
    /// Hard cap on any single preview tile height (well below Metal's 16,384 px 2D texture limit).
    static let maxTilePixelHeight = 2_048

    /// Avoids destructive near-1:1 resampling when native width is already within 15% of target Retina width.
    static let nativePassThroughRatio: Double = 1.15

    /// Extra source rows preserved above the top edge of the visible preview window to absorb rounding.
    private static let verticalHeadroomPixels = 64

    private struct TileCacheKey: Hashable {
        let imageID: ObjectIdentifier
        let startY: Int
        let height: Int
        let outputWidth: Int
    }

    private struct PlannedSlice {
        let image: CGImage
        let startY: Int
        let height: Int
        let cacheable: Bool
    }

    private var tileCache: [TileCacheKey: CGImage] = [:]

    static func outputWidth(forSourceWidth sourceWidth: Int, viewport: LongCapturePreviewViewport) -> Int {
        let targetWidth = viewport.targetPixelWidth
        guard sourceWidth > 0, targetWidth > 0 else { return 0 }
        let passThroughLimit = max(targetWidth, Int(ceil(Double(targetWidth) * nativePassThroughRatio)))
        return sourceWidth <= passThroughLimit ? sourceWidth : targetWidth
    }

    mutating func buildSegments(
        from strips: [IncrementalStitchAccumulator.Strip],
        viewport: LongCapturePreviewViewport
    ) -> [LongCapturePreviewSegment] {
        guard let sampleWidth = strips.last(where: { $0.height > 0 && $0.image.width > 0 })?.image.width else {
            return []
        }
        let outWidth = Self.outputWidth(forSourceWidth: sampleWidth, viewport: viewport)
        guard outWidth > 0 else { return [] }

        let neededSourceHeight: Int
        if viewport.visiblePixelHeight > 0, viewport.targetPixelWidth > 0 {
            let exact = Int(ceil(
                Double(viewport.visiblePixelHeight) * Double(sampleWidth) / Double(viewport.targetPixelWidth)
            ))
            neededSourceHeight = exact + Self.verticalHeadroomPixels
        } else {
            neededSourceHeight = Int.max
        }

        let maxSourceForOutputCap = max(
            1,
            Int(floor(Double(Self.maxTilePixelHeight) * Double(sampleWidth) / Double(outWidth)))
        )
        let tileSourceStep = min(Self.maxTilePixelHeight, maxSourceForOutputCap)

        var remainingSource = neededSourceHeight
        var reversedPlan: [PlannedSlice] = []
        reversedPlan.reserveCapacity(min(strips.count, 16))

        for strip in strips.reversed() {
            guard remainingSource > 0 else { break }
            guard strip.height > 0, strip.image.width > 0 else { continue }
            let isMaterialized = (strip.startY == 0 && strip.height == strip.image.height)

            if strip.height <= remainingSource {
                remainingSource -= strip.height
                appendChunksReversed(
                    image: strip.image,
                    baseStartY: strip.startY,
                    localStart: 0,
                    localEnd: strip.height,
                    step: tileSourceStep,
                    cacheable: isMaterialized,
                    into: &reversedPlan
                )
            } else {
                if strip.height <= tileSourceStep {
                    reversedPlan.append(PlannedSlice(
                        image: strip.image,
                        startY: strip.startY,
                        height: strip.height,
                        cacheable: isMaterialized
                    ))
                } else {
                    let localTopNeeded = strip.height - remainingSource
                    let alignedLocalStart = (localTopNeeded / tileSourceStep) * tileSourceStep
                    appendChunksReversed(
                        image: strip.image,
                        baseStartY: strip.startY,
                        localStart: alignedLocalStart,
                        localEnd: strip.height,
                        step: tileSourceStep,
                        cacheable: isMaterialized,
                        into: &reversedPlan
                    )
                }
                remainingSource = 0
                break
            }
        }

        var activeKeys = Set<TileCacheKey>()
        activeKeys.reserveCapacity(reversedPlan.count)
        var segments: [LongCapturePreviewSegment] = []
        segments.reserveCapacity(reversedPlan.count)

        for slice in reversedPlan.reversed() {
            let sliceOutWidth = Self.outputWidth(forSourceWidth: slice.image.width, viewport: viewport)
            guard sliceOutWidth > 0 else { continue }
            if slice.cacheable {
                let key = TileCacheKey(
                    imageID: ObjectIdentifier(slice.image),
                    startY: slice.startY,
                    height: slice.height,
                    outputWidth: sliceOutWidth
                )
                activeKeys.insert(key)
                if let cached = tileCache[key] {
                    segments.append(LongCapturePreviewSegment(image: cached))
                } else {
                    let rendered = Self.makeTileImage(
                        image: slice.image,
                        startY: slice.startY,
                        height: slice.height,
                        outputWidth: sliceOutWidth
                    )
                    tileCache[key] = rendered
                    segments.append(LongCapturePreviewSegment(image: rendered))
                }
            } else {
                let rendered = Self.makeTileImage(
                    image: slice.image,
                    startY: slice.startY,
                    height: slice.height,
                    outputWidth: sliceOutWidth
                )
                segments.append(LongCapturePreviewSegment(image: rendered))
            }
        }

        if tileCache.count > activeKeys.count + 8 {
            tileCache = tileCache.filter { activeKeys.contains($0.key) }
        }
        return segments
    }

    mutating func reset() {
        tileCache.removeAll()
    }

    private func appendChunksReversed(
        image: CGImage,
        baseStartY: Int,
        localStart: Int,
        localEnd: Int,
        step: Int,
        cacheable: Bool,
        into reversedPlan: inout [PlannedSlice]
    ) {
        var topToBottom: [PlannedSlice] = []
        var cursor = localStart
        while cursor < localEnd {
            let nextBoundary = ((cursor / step) + 1) * step
            let chunkEnd = min(localEnd, nextBoundary)
            let chunkHeight = chunkEnd - cursor
            if chunkHeight > 0 {
                topToBottom.append(PlannedSlice(
                    image: image,
                    startY: baseStartY + cursor,
                    height: chunkHeight,
                    cacheable: cacheable
                ))
            }
            cursor = chunkEnd
        }
        reversedPlan.append(contentsOf: topToBottom.reversed())
    }

    private static func makeTileImage(
        image: CGImage,
        startY: Int,
        height: Int,
        outputWidth: Int
    ) -> CGImage {
        let clampedStartY = max(0, min(startY, image.height))
        let clampedHeight = max(0, min(height, image.height - clampedStartY))
        guard clampedHeight > 0 else { return image }

        let slice: CGImage
        if clampedStartY == 0, clampedHeight == image.height {
            slice = image
        } else if let cropped = image.cropping(
            to: CGRect(x: 0, y: clampedStartY, width: image.width, height: clampedHeight)
        ) {
            slice = cropped
        } else {
            slice = image
        }

        guard outputWidth > 0, slice.width > outputWidth else {
            return slice
        }

        let scaledHeight = max(1, Int((CGFloat(slice.height) * CGFloat(outputWidth) / CGFloat(slice.width)).rounded()))
        let colorSpace: CGColorSpace
        if let cs = slice.colorSpace, cs.model == .rgb {
            colorSpace = cs
        } else {
            colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: outputWidth,
            height: scaledHeight,
            bitsPerComponent: 8,
            bytesPerRow: outputWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return slice
        }
        ctx.interpolationQuality = .high
        ctx.draw(slice, in: CGRect(x: 0, y: 0, width: outputWidth, height: scaledHeight))
        return ctx.makeImage() ?? slice
    }
}
