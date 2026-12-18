import AppKit
import CoreGraphics
import XCTest
@testable import ScreenCapture

final class MosaicRedactionTests: XCTestCase {
    func testPixelateAveragesHighContrastStripesAndPreservesDisplayP3ColorSpace() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let source = try makeStripedImage(width: 64, height: 64, colorSpace: p3)

        let pixelated = try XCTUnwrap(
            RedactionRenderer.redactedImage(from: source, effect: .pixelate, strength: 16, pixelScale: 1)
        )

        XCTAssertEqual(pixelated.width, 64)
        XCTAssertEqual(pixelated.height, 64)
        XCTAssertEqual(pixelated.colorSpace?.name, CGColorSpace.displayP3)

        let center = try readPixel(in: pixelated, x: 32, y: 32)
        // Area average of alternating 0 and 255 stripes should settle near mid-gray, never pure black or pure white.
        XCTAssertGreaterThan(center.r, 60)
        XCTAssertLessThan(center.r, 200)
        XCTAssertEqual(center.a, 255)
    }

    func testGaussianBlurSoftensSplitBoundaryWithoutDarkEdgeBleedAndPreservesP3() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let source = try makeSplitColorImage(width: 80, height: 80, colorSpace: p3)

        let blurred = try XCTUnwrap(
            RedactionRenderer.redactedImage(from: source, effect: .blur, strength: 12, pixelScale: 1)
        )

        XCTAssertEqual(blurred.width, 80)
        XCTAssertEqual(blurred.height, 80)
        XCTAssertEqual(blurred.colorSpace?.name, CGColorSpace.displayP3)

        let corner = try readPixel(in: blurred, x: 1, y: 1)
        XCTAssertGreaterThan(corner.r, 220, "Clamped blur must not bleed dark/transparent borders into corners")
        XCTAssertLessThan(corner.b, 30)

        let seam = try readPixel(in: blurred, x: 40, y: 40)
        XCTAssertGreaterThan(seam.r, 70, "Split seam should blend left red half into center")
        XCTAssertGreaterThan(seam.b, 70, "Split seam should blend right blue half into center")
    }

    func testSolidEffectReturnsNilFilteredImageAndClampsInvalidInputsSafely() throws {
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let tiny = try makeSplitColorImage(width: 1, height: 1, colorSpace: srgb)

        XCTAssertNil(RedactionRenderer.redactedImage(from: tiny, effect: .solidBlack, strength: 12, pixelScale: 2))
        XCTAssertNil(RedactionRenderer.redactedImage(from: tiny, effect: .solidWhite, strength: 12, pixelScale: 2))
        XCTAssertNotNil(RedactionRenderer.solidColor(for: .solidBlack))
        XCTAssertNotNil(RedactionRenderer.solidColor(for: .solidWhite))
        XCTAssertNil(RedactionRenderer.solidColor(for: .pixelate))
        XCTAssertNil(RedactionRenderer.solidColor(for: .blur))
        XCTAssertNotNil(RedactionRenderer.redactedImage(from: tiny, effect: .pixelate, strength: .nan, pixelScale: .infinity))
        XCTAssertEqual(RedactionRenderer.clampedStrength(.nan), AnnotationStyle.defaultMosaicStrength)
        XCTAssertEqual(RedactionRenderer.clampedStrength(2), 4)
        XCTAssertEqual(RedactionRenderer.clampedStrength(999), 36)
        XCTAssertEqual(RedactionRenderer.clampedBrushWidth(.nan), AnnotationStyle.defaultMosaicBrushWidth)
        XCTAssertEqual(RedactionRenderer.clampedBrushWidth(1), 8)
        XCTAssertEqual(RedactionRenderer.clampedBrushWidth(999), 64)
    }

    @MainActor
    func testCanvasRendersRectangleMosaicOnlyInsideDraggedRegion() throws {
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let source = try makeStripedImage(width: 200, height: 120, colorSpace: srgb)
        let document = AnnotationDocument()
        document.tool = .mosaic
        document.setMosaicShape(.rectangle)
        document.setMosaicEffect(.pixelate)
        document.setMosaicStrength(12)

        let canvas = AnnotationCanvasView(image: source, frame: CGRect(x: 0, y: 0, width: 100, height: 60), document: document)
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 25, y: 15))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 75, y: 45))
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 75, y: 45))

        XCTAssertEqual(document.elements.count, 1)
        let rendered = try XCTUnwrap(canvas.renderedImage())
        XCTAssertEqual(rendered.width, 200)
        XCTAssertEqual(rendered.height, 120)

        // Outside the redaction box (canvas (5, 5) => pixel (10, 110) in top-down coords): stripes remain sharp black/white.
        let outsideA = try readPixel(in: rendered, x: 4, y: 10)
        let outsideB = try readPixel(in: rendered, x: 5, y: 10)
        XCTAssertEqual(abs(Int(outsideA.r) - Int(outsideB.r)), 255)

        // Inside the redaction box (center of 200x120 => pixel (100, 60)): stripes are averaged into gray mosaic blocks.
        let inside = try readPixel(in: rendered, x: 100, y: 60)
        XCTAssertGreaterThan(inside.r, 50)
        XCTAssertLessThan(inside.r, 210)
    }

    @MainActor
    func testCanvasSolidBrushSingleTapAndStrokeRedactExactArea() throws {
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let source = try makeSplitColorImage(width: 100, height: 100, colorSpace: srgb)
        let document = AnnotationDocument()
        document.tool = .mosaic
        document.setMosaicShape(.brush)
        document.setMosaicEffect(.solidBlack)
        document.setMosaicBrushWidth(24)

        let canvas = AnnotationCanvasView(image: source, frame: CGRect(x: 0, y: 0, width: 100, height: 100), document: document)
        // Single click without drag must stamp a circular brush dab rather than being discarded.
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 25, y: 50))
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 25, y: 50))

        XCTAssertEqual(document.elements.count, 1)
        let dab = try XCTUnwrap(document.elements.first)
        XCTAssertEqual(dab.bounds.width, 25, accuracy: 2)

        let rendered = try XCTUnwrap(canvas.renderedImage())
        // Center of dab at AppKit (25, 50) => top-down pixel (25, 50) must be deep charcoal blackout.
        let redacted = try readPixel(in: rendered, x: 25, y: 50)
        XCTAssertLessThan(redacted.r, 45)
        XCTAssertLessThan(redacted.g, 45)
        XCTAssertLessThan(redacted.b, 55)

        // Unpainted right side at (85, 50) must remain pure blue.
        let untouched = try readPixel(in: rendered, x: 85, y: 50)
        XCTAssertGreaterThan(untouched.b, 240)
        XCTAssertLessThan(untouched.r, 15)
    }

    @MainActor
    func testCanvasSolidWhiteRedactsPureWhiteInRectangleAndBrushModesOnP3() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let source = try makeSplitColorImage(width: 100, height: 100, colorSpace: p3)
        let document = AnnotationDocument()
        document.tool = .mosaic
        document.setMosaicShape(.rectangle)
        document.setMosaicEffect(.solidWhite)

        let canvas = AnnotationCanvasView(image: source, frame: CGRect(x: 0, y: 0, width: 100, height: 100), document: document)
        // Rectangle white-out over left red half
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 10, y: 30))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 40, y: 70))
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 40, y: 70))

        // Brush white-out over right blue half
        document.setMosaicShape(.brush)
        document.setMosaicBrushWidth(20)
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 65, y: 50))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 85, y: 50))
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 85, y: 50))

        let rendered = try XCTUnwrap(canvas.renderedImage())
        XCTAssertEqual(rendered.colorSpace?.name, CGColorSpace.displayP3)

        let whiteRect = try readPixel(in: rendered, x: 25, y: 50)
        XCTAssertEqual(whiteRect.r, 255)
        XCTAssertEqual(whiteRect.g, 255)
        XCTAssertEqual(whiteRect.b, 255)
        XCTAssertEqual(whiteRect.a, 255)

        let whiteBrush = try readPixel(in: rendered, x: 75, y: 50)
        XCTAssertEqual(whiteBrush.r, 255)
        XCTAssertEqual(whiteBrush.g, 255)
        XCTAssertEqual(whiteBrush.b, 255)

        // Untouched corner stays red
        let untouched = try readPixel(in: rendered, x: 5, y: 5)
        XCTAssertGreaterThan(untouched.r, 240)
        XCTAssertLessThan(untouched.b, 15)
    }

    @MainActor
    func testMosaicShortcutsUndoProtectionAndOneShotColorIsolation() throws {
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let source = try makeSplitColorImage(width: 100, height: 100, colorSpace: srgb)
        let document = AnnotationDocument()
        document.setOneShotColor(.systemGreen)
        let canvas = AnnotationCanvasView(image: source, frame: CGRect(x: 0, y: 0, width: 100, height: 100), document: document)

        // 'm' shortcut activates mosaic.
        let keyM = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "m", charactersIgnoringModifiers: "m", isARepeat: false, keyCode: 46
        ))
        canvas.keyDown(with: keyM)
        XCTAssertEqual(document.tool, .mosaic)

        // Drawing mosaic must NOT consume pending one-shot color for color-bearing tools.
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 10, y: 10))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 60, y: 40))
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 60, y: 40))
        XCTAssertNotNil(document.oneShotColor)

        // Global color & lineWidth mutations must NOT alter a selected mosaic element.
        let id = try XCTUnwrap(document.selectedElementID)
        document.setColor(.systemPurple)
        document.setLineWidth(14)
        XCTAssertEqual(document.element(id: id)?.style.lineWidth, AnnotationStyle.defaultLineWidth)

        // Continuous mosaic strength adjustment records exactly one undo step.
        document.beginMosaicAdjustment()
        document.setMosaicStrength(18)
        document.setMosaicStrength(28)
        document.endMosaicAdjustment()
        XCTAssertEqual(document.element(id: id)?.style.mosaicStrength, 28)

        document.undo()
        XCTAssertEqual(document.element(id: id)?.style.mosaicStrength, AnnotationStyle.defaultMosaicStrength)

        // Switching shape for the next stroke reflects immediately in activeMosaicShape without corrupting the selected rect.
        document.setMosaicShape(.brush)
        XCTAssertEqual(document.activeMosaicShape, .brush)
        XCTAssertEqual(document.element(id: id)?.style.mosaicShape, .rectangle)

        // Key '7' also activates mosaic after switching away.
        document.tool = .select
        let key7 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "7", charactersIgnoringModifiers: "7", isARepeat: false, keyCode: 26
        ))
        canvas.keyDown(with: key7)
        XCTAssertEqual(document.tool, .mosaic)
    }

    @MainActor
    func testMovingMosaicElementRedactsNewLocationAndUncoversOldLocation() throws {
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let source = try makeSplitColorImage(width: 100, height: 100, colorSpace: srgb)
        let document = AnnotationDocument()
        document.tool = .mosaic
        document.setMosaicShape(.rectangle)
        document.setMosaicEffect(.solidBlack)

        let canvas = AnnotationCanvasView(image: source, frame: CGRect(x: 0, y: 0, width: 100, height: 100), document: document)
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 10, y: 30))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 40, y: 70))
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 40, y: 70))

        // Switch to select tool and drag the redaction box from left red half to right blue half.
        document.tool = .select
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, x: 25, y: 50))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, x: 75, y: 50))
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, x: 75, y: 50))

        let rendered = try XCTUnwrap(canvas.renderedImage())
        // Old left position (25, 50) must be uncovered pure red again.
        let uncovered = try readPixel(in: rendered, x: 25, y: 50)
        XCTAssertGreaterThan(uncovered.r, 240)
        XCTAssertLessThan(uncovered.b, 15)

        // New right position (75, 50) must now be redacted dark charcoal.
        let covered = try readPixel(in: rendered, x: 75, y: 50)
        XCTAssertLessThan(covered.r, 45)
        XCTAssertLessThan(covered.b, 55)
    }

    // MARK: - Helpers

    private func makeStripedImage(width: Int, height: Int, colorSpace: CGColorSpace) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let v: UInt8 = (x % 2 == 0) ? 0 : 255
                let i = (y * width + x) * 4
                bytes[i] = v; bytes[i + 1] = v; bytes[i + 2] = v; bytes[i + 3] = 255
            }
        }
        let ctx = try XCTUnwrap(CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func makeSplitColorImage(width: Int, height: Int, colorSpace: CGColorSpace) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1, 0, 0, 1])!)
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0, 0, 1, 1])!)
        ctx.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func readPixel(in image: CGImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let w = image.width, h = image.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let i = (y * w + x) * 4
        return (buf[i], buf[i + 1], buf[i + 2], buf[i + 3])
    }

    private func mouseEvent(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }
}
