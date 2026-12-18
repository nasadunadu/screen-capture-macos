import CoreImage
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import VideoToolbox

enum LongCapturePipelinePolicy {
    static let framesPerSecond: Int32 = 60
    static let queueDepth = 6
    static let maximumPendingFrames = 24
    static let maximumDeliveringFrames = 4
    static let minimumFrameInterval = CMTime(value: 1, timescale: framesPerSecond)
}

final class BoundedFrameDelivery: @unchecked Sendable {
    private let handler: @Sendable (CGImage) async -> Void
    private let lock = NSLock()
    private var inFlight = 0

    init(handler: @escaping @Sendable (CGImage) async -> Void) {
        self.handler = handler
    }

    @discardableResult
    func offer(_ makeImage: () -> CGImage?) -> Bool {
        guard lock.withLock({
            guard inFlight < LongCapturePipelinePolicy.maximumDeliveringFrames else { return false }
            inFlight += 1
            return true
        }) else { return false }
        guard let image = makeImage() else {
            lock.withLock { inFlight -= 1 }
            return false
        }
        Task {
            defer { self.lock.withLock { self.inFlight -= 1 } }
            await handler(image)
        }
        return true
    }
}

/// Lock-protected, zero-MainActor-hop frame queue that tags every frame with a monotonic sequence number
/// and preserves contiguous bridge frames adjacent to the last stitched anchor during burst compaction.
final class FrameIngressBuffer: @unchecked Sendable {
    struct Entry: Sendable {
        let image: CGImage
        let sequence: UInt64
    }

    private let lock = NSLock()
    private var queue: [Entry] = []
    private var nextSequence: UInt64 = 1
    private var waiter: CheckedContinuation<Void, Never>?
    private var closed = false
    private var didCompact = false

    func enqueue(_ frame: CGImage) {
        let resumeWaiter: CheckedContinuation<Void, Never>? = lock.withLock {
            guard !closed else { return nil }
            let seq = nextSequence
            nextSequence &+= 1
            if queue.count >= LongCapturePipelinePolicy.maximumPendingFrames {
                // Keep the 6 earliest contiguous bridge frames closest to `previousPrepared`
                // and the 2 newest frames, thinning only the middle burst so overlap never breaks.
                let prefixCount = min(6, queue.count)
                let suffixCount = min(2, max(0, queue.count - prefixCount))
                let middleEnd = queue.count - suffixCount
                let prefix = Array(queue.prefix(prefixCount))
                let middle = queue[prefixCount..<middleEnd].enumerated().compactMap { idx, entry in
                    idx.isMultiple(of: 2) ? entry : nil
                }
                let suffix = suffixCount > 0 ? Array(queue.suffix(suffixCount)) : []
                queue = prefix + middle + suffix
                didCompact = true
            }
            queue.append(Entry(image: frame, sequence: seq))
            let w = waiter
            waiter = nil
            return w
        }
        resumeWaiter?.resume()
    }

    func waitForFrames() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let shouldResumeImmediately: Bool = lock.withLock {
                if closed || !queue.isEmpty {
                    return true
                }
                waiter = continuation
                return false
            }
            if shouldResumeImmediately {
                continuation.resume()
            }
        }
        return lock.withLock { !queue.isEmpty || !closed }
    }

    func peekEntries(maxCount: Int = 4) -> (entries: [Entry], totalPending: Int, didCompact: Bool, isClosed: Bool) {
        lock.withLock {
            let compacted = didCompact
            return (Array(queue.prefix(max(1, maxCount))), queue.count, compacted, closed)
        }
    }

    func peekFrames(maxCount: Int = 5) -> (frames: [CGImage], totalPending: Int, didCompact: Bool, isClosed: Bool) {
        lock.withLock {
            let compacted = didCompact
            return (queue.prefix(max(1, maxCount)).map(\.image), queue.count, compacted, closed)
        }
    }

    func consume(count: Int) {
        guard count > 0 else { return }
        lock.withLock {
            let n = min(count, queue.count)
            if n > 0 { queue.removeFirst(n) }
            if queue.isEmpty { didCompact = false }
        }
    }

    var isEmpty: Bool {
        lock.withLock { queue.isEmpty }
    }

    func finish() {
        let w: CheckedContinuation<Void, Never>? = lock.withLock {
            closed = true
            let current = waiter
            waiter = nil
            return current
        }
        w?.resume()
    }

    func cancelAndClear() {
        let w: CheckedContinuation<Void, Never>? = lock.withLock {
            closed = true
            queue.removeAll()
            let current = waiter
            waiter = nil
            return current
        }
        w?.resume()
    }
}

final class RegionCaptureStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    typealias FrameHandler = @Sendable (CGImage) async -> Void
    typealias ErrorHandler = @Sendable (Error) -> Void

    private let filter: SCContentFilter
    private let configuration: SCStreamConfiguration
    private let targetColorSpace: CGColorSpace
    private let delivery: BoundedFrameDelivery
    private let errorHandler: ErrorHandler
    private let frameQueue = DispatchQueue(label: "com.nasa.ScreenCapture.long-capture.frames", qos: .userInteractive)
    private lazy var fallbackContext = CIContext(options: [
        .cacheIntermediates: false,
        .workingColorSpace: targetColorSpace,
        .outputColorSpace: targetColorSpace
    ])
    private let stateLock = NSLock()
    private var stream: SCStream?
    private var lastSignature: FrameSignature?

    init(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration,
        frameHandler: @escaping FrameHandler,
        errorHandler: @escaping ErrorHandler
    ) {
        self.filter = filter
        self.configuration = configuration
        self.targetColorSpace = CGColorSpace(name: configuration.colorSpaceName)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        self.delivery = BoundedFrameDelivery(handler: frameHandler)
        self.errorHandler = errorHandler
        super.init()
    }

    func start() async throws {
        let s = SCStream(filter: filter, configuration: configuration, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: frameQueue)
        stateLock.withLock { self.stream = s }
        do {
            try await s.startCapture()
        } catch {
            clearStream(ifMatching: s)
            throw error
        }
    }

    func stop() async {
        guard let active = stateLock.withLock({
            let s = stream
            stream = nil
            return s
        }) else { return }
        try? active.removeStreamOutput(self, type: .screen)
        try? await active.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        autoreleasepool {
            guard outputType == .screen,
                  sampleBuffer.isValid,
                  let att = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let status = att[.status] as? Int,
                  SCFrameStatus(rawValue: status) == .complete,
                  let buf = sampleBuffer.imageBuffer,
                  stateLock.withLock({ self.stream === stream }) else { return }

            if let sig = Self.quickSignature(from: buf) {
                if let prev = lastSignature,
                   sig.distance(to: prev) < 0.00016,
                   sig.maxCellDelta(to: prev) < 3 {
                    return
                }
                if delivery.offer({ self.makeCGImage(from: buf) }) {
                    lastSignature = sig
                }
            } else {
                delivery.offer { self.makeCGImage(from: buf) }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        clearStream(ifMatching: stream)
        errorHandler(error)
    }

    private func clearStream(ifMatching target: SCStream) {
        stateLock.withLock {
            if stream === target { stream = nil }
        }
    }

    private func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        var out: CGImage?
        if VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &out) == noErr, let out {
            return Self.normalizedFrameImage(out, targetColorSpace: targetColorSpace)
        }
        let ci = CIImage(cvPixelBuffer: pixelBuffer)
        guard let fallback = fallbackContext.createCGImage(ci, from: ci.extent) else { return nil }
        return Self.normalizedFrameImage(fallback, targetColorSpace: targetColorSpace)
    }

    /// Normalizes pixel layout (32BGRA premultipliedFirst little-endian) and color space ONLY when a frame
    /// diverges from `targetColorSpace`, guaranteeing Frame 0 and SCStream frames remain color-consistent
    /// without double-blitting frames that already match.
    static func normalizedFrameImage(_ image: CGImage, targetColorSpace: CGColorSpace) -> CGImage {
        let expectedBitmap = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let sameColorSpace = image.colorSpace?.name == targetColorSpace.name || image.colorSpace == targetColorSpace
        let sameLayout = image.bitsPerComponent == 8 && image.bitsPerPixel == 32 && image.bitmapInfo.rawValue == expectedBitmap
        if sameColorSpace && sameLayout {
            return image
        }
        guard let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: targetColorSpace,
            bitmapInfo: expectedBitmap
        ) else {
            return image
        }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage() ?? image
    }

    /// High-sensitivity 16x16 luma grid sampling 128 distinct horizontal scanlines (8 rows x 2 cols per cell)
    /// so genuinely idle frames cost zero CPU while 2px micro-scrolls on sparse text pass through immediately.
    private static func quickSignature(from pixelBuffer: CVPixelBuffer) -> FrameSignature? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard w >= 16, h >= 16 else { return nil }

        var vals = [UInt8](repeating: 0, count: 256)
        for gy in 0..<16 {
            let cellY0 = (gy * h) / 16
            let cellY1 = max(cellY0 + 1, ((gy + 1) * h) / 16)
            let cellH = cellY1 - cellY0
            for gx in 0..<16 {
                let x0 = min(w - 1, (gx * w + w / 4) / 16)
                let x1 = min(w - 1, (gx * w + (w * 3) / 4) / 16)
                var sum = 0
                for tap in 0..<8 {
                    let y = min(h - 1, cellY0 + ((tap * 2 + 1) * cellH) / 16)
                    let row = y * bpr
                    let p0 = row + x0 * 4
                    let p1 = row + x1 * 4
                    sum += (Int(base[p0 + 2]) + (Int(base[p0 + 1]) << 1) + Int(base[p0])) >> 2
                    sum += (Int(base[p1 + 2]) + (Int(base[p1 + 1]) << 1) + Int(base[p1])) >> 2
                }
                vals[gy * 16 + gx] = UInt8((sum + 8) >> 4)
            }
        }
        return FrameSignature(values: vals)
    }
}
