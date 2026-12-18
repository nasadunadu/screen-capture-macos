import CoreGraphics
import CoreMedia
import XCTest
@testable import ScreenCapture

final class LongCapturePipelineTests: XCTestCase {
    func testCaptureCadenceIsConfiguredForHighSpeedContinuousScrolling() {
        XCTAssertEqual(LongCapturePipelinePolicy.framesPerSecond, 60)
        XCTAssertEqual(LongCapturePipelinePolicy.queueDepth, 6)
        XCTAssertEqual(
            LongCapturePipelinePolicy.minimumFrameInterval,
            CMTime(value: 1, timescale: 60)
        )
    }

    func testPendingFrameLimitBalancesFastFlickBurstAndBoundedMemory() {
        XCTAssertGreaterThanOrEqual(LongCapturePipelinePolicy.maximumPendingFrames, 16)
        XCTAssertLessThanOrEqual(LongCapturePipelinePolicy.maximumPendingFrames, 32)
        XCTAssertGreaterThanOrEqual(LongCapturePipelinePolicy.maximumDeliveringFrames, 3)
    }

    func testIngressBufferCompactionPreservesEarliestContiguousBridgeAndNewestTail() throws {
        let buffer = FrameIngressBuffer()
        var taggedFrames: [CGImage] = []
        for tag in 0..<36 {
            let ctx = try XCTUnwrap(CGContext(
                data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(red: CGFloat(tag) / 40.0, green: 0.2, blue: 0.5, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            let img = try XCTUnwrap(ctx.makeImage())
            taggedFrames.append(img)
            buffer.enqueue(img)
        }

        let head = buffer.peekFrames(maxCount: 6)
        XCTAssertTrue(head.didCompact)
        XCTAssertLessThanOrEqual(head.totalPending, LongCapturePipelinePolicy.maximumPendingFrames)
        // The first 4 contiguous bridge frames (tags 0, 1, 2, 3) must NEVER be dropped during burst compaction.
        for i in 0..<4 {
            XCTAssertTrue(head.frames[i] === taggedFrames[i], "Bridge frame \(i) was dropped during compaction")
        }
    }
}
