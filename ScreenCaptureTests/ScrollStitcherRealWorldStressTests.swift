import CoreGraphics
import CoreText
import Foundation
import XCTest
@testable import ScreenCapture

final class ScrollStitcherRealWorldStressTests: XCTestCase {

    // MARK: - 1. Code Editor (Periodic Indentation + Line Numbers, 20 Frames Variable Speed)
    func testMultiFrameVariableSpeedCodeEditorWithLineNumbers() throws {
        let doc = renderCodeDocument(width: 960, height: 5200)
        let vpH = 900
        let offsets = [0, 24, 48, 48, 120, 260, 273, 450, 780, 1190, 1510, 1510, 1890, 2320, 2750, 3120, 3490, 3810, 4120, 4300]
        let frames = try offsets.map { try crop(doc, y: $0, height: vpH) }

        let stitched = try ScrollStitcher.stitch(frames)
        let expected = try crop(doc, y: 0, height: offsets.last! + vpH)
        XCTAssertEqual(stitched.height, expected.height, "Code editor variable-speed stitch height drift")
        XCTAssertLessThan(pixelMAE(stitched, expected), 0.5, "Code editor stitch has seam mismatch")
    }

    // MARK: - 2. Dense Repeating Table (Identical Row Chrome, Unique Numbers)
    func testDenseIdenticalStructureTableWithUniqueCells() throws {
        let doc = renderDenseTable(width: 920, height: 3200)
        let vpH = 840
        let offsets = [0, 132, 264, 440, 616, 880, 1144, 1408, 1760, 2024, 2288, 2360]
        let frames = try offsets.map { try crop(doc, y: $0, height: vpH) }

        let stitched = try ScrollStitcher.stitch(frames)
        let expected = try crop(doc, y: 0, height: offsets.last! + vpH)
        XCTAssertEqual(stitched.height, expected.height, "Dense table stitch skipped or duplicated rows")
        XCTAssertLessThan(pixelMAE(stitched, expected), 0.5, "Dense table stitch pixels diverged")
    }

    // MARK: - 3. Sticky Left Sidebar (ChatGPT / Notion / Feishu / IDE Layout)
    func testStickyLeftSidebarWithScrollingMainContent() throws {
        let content = renderRichArticle(width: 720, height: 3200)
        let sidebar = renderSidebar(width: 280, height: 900)
        let vpH = 900
        let offsets = [0, 160, 340, 560, 820, 1120, 1460, 1820, 2100]

        var prev = composeWithSidebar(sidebar: sidebar, content: try crop(content, y: offsets[0], height: vpH))
        for i in 1..<offsets.count {
            let cur = composeWithSidebar(sidebar: sidebar, content: try crop(content, y: offsets[i], height: vpH))
            let expectedDelta = offsets[i] - offsets[i - 1]
            let align = try XCTUnwrap(ScrollStitcher.alignment(previous: prev, next: cur), "Failed at step \(i) with sticky left sidebar")
            XCTAssertLessThanOrEqual(abs(align.scrollDelta - expectedDelta), 1, "Sidebar step \(i): got \(align.scrollDelta), expected \(expectedDelta)")
            prev = cur
        }
    }

    // MARK: - 4. Overlay Scrollbar Moving Independently on Right Edge
    func testOverlayScrollbarMovingIndependently() throws {
        let doc = renderRichArticle(width: 860, height: 3400)
        let vpH = 880
        let offsets = [0, 180, 380, 620, 910, 1250, 1620, 2000, 2400]

        var prev = overlayScrollbar(on: try crop(doc, y: offsets[0], height: vpH), progress: 0)
        for i in 1..<offsets.count {
            let progress = CGFloat(offsets[i]) / CGFloat(3400 - vpH)
            let cur = overlayScrollbar(on: try crop(doc, y: offsets[i], height: vpH), progress: progress)
            let expectedDelta = offsets[i] - offsets[i - 1]
            let align = try XCTUnwrap(ScrollStitcher.alignment(previous: prev, next: cur), "Scrollbar step \(i) failed")
            XCTAssertLessThanOrEqual(abs(align.scrollDelta - expectedDelta), 1, "Scrollbar step \(i): got \(align.scrollDelta), expected \(expectedDelta)")
            prev = cur
        }
    }

    // MARK: - 5. Sticky Header + Sticky Footer End-to-End Stitch (Zero Duplicate Footer)
    func testStickyHeaderAndStickyFooterEndToEndStitchNoDuplicateFooter() throws {
        let doc = renderRichArticle(width: 800, height: 2800)
        let vpH = 860
        let headerH = 96
        let footerH = 88
        let bodyH = vpH - headerH - footerH
        let offsets = [0, 180, 360, 560, 780, 1020, 1260]

        let frames = try offsets.map { off in
            composeStickyHeaderFooter(body: try crop(doc, y: off, height: bodyH), headerH: headerH, footerH: footerH)
        }
        let stitched = try ScrollStitcher.stitch(frames)
        // Total height should be header + bodyH + lastOffset (plus optional single footer at the very end, NEVER repeated inside)
        let expectedWithoutFooter = headerH + bodyH + offsets.last!
        let expectedWithSingleFooter = expectedWithoutFooter + footerH
        XCTAssertTrue(
            abs(stitched.height - expectedWithoutFooter) <= 4 || abs(stitched.height - expectedWithSingleFooter) <= 4,
            "Stitched height \(stitched.height) neither matches \(expectedWithoutFooter) nor \(expectedWithSingleFooter) — likely duplicate footer or drift"
        )

        // Verify the scrollable body portion matches ground truth cleanly with NO footer stamped in the middle!
        let stitchedBody = try crop(stitched, y: headerH, height: bodyH + offsets.last! - 12)
        let expectedBody = try crop(doc, y: 0, height: bodyH + offsets.last! - 12)
        XCTAssertLessThan(pixelMAE(stitchedBody, expectedBody), 2.0, "Sticky header/footer left artifacts or misalignments in body")
    }

    // MARK: - 6. Floating Action Button + Local Animated/Blinking Region
    func testFloatingActionButtonAndBlinkingCursorOverlay() throws {
        let doc = renderRichArticle(width: 900, height: 3000)
        let vpH = 880
        let offsets = [0, 175, 365, 590, 845, 1130, 1450, 1800]

        var prev = overlayFloatingWidget(on: try crop(doc, y: offsets[0], height: vpH), phase: 0)
        for i in 1..<offsets.count {
            let cur = overlayFloatingWidget(on: try crop(doc, y: offsets[i], height: vpH), phase: i)
            let expectedDelta = offsets[i] - offsets[i - 1]
            let align = try XCTUnwrap(ScrollStitcher.alignment(previous: prev, next: cur), "FAB step \(i) failed")
            XCTAssertLessThanOrEqual(abs(align.scrollDelta - expectedDelta), 1, "FAB step \(i): got \(align.scrollDelta), expected \(expectedDelta)")
            prev = cur
        }
    }

    // MARK: - 7. Large Whitespace Gaps Covering Top 260px of Next Frame
    func testLargeWhitespaceGapsBetweenParagraphs() throws {
        let doc = renderArticleWithBigWhitespaceGaps(width: 840, height: 2400)
        let vpH = 840
        // Frame 2 starts right inside a 260px pure white band (y = 320..580 is pure white)
        let f1 = try crop(doc, y: 120, height: vpH)
        let f2 = try crop(doc, y: 325, height: vpH) // delta = 205, top 255px of f2 is completely blank!
        let f3 = try crop(doc, y: 580, height: vpH) // delta = 255

        let a12 = try XCTUnwrap(ScrollStitcher.alignment(previous: f1, next: f2))
        XCTAssertEqual(a12.scrollDelta, 205, "Blank top band caused refineNative drift: got \(a12.scrollDelta)")
        let a23 = try XCTUnwrap(ScrollStitcher.alignment(previous: f2, next: f3))
        XCTAssertEqual(a23.scrollDelta, 255, "Post-whitespace step drifted: got \(a23.scrollDelta)")

        let stitched = try ScrollStitcher.stitch([f1, f2, f3])
        let expected = try crop(doc, y: 120, height: 580 - 120 + vpH)
        XCTAssertEqual(stitched.height, expected.height)
        XCTAssertLessThan(pixelMAE(stitched, expected), 0.5)
    }

    // MARK: - 8. Dark Mode Low Contrast Interface
    func testDarkModeLowContrastInterface() throws {
        let doc = renderRichArticle(width: 900, height: 2800, darkMode: true)
        let vpH = 860
        let offsets = [0, 143, 319, 557, 811, 1105, 1429, 1773]
        let frames = try offsets.map { try crop(doc, y: $0, height: vpH) }

        let stitched = try ScrollStitcher.stitch(frames)
        let expected = try crop(doc, y: 0, height: offsets.last! + vpH)
        XCTAssertEqual(stitched.height, expected.height, "Dark mode height drift")
        XCTAssertLessThan(pixelMAE(stitched, expected), 0.5, "Dark mode seam mismatch")
    }

    // MARK: - 9. Upward Scroll & Rubber-Band Bounce Must NEVER Produce False Positive
    func testUpwardScrollAndRubberBandBounceRejected() throws {
        let doc = renderCodeDocument(width: 900, height: 2600)
        let vpH = 860
        let fAt500 = try crop(doc, y: 500, height: vpH)
        for bounceUp in [24, 48, 120, 260] {
            let fBounced = try crop(doc, y: 500 - bounceUp, height: vpH)
            let result = ScrollStitcher.alignment(previous: fAt500, next: fBounced)
            XCTAssertNil(result, "Upward scroll by \(bounceUp)px falsely aligned with delta=\(result?.scrollDelta ?? -1) conf=\(result?.confidence ?? 0)")
        }
    }

    // MARK: - 10. Ultra-Fast Scroll (85% Viewport Jump, Only 15% Overlap)
    func testUltraFastScrollSmallOverlap() throws {
        let doc = renderRichArticle(width: 960, height: 2600)
        let vpH = 1200
        let f1 = try crop(doc, y: 0, height: vpH)
        let f2 = try crop(doc, y: 1020, height: vpH) // 85% scroll, 180px overlap

        let align = try XCTUnwrap(ScrollStitcher.alignment(previous: f1, next: f2), "Failed on 85% fast scroll")
        XCTAssertEqual(align.scrollDelta, 1020, "85% fast scroll delta error: got \(align.scrollDelta)")
    }

    // MARK: - 11. Completely Non-Overlapping Jump Must Be Rejected (Zero False Positives)
    func testUnrelatedJumpFrameRejectedStrictly() throws {
        let doc = renderCodeDocument(width: 900, height: 3200)
        let vpH = 840
        let f1 = try crop(doc, y: 0, height: vpH)
        let f2 = try crop(doc, y: 1400, height: vpH) // 0% overlap, same code style!

        let align = ScrollStitcher.alignment(previous: f1, next: f2)
        XCTAssertNil(align, "Non-overlapping similar code page falsely accepted with delta=\(align?.scrollDelta ?? -1)")
    }

    // MARK: - 12. Odd-Pixel Micro-Scrolls (13px, 27px, 41px on Retina)
    func testSmallIncrementalMicroScrolls() throws {
        let doc = renderRichArticle(width: 920, height: 1800)
        let vpH = 1000
        let offsets = [0, 13, 27, 54, 95, 136, 179, 230, 301]
        let frames = try offsets.map { try crop(doc, y: $0, height: vpH) }

        let stitched = try ScrollStitcher.stitch(frames)
        let expected = try crop(doc, y: 0, height: offsets.last! + vpH)
        XCTAssertEqual(stitched.height, expected.height, "Odd-pixel micro-scroll accumulated drift")
        XCTAssertLessThan(pixelMAE(stitched, expected), 0.5)
    }

    // MARK: - 13. Bottom Whitespace Must NOT False-Trigger Sticky Footer Trim
    func testStickyFooterDoesNotFalseTriggerOnBottomWhitespace() throws {
        let doc = renderArticleWithBigWhitespaceGaps(width: 840, height: 2400)
        let vpH = 840
        // Position f1 and f2 so both happen to have a white band near the bottom
        let f1 = try crop(doc, y: 0, height: vpH)
        let f2 = try crop(doc, y: 110, height: vpH)
        let align = try XCTUnwrap(ScrollStitcher.alignment(previous: f1, next: f2))
        XCTAssertEqual(align.trailingTrim, 0, "Bottom whitespace falsely triggered trailingTrim=\(align.trailingTrim)")
        XCTAssertEqual(align.scrollDelta, 110)
    }

    // MARK: - 14. Rich Chinese + English Article with Cards & Images (15 Frames, Zero Pixel Drift)
    func testRichChineseArticleWithCardsAndImages() throws {
        let doc = renderRichArticle(width: 1000, height: 5600)
        let vpH = 1200
        let offsets = [0, 280, 610, 990, 1340, 1720, 2110, 2500, 2870, 3260, 3650, 3980, 4190, 4340, 4400]
        let frames = try offsets.map { try crop(doc, y: $0, height: vpH) }

        let stitched = try ScrollStitcher.stitch(frames)
        let expected = try crop(doc, y: 0, height: offsets.last! + vpH)
        XCTAssertEqual(stitched.height, expected.height, "Rich Chinese article height drift")
        XCTAssertLessThan(pixelMAE(stitched, expected), 0.5, "Rich Chinese article seam artifacts")
    }

    // MARK: - 15. Live Session Simulation: Down -> Bounce Up -> Resume Down (0px Error)
    func testScrollDownThenBounceUpThenResumeDownProducesExactZeroErrorLongImage() throws {
        let doc = renderRichArticle(width: 900, height: 2400)
        let vpH = 880
        // Sequence: down to 420, bounce UP to 340 & 280, return to 420, then continue down to 1120
        let streamOffsets = [0, 200, 420, 340, 280, 420, 640, 880, 1120]
        var segments: [CGImage] = []
        var prev = PreparedStitchFrame(try crop(doc, y: streamOffsets[0], height: vpH))
        segments.append(prev.image)

        var sawScrolledUp = 0
        for off in streamOffsets.dropFirst() {
            let cur = PreparedStitchFrame(try crop(doc, y: off, height: vpH))
            switch ScrollStitcher.alignmentOutcome(previous: prev, next: cur) {
            case .scrolledUp:
                sawScrolledUp += 1
            case .stationary:
                break
            case .noOverlap:
                XCTFail("Unexpected noOverlap at offset \(off)")
            case let .aligned(m):
                segments.append(try ScrollStitcher.newContentSegment(from: cur.image, overlap: m.overlap, trailingTrim: m.trailingTrim))
                prev = cur
            }
        }
        XCTAssertEqual(sawScrolledUp, 2, "Should explicitly classify both upward bounce frames as .scrolledUp")
        let stitched = try ScrollStitcher.render(segments: segments)
        let expected = try crop(doc, y: 0, height: 1120 + vpH)
        XCTAssertEqual(stitched.height, expected.height)
        XCTAssertLessThan(pixelMAE(stitched, expected), 0.5)
    }

    // MARK: - 16. Live Session Simulation: Fast Overshoot -> Backtrack Recovery (0px Error)
    func testOvershootFastScrollThenBacktrackRecovery() throws {
        let doc = renderCodeDocument(width: 900, height: 2600)
        let vpH = 860
        // 0 -> 200 -> 1500 (overshoot, 0% overlap!) -> user backtracks to 650 (overlap with 200 = 410px) -> 980
        let streamOffsets = [0, 200, 1500, 650, 980]
        var segments: [CGImage] = []
        var prev = PreparedStitchFrame(try crop(doc, y: streamOffsets[0], height: vpH))
        segments.append(prev.image)

        var sawNoOverlap = false
        var overshootOutcomeDescription = "none"
        for off in streamOffsets.dropFirst() {
            let cur = PreparedStitchFrame(try crop(doc, y: off, height: vpH))
            let outcome = ScrollStitcher.alignmentOutcome(previous: prev, next: cur)
            if off == 1500 { overshootOutcomeDescription = "\(outcome)" }
            switch outcome {
            case .noOverlap:
                sawNoOverlap = true
            case .stationary, .scrolledUp:
                break
            case let .aligned(m):
                segments.append(try ScrollStitcher.newContentSegment(from: cur.image, overlap: m.overlap, trailingTrim: m.trailingTrim))
                prev = cur
            }
        }
        XCTAssertTrue(sawNoOverlap, "Overshoot frame must be rejected cleanly as .noOverlap, got \(overshootOutcomeDescription)")
        let stitched = try ScrollStitcher.render(segments: segments)
        let expected = try crop(doc, y: 0, height: 980 + vpH)
        XCTAssertEqual(stitched.height, expected.height)
        XCTAssertLessThan(pixelMAE(stitched, expected), 0.5)
    }

    // MARK: - 17. Chat Window with Centered Floating `↓` Button + Top/Bottom CSS Fade Masks (25 Continuous Frames)
    func testChatWindowCenteredFloatingScrollDownButtonAndFadeMasksEliminated() throws {
        let doc = renderDenseTable(width: 940, height: 3400)
        let vpH = 900
        // Simulate 25 continuous 35-48px scroll steps (just like real trackpad scrolling in ChatGPT / Antigravity / OpenCode)
        var offsets: [Int] = []
        var curY = 0
        while curY <= 1120 {
            offsets.append(curY)
            curY += 44
        }
        let frames = try offsets.enumerated().map { idx, off -> CGImage in
            let raw = try crop(doc, y: off, height: vpH)
            let isLastAtBottom = (idx == offsets.count - 1)
            return overlayChatFadeMasksAndScrollDownButton(on: raw, showFloatingArrow: !isLastAtBottom)
        }

        let stitched = try ScrollStitcher.stitch(frames)
        let expectedTotalH = offsets.last! + vpH
        XCTAssertEqual(stitched.height, expectedTotalH, "Chat floating-button + fade-mask stitch drifted in height")

        // Verify the entire interior body (excluding top 70px of frame 0 and bottom 80px of final frame)
        // has ZERO `↓` button stamps and ZERO white fade bands!
        let checkTop = 72
        let checkHeight = expectedTotalH - checkTop - 84
        let stitchedInterior = try crop(stitched, y: checkTop, height: checkHeight)
        let expectedInterior = try crop(doc, y: checkTop, height: checkHeight)
        XCTAssertLessThan(
            pixelMAE(stitchedInterior, expectedInterior),
            0.6,
            "Floating `↓` button or translucent fade gradient leaked into stitched body"
        )
    }

    // MARK: - 18. End-to-End Stitch Eliminates Intermediate Bottom-Right FAB & Top-Right Blinking Widget
    func testEndToEndStitchEliminatesIntermediateFloatingActionButtons() throws {
        let doc = renderRichArticle(width: 900, height: 3200)
        let vpH = 880
        let offsets = [0, 80, 175, 290, 430, 590, 770, 980, 1210, 1450, 1700, 1960]
        let frames = try offsets.enumerated().map { idx, off in
            overlayFloatingWidget(on: try crop(doc, y: off, height: vpH), phase: idx)
        }

        let stitched = try ScrollStitcher.stitch(frames)
        let expectedTotalH = offsets.last! + vpH
        XCTAssertEqual(stitched.height, expectedTotalH)

        // Check region y = 80 ..< (expectedTotalH - 130): neither the top blinking dot (y=20..52)
        // nor the bottom-right 80x80 FAB (y=vpH-110..vpH-30) may repeat anywhere in the middle!
        let checkY = 80
        let checkH = expectedTotalH - checkY - 130
        let stitchedMiddle = try crop(stitched, y: checkY, height: checkH)
        let expectedMiddle = try crop(doc, y: checkY, height: checkH)
        XCTAssertLessThan(pixelMAE(stitchedMiddle, expectedMiddle), 0.5, "Intermediate FAB or blinking widget repeated in stitched output")
    }

    // MARK: - 19. High-Speed 60fps Continuous Burst + Bridge Compaction + Greedy Hop End-to-End
    func testHighSpeedContinuousBurstWithIngressCompactionAndGreedyHop() throws {
        let doc = renderRichArticle(width: 920, height: 6800)
        let vpH = 960
        // 48 frames simulating slow start -> rapid 60fps trackpad flick -> deceleration -> settle
        var offsets: [Int] = [0]
        let deltas = [
            12, 18, 28, 45, 72, 110, 155, 190, 220, 240, 250, 245,
            230, 210, 195, 180, 165, 150, 140, 135, 130, 125, 120, 115,
            110, 105, 98, 90, 82, 75, 68, 60, 52, 44, 36, 28, 20, 14, 9, 5
        ]
        for d in deltas { offsets.append(offsets.last! + d) }

        let buffer = FrameIngressBuffer()
        // Burst-enqueue 32 frames at once (exceeding maximumPendingFrames=24 to trigger bridge-preserving compaction),
        // then stream the remaining frames.
        let allFrames = try offsets.map { try crop(doc, y: $0, height: vpH) }
        for f in allFrames.prefix(32) { buffer.enqueue(f) }

        var accumulator = IncrementalStitchAccumulator()
        var nextRemainingIdx = 32

        let safeHopMinOverlap = (vpH * 62) / 100
        var lastSeq: UInt64 = 0
        while !buffer.isEmpty {
            let batch = buffer.peekEntries(maxCount: 4)
            if accumulator.isEmpty {
                let first = batch.entries[0]
                buffer.consume(count: 1)
                try accumulator.appendFirst(PreparedStitchFrame(first.image))
                lastSeq = first.sequence
            } else if let prev = accumulator.previousPrepared {
                var pickedIdx = 0
                var pickedPrep: PreparedStitchFrame?
                var pickedAlign: FrameAlignment?
                for candidateIdx in stride(from: min(batch.entries.count - 1, 3), through: 1, by: -1) {
                    let entry = batch.entries[candidateIdx]
                    guard entry.sequence > lastSeq, entry.sequence - lastSeq <= 3 else { continue }
                    let candPrep = PreparedStitchFrame(entry.image)
                    if case let .aligned(a) = ScrollStitcher.alignmentOutcome(previous: prev, next: candPrep),
                       a.overlap >= safeHopMinOverlap, a.confidence >= 0.90 {
                        pickedIdx = candidateIdx
                        pickedPrep = candPrep
                        pickedAlign = a
                        break
                    }
                }
                if pickedAlign == nil {
                    let p0 = PreparedStitchFrame(batch.entries[0].image)
                    if case let .aligned(a) = ScrollStitcher.alignmentOutcome(previous: prev, next: p0) {
                        pickedIdx = 0
                        pickedPrep = p0
                        pickedAlign = a
                    }
                }
                let entry = batch.entries[pickedIdx]
                buffer.consume(count: pickedIdx + 1)
                let targetPrep = pickedPrep ?? PreparedStitchFrame(entry.image)
                let align = try XCTUnwrap(pickedAlign, "Lost tracking during high-speed burst compaction at seq=\(entry.sequence)")
                try accumulator.appendNext(targetPrep, alignment: align)
                lastSeq = entry.sequence
            }
            if nextRemainingIdx < allFrames.count {
                buffer.enqueue(allFrames[nextRemainingIdx])
                nextRemainingIdx += 1
            }
        }

        let stitched = try accumulator.render()
        let expected = try crop(doc, y: 0, height: offsets.last! + vpH)
        XCTAssertEqual(stitched.height, expected.height, "High-speed burst stitch height drifted")
        XCTAssertLessThan(pixelMAE(stitched, expected), 0.5, "High-speed burst stitch has seam artifacts")
    }

    // MARK: - 20. Warm-Paper Dual-Column High-Contrast KPI Cards + List (Production Repro Layout & Autocorrelation)
    func testWarmPaperDualColumnKPICardsSubpixelScrollAndRowAutocorrelation() throws {
        let doc = renderWarmPaperKPICardBoard(width: 1252, height: 2400)
        let vpH = 956
        let ys: [Double] = [0, 18.25, 42.5, 78.75, 134.25, 206.5, 294.75, 402.25, 528.5, 672.25]
        let frames = try ys.map { try cropSubpixel(doc, y: $0, height: vpH) }

        var acc = IncrementalStitchAccumulator()
        try acc.appendFirst(PreparedStitchFrame(frames[0]))
        var prev = PreparedStitchFrame(frames[0])
        for i in 1..<frames.count {
            let cur = PreparedStitchFrame(frames[i])
            let trueDelta = ys[i] - ys[i - 1]
            let outcome = ScrollStitcher.alignmentOutcome(previous: prev, next: cur)
            guard case let .aligned(align) = outcome else {
                XCTFail("Expected alignment at step \(i) (y=\(ys[i])), got \(outcome)")
                return
            }
            XCTAssertLessThanOrEqual(abs(Double(align.scrollDelta) - trueDelta), 1.0, "Subpixel KPI step \(i) delta drifted")
            XCTAssertGreaterThan(align.overlap, vpH / 5, "Falsely picked short-overlap candidate on KPI cards at step \(i)")
            try acc.appendNext(cur, alignment: align, allowInteriorRewind: true, requireCleanSeam: true)
            prev = cur
        }

        let stitched = try acc.render()
        let expectedH = Int(ys.last!.rounded()) + vpH
        XCTAssertLessThanOrEqual(abs(stitched.height - expectedH), 2, "Warm-paper KPI subpixel scroll height drifted")

        let ghostBand = findUnexpectedDuplicateBand(in: stitched, minDy: 4, maxDy: 120)
        XCTAssertNil(ghostBand, "Detected duplicated band ghosting: \(ghostBand ?? "")")
    }

    // MARK: - 21. Subpixel Fractional Scroll Precision (0.25 / 0.50 / 0.75 px Pairwise Zero False Positives)
    func testSubpixelQuarterHalfThreeQuarterOffsetsHaveZeroFalsePositives() throws {
        let doc = renderWarmPaperKPICardBoard(width: 1200, height: 2200)
        let vpH = 920
        for y0 in [40, 120, 210] {
            let base = PreparedStitchFrame(try cropSubpixel(doc, y: Double(y0), height: vpH))
            for delta in stride(from: 24, through: 360, by: 48) {
                for frac in [0.25, 0.50, 0.75] {
                    let trueD = Double(delta) + frac
                    guard Double(y0) + trueD + Double(vpH) + 2 < Double(doc.height) else { continue }
                    let moved = PreparedStitchFrame(try cropSubpixel(doc, y: Double(y0) + trueD, height: vpH))
                    let align = try XCTUnwrap(
                        ScrollStitcher.alignment(previous: base, next: moved),
                        "Rejected valid subpixel step y0=\(y0) d=\(trueD)"
                    )
                    XCTAssertLessThanOrEqual(
                        abs(Double(align.scrollDelta) - trueD), 1.0,
                        "Subpixel error >1px at y0=\(y0) d=\(trueD): got \(align.scrollDelta) (src=\(align.source))"
                    )
                }
            }
        }
    }

    // MARK: - 22. Interior Seam Chooser Strictly Avoids Big KPI Numerals & Rejects Mismatched Seams
    func testChooseCleanInteriorSeamAvoidsKPIGlyphStrokesAndRejectsDirtyFrames() throws {
        let doc = renderWarmPaperKPICardBoard(width: 1252, height: 1800)
        let vpH = 600
        let f0 = PreparedStitchFrame(try cropSubpixel(doc, y: 0, height: vpH))
        // d = 120 -> ov = 480; KPI row 2 bold numerals ("38.6 KB" / "451.4 KB") sit around y=260..320 (next y=140..200).
        let f1 = PreparedStitchFrame(try cropSubpixel(doc, y: 120.25, height: vpH))
        let seamY = try XCTUnwrap(
            ScrollStitcher.chooseCleanInteriorSeam(
                previous: f0, next: f1, overlap: 480, leadingTrim: 0, minSeamY: 120, maxSeamY: 360
            )
        )
        let maxStrokeEnergy = maxHorizontalBandGradient(in: f1.image, aroundY: seamY, radius: 2)
        XCTAssertLessThan(maxStrokeEnergy, 8.0, "Interior seam \(seamY) sliced through foreground text/strokes (grad=\(maxStrokeEnergy))")

        // Mismatched dark/high-contrast frame at seam must return nil instead of blindly falling back to maxSeamY.
        let unrelatedDark = PreparedStitchFrame(renderRichArticle(width: 1252, height: vpH, darkMode: true))
        XCTAssertNil(
            ScrollStitcher.chooseCleanInteriorSeam(
                previous: f0, next: unrelatedDark, overlap: 300, leadingTrim: 0, minSeamY: 60, maxSeamY: 260
            )
        )
    }

    // MARK: - 23. Periodic Borders + Sticky Chrome: Reject 0% Body Overlap & Prefer Large True Overlap
    func testPeriodicChromeZeroOverlapRejectedWhileLargeSubpixelOverlapWins() throws {
        let doc = renderWarmPaperKPICardBoard(width: 1252, height: 3200)
        let header = renderStickyHeaderBanner(width: 1252, height: 100)
        let footer = renderStickyFooterBanner(width: 1252, height: 160)
        let vpH = 960
        let bodyH = vpH - header.height - footer.height

        func makeChromeFrame(y: Double) throws -> CGImage {
            let body = try cropSubpixel(doc, y: y, height: bodyH)
            return composeChromeBands(body: body, header: header, footer: footer)
        }

        // True large overlap (delta = 180.5 -> overlap = 779, bodyOverlap = 519) under subpixel scroll must win reliably.
        let fA = PreparedStitchFrame(try makeChromeFrame(y: 120))
        let fB = PreparedStitchFrame(try makeChromeFrame(y: 300.5))
        let aligned = try XCTUnwrap(ScrollStitcher.alignment(previous: fA, next: fB))
        XCTAssertLessThanOrEqual(abs(Double(aligned.scrollDelta) - 180.5), 1.0)

        // 0% body overlap (delta = 760 > bodyH = 700, repeating card chrome present) MUST be rejected as nil.
        let fNoOv = PreparedStitchFrame(try makeChromeFrame(y: 880.5))
        XCTAssertNil(
            ScrollStitcher.alignment(previous: fA, next: fNoOv),
            "Non-overlapping repeating chrome frames must never align falsely"
        )
    }

    // MARK: - Helpers & Synthetic Real-World Renderers

    private func crop(_ image: CGImage, y: Int, height: Int) throws -> CGImage {
        guard let c = image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: height)) else {
            throw XCTSkip("Crop failed")
        }
        // Materialize uncropped RGBA buffer just like ScreenCaptureKit frames
        let ctx = makeContext(width: image.width, height: height)
        ctx.draw(c, in: CGRect(x: 0, y: 0, width: image.width, height: height))
        return ctx.makeImage()!
    }

    private func makeContext(width: Int, height: Int) -> CGContext {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
    }

    private func pixelMAE(_ a: CGImage, _ b: CGImage) -> Double {
        let w = min(a.width, b.width), h = min(a.height, b.height)
        guard w > 0, h > 0 else { return 255 }
        func rawRGBA(_ img: CGImage) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            buf.withUnsafeMutableBytes { ptr in
                let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            return buf
        }
        let ba = rawRGBA(a), bb = rawRGBA(b)
        var sum = 0
        for i in stride(from: 0, to: ba.count, by: 4) {
            sum += abs(Int(ba[i]) - Int(bb[i])) + abs(Int(ba[i + 1]) - Int(bb[i + 1])) + abs(Int(ba[i + 2]) - Int(bb[i + 2]))
        }
        return Double(sum) / Double(w * h * 3)
    }

    private func drawText(_ ctx: CGContext, _ text: String, x: CGFloat, topY: CGFloat, docH: CGFloat, size: CGFloat, color: CGColor, mono: Bool = false) {
        let fontName = mono ? "Menlo-Regular" : "PingFangSC-Regular"
        let font = CTFontCreateWithName(fontName as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: docH - topY - size)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private func fillTopRect(_ ctx: CGContext, x: CGFloat, topY: CGFloat, w: CGFloat, h: CGFloat, docH: CGFloat, color: CGColor) {
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: x, y: docH - topY - h, width: w, height: h))
    }

    private func renderCodeDocument(width: Int, height: Int) -> CGImage {
        let ctx = makeContext(width: width, height: height)
        let H = CGFloat(height)
        fillTopRect(ctx, x: 0, topY: 0, w: CGFloat(width), h: H, docH: H, color: CGColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 1))
        fillTopRect(ctx, x: 0, topY: 0, w: 72, h: H, docH: H, color: CGColor(red: 0.14, green: 0.15, blue: 0.18, alpha: 1))
        let lineNumColor = CGColor(red: 0.45, green: 0.48, blue: 0.55, alpha: 1)
        let kwColor = CGColor(red: 0.85, green: 0.47, blue: 0.72, alpha: 1)
        let fgColor = CGColor(red: 0.86, green: 0.89, blue: 0.94, alpha: 1)
        let tokens = ["computeOverlap", "validateFrame", "renderSegment", "trimStickyEdge", "normalizeSignal", "extractFeature", "verifySeamHash", "accumulateRows"]
        let rowH: CGFloat = 28
        let count = Int(H / rowH)
        for i in 0..<count {
            let y = CGFloat(i) * rowH + 4
            drawText(ctx, String(format: "%4d", i + 1), x: 10, topY: y, docH: H, size: 15, color: lineNumColor, mono: true)
            let indent = CGFloat((i % 4) * 24)
            let tok = tokens[(i * 7 + i / 3) % tokens.count]
            let text = (i % 5 == 0)
                ? "func \(tok)_\(i)(frame: Int, offset: Int) -> Double {"
                : "let v\(i) = \(tok)(lhs: row[\(i % 97)], rhs: col[\((i * 13) % 89)]) + \((i * 37) % 991)"
            drawText(ctx, text, x: 88 + indent, topY: y, docH: H, size: 15, color: i % 5 == 0 ? kwColor : fgColor, mono: true)
        }
        return ctx.makeImage()!
    }

    private func renderDenseTable(width: Int, height: Int) -> CGImage {
        let ctx = makeContext(width: width, height: height)
        let H = CGFloat(height)
        fillTopRect(ctx, x: 0, topY: 0, w: CGFloat(width), h: H, docH: H, color: CGColor(gray: 0.99, alpha: 1))
        let rowH: CGFloat = 44
        let border = CGColor(gray: 0.85, alpha: 1)
        let altBg = CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1)
        let ink = CGColor(gray: 0.14, alpha: 1)
        for i in 0..<Int(H / rowH) {
            let y = CGFloat(i) * rowH
            if i % 2 == 1 { fillTopRect(ctx, x: 20, topY: y, w: CGFloat(width - 40), h: rowH, docH: H, color: altBg) }
            fillTopRect(ctx, x: 20, topY: y + rowH - 1, w: CGFloat(width - 40), h: 1, docH: H, color: border)
            drawText(ctx, String(format: "ORD-%05d", 10000 + i * 17), x: 36, topY: y + 11, docH: H, size: 16, color: ink, mono: true)
            drawText(ctx, "项目节点 #\((i * 23) % 499) - 区域\((i % 9) + 1)", x: 210, topY: y + 11, docH: H, size: 16, color: ink)
            drawText(ctx, String(format: "¥ %d.%02d", (i * 89 + 123) % 9999, (i * 41) % 100), x: 560, topY: y + 11, docH: H, size: 16, color: ink, mono: true)
            drawText(ctx, ["已完成", "校验中", "待归档", "已发布"][(i * 3 + i / 4) % 4], x: 760, topY: y + 11, docH: H, size: 16, color: ink)
        }
        return ctx.makeImage()!
    }

    private func renderRichArticle(width: Int, height: Int, darkMode: Bool = false) -> CGImage {
        let ctx = makeContext(width: width, height: height)
        let H = CGFloat(height)
        let bg = darkMode ? CGColor(red: 0.095, green: 0.10, blue: 0.115, alpha: 1) : CGColor(gray: 0.99, alpha: 1)
        let ink = darkMode ? CGColor(red: 0.72, green: 0.75, blue: 0.79, alpha: 1) : CGColor(gray: 0.13, alpha: 1)
        let sub = darkMode ? CGColor(red: 0.52, green: 0.56, blue: 0.62, alpha: 1) : CGColor(gray: 0.45, alpha: 1)
        let cardBg = darkMode ? CGColor(red: 0.14, green: 0.15, blue: 0.18, alpha: 1) : CGColor(red: 0.94, green: 0.96, blue: 0.99, alpha: 1)
        fillTopRect(ctx, x: 0, topY: 0, w: CGFloat(width), h: H, docH: H, color: bg)

        let phrases = [
            "长截图拼接引擎在真实桌面场景下需要同时面对高密度中文、侧边栏与浮动控件。",
            "基于频域互相关与全宽活跃行精验的混合架构可以有效避免周期性文本跳行问题。",
            "当用户使用触控板快速滚动或触底发生橡皮筋回弹时，系统必须精准识别方向变化。",
            "对于包含底部固定输入栏的聊天窗口，离线合成与实时增量拼接必须保持一致的裁切。"
        ]
        var y: CGFloat = 24
        var sec = 1
        while y < H - 60 {
            drawText(ctx, "第 \(sec) 节：核心场景稳定性检验 #\(sec * 13)", x: 40, topY: y, docH: H, size: 22, color: ink)
            y += 40
            for lineIdx in 0..<4 where y < H - 40 {
                let p = phrases[(sec + lineIdx) % phrases.count]
                drawText(ctx, "[\(sec).\(lineIdx + 1)] \(p)", x: 40, topY: y, docH: H, size: 16, color: lineIdx == 3 ? sub : ink)
                y += 30
            }
            if sec % 2 == 0, y + 130 < H {
                fillTopRect(ctx, x: 40, topY: y + 6, w: CGFloat(width - 80), h: 112, docH: H, color: cardBg)
                let accent = CGColor(red: CGFloat((sec * 37) % 100) / 140.0 + 0.15,
                                     green: CGFloat((sec * 59) % 100) / 140.0 + 0.2,
                                     blue: CGFloat((sec * 83) % 100) / 140.0 + 0.25, alpha: 1)
                fillTopRect(ctx, x: 56, topY: y + 22, w: 120, h: 80, docH: H, color: accent)
                drawText(ctx, "数据卡片 #\(sec) · 指标偏差 0.00px · 样本 \((sec * 91) % 997)", x: 196, topY: y + 34, docH: H, size: 17, color: ink)
                drawText(ctx, "覆盖高对比卡片、中文混排与非均匀行高。", x: 196, topY: y + 68, docH: H, size: 15, color: sub)
                y += 136
            }
            y += 26
            sec += 1
        }
        return ctx.makeImage()!
    }

    private func renderArticleWithBigWhitespaceGaps(width: Int, height: Int) -> CGImage {
        let ctx = makeContext(width: width, height: height)
        let H = CGFloat(height)
        fillTopRect(ctx, x: 0, topY: 0, w: CGFloat(width), h: H, docH: H, color: CGColor(gray: 1, alpha: 1))
        let ink = CGColor(gray: 0.12, alpha: 1)
        // Band 1: y = 30..310
        for i in 0..<9 {
            drawText(ctx, "段落一第 \(i + 1) 行：前面是紧凑文字，紧接着下方会出现 260px 纯白留白区 #\(i * 19)", x: 36, topY: CGFloat(30 + i * 30), docH: H, size: 16, color: ink)
        }
        // Pure white gap: y = 320..580 (260px!)
        // Band 2: y = 585..950
        for i in 0..<12 {
            drawText(ctx, "段落二第 \(i + 1) 行：大留白之后恢复正文内容，测试精调锚点不被空白拉偏 #\(i * 29)", x: 36, topY: CGFloat(585 + i * 30), docH: H, size: 16, color: ink)
        }
        // Pure white gap: y = 960..1200
        for i in 0..<35 {
            let y = CGFloat(1210 + i * 32)
            if y < H - 30 {
                drawText(ctx, "段落三第 \(i + 1) 行：后续正文内容校验 \((i * 43) % 773)", x: 36, topY: y, docH: H, size: 16, color: ink)
            }
        }
        return ctx.makeImage()!
    }

    private func renderSidebar(width: Int, height: Int) -> CGImage {
        let ctx = makeContext(width: width, height: height)
        let H = CGFloat(height)
        fillTopRect(ctx, x: 0, topY: 0, w: CGFloat(width), h: H, docH: H, color: CGColor(red: 0.95, green: 0.95, blue: 0.96, alpha: 1))
        fillTopRect(ctx, x: CGFloat(width - 1), topY: 0, w: 1, h: H, docH: H, color: CGColor(gray: 0.84, alpha: 1))
        let ink = CGColor(gray: 0.2, alpha: 1)
        for i in 0..<18 {
            drawText(ctx, "• 固定目录菜单项 \(i + 1)", x: 20, topY: CGFloat(24 + i * 44), docH: H, size: 15, color: ink)
        }
        return ctx.makeImage()!
    }

    private func composeWithSidebar(sidebar: CGImage, content: CGImage) -> CGImage {
        let w = sidebar.width + content.width, h = content.height
        let ctx = makeContext(width: w, height: h)
        ctx.draw(sidebar, in: CGRect(x: 0, y: 0, width: sidebar.width, height: h))
        ctx.draw(content, in: CGRect(x: sidebar.width, y: 0, width: content.width, height: h))
        return ctx.makeImage()!
    }

    private func overlayScrollbar(on frame: CGImage, progress: CGFloat) -> CGImage {
        let w = frame.width, h = frame.height
        let ctx = makeContext(width: w, height: h)
        ctx.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))
        let trackH = CGFloat(h) - 24
        let thumbH: CGFloat = 140
        let thumbTop = 12 + progress * (trackH - thumbH)
        fillTopRect(ctx, x: CGFloat(w - 18), topY: thumbTop, w: 12, h: thumbH, docH: CGFloat(h), color: CGColor(gray: 0.35, alpha: 0.72))
        return ctx.makeImage()!
    }

    private func composeStickyHeaderFooter(body: CGImage, headerH: Int, footerH: Int) -> CGImage {
        let w = body.width, h = body.height + headerH + footerH
        let ctx = makeContext(width: w, height: h)
        let H = CGFloat(h)
        ctx.draw(body, in: CGRect(x: 0, y: footerH, width: w, height: body.height))
        // Sticky header
        fillTopRect(ctx, x: 0, topY: 0, w: CGFloat(w), h: CGFloat(headerH), docH: H, color: CGColor(red: 0.96, green: 0.97, blue: 0.98, alpha: 1))
        fillTopRect(ctx, x: 0, topY: CGFloat(headerH - 2), w: CGFloat(w), h: 2, docH: H, color: CGColor(gray: 0.80, alpha: 1))
        drawText(ctx, "固定顶部导航栏 · 搜索 / 分享 / 设置", x: 32, topY: 34, docH: H, size: 20, color: CGColor(gray: 0.15, alpha: 1))
        // Sticky footer
        fillTopRect(ctx, x: 0, topY: CGFloat(h - footerH), w: CGFloat(w), h: CGFloat(footerH), docH: H, color: CGColor(red: 0.95, green: 0.96, blue: 0.98, alpha: 1))
        fillTopRect(ctx, x: 0, topY: CGFloat(h - footerH), w: CGFloat(w), h: 2, docH: H, color: CGColor(gray: 0.78, alpha: 1))
        fillTopRect(ctx, x: 24, topY: CGFloat(h - footerH + 16), w: CGFloat(w - 140), h: CGFloat(footerH - 32), docH: H, color: CGColor(gray: 1, alpha: 1))
        drawText(ctx, "底部固定输入框：输入消息发送…", x: 40, topY: CGFloat(h - footerH + 30), docH: H, size: 17, color: CGColor(gray: 0.45, alpha: 1))
        return ctx.makeImage()!
    }

    private func overlayFloatingWidget(on frame: CGImage, phase: Int) -> CGImage {
        let w = frame.width, h = frame.height
        let ctx = makeContext(width: w, height: h)
        ctx.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))
        let H = CGFloat(h)
        // Floating bottom-right action button (fixed at bottom-right)
        fillTopRect(ctx, x: CGFloat(w - 110), topY: CGFloat(h - 110), w: 80, h: 80, docH: H, color: CGColor(red: 0.12, green: 0.45, blue: 0.92, alpha: 1))
        drawText(ctx, "TOP", x: CGFloat(w - 92), topY: CGFloat(h - 82), docH: H, size: 18, color: CGColor(gray: 1, alpha: 1))
        // Local blinking status dot / widget at top-right
        let blinkColor = (phase % 2 == 0) ? CGColor(red: 0.95, green: 0.25, blue: 0.25, alpha: 1) : CGColor(red: 0.2, green: 0.8, blue: 0.4, alpha: 1)
        fillTopRect(ctx, x: CGFloat(w - 60), topY: 20, w: 32, h: 32, docH: H, color: blinkColor)
        return ctx.makeImage()!
    }

    private func overlayChatFadeMasksAndScrollDownButton(on frame: CGImage, showFloatingArrow: Bool) -> CGImage {
        let w = frame.width, h = frame.height
        let ctx = makeContext(width: w, height: h)
        let H = CGFloat(h)
        ctx.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Top 56px translucent white gradient fade mask
        let topFadeH = 56
        for row in 0..<topFadeH {
            let alpha = 0.88 * (1.0 - CGFloat(row) / CGFloat(topFadeH))
            fillTopRect(ctx, x: 0, topY: CGFloat(row), w: CGFloat(w), h: 1, docH: H, color: CGColor(gray: 0.99, alpha: alpha))
        }

        // Bottom 68px translucent white gradient fade mask
        let botFadeH = 68
        for row in 0..<botFadeH {
            let alpha = 0.92 * (CGFloat(row + 1) / CGFloat(botFadeH))
            fillTopRect(ctx, x: 0, topY: CGFloat(h - botFadeH + row), w: CGFloat(w), h: 1, docH: H, color: CGColor(gray: 0.99, alpha: alpha))
        }

        // Centered circular floating `↓` button + drop shadow (exact replica of ChatGPT / Antigravity / OpenCode UI)
        if showFloatingArrow {
            let btnSize: CGFloat = 40
            let bx = CGFloat(w) / 2 - btnSize / 2
            let by = H - 72
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 8, color: CGColor(gray: 0, alpha: 0.18))
            ctx.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
            ctx.fillEllipse(in: CGRect(x: bx, y: H - by - btnSize, width: btnSize, height: btnSize))
            ctx.restoreGState()
            ctx.setStrokeColor(CGColor(gray: 0.82, alpha: 1.0))
            ctx.setLineWidth(1.2)
            ctx.strokeEllipse(in: CGRect(x: bx, y: H - by - btnSize, width: btnSize, height: btnSize))
            drawText(ctx, "↓", x: bx + 12, topY: by + 9, docH: H, size: 19, color: CGColor(gray: 0.22, alpha: 1), mono: true)
        }
        return ctx.makeImage()!
    }

    /// Crops a viewport image at fractional `y` using bilinear/high-quality interpolation (modeling Chromium smooth scroll).
    private func cropSubpixel(_ image: CGImage, y: Double, height: Int) throws -> CGImage {
        let W = image.width, H = image.height
        let yi = Int(floor(y))
        let sub = y - Double(yi)
        guard yi >= 0, yi + height + (sub > 0 ? 1 : 0) <= H else {
            throw XCTSkip("Subpixel crop out of bounds")
        }
        let ctx = CGContext(
            data: nil, width: W, height: height, bitsPerComponent: 8, bytesPerRow: W * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: CGFloat(-(H - yi - height)) + CGFloat(sub), width: CGFloat(W), height: CGFloat(H)))
        return ctx.makeImage()!
    }

    /// Renders a warm-paper (`#FAF6EE`) two-column KPI card page ("38.6 KB" / "451.4 KB") followed by a dense list.
    private func renderWarmPaperKPICardBoard(width: Int, height: Int) -> CGImage {
        let ctx = makeContext(width: width, height: height)
        let H = CGFloat(height)
        let warmBg = CGColor(red: 0.980, green: 0.965, blue: 0.933, alpha: 1)
        let cardBg = CGColor(red: 0.996, green: 0.988, blue: 0.969, alpha: 1)
        let border = CGColor(red: 0.855, green: 0.831, blue: 0.784, alpha: 1)
        let ink = CGColor(red: 0.118, green: 0.110, blue: 0.098, alpha: 1)
        let subInk = CGColor(red: 0.435, green: 0.408, blue: 0.369, alpha: 1)
        let badgeFill = CGColor(red: 0.910, green: 0.945, blue: 0.898, alpha: 1)

        fillTopRect(ctx, x: 0, topY: 0, w: CGFloat(width), h: H, docH: H, color: warmBg)
        fillTopRect(ctx, x: 40, topY: 28, w: CGFloat(width - 80), h: 52, docH: H, color: cardBg)
        drawText(ctx, "Orca Storage Overview · Warm Ledger Board", x: 64, topY: 42, docH: H, size: 22, color: ink)

        // Two rows of two-column KPI cards with thin 1px repeating borders + bold figures ("38.6 KB" & "451.4 KB").
        let cardMetrics: [(String, String, String)] = [
            ("TRANSCRIPT INDEX", "38.6 KB", "Compact cache slice #A1"),
            ("ARTIFACT ARCHIVE", "192.3 KB", "Verified snapshot #B2"),
            ("FULL TELEMETRY LOG", "451.4 KB", "Live session payload #C3"),
            ("MEDIA INDEX STORE", "884.0 KB", "Deduplicated pool #D4")
        ]
        let colW = CGFloat(width - 104) / 2
        for idx in 0..<cardMetrics.count {
            let row = idx / 2, col = idx % 2
            let cx = 40 + CGFloat(col) * (colW + 24)
            let cy = CGFloat(100 + row * 144)
            let cardH: CGFloat = 122
            fillTopRect(ctx, x: cx, topY: cy, w: colW, h: cardH, docH: H, color: cardBg)
            fillTopRect(ctx, x: cx, topY: cy, w: colW, h: 1, docH: H, color: border)
            fillTopRect(ctx, x: cx, topY: cy + cardH - 1, w: colW, h: 1, docH: H, color: border)
            fillTopRect(ctx, x: cx + 22, topY: cy + 16, w: 150, h: 20, docH: H, color: badgeFill)
            drawText(ctx, cardMetrics[idx].0, x: cx + 28, topY: cy + 18, docH: H, size: 12, color: subInk, mono: true)
            drawText(ctx, cardMetrics[idx].1, x: cx + 22, topY: cy + 44, docH: H, size: 36, color: ink, mono: true)
            drawText(ctx, cardMetrics[idx].2, x: cx + 22, topY: cy + 90, docH: H, size: 14, color: subInk)
        }

        // Dense heterogeneous list section below y = 410 all the way to `height`.
        var y = 412
        var item = 1
        while y < height - 56 {
            let rowH = 54
            fillTopRect(ctx, x: 40, topY: CGFloat(y), w: CGFloat(width - 80), h: CGFloat(rowH - 8), docH: H, color: cardBg)
            fillTopRect(ctx, x: 40, topY: CGFloat(y + rowH - 9), w: CGFloat(width - 80), h: 1, docH: H, color: border)
            drawText(ctx, String(format: "#%04d  Chunk_%02d  checksum=%04X", item, item * 3, (item * 7919) & 0xFFFF),
                     x: 64, topY: CGFloat(y + 12), docH: H, size: 16, color: ink, mono: true)
            drawText(ctx, "Size: \(12 + (item * 37) % 890) KB · Path /session/\(item)/artifact_\((item * 13) % 97).json",
                     x: 520, topY: CGFloat(y + 14), docH: H, size: 14, color: subInk)
            y += rowH
            item += 1
        }
        return ctx.makeImage()!
    }

    private func renderStickyHeaderBanner(width: Int, height: Int) -> CGImage {
        let ctx = makeContext(width: width, height: height)
        let H = CGFloat(height)
        fillTopRect(ctx, x: 0, topY: 0, w: CGFloat(width), h: H, docH: H, color: CGColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1))
        fillTopRect(ctx, x: 0, topY: H - 2, w: CGFloat(width), h: 2, docH: H, color: CGColor(gray: 0.78, alpha: 1))
        drawText(ctx, "Fixed Top Command Header · Filter · Export", x: 36, topY: 36, docH: H, size: 22, color: CGColor(gray: 0.14, alpha: 1))
        return ctx.makeImage()!
    }

    private func renderStickyFooterBanner(width: Int, height: Int) -> CGImage {
        let ctx = makeContext(width: width, height: height)
        let H = CGFloat(height)
        fillTopRect(ctx, x: 0, topY: 0, w: CGFloat(width), h: H, docH: H, color: CGColor(red: 0.93, green: 0.94, blue: 0.96, alpha: 1))
        fillTopRect(ctx, x: 0, topY: 0, w: CGFloat(width), h: 2, docH: H, color: CGColor(gray: 0.76, alpha: 1))
        drawText(ctx, "Fixed Composer Bar · Command Prompt Input", x: 40, topY: 56, docH: H, size: 18, color: CGColor(gray: 0.25, alpha: 1))
        return ctx.makeImage()!
    }

    private func composeChromeBands(body: CGImage, header: CGImage, footer: CGImage) -> CGImage {
        let w = body.width, h = body.height + header.height + footer.height
        let ctx = makeContext(width: w, height: h)
        ctx.draw(body, in: CGRect(x: 0, y: footer.height, width: w, height: body.height))
        ctx.draw(header, in: CGRect(x: 0, y: footer.height + body.height, width: w, height: header.height))
        ctx.draw(footer, in: CGRect(x: 0, y: 0, width: w, height: footer.height))
        return ctx.makeImage()!
    }

    /// Computes maximum mean absolute gradient across `[aroundY - radius ... aroundY + radius]`.
    private func maxHorizontalBandGradient(in image: CGImage, aroundY: Int, radius: Int) -> Double {
        let w = image.width, h = image.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        buf.withUnsafeMutableBytes { ptr in
            let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var worst = 0.0
        for y in max(1, aroundY - radius)...min(h - 2, aroundY + radius) {
            var sum = 0
            for x in stride(from: 2, to: w - 2, by: 2) {
                let i = (y * w + x) * 4, il = (y * w + x - 2) * 4, iu = ((y - 1) * w + x) * 4
                let gx = abs(Int(buf[i + 1]) - Int(buf[il + 1]))
                let gy = abs(Int(buf[i + 1]) - Int(buf[iu + 1]))
                sum += max(gx, gy)
            }
            worst = max(worst, Double(sum) / Double(max(1, (w - 4) / 2)))
        }
        return worst
    }

    /// Scans `dy in minDy...maxDy` over a `bandH`-row sliding window across ink-heavy text rows to detect unexpected ghost bands.
    private func findUnexpectedDuplicateBand(in image: CGImage, minDy: Int, maxDy: Int) -> String? {
        let w = image.width, h = image.height, bandH = 12
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        buf.withUnsafeMutableBytes { ptr in
            let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let stepX = max(2, w / 240)
        func rowGrad(_ y: Int) -> Double {
            guard y > 0, y < h else { return 0 }
            var g = 0, cnt = 0
            var x = 2
            while x < w - 2 {
                let i = (y * w + x) * 4, il = (y * w + x - 2) * 4, iu = ((y - 1) * w + x) * 4
                g += max(abs(Int(buf[i + 1]) - Int(buf[il + 1])), abs(Int(buf[i + 1]) - Int(buf[iu + 1])))
                cnt += 1; x += stepX
            }
            return Double(g) / Double(max(1, cnt))
        }
        let grads = (0..<h).map(rowGrad)
        for y in 0..<(h - maxDy - bandH) {
            let activeRows = (0..<bandH).filter { grads[y + $0] > 7.5 }.count
            guard activeRows >= 6 else { continue }
            for dy in minDy...maxDy {
                var diff = 0, cnt = 0
                for off in 0..<bandH {
                    let r0 = (y + off) * w * 4, r1 = (y + off + dy) * w * 4
                    var x = 0
                    while x < w {
                        let i0 = r0 + x * 4, i1 = r1 + x * 4
                        diff += abs(Int(buf[i0]) - Int(buf[i1])) + abs(Int(buf[i0 + 1]) - Int(buf[i1 + 1])) + abs(Int(buf[i0 + 2]) - Int(buf[i1 + 2]))
                        cnt += 3; x += stepX
                    }
                }
                let mae = Double(diff) / Double(max(1, cnt))
                if mae < 1.5 {
                    return "band y=\(y) matches y+\(dy) (\(y + dy)) with MAE=\(String(format: "%.2f", mae))"
                }
            }
        }
        return nil
    }
}
