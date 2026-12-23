import AppKit
import CoreGraphics
import XCTest
@testable import ScreenCapture

final class LongCaptureLayoutTests: XCTestCase {
    func testGuideMasksNeverOverlapCaptureSource() {
        let screen = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let selection = CGRect(x: 120, y: 90, width: 720, height: 680)
        let masks = LongCaptureLayout.maskDescriptors(
            screenFrame: screen,
            selectionFrame: selection
        )

        XCTAssertEqual(masks.count, 4)
        XCTAssertTrue(masks.allSatisfy { !$0.frame.intersects(selection) })
    }

    func testPreviewUsesRightSideWithoutTouchingCaptureSource() throws {
        let visible = CGRect(x: 0, y: 0, width: 1_440, height: 860)
        let selection = CGRect(x: 80, y: 80, width: 560, height: 700)
        let preview = try XCTUnwrap(LongCaptureLayout.previewFrame(
            visibleFrame: visible,
            selectionFrame: selection
        ))

        XCTAssertGreaterThan(preview.minX, selection.maxX)
        XCTAssertFalse(preview.intersects(selection))
        XCTAssertTrue(visible.contains(preview))
    }

    func testPreviewIsHiddenRatherThanOverlayingWideSelection() {
        let visible = CGRect(x: 0, y: 0, width: 1_440, height: 860)
        let selection = CGRect(x: 20, y: 80, width: 1_400, height: 700)

        XCTAssertNil(LongCaptureLayout.previewFrame(
            visibleFrame: visible,
            selectionFrame: selection
        ))
    }

    @MainActor
    func testActionBarExposesSaveAsCancelAndConfirmIconsAndStaysWithinVisibleBounds() {
        XCTAssertEqual(
            LongCaptureActionBarView.actionButtonAssetNames,
            ["toolbar_save_as", "toolbar_cancel", "toolbar_confirm"]
        )
        for name in LongCaptureActionBarView.actionButtonAssetNames {
            let icon = NSImage(named: NSImage.Name(name))
            XCTAssertNotNil(icon, "Missing long-capture action bar asset: \(name)")
            XCTAssertGreaterThan(icon?.size.width ?? 0, 0)
        }

        let visible = CGRect(x: 0, y: 24, width: 1_440, height: 860)
        let normalSelection = CGRect(x: 240, y: 180, width: 520, height: 520)
        let normalBar = LongCaptureLayout.actionBarFrame(visibleFrame: visible, selectionFrame: normalSelection)
        XCTAssertTrue(visible.contains(normalBar))
        XCTAssertGreaterThanOrEqual(normalBar.width, 356)

        let narrowFullHeightSelection = CGRect(x: 20, y: 28, width: 160, height: 850)
        let fallbackBar = LongCaptureLayout.actionBarFrame(visibleFrame: visible, selectionFrame: narrowFullHeightSelection)
        XCTAssertTrue(visible.contains(fallbackBar))
        XCTAssertGreaterThanOrEqual(fallbackBar.width, 240)
    }
}
