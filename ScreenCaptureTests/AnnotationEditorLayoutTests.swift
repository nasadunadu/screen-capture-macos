import CoreGraphics
import XCTest
@testable import ScreenCapture

final class AnnotationEditorLayoutTests: XCTestCase {
    func testDimmingFramesCoverOnlyOutsideSelection() {
        let screen = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let selection = CGRect(x: 320, y: 180, width: 720, height: 540)
        let frames = AnnotationEditorLayout.dimmingFrames(
            screenFrame: screen,
            selectionFrame: selection
        )

        XCTAssertEqual(frames.count, 4)
        XCTAssertTrue(frames.allSatisfy { !$0.intersects(selection) })
        XCTAssertEqual(frames.reduce(0) { $0 + $1.width * $1.height }, screen.width * screen.height - selection.width * selection.height)
    }

    func testToolbarAlignsItsRightEdgeBelowSelection() {
        let visible = CGRect(x: 0, y: 0, width: 1_440, height: 860)
        let selection = CGRect(x: 300, y: 180, width: 980, height: 560)
        let layout = AnnotationEditorLayout.toolbarLayout(
            visibleFrame: visible,
            selectionFrame: selection,
            desiredSize: CGSize(width: 940, height: 62)
        )

        XCTAssertEqual(layout.placement, .belowSelection)
        XCTAssertEqual(layout.frame.maxX, selection.maxX)
        XCTAssertEqual(layout.frame.maxY, selection.minY - 8)
        XCTAssertTrue(visible.contains(layout.frame))
    }

    func testToolbarMovesAboveSelectionWhenBottomSpaceIsUnavailable() {
        let visible = CGRect(x: 0, y: 0, width: 1_440, height: 860)
        let selection = CGRect(x: 260, y: 20, width: 920, height: 600)
        let layout = AnnotationEditorLayout.toolbarLayout(
            visibleFrame: visible,
            selectionFrame: selection,
            desiredSize: CGSize(width: 900, height: 62)
        )

        XCTAssertEqual(layout.placement, .aboveSelection)
        XCTAssertEqual(layout.frame.minY, selection.maxY + 8)
        XCTAssertTrue(visible.contains(layout.frame))
    }

    func testFittedCanvasFramePreservesAspectRatioWhenHeightExceedsVisibleSpace() {
        let visible = CGRect(x: 0, y: 0, width: 1_440, height: 860)
        let fullScreenRequest = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let imageSize = CGSize(width: 2_880, height: 1_800) // 16:10 Retina full screen

        let fitted = AnnotationEditorLayout.fittedCanvasFrame(
            requested: fullScreenRequest,
            imageSize: imageSize,
            visibleFrame: visible
        )

        let expectedAspect = imageSize.width / imageSize.height
        let actualAspect = fitted.width / fitted.height
        XCTAssertEqual(actualAspect, expectedAspect, accuracy: 0.01)
        XCTAssertLessThanOrEqual(fitted.width, visible.width)
        XCTAssertLessThanOrEqual(fitted.height, visible.height - 70)
        XCTAssertTrue(visible.contains(fitted))
    }

    func testConfirmButtonCenterAndQuartzCoordinateConversion() {
        let toolbarFrame = CGRect(x: 500, y: 200, width: 480, height: 47)
        let center = AnnotationEditorLayout.confirmButtonCenter(in: toolbarFrame)
        XCTAssertEqual(center.x, 955, accuracy: 0.5)
        XCTAssertEqual(center.y, 223.5, accuracy: 0.5)

        let quartz = CaptureGeometry.quartzPoint(fromAppKit: center, primaryScreenHeight: 900)
        XCTAssertEqual(quartz.x, 955, accuracy: 0.5)
        XCTAssertEqual(quartz.y, 676.5, accuracy: 0.5)
    }
}
