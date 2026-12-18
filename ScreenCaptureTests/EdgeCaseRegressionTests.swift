import AppKit
import CoreGraphics
import ImageIO
import XCTest
@testable import ScreenCapture

final class EdgeCaseRegressionTests: XCTestCase {
    func testOversizedCornerRadiusClampsSafelyOnThinCrop() {
        let ctx = CGContext(
            data: nil, width: 12, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 12, height: 200))
        let thin = ctx.makeImage()!

        let options = ExportOptions(
            format: .png, jpegQuality: 0.92, directoryURL: FileManager.default.temporaryDirectory,
            copyAfterSave: false, playSound: false, cornerRadius: 64, shadowEnabled: false
        )
        let output = ImageEffects.apply(to: thin, options: options)
        XCTAssertEqual(output.width, 12)
        XCTAssertEqual(output.height, 200)
    }

    func testJPEGExportFlattensTransparentCornersToWhiteInsteadOfBlack() throws {
        let ctx = CGContext(
            data: nil, width: 60, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 60, height: 60))
        let options = ExportOptions(
            format: .jpeg, jpegQuality: 1.0, directoryURL: FileManager.default.temporaryDirectory,
            copyAfterSave: false, playSound: false, cornerRadius: 20, shadowEnabled: false
        )
        let rounded = ImageEffects.apply(to: ctx.makeImage()!, options: options)
        let jpegData = try ImageExporter.encodedData(for: rounded, options: options)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(jpegData as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))

        var cornerPixel = [UInt8](repeating: 0, count: 4)
        let probe = try XCTUnwrap(CGContext(
            data: &cornerPixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        probe.draw(decoded, in: CGRect(x: 0, y: 1 - decoded.height, width: decoded.width, height: decoded.height))
        XCTAssertGreaterThan(cornerPixel[0], 240, "JPEG transparent corner should flatten to white, not black")
        XCTAssertGreaterThan(cornerPixel[1], 240)
        XCTAssertGreaterThan(cornerPixel[2], 240)
    }

    func testNewContentSegmentClampsTrailingTrimLargerThanOverlap() throws {
        let ctx = CGContext(
            data: nil, width: 60, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let frame = try XCTUnwrap(ctx.makeImage())
        let segment = try ScrollStitcher.newContentSegment(from: frame, overlap: 20, trailingTrim: 45)
        XCTAssertEqual(segment.height, 80)
    }

    @MainActor
    func testZeroSizeAccidentalClickIsDiscardedOnMouseUp() throws {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let document = AnnotationDocument()
        document.tool = .rectangle
        let canvas = AnnotationCanvasView(image: try XCTUnwrap(ctx.makeImage()), frame: CGRect(x: 0, y: 0, width: 100, height: 100), document: document)
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 30, y: 30), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: 30, y: 30), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))

        canvas.mouseDown(with: down)
        XCTAssertEqual(document.elements.count, 1)
        canvas.mouseUp(with: up)
        XCTAssertTrue(document.elements.isEmpty)
        XCTAssertFalse(document.canUndo)
    }

    func testCrossColorSpaceEqualityMatchesCatalogAndSRGBColors() throws {
        let catalogRed = NSColor.systemRed
        let srgbRed = try XCTUnwrap(catalogRed.usingColorSpace(.sRGB))
        XCTAssertTrue(catalogRed.isVisuallyEqual(to: srgbRed))
        XCTAssertFalse(catalogRed.isVisuallyEqual(to: .systemBlue))
    }

    func testStickyFooterTrackerDebouncesAndRecoversTrimmedContentWhenFooterDisappears() throws {
        var tracker = StickyFooterTracker(releaseConfirmFrames: 2)
        // Frame 1 -> 2 detects an 80px sticky footer.
        let t1 = tracker.nextTransition(detectedTrim: 80, overlap: 400)
        XCTAssertEqual(t1.tailTrimDelta, 80)
        tracker.recordTailTrimmed(80, baseTrim: t1.previousTrim)
        XCTAssertEqual(tracker.activeTrim, 80)

        // Single-frame dip to 0 must be debounced (keep activeTrim == 80).
        let t2 = tracker.nextTransition(detectedTrim: 0, overlap: 400)
        XCTAssertEqual(t2.tailTrimDelta, 0)
        XCTAssertEqual(t2.nextTrim, 80)
        XCTAssertEqual(tracker.activeTrim, 80)

        // Second consecutive frame with 0 confirms footer disappeared and recovers previous 80px.
        let t3 = tracker.nextTransition(detectedTrim: 0, overlap: 400)
        XCTAssertEqual(t3.tailTrimDelta, 0)
        XCTAssertEqual(t3.previousTrim, 80)
        XCTAssertEqual(t3.nextTrim, 0)
        XCTAssertEqual(tracker.activeTrim, 0)

        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 60, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let frame = try XCTUnwrap(ctx.makeImage())
        // scrollDelta = 200 (600 - 400), plus 80px recovered from prior trim => 280px slice.
        let recovered = try ScrollStitcher.newContentSegment(
            from: frame, overlap: 400, trailingTrim: t3.nextTrim, previousTrailingTrim: t3.previousTrim
        )
        XCTAssertEqual(recovered.height, 280)
    }

    func testStickyFooterTrackerPreservesTrimAcrossShortFastOverlapWithoutTruncation() {
        var tracker = StickyFooterTracker(releaseConfirmFrames: 2)
        let t1 = tracker.nextTransition(detectedTrim: 80, overlap: 500)
        XCTAssertEqual(t1.tailTrimDelta, 80)
        tracker.recordTailTrimmed(t1.tailTrimDelta, baseTrim: t1.previousTrim)
        XCTAssertEqual(tracker.activeTrim, 80)

        // When next fast frame has overlap (64) smaller than activeTrim (80), activeTrim must not truncate down to 63.
        let t2 = tracker.nextTransition(detectedTrim: 0, overlap: 64)
        XCTAssertEqual(t2.previousTrim, 80)
        XCTAssertEqual(t2.nextTrim, 80)
        XCTAssertEqual(tracker.activeTrim, 80)
    }

    func testAccumulatorTailTrackingEliminatesFooterDriftOnOv150Then300() throws {
        // Synthetic document with uniquely encoded body rows + fixed 220px footer bar on a 1000px viewport.
        let width = 320, frameH = 1000, footerH = 220
        let fullBody = makeUniqueStripedImage(width: width, height: 2600)
        func frameWithFooter(bodyOffset: Int) -> CGImage {
            let bodyH = frameH - footerH
            let bodyCrop = fullBody.cropping(to: CGRect(x: 0, y: bodyOffset, width: width, height: bodyH))!
            let ctx = CGContext(
                data: nil, width: width, height: frameH, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.draw(bodyCrop, in: CGRect(x: 0, y: footerH, width: width, height: bodyH))
            ctx.setFillColor(red: 0.94, green: 0.94, blue: 0.95, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: footerH))
            ctx.setFillColor(red: 0.25, green: 0.25, blue: 0.30, alpha: 1)
            ctx.fill(CGRect(x: 24, y: 80, width: width - 48, height: 6))
            return ctx.makeImage()!
        }

        // Frame 0 at y=0, Frame 1 at y=850 (ov=150 < T=220), Frame 2 at y=1550 (delta=700, ov=300 >= T=220).
        let f0 = PreparedStitchFrame(frameWithFooter(bodyOffset: 0))
        let f1 = PreparedStitchFrame(frameWithFooter(bodyOffset: 850))
        let f2 = PreparedStitchFrame(frameWithFooter(bodyOffset: 1550))

        var acc = IncrementalStitchAccumulator()
        try acc.appendFirst(f0)
        try acc.appendNext(
            f1,
            alignment: FrameAlignment(overlap: 150, scrollDelta: 850, trailingTrim: footerH, leadingTrim: 0, confidence: 1, source: .pixelFallback),
            allowInteriorRewind: false,
            requireCleanSeam: false
        )
        // Frame 1 can only trim `min(footerH, ov - 1) = 149` from its own tail (`tailEndRowInPrev = 851`).
        XCTAssertEqual(acc.tailEndRowInPrev, 851)

        try acc.appendNext(
            f2,
            alignment: FrameAlignment(overlap: 300, scrollDelta: 700, trailingTrim: footerH, leadingTrim: 0, confidence: 1, source: .pixelFallback),
            allowInteriorRewind: false,
            requireCleanSeam: false
        )
        // Exact body height written so far: 0 ..< (1550 + 780) = 2330px with zero 70px footer drift duplication!
        let stitched = try acc.render()
        XCTAssertEqual(stitched.height, 2330)
        XCTAssertEqual(acc.tailEndRowInPrev, frameH - footerH)
    }

    private func makeUniqueStripedImage(width: Int, height: Int) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let r = UInt8(truncatingIfNeeded: (y * 29 + 17) & 0xFF)
            let g = UInt8(truncatingIfNeeded: (y * 53 + 91) & 0xFF)
            let b = UInt8(truncatingIfNeeded: (y * 71 + 43) & 0xFF)
            for x in 0..<width {
                let i = (y * width + x) * 4
                bytes[i] = r; bytes[i + 1] = g; bytes[i + 2] = b; bytes[i + 3] = 255
            }
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }
}
