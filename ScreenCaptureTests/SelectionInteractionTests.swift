import AppKit
import XCTest
@testable import ScreenCapture

final class SelectionInteractionTests: XCTestCase {
    @MainActor
    func testInitialRegionDragMovesCropThenExplicitToolDrawsOnFirstDrag() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 600,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let document = AnnotationDocument()
        let view = SelectionOverlayView(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            image: try XCTUnwrap(context.makeImage()), screen: screen, windows: [],
            mode: .region, document: document)
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, 100, 100))
        view.mouseDragged(with: try event(.leftMouseDragged, 400, 350))
        view.mouseUp(with: try event(.leftMouseUp, 400, 350))
        XCTAssertTrue(view.hitTest(CGPoint(x: 200, y: 200)) === view)
        view.mouseDown(with: try event(.leftMouseDown, 200, 200))
        view.mouseDragged(with: try event(.leftMouseDragged, 250, 230))
        view.mouseUp(with: try event(.leftMouseUp, 250, 230))
        XCTAssertTrue(document.elements.isEmpty)
        var capturedRect: CGRect?
        view.onResult = { result in
            if case let .region(region) = result { capturedRect = region.rect }
        }
        view.complete(action: .defaultExport, style: document.style)
        XCTAssertEqual(capturedRect, CGRect(x: 150, y: 130, width: 300, height: 250))

        // The crop remains resizable after being moved, even though a canvas exists.
        XCTAssertTrue(view.hitTest(CGPoint(x: 450, y: 380)) === view)
        view.mouseDown(with: try event(.leftMouseDown, 450, 380))
        view.mouseDragged(with: try event(.leftMouseDragged, 480, 400))
        view.mouseUp(with: try event(.leftMouseUp, 480, 400))
        view.complete(action: .defaultExport, style: document.style)
        XCTAssertEqual(capturedRect, CGRect(x: 150, y: 130, width: 330, height: 270))

        // An overlapping toolbar must stay clickable instead of initiating a region move.
        let toolbar = NSView(frame: .zero)
        view.installToolbar(toolbar)
        view.keepToolbarVisible()
        toolbar.frame = CGRect(x: 200, y: 150, width: 80, height: 40)
        XCTAssertTrue(view.hitTest(CGPoint(x: 220, y: 160)) === toolbar)

        document.tool = .arrow
        let canvas = try XCTUnwrap(view.hitTest(CGPoint(x: 250, y: 230)) as? AnnotationCanvasView)
        canvas.mouseDown(with: try event(.leftMouseDown, 230, 200))
        canvas.mouseDragged(with: try event(.leftMouseDragged, 320, 280))
        canvas.mouseUp(with: try event(.leftMouseUp, 320, 280))
        XCTAssertEqual(document.elements.count, 1)
        XCTAssertEqual(document.elements.first?.tool, .arrow)

        view.tearDownSubviews()
        XCTAssertTrue(view.subviews.isEmpty)
    }

    @MainActor
    func testLongCaptureSelectionSkipsAnnotationCanvasAndKeepsRegionAdjustable() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 600,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let document = AnnotationDocument()
        let view = SelectionOverlayView(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            image: try XCTUnwrap(context.makeImage()), screen: screen, windows: [],
            mode: .longCapture, document: document)
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, 100, 100))
        view.mouseDragged(with: try event(.leftMouseDragged, 400, 350))
        view.mouseUp(with: try event(.leftMouseUp, 400, 350))

        XCTAssertFalse(view.subviews.contains { $0 is AnnotationCanvasView })
        XCTAssertTrue(view.hitTest(CGPoint(x: 200, y: 200)) === view)
    }

    @MainActor
    func testCanvasShortcutVReturnsToSelectAndAllowsMovingExistingAnnotation() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 300,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let document = AnnotationDocument()
        document.tool = .rectangle
        let canvas = AnnotationCanvasView(
            image: try XCTUnwrap(context.makeImage()),
            frame: CGRect(x: 0, y: 0, width: 400, height: 300),
            document: document
        )
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try mouse(.leftMouseDown, 50, 50))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 150, 130))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 150, 130))
        XCTAssertEqual(document.elements.count, 1)

        let keyV = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9
        ))
        canvas.keyDown(with: keyV)
        XCTAssertEqual(document.tool, .select)

        // Clicking an existing element without dragging must not create a phantom undo step.
        canvas.mouseDown(with: try mouse(.leftMouseDown, 100, 90))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 100, 90))
        let startBeforeDrag = try XCTUnwrap(document.elements.first?.start)
        canvas.mouseDown(with: try mouse(.leftMouseDown, 100, 90))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 130, 110))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 130, 110))
        let startAfterDrag = try XCTUnwrap(document.elements.first?.start)
        XCTAssertEqual(startAfterDrag.x - startBeforeDrag.x, 30, accuracy: 0.5)
        XCTAssertEqual(startAfterDrag.y - startBeforeDrag.y, 20, accuracy: 0.5)

        // Single undo reverts the move (proving the non-dragging click added no empty snapshot).
        document.undo()
        XCTAssertEqual(try XCTUnwrap(document.elements.first?.start).x, startBeforeDrag.x, accuracy: 0.5)
    }

    @MainActor
    func testEditorPanelRetireDetachesContentViewAndOrdersOutSafely() {
        let panel = EditorPanel(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        XCTAssertFalse(panel.isReleasedWhenClosed)
        XCTAssertEqual(panel.animationBehavior, .none)
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 120))
        panel.contentView = host
        EditorPanel.retire(panel)
        XCTAssertNil(panel.contentView)
        XCTAssertFalse(panel.isVisible)
    }
}
