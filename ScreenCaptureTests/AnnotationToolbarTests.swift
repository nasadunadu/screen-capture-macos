import SwiftUI
import XCTest
@testable import ScreenCapture

final class AnnotationToolbarTests: XCTestCase {
    @MainActor
    func testPrimaryToolOrderMatchesCompactAnnotationWorkflow() {
        let tools = AnnotationToolbarView.primaryTools
        XCTAssertEqual(
            tools,
            [.rectangle, .ellipse, .line, .arrow, .pen, .text, .mosaic]
        )
        XCTAssertFalse(tools.contains(.select))
        XCTAssertFalse(tools.contains(.spotlight))
        XCTAssertEqual(AnnotationCanvasView.keyboardTools, tools)
    }

    @MainActor
    func testNoDrawingToolIsActiveBeforeExplicitSelection() {
        let document = AnnotationDocument()
        XCTAssertEqual(document.tool, .select)
        XCTAssertFalse(AnnotationToolbarView.primaryTools.contains(document.tool))
    }

    @MainActor
    func testToolSelectionRequiresSecondClickToPresentStyleOptions() {
        // First click from idle or another tool activates the tool without obstructing the capture.
        XCTAssertNil(
            AnnotationToolbarView.optionsToolAfterSelecting(
                .rectangle,
                currentTool: .select,
                presentedTool: nil
            )
        )
        XCTAssertNil(
            AnnotationToolbarView.optionsToolAfterSelecting(
                .line,
                currentTool: .arrow,
                presentedTool: nil
            )
        )
        // Switching tools while another tool's style sheet is open dismisses it instead of opening a new one.
        XCTAssertNil(
            AnnotationToolbarView.optionsToolAfterSelecting(
                .line,
                currentTool: .arrow,
                presentedTool: .arrow
            )
        )
        // Clicking the already-active tool toggles its style options popover.
        XCTAssertEqual(
            AnnotationToolbarView.optionsToolAfterSelecting(
                .arrow,
                currentTool: .arrow,
                presentedTool: nil
            ),
            .arrow
        )
        XCTAssertNil(
            AnnotationToolbarView.optionsToolAfterSelecting(
                .arrow,
                currentTool: .arrow,
                presentedTool: .arrow
            )
        )
        // Mosaic tool also obeys second-click popover rule (first click never obstructs capture).
        XCTAssertNil(
            AnnotationToolbarView.optionsToolAfterSelecting(
                .mosaic,
                currentTool: .select,
                presentedTool: nil
            )
        )
        XCTAssertEqual(
            AnnotationToolbarView.optionsToolAfterSelecting(
                .mosaic,
                currentTool: .mosaic,
                presentedTool: nil
            ),
            .mosaic
        )
        XCTAssertNil(
            AnnotationToolbarView.optionsToolAfterSelecting(
                .mosaic,
                currentTool: .mosaic,
                presentedTool: .mosaic
            )
        )
        // Tools without style options never open a popover.
        XCTAssertNil(
            AnnotationToolbarView.optionsToolAfterSelecting(
                .select,
                currentTool: .select,
                presentedTool: nil
            )
        )
    }

    @MainActor
    func testPopoverOpensAwayFromSelectionAndPresetsStayValid() {
        XCTAssertEqual(AnnotationToolbarPlacement.belowSelection.popoverArrowEdge, .top)
        XCTAssertEqual(AnnotationToolbarPlacement.aboveSelection.popoverArrowEdge, .bottom)
        XCTAssertEqual(AnnotationToolbarView.lineWidthPresets, [2, 4, 8, 14])
        XCTAssertTrue(AnnotationToolbarView.lineWidthPresets.allSatisfy { (1...18).contains($0) })
        XCTAssertTrue(AnnotationToolbarView.mosaicStrengthPresets.allSatisfy { (4...36).contains($0) })
        XCTAssertTrue(AnnotationToolbarView.mosaicBrushWidthPresets.allSatisfy { (8...64).contains($0) })
    }

    @MainActor
    func testLineAndArrowUseCenteredPrecisionCursor() {
        XCTAssertTrue(AnnotationPrecisionCursor.isUsed(for: .line))
        XCTAssertTrue(AnnotationPrecisionCursor.isUsed(for: .arrow))
        XCTAssertTrue(AnnotationPrecisionCursor.isUsed(for: .mosaic))
        XCTAssertFalse(AnnotationPrecisionCursor.isUsed(for: .rectangle))
        XCTAssertFalse(AnnotationPrecisionCursor.isUsed(for: .pen))
        XCTAssertEqual(AnnotationPrecisionCursor.cursor.image.size, AnnotationPrecisionCursor.imageSize)
        XCTAssertEqual(AnnotationPrecisionCursor.cursor.hotSpot, AnnotationPrecisionCursor.hotSpot)
    }

    @MainActor
    func testToolbarFitsACompactSingleRow() {
        let view = AnnotationToolbarView(
            document: AnnotationDocument(),
            supportsLongCapture: true,
            onLongCapture: {},
            onSave: {},
            onSaveAs: {},
            onCancel: {}
        )
        let size = NSHostingView(rootView: view).fittingSize

        XCTAssertGreaterThan(size.width, 460)
        XCTAssertLessThan(size.width, 610)
        XCTAssertLessThanOrEqual(size.height, 54)
    }

    @MainActor
    func testLongCaptureModeToolbarHidesDrawingToolsAndStaysCompact() {
        let fullSize = NSHostingView(rootView: AnnotationToolbarView(
            document: AnnotationDocument(),
            supportsLongCapture: true,
            allowsAnnotation: true,
            onLongCapture: {},
            onSave: {},
            onSaveAs: {},
            onCancel: {}
        )).fittingSize
        let longCaptureSize = NSHostingView(rootView: AnnotationToolbarView(
            document: AnnotationDocument(),
            supportsLongCapture: false,
            allowsAnnotation: false,
            onLongCapture: {},
            onSave: {},
            onSaveAs: {},
            onCancel: {}
        )).fittingSize

        XCTAssertLessThan(longCaptureSize.width, fullSize.width - 150)
        XCTAssertLessThanOrEqual(longCaptureSize.height, 54)
    }

    @MainActor
    func testAllModernAIToolbarIconAssetsLoadFromAppBundle() {
        for name in AnnotationToolbarView.allToolbarIconAssetNames {
            let image = NSImage(named: NSImage.Name(name))
            XCTAssertNotNil(image, "Missing toolbar icon asset: \(name)")
            XCTAssertGreaterThan(image?.size.width ?? 0, 0, "Empty toolbar icon asset: \(name)")
        }
    }

    @MainActor
    func testEditorToolbarStaysInSingleRetainedViewHierarchy() {
        let root = AnnotationEditorRootView(frame: CGRect(x: 0, y: 0, width: 500, height: 400))
        let canvas = NSView(frame: CGRect(x: 0, y: 80, width: 500, height: 320))
        let toolbar = NSView(frame: .zero)

        root.addCanvas(canvas)
        root.installToolbar(toolbar, frame: CGRect(x: 100, y: 10, width: 300, height: 62))

        XCTAssertTrue(canvas.superview === root)
        XCTAssertTrue(toolbar.superview === root)
        XCTAssertTrue(root.subviews.last === toolbar)

        toolbar.isHidden = true
        root.keepToolbarVisible()
        XCTAssertFalse(toolbar.isHidden)
        XCTAssertTrue(toolbar.superview === root)
    }
}
