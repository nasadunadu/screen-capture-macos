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
}
