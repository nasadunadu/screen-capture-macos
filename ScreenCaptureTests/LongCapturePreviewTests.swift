import CoreGraphics
import XCTest
@testable import ScreenCapture

final class LongCapturePreviewTests: XCTestCase {
    private func makeDistinctRowImage(width: Int, height: Int, seedOffset: Int = 0) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let rowTag = y + seedOffset
            let r = UInt8((rowTag * 7) & 0xFF)
            let g = UInt8((rowTag * 13 + 31) & 0xFF)
            let b = UInt8((rowTag * 29 + 73) & 0xFF)
            let rowBase = y * width * 4
            for x in 0..<width {
                let p = rowBase + x * 4
                let stripe: UInt8 = ((x + y) & 1) == 0 ? 0 : 12
                bytes[p] = b ^ stripe
                bytes[p + 1] = g ^ stripe
                bytes[p + 2] = r ^ stripe
                bytes[p + 3] = 255
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ))
    }

    private func sampleRGBA(of image: CGImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        var pixel = [UInt8](repeating: 0, count: 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        let crop = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (r: pixel[2], g: pixel[1], b: pixel[0], a: pixel[3])
    }

    private func sampleRGB(of image: CGImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8) {
        let p = try sampleRGBA(of: image, x: x, y: y)
        return (r: p.r, g: p.g, b: p.b)
    }

    func testTallLongCapturePreservesFullRetinaHorizontalResolutionAndBoundedTiles() throws {
        // Simulates a 626x800 pt capture on a 2x Retina display (1252 px wide) scrolled to 6000 px tall.
        let tallImage = try makeDistinctRowImage(width: 1_252, height: 6_000)
        let viewport = LongCapturePreviewViewport(
            logicalSize: CGSize(width: 626, height: 800),
            backingScaleFactor: 2.0
        )
        var builder = LongCapturePreviewBuilder()
        let segments = builder.buildSegments(
            from: [IncrementalStitchAccumulator.Strip(image: tallImage, startY: 0, height: 6_000)],
            viewport: viewport
        )

        XCTAssertFalse(segments.isEmpty)
        for segment in segments {
            // Regression guard: must NEVER crush width down to 320 px or scale down by total height.
            XCTAssertEqual(segment.image.width, 1_252)
            XCTAssertGreaterThanOrEqual(segment.image.width, viewport.targetPixelWidth)
            XCTAssertLessThanOrEqual(segment.image.height, LongCapturePreviewBuilder.maxTilePixelHeight)
        }

        let totalHeight = segments.reduce(0) { $0 + $1.image.height }
        XCTAssertGreaterThanOrEqual(totalHeight, viewport.visiblePixelHeight)

        // Bottommost row of the preview must match row 5999 of the source long image pixel-for-pixel.
        let lastTile = try XCTUnwrap(segments.last?.image)
        let expectedBottom = try sampleRGB(of: tallImage, x: 100, y: 5_999)
        let actualBottom = try sampleRGB(of: lastTile, x: 100, y: lastTile.height - 1)
        XCTAssertEqual(actualBottom.r, expectedBottom.r)
        XCTAssertEqual(actualBottom.g, expectedBottom.g)
        XCTAssertEqual(actualBottom.b, expectedBottom.b)
    }

    func testMultiStripUltraTallCaptureStaysSharpAndBoundedPastTwelveThousandPixels() throws {
        // 1252 x 14000 across compacted prefix + materialized strips + partial live tail frame.
        let prefix = try makeDistinctRowImage(width: 1_252, height: 11_000, seedOffset: 0)
        let middle = try makeDistinctRowImage(width: 1_252, height: 2_200, seedOffset: 11_000)
        let liveFrame = try makeDistinctRowImage(width: 1_252, height: 1_600, seedOffset: 12_400)

        let strips = [
            IncrementalStitchAccumulator.Strip(image: prefix, startY: 0, height: 11_000),
            IncrementalStitchAccumulator.Strip(image: middle, startY: 0, height: 2_200),
            IncrementalStitchAccumulator.Strip(image: liveFrame, startY: 800, height: 800)
        ]
        let viewport = LongCapturePreviewViewport(
            logicalSize: CGSize(width: 626, height: 800),
            backingScaleFactor: 2.0
        )

        var builder = LongCapturePreviewBuilder()
        let segments = builder.buildSegments(from: strips, viewport: viewport)

        XCTAssertFalse(segments.isEmpty)
        XCTAssertTrue(segments.allSatisfy { $0.image.width == 1_252 })
        XCTAssertTrue(segments.allSatisfy { $0.image.height <= LongCapturePreviewBuilder.maxTilePixelHeight })

        let totalHeight = segments.reduce(0) { $0 + $1.image.height }
        XCTAssertGreaterThanOrEqual(totalHeight, viewport.visiblePixelHeight)
        XCTAssertLessThan(totalHeight, 6_000, "Preview builder should keep only the rolling bottom window")

        let lastTile = try XCTUnwrap(segments.last?.image)
        XCTAssertEqual(lastTile.height, 800)
        let expectedTail = try sampleRGB(of: liveFrame, x: 64, y: 1_599)
        let actualTail = try sampleRGB(of: lastTile, x: 64, y: lastTile.height - 1)
        XCTAssertEqual(actualTail.r, expectedTail.r)
        XCTAssertEqual(actualTail.g, expectedTail.g)
        XCTAssertEqual(actualTail.b, expectedTail.b)
    }

    func testWideCaptureInNarrowerRetinaPreviewPanelAnchorsToTwoXContainerWidth() throws {
        // 2400 x 6000 source rendered inside a 500 x 800 pt Retina preview panel -> 1000 px wide (2x).
        let wideTall = try makeDistinctRowImage(width: 2_400, height: 6_000)
        let viewport = LongCapturePreviewViewport(
            logicalSize: CGSize(width: 500, height: 800),
            backingScaleFactor: 2.0
        )
        var builder = LongCapturePreviewBuilder()
        let segments = builder.buildSegments(
            from: [IncrementalStitchAccumulator.Strip(image: wideTall, startY: 0, height: 6_000)],
            viewport: viewport
        )

        XCTAssertFalse(segments.isEmpty)
        for segment in segments {
            XCTAssertEqual(segment.image.width, 1_000)
            XCTAssertLessThanOrEqual(segment.image.height, LongCapturePreviewBuilder.maxTilePixelHeight)
        }

        let totalOutputHeight = segments.reduce(0) { $0 + $1.image.height }
        XCTAssertGreaterThanOrEqual(totalOutputHeight, viewport.visiblePixelHeight)
    }

    func testNarrowPreviewPanelStillHonorsRetinaBackingScaleFloor() throws {
        // Minimum useful preview width (240 pt) on 2x Retina must produce at least 480 px (never 320 px).
        let tall = try makeDistinctRowImage(width: 1_252, height: 5_000)
        let viewport = LongCapturePreviewViewport(
            logicalSize: CGSize(width: 240, height: 800),
            backingScaleFactor: 2.0
        )
        var builder = LongCapturePreviewBuilder()
        let segments = builder.buildSegments(
            from: [IncrementalStitchAccumulator.Strip(image: tall, startY: 0, height: 5_000)],
            viewport: viewport
        )

        XCTAssertFalse(segments.isEmpty)
        XCTAssertTrue(segments.allSatisfy { $0.image.width == 480 })
        XCTAssertTrue(segments.allSatisfy { $0.image.height <= LongCapturePreviewBuilder.maxTilePixelHeight })
    }

    @MainActor
    func testPreviewViewRendersRetinaBottomAlignedAndTopAlignedRightSideUp() throws {
        let scale: CGFloat = 2.0
        let logicalSize = CGSize(width: 626, height: 800)
        let viewport = LongCapturePreviewViewport(logicalSize: logicalSize, backingScaleFactor: scale)
        let view = LongCapturePreviewView(frame: CGRect(origin: .zero, size: logicalSize), displayScale: scale)

        func renderToRetinaBacking() throws -> CGImage {
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            let ctx = try XCTUnwrap(CGContext(
                data: nil,
                width: Int(logicalSize.width * scale),
                height: Int(logicalSize.height * scale),
                bitsPerComponent: 8,
                bytesPerRow: Int(logicalSize.width * scale) * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ))
            ctx.scaleBy(x: scale, y: scale)
            view.render(into: ctx, dirtyRect: view.bounds, scale: scale)
            return try XCTUnwrap(ctx.makeImage())
        }

        // 1. Short capture (1252 x 600): must render top-aligned, right-side-up, transparent below row 599.
        let shortImage = try makeDistinctRowImage(width: 1_252, height: 600)
        var builder = LongCapturePreviewBuilder()
        let shortSegments = builder.buildSegments(
            from: [IncrementalStitchAccumulator.Strip(image: shortImage, startY: 0, height: 600)],
            viewport: viewport
        )
        view.update(segments: shortSegments)
        let renderedShort = try renderToRetinaBacking()

        let shortTopExpected = try sampleRGBA(of: shortImage, x: 20, y: 0)
        let shortTopActual = try sampleRGBA(of: renderedShort, x: 20, y: 0)
        XCTAssertEqual(shortTopActual.r, shortTopExpected.r)
        XCTAssertEqual(shortTopActual.g, shortTopExpected.g)
        XCTAssertEqual(shortTopActual.b, shortTopExpected.b)
        XCTAssertEqual(shortTopActual.a, 255)

        let shortBottomExpected = try sampleRGBA(of: shortImage, x: 20, y: 599)
        let shortBottomActual = try sampleRGBA(of: renderedShort, x: 20, y: 599)
        XCTAssertEqual(shortBottomActual.r, shortBottomExpected.r)
        XCTAssertEqual(shortBottomActual.g, shortBottomExpected.g)
        XCTAssertEqual(shortBottomActual.b, shortBottomExpected.b)
        XCTAssertEqual(shortBottomActual.a, 255)

        let emptyBelow = try sampleRGBA(of: renderedShort, x: 20, y: 1_500)
        XCTAssertEqual(emptyBelow.a, 0)

        // 2. Tall capture (1252 x 5000 across 2 strips): must render bottom-aligned (rows 3400..4999) right-side-up
        // with exact 1:1 Retina horizontal pixel fidelity (even 1px alternating parity survives untouched).
        let topStrip = try makeDistinctRowImage(width: 1_252, height: 4_400, seedOffset: 0)
        let bottomStrip = try makeDistinctRowImage(width: 1_252, height: 600, seedOffset: 4_400)
        let tallSegments = builder.buildSegments(
            from: [
                IncrementalStitchAccumulator.Strip(image: topStrip, startY: 0, height: 4_400),
                IncrementalStitchAccumulator.Strip(image: bottomStrip, startY: 0, height: 600)
            ],
            viewport: viewport
        )
        view.update(segments: tallSegments)
        let renderedTall = try renderToRetinaBacking()

        // Top visible row (y = 0) corresponds to source row 3400 of topStrip.
        let tallTopExpected = try sampleRGBA(of: topStrip, x: 101, y: 3_400)
        let tallTopActual = try sampleRGBA(of: renderedTall, x: 101, y: 0)
        XCTAssertEqual(tallTopActual.r, tallTopExpected.r)
        XCTAssertEqual(tallTopActual.g, tallTopExpected.g)
        XCTAssertEqual(tallTopActual.b, tallTopExpected.b)

        // Adjacent 1px neighbor (x = 100 vs x = 101) proves true 1:1 Retina horizontal sharpness (no 320px blur).
        let neighborExpected = try sampleRGBA(of: topStrip, x: 100, y: 3_400)
        let neighborActual = try sampleRGBA(of: renderedTall, x: 100, y: 0)
        XCTAssertEqual(neighborActual.r, neighborExpected.r)
        XCTAssertNotEqual(neighborActual.r, tallTopActual.r)

        // Bottom visible row (y = 1599) corresponds to source row 599 of bottomStrip (row 4999 overall).
        let tallBottomExpected = try sampleRGBA(of: bottomStrip, x: 101, y: 599)
        let tallBottomActual = try sampleRGBA(of: renderedTall, x: 101, y: 1_599)
        XCTAssertEqual(tallBottomActual.r, tallBottomExpected.r)
        XCTAssertEqual(tallBottomActual.g, tallBottomExpected.g)
        XCTAssertEqual(tallBottomActual.b, tallBottomExpected.b)
    }
}
