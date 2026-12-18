import Accelerate
import CoreGraphics
import Foundation
import Vision

enum StitchError: LocalizedError {
    case mismatchedFrames, insufficientOverlap(frame: Int), outputTooTall, outputTooLarge, renderingFailed

    var errorDescription: String? {
        switch self {
        case .mismatchedFrames: "长截图帧的尺寸不一致。"
        case let .insufficientOverlap(frame): "第 \(frame) 帧与上一帧没有找到可靠的重叠区域。请减慢滚动后重试。"
        case .outputTooTall: "长截图超过当前版本支持的最大高度。"
        case .outputTooLarge: "长截图像素量过大，继续生成可能耗尽内存。请缩小选区宽度后重试。"
        case .renderingFailed: "无法生成拼接后的长截图。"
        }
    }
}

struct StitchAnalysis {
    let overlaps: [Int]
    let trailingTrims: [Int]
    let leadingTrims: [Int]
    let outputHeight: Int

    init(overlaps: [Int], trailingTrims: [Int]? = nil, leadingTrims: [Int]? = nil, outputHeight: Int) {
        self.overlaps = overlaps
        self.trailingTrims = trailingTrims ?? Array(repeating: 0, count: overlaps.count)
        self.leadingTrims = leadingTrims ?? Array(repeating: 0, count: overlaps.count)
        self.outputHeight = outputHeight
    }
}

struct FrameAlignment {
    enum Source { case visionBands, visionFullFrame, pixelFallback }
    let overlap: Int
    let scrollDelta: Int
    let trailingTrim: Int
    let leadingTrim: Int
    let confidence: Float
    let source: Source

    init(
        overlap: Int,
        scrollDelta: Int,
        trailingTrim: Int,
        leadingTrim: Int = 0,
        confidence: Float,
        source: Source
    ) {
        self.overlap = overlap
        self.scrollDelta = scrollDelta
        self.trailingTrim = trailingTrim
        self.leadingTrim = leadingTrim
        self.confidence = confidence
        self.source = source
    }
}

enum AlignmentOutcome {
    case aligned(FrameAlignment)
    case stationary
    case scrolledUp
    case noOverlap
}

/// Tracks active sticky footer trim across consecutive frames with debounced release
/// so transient overlays/banners do not permanently over-trim subsequent frames.
struct StickyFooterTracker: Equatable, Sendable {
    private(set) var activeTrim = 0
    private var lowerStreak = 0
    private var pendingLowerTrim = 0
    private let releaseConfirmFrames: Int

    init(releaseConfirmFrames: Int = 2) {
        self.releaseConfirmFrames = max(1, releaseConfirmFrames)
    }

    struct Transition: Equatable {
        let tailTrimDelta: Int
        let previousTrim: Int
        let nextTrim: Int
    }

    mutating func nextTransition(detectedTrim: Int, overlap: Int) -> Transition {
        let prevTrim = activeTrim
        let rawDetected = max(0, detectedTrim)

        if rawDetected > prevTrim {
            let maxGrowTrim = max(0, overlap - 1)
            let grownTrim = min(rawDetected, maxGrowTrim)
            guard grownTrim > prevTrim else {
                return Transition(tailTrimDelta: 0, previousTrim: prevTrim, nextTrim: prevTrim)
            }
            lowerStreak = 0
            pendingLowerTrim = 0
            return Transition(tailTrimDelta: grownTrim - prevTrim, previousTrim: prevTrim, nextTrim: grownTrim)
        } else if rawDetected < prevTrim {
            lowerStreak += 1
            pendingLowerTrim = lowerStreak == 1 ? rawDetected : max(pendingLowerTrim, rawDetected)
            if lowerStreak >= releaseConfirmFrames {
                let target = min(pendingLowerTrim, prevTrim)
                lowerStreak = 0
                pendingLowerTrim = 0
                activeTrim = target
                return Transition(tailTrimDelta: 0, previousTrim: prevTrim, nextTrim: target)
            }
            return Transition(tailTrimDelta: 0, previousTrim: prevTrim, nextTrim: prevTrim)
        } else {
            lowerStreak = 0
            pendingLowerTrim = 0
            return Transition(tailTrimDelta: 0, previousTrim: prevTrim, nextTrim: prevTrim)
        }
    }

    mutating func recordTailTrimmed(_ actualTrimmed: Int, baseTrim: Int) {
        activeTrim = max(0, baseTrim + actualTrimmed)
    }

    mutating func reset() {
        activeTrim = 0
        lowerStreak = 0
        pendingLowerTrim = 0
    }
}

struct StitchDiagnostics: Sendable, Codable {
    struct CandidateSummary: Sendable, Codable {
        let overlap: Int
        let leadPx: Int
        let trailPx: Int
        let coarseScore: Double
        let fgScore: Double
        let trimmedMaxFg: Double
        let fullScore: Double
        let combinedScore: Double
        let rankScore: Double
        let fgCount: Int
        let phase: Double
        let source: String
        let hasSticky: Bool
    }

    let decision: String
    let anchorCount: Int
    let chosenOverlap: Int?
    let scrollDelta: Int?
    let confidence: Float
    let peakRatio: Double
    let psr: Double
    var seamY: Int?
    let candidates: [CandidateSummary]
}

enum LongCaptureForensics {
    static let defaultsKey = "LongCaptureForensics"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: defaultsKey)
    }
}

struct FrameSignature: Sendable {
    fileprivate let values: [UInt8]
    init(_ image: CGImage) { self.values = PixelOps.sampleGray(from: image, width: 16, height: 16) }
    init(values: [UInt8]) { self.values = values }

    func distance(to other: FrameSignature) -> Double {
        guard values.count == other.values.count, !values.isEmpty else { return 1 }
        var total = 0
        values.withUnsafeBufferPointer { a in other.values.withUnsafeBufferPointer { b in
            for i in 0..<a.count { total += abs(Int(a[i]) - Int(b[i])) }
        }}
        return Double(total) / Double(values.count * 255)
    }

    func maxCellDelta(to other: FrameSignature) -> Int {
        guard values.count == other.values.count, !values.isEmpty else { return 255 }
        var peak = 0
        values.withUnsafeBufferPointer { a in other.values.withUnsafeBufferPointer { b in
            for i in 0..<a.count { let d = abs(Int(a[i]) - Int(b[i])); if d > peak { peak = d } }
        }}
        return peak
    }
}

struct GrayFrame: Sendable {
    let width, height: Int
    let bytes: [UInt8]
    fileprivate let gradX: [UInt8]
    fileprivate let gradY: [UInt8]
    fileprivate let rowEnergy: [Int]
    fileprivate let activeRows: [Int]
    let detailScore: Double

    init(width: Int, height: Int, bytes: [UInt8]) {
        precondition(width > 0 && height > 0 && bytes.count == width * height)
        self.width = width
        self.height = height
        self.bytes = bytes
        var gxBuf = [UInt8](repeating: 0, count: width * height)
        var gyBuf = [UInt8](repeating: 0, count: width * height)
        var rEnergy = [Int](repeating: 0, count: height)
        var active: [Int] = []
        var edgeTotal = 0
        active.reserveCapacity(height)
        bytes.withUnsafeBufferPointer { src in
            gxBuf.withUnsafeMutableBufferPointer { dstX in
                gyBuf.withUnsafeMutableBufferPointer { dstY in
                    for y in 0..<height {
                        let row = y * width
                        let prev = max(0, y - 1) * width
                        var rowEdge = 0
                        for x in 1..<width {
                            let c = Int(src[row + x])
                            let gx = abs(c - Int(src[row + x - 1]))
                            dstX[row + x] = UInt8(gx)
                            rowEdge += gx
                            if y > 0 {
                                let gy = abs(c - Int(src[prev + x]))
                                dstY[row + x] = UInt8(gy)
                                edgeTotal += gx + gy
                                rowEdge += gy
                            }
                        }
                        rEnergy[y] = rowEdge
                        if rowEdge >= max(10, width / 2) { active.append(y) }
                    }
                }
            }
        }
        self.gradX = gxBuf
        self.gradY = gyBuf
        self.rowEnergy = rEnergy
        self.activeRows = active
        self.detailScore = Double(edgeTotal) / Double(max(1, (width - 1) * max(1, height - 1) * 2) * 255)
    }

    init(_ image: CGImage, targetWidth: Int? = nil, targetHeight: Int? = nil) {
        let w = min(targetWidth ?? 96, image.width)
        let strideY = max(1, (image.height + 799) / 800)
        let h = targetHeight.map { min($0, image.height) } ?? max(1, image.height / strideY)
        self.init(width: w, height: h, bytes: PixelOps.sampleGray(from: image, width: w, height: h))
    }

    subscript(x: Int, y: Int) -> UInt8 { bytes[y * width + x] }
}

/// Caches downsampled luma + 2D gradient features + native pixel view across consecutive stream frames.
struct PreparedStitchFrame: Sendable {
    let image: CGImage
    let signature: FrameSignature
    let sample: GrayFrame
    fileprivate let nativeView: PixelOps.NativeView?

    init(_ image: CGImage, signature: FrameSignature? = nil) {
        self.image = image
        self.nativeView = PixelOps.NativeView(image)
        let s = GrayFrame(image)
        self.sample = s
        if let signature { self.signature = signature; return }
        var grid = [UInt8](repeating: 0, count: 256)
        s.bytes.withUnsafeBufferPointer { src in
            for gy in 0..<16 {
                let y0 = (gy * s.height) / 16
                let y1 = max(y0 + 1, ((gy + 1) * s.height) / 16)
                for gx in 0..<16 {
                    let x0 = (gx * s.width) / 16
                    let x1 = max(x0 + 1, ((gx + 1) * s.width) / 16)
                    var sum = 0, cnt = 0
                    for y in y0..<y1 {
                        for x in x0..<x1 {
                            sum += Int(src[y * s.width + x])
                            cnt += 1
                        }
                    }
                    grid[gy * 16 + gx] = UInt8(sum / max(1, cnt))
                }
            }
        }
        self.signature = FrameSignature(values: grid)
    }
}

/// Unified incremental stitch accumulator shared by offline `ScrollStitcher.stitch` and live `LongCaptureSession`.
/// Uses Rolling Interior Minimum-Energy Seams (deferred tail replacement) to automatically erase floating
/// buttons (`↓`), bottom-right FABs, sticky headers/footers, and CSS top/bottom scroll-fade gradient masks
/// while tightly materializing graduated strips so full-frame buffers are released immediately.
struct IncrementalStitchAccumulator: Sendable {
    struct Strip: Sendable {
        var image: CGImage
        var startY: Int
        var height: Int
    }

    private(set) var strips: [Strip] = []
    private(set) var previousPrepared: PreparedStitchFrame?
    private(set) var outputHeight = 0
    private(set) var frameCount = 0
    private(set) var tailEndRowInPrev = 0
    private(set) var lastSeamY = 0
    private var footerTracker = StickyFooterTracker()

    var currentTailTrim: Int { footerTracker.activeTrim }
    var isEmpty: Bool { strips.isEmpty }

    mutating func reset() {
        strips.removeAll()
        previousPrepared = nil
        outputHeight = 0
        frameCount = 0
        tailEndRowInPrev = 0
        lastSeamY = 0
        footerTracker.reset()
    }

    mutating func appendFirst(_ prepared: PreparedStitchFrame) throws {
        let w = prepared.image.width, h = prepared.image.height
        try ScrollStitcher.validateOutputSize(width: w, height: h)
        strips = [Strip(image: prepared.image, startY: 0, height: h)]
        outputHeight = h
        previousPrepared = prepared
        frameCount = 1
        tailEndRowInPrev = h
        lastSeamY = 0
        footerTracker.reset()
    }

    mutating func appendNext(
        _ prepared: PreparedStitchFrame,
        alignment: FrameAlignment,
        allowInteriorRewind: Bool = true,
        requireCleanSeam: Bool = true
    ) throws {
        guard let prev = previousPrepared, !strips.isEmpty else {
            try appendFirst(prepared)
            return
        }
        let frameW = prepared.image.width, frameH = prepared.image.height
        guard frameW == prev.image.width, frameH == prev.image.height else {
            throw StitchError.mismatchedFrames
        }
        let ov = alignment.overlap
        guard ov >= 0, ov <= frameH else { throw StitchError.renderingFailed }
        guard ov < frameH else { return }

        let scrollDelta = frameH - ov
        let prevEndRow = tailEndRowInPrev > 0 ? tailEndRowInPrev : prev.image.height
        let prevActualTrim = max(0, prev.image.height - prevEndRow)
        let rawBaseSeamY = prevEndRow - scrollDelta
        if requireCleanSeam, prevActualTrim > 0, rawBaseSeamY <= 0 {
            throw StitchError.insufficientOverlap(frame: frameCount + 1)
        }

        var candidateTracker = footerTracker
        let transition = candidateTracker.nextTransition(detectedTrim: alignment.trailingTrim, overlap: ov)
        let maxAvailTrim = availableTailTrim()

        let baseSeamY = max(0, min(frameH, rawBaseSeamY))
        let endY = max(1, min(frameH, frameH - min(transition.nextTrim, ov)))
        let nextActualTrim = frameH - endY
        let residualFooterDelta = max(0, nextActualTrim - prevActualTrim)
        let desiredTailTrim = max(transition.tailTrimDelta, residualFooterDelta)

        let requiredFooterTrim: Int
        if desiredTailTrim > 0 {
            let actual = min(desiredTailTrim, maxAvailTrim)
            if transition.tailTrimDelta > 0 {
                candidateTracker.recordTailTrimmed(min(transition.tailTrimDelta, actual), baseTrim: transition.previousTrim)
            }
            requiredFooterTrim = actual
        } else {
            requiredFooterTrim = 0
        }

        let minRewind = max(requiredFooterTrim, max(0, baseSeamY - endY + 1))

        let protectedCanvasTop = max(alignment.leadingTrim + 8, min(frameH / 3, 240))
        let maxCanvasRewind = max(minRewind, min(maxAvailTrim, max(0, outputHeight - protectedCanvasTop)))
        let hardTopInNext = min(baseSeamY, max(0, alignment.leadingTrim))
        let maxFrameRewind = max(0, baseSeamY - hardTopInNext)
        let maxRewind = max(minRewind, min(maxCanvasRewind, maxFrameRewind))

        let minSeamY = max(0, baseSeamY - maxRewind)
        let maxSeamY = max(minSeamY, baseSeamY - minRewind)

        let startY: Int
        if allowInteriorRewind, maxSeamY > minSeamY {
            if let cleanY = ScrollStitcher.chooseCleanInteriorSeam(
                previous: prev,
                next: prepared,
                overlap: ov,
                leadingTrim: alignment.leadingTrim,
                minSeamY: minSeamY,
                maxSeamY: maxSeamY
            ) {
                startY = cleanY
            } else if requireCleanSeam {
                throw StitchError.insufficientOverlap(frame: frameCount + 1)
            } else {
                startY = maxSeamY
            }
        } else {
            startY = maxSeamY
        }

        let rewind = min(maxAvailTrim, max(0, baseSeamY - startY))
        let actualStartY = max(0, baseSeamY - rewind)
        let sliceH = endY - actualStartY
        guard actualStartY >= 0, endY <= frameH, sliceH > 0 else {
            throw StitchError.renderingFailed
        }

        let projectedHeight = outputHeight - rewind + sliceH
        try ScrollStitcher.validateOutputSize(width: frameW, height: projectedHeight)

        rewindAndMaterializeTail(by: rewind)
        // Compact the graduated tail strip before appending the new live tail frame so old 10MB+ frames release immediately.
        materializeLastStripIfNeeded()

        strips.append(Strip(image: prepared.image, startY: actualStartY, height: sliceH))
        outputHeight = projectedHeight
        footerTracker = candidateTracker
        previousPrepared = prepared
        frameCount += 1
        tailEndRowInPrev = endY
        lastSeamY = actualStartY
        compactImmutablePrefixIfNeeded(frameHeight: frameH)
    }

    private mutating func compactImmutablePrefixIfNeeded(frameHeight: Int) {
        guard strips.count > 26 else { return }
        // Any strip ending below `outputHeight - frameHeight - 64` can never be touched by future rewinds (`rewind <= frameHeight`).
        let immutableLimit = outputHeight - frameHeight - 64
        guard immutableLimit > 0 else { return }
        var prefixCount = 0
        var prefixHeight = 0
        for s in strips.dropLast(2) {
            if prefixHeight + s.height <= immutableLimit {
                prefixHeight += s.height
                prefixCount += 1
                if prefixCount >= 16 { break }
            } else {
                break
            }
        }
        guard prefixCount >= 12,
              let merged = PixelOps.stitchSlices(
                  strips[0..<prefixCount].map { ($0.image, $0.startY, $0.height) },
                  totalHeight: prefixHeight
              ) else { return }
        strips.replaceSubrange(0..<prefixCount, with: [Strip(image: merged, startY: 0, height: prefixHeight)])
    }

    func render() throws -> CGImage {
        guard let first = strips.first else { throw StitchError.renderingFailed }
        try ScrollStitcher.validateOutputSize(width: first.image.width, height: outputHeight)
        if strips.count == 1, first.startY == 0, first.height == first.image.height {
            return first.image
        }
        let rawSlices = strips.map { ($0.image, $0.startY, $0.height) }
        if let fast = PixelOps.stitchSlices(rawSlices, totalHeight: outputHeight) {
            return fast
        }
        let materialized = try strips.map { strip -> CGImage in
            if strip.startY == 0, strip.height == strip.image.height { return strip.image }
            guard let sub = PixelOps.copyStrip(from: strip.image, startY: strip.startY, height: strip.height) else {
                throw StitchError.renderingFailed
            }
            return sub
        }
        return try ScrollStitcher.render(segments: materialized)
    }

    private func availableTailTrim() -> Int {
        guard !strips.isEmpty else { return 0 }
        let minFirstKeep = max(1, strips[0].height / 3)
        return max(0, outputHeight - minFirstKeep)
    }

    private mutating func rewindAndMaterializeTail(by deltaTrim: Int) {
        guard deltaTrim > 0, !strips.isEmpty else { return }
        var rem = deltaTrim
        while rem > 0, let last = strips.last {
            let minKeep = strips.count == 1 ? max(1, last.height / 3) : 0
            let avail = max(0, last.height - minKeep)
            guard avail > 0 else { break }
            if rem >= last.height, strips.count > 1 {
                strips.removeLast()
                outputHeight -= last.height
                rem -= last.height
            } else {
                let cut = min(rem, avail)
                strips[strips.count - 1].height -= cut
                outputHeight -= cut
                break
            }
        }
    }

    private mutating func materializeLastStripIfNeeded() {
        guard !strips.isEmpty else { return }
        let idx = strips.count - 1
        let s = strips[idx]
        guard s.startY != 0 || s.height != s.image.height else { return }
        if let compact = PixelOps.copyStrip(from: s.image, startY: s.startY, height: s.height) {
            strips[idx] = Strip(image: compact, startY: 0, height: s.height)
        }
    }
}

enum ScrollStitcher {
    static let maximumOutputHeight = 100_000, maximumOutputPixels = 60_000_000

    static func validateOutputSize(width: Int, height: Int) throws {
        guard width > 0, height > 0 else { throw StitchError.renderingFailed }
        guard height <= maximumOutputHeight else { throw StitchError.outputTooTall }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixels <= maximumOutputPixels else { throw StitchError.outputTooLarge }
    }

    static func alignment(previous: CGImage, next: CGImage) -> FrameAlignment? {
        guard previous.width == next.width, previous.height == next.height,
              previous.width > 0, previous.height > 0 else { return nil }
        return alignment(previous: PreparedStitchFrame(previous), next: PreparedStitchFrame(next))
    }

    static func alignment(previous: PreparedStitchFrame, next: PreparedStitchFrame) -> FrameAlignment? {
        switch alignmentOutcome(previous: previous, next: next) {
        case let .aligned(match):
            return match
        case .stationary:
            return FrameAlignment(
                overlap: previous.image.height,
                scrollDelta: 0,
                trailingTrim: 0,
                leadingTrim: 0,
                confidence: 1,
                source: .pixelFallback
            )
        case .scrolledUp, .noOverlap:
            return nil
        }
    }

    static func alignmentOutcome(previous: PreparedStitchFrame, next: PreparedStitchFrame) -> AlignmentOutcome {
        alignmentOutcomeInternal(previous: previous, next: next, collectDiagnostics: false).outcome
    }

    static func alignmentOutcomeWithDiagnostics(
        previous: PreparedStitchFrame,
        next: PreparedStitchFrame
    ) -> (outcome: AlignmentOutcome, diagnostics: StitchDiagnostics?) {
        alignmentOutcomeInternal(previous: previous, next: next, collectDiagnostics: LongCaptureForensics.isEnabled)
    }

    private static func alignmentOutcomeInternal(
        previous: PreparedStitchFrame,
        next: PreparedStitchFrame,
        collectDiagnostics: Bool
    ) -> (outcome: AlignmentOutcome, diagnostics: StitchDiagnostics?) {
        func rejected(_ decision: String, anchors: Int = 0, cands: [StitchDiagnostics.CandidateSummary] = [], peakRatio: Double = 0, psr: Double = 0) -> (AlignmentOutcome, StitchDiagnostics?) {
            guard collectDiagnostics else { return (.noOverlap, nil) }
            return (.noOverlap, StitchDiagnostics(
                decision: decision, anchorCount: anchors, chosenOverlap: nil, scrollDelta: nil,
                confidence: 0, peakRatio: peakRatio, psr: psr, seamY: nil, candidates: cands
            ))
        }

        guard previous.image.width == next.image.width, previous.image.height == next.image.height,
              previous.image.width > 0, previous.image.height > 0 else { return rejected("mismatched") }
        let pS = previous.sample, nS = next.sample
        let frameH = previous.image.height, frameW = previous.image.width

        if previous.signature.distance(to: next.signature) < 0.00030,
           previous.signature.maxCellDelta(to: next.signature) < 3,
           frameDiff(pS, nS) < 0.00035 {
            return (.stationary, collectDiagnostics ? StitchDiagnostics(
                decision: "stationary", anchorCount: 0, chosenOverlap: frameH, scrollDelta: 0,
                confidence: 1, peakRatio: 0, psr: 0, seamY: nil, candidates: []
            ) : nil)
        }
        guard pS.detailScore >= 0.00035, nS.detailScore >= 0.00035 else { return rejected("lowDetail") }

        // 1. Detect sticky sidebars & right overlay scrollbar so only scrolling columns drive alignment.
        let xRange = activeColumnRange(previous: pS, next: nS, frameWidth: frameW)
        // 2. Detect stationary sticky header / footer inside the active scrolling columns.
        let stat = stationaryEdgeInsets(previous: pS, next: nS, xRange: xRange)
        let h = pS.height

        // 3. Gather candidate profiles: (leadingSample, trailingSample)
        var profiles: [(Int, Int)] = []
        if stat.leading >= 4 || stat.trailing >= 4 { profiles.append((stat.leading, stat.trailing)) }
        profiles.append((0, 0))
        if stat.leading >= 4 && stat.trailing >= 4 {
            profiles.append((stat.leading, 0))
            profiles.append((0, stat.trailing))
        }

        let prevNative = previous.nativeView ?? PixelOps.NativeView(previous.image)
        let nextNative = next.nativeView ?? PixelOps.NativeView(next.image)
        let nativeXStart = (xRange.lowerBound * frameW) / pS.width
        let nativeXEnd = min(frameW, (xRange.upperBound * frameW + pS.width - 1) / pS.width)
        let nativeXRange = nativeXStart..<max(nativeXStart + 1, nativeXEnd)

        struct Candidate {
            let overlap, leadPx, trailPx: Int
            let coarseScore: Double
            let hasSticky: Bool
            let source: FrameAlignment.Source
        }
        var candidates: [Candidate] = []
        var bestUpDeltaPx: Int?
        var bestUpScore = Double.greatestFiniteMagnitude

        // 4. Bidirectional Windowed-NCC FFT + multi-block coarse scoring
        for (l, t) in profiles {
            let minOv = max(max(10, h / 18), l + t + (l + t > 0 ? max(12, min(24, h / 12)) : 0))
            let maxOv = max(minOv, h - 1)
            guard minOv <= maxOv else { continue }
            let fft = fftBidirectionalCandidates(
                previous: pS, next: nS, xRange: xRange,
                leading: l, trailing: t, minOverlap: minOv, maxOverlap: maxOv, topK: 12
            )
            let leadPx = scaledTrim(l, sampleHeight: h, frameHeight: frameH)
            let trailPx = scaledTrim(t, sampleHeight: h, frameHeight: frameH)

            if let upSampleDelta = fft.upwardDeltas.first, upSampleDelta >= 1 {
                let upPx = Int((Double(upSampleDelta) * Double(frameH) / Double(h)).rounded())
                if upPx >= 4, upPx < frameH - leadPx - trailPx - 20 {
                    let upVerified = verifyNativeUpward(
                        upDeltaPx: upPx,
                        radius: max(2, Int(ceil(Double(frameH) / Double(h))) + 1),
                        previous: prevNative, next: nextNative, nextSample: nS,
                        xRange: nativeXRange, leadPx: leadPx, trailPx: trailPx
                    )
                    if upVerified.score < bestUpScore {
                        bestUpScore = upVerified.score
                        bestUpDeltaPx = upVerified.delta
                    }
                }
            }

            var scored: [(ov: Int, score: Double)] = []
            var seen = Set<Int>()
            func eval(_ ov: Int) {
                guard ov >= minOv, ov <= maxOv, seen.insert(ov).inserted else { return }
                let s = coarseBandScore(
                    previous: pS, next: nS, xRange: xRange,
                    prevStartY: h - ov + l, nextStartY: l, rowCount: ov - l - t
                )
                scored.append((ov, s))
            }
            for c in fft.downwardOverlaps { eval(c - 1); eval(c); eval(c + 1) }
            for d in 1...min(12, h - minOv) { eval(h - d) }
            scored.sort { $0.score < $1.score }
            if let best = scored.first, best.score >= 0.13 {
                var ov = minOv
                let step = max(1, h / 56)
                while ov <= maxOv { eval(ov); ov += step }
                scored.sort { $0.score < $1.score }
            }

            func appendCandidate(_ item: (ov: Int, score: Double)) {
                let ovPx = min(frameH - 1, max(1, Int((Double(item.ov) * Double(frameH) / Double(h)).rounded())))
                if candidates.contains(where: { abs($0.overlap - ovPx) <= 6 && $0.leadPx == leadPx && $0.trailPx == trailPx }) { return }
                candidates.append(Candidate(
                    overlap: ovPx, leadPx: leadPx, trailPx: trailPx,
                    coarseScore: item.score, hasSticky: l > 0 || t > 0, source: .pixelFallback
                ))
            }

            var picked = 0
            for item in scored {
                let before = candidates.count
                appendCandidate(item)
                if candidates.count > before { picked += 1 }
                if picked >= 4 { break }
            }
            // Guarantee top large-overlap candidates are not evicted by small periodic borders.
            var largePicked = 0
            for item in scored where item.ov >= l + t + max(16, (h - l - t) / 3) && item.score < 0.35 {
                let before = candidates.count
                appendCandidate(item)
                if candidates.count > before { largePicked += 1 }
                if largePicked >= 2 { break }
            }
        }

        // Edge-aware fallback when sticky header/footer has subtle contrast
        if (candidates.first?.coarseScore ?? 1) >= 0.13, stat.leading < 4, stat.trailing < 4,
           let edge = edgeAwareSearch(previous: pS, next: nS, xRange: xRange, detectedLeading: stat.leading, detectedTrailing: stat.trailing) {
            let ovPx = min(frameH - 1, max(1, Int((Double(edge.rows) * Double(frameH) / Double(h)).rounded())))
            candidates.append(Candidate(
                overlap: ovPx,
                leadPx: scaledTrim(edge.leading, sampleHeight: h, frameHeight: frameH),
                trailPx: scaledTrim(edge.trailing, sampleHeight: h, frameHeight: frameH),
                coarseScore: edge.score, hasSticky: true, source: .pixelFallback
            ))
        }

        candidates.sort {
            ($0.coarseScore + ($0.hasSticky ? 0.005 : 0.0)) < ($1.coarseScore + ($1.hasSticky ? 0.005 : 0.0))
        }
        var prunedCandidates: [Candidate] = []
        prunedCandidates.reserveCapacity(8)
        for c in candidates {
            let activeC = c.overlap - c.leadPx - c.trailPx
            let isLarge = activeC >= max(48, (frameH - c.leadPx - c.trailPx) / 3)
            if prunedCandidates.count < 5 || (isLarge && prunedCandidates.count < 7 && c.coarseScore < 0.35) {
                prunedCandidates.append(c)
            }
        }

        // 5. Build ONE unified stratified high-gradient anchor set across the frame for apples-to-apples scoring.
        let globalAnchors = buildUnifiedNativeAnchorRows(sample: nS, frameHeight: frameH, minY: 0, maxY: frameH, targetRows: 72)
        let searchRadius = min(4, max(3, Int(ceil(Double(frameH) / Double(h))) + 1))

        struct VerifiedCandidate {
            let overlap, leadPx, trailPx: Int
            let uniformCoarse: Double
            let fgScore, trimmedMaxFg, fullScore, combinedScore: Double
            let fgCount, richRows, verticalBands, verticalSpan, phaseIdx: Int
            let usedAnchors: [Int]
            let hasSticky: Bool
            let source: FrameAlignment.Source
            var rankScore: Double = 1.0

            func meetsViabilityGate(frameH: Int) -> Bool {
                let activeOv = max(1, overlap - leadPx - trailPx)
                let activeH = max(1, frameH - leadPx - trailPx)
                let isShortOverlap = activeOv < min(220, activeH / 4)
                if isShortOverlap {
                    let minActiveOv = max(24, activeH / 14)
                    let minSpan = min(20, max(8, activeOv / 4))
                    let coarseOk = !uniformCoarse.isFinite || uniformCoarse <= 0.22 || (uniformCoarse <= 0.26 && combinedScore < 0.008)
                    return activeOv >= minActiveOv
                        && fgCount >= 18
                        && richRows >= 4
                        && verticalBands >= 2
                        && verticalSpan >= minSpan
                        && coarseOk
                        && fgScore < 0.036
                        && trimmedMaxFg < 0.068
                        && fullScore < 0.022
                        && combinedScore < 0.030
                } else if fgCount >= 24 {
                    return fgScore < 0.055
                        && trimmedMaxFg < 0.115
                        && fullScore < 0.036
                        && combinedScore < 0.048
                } else if fgCount >= 10 {
                    return fgScore < 0.032
                        && trimmedMaxFg < 0.060
                        && fullScore < 0.015
                        && combinedScore < 0.024
                }
                return false
            }
        }

        var verifiedList: [VerifiedCandidate] = []
        var bestVerifiedComb = Double.greatestFiniteMagnitude
        var bestVerifiedCoarse = Double.greatestFiniteMagnitude

        func verifyCandidate(_ cand: Candidate) {
            let activeC = cand.overlap - cand.leadPx - cand.trailPx
            let activeH = max(1, frameH - cand.leadPx - cand.trailPx)
            let isLarge = activeC >= activeH / 3
            if !isLarge,
               bestVerifiedComb < 0.015,
               cand.coarseScore > bestVerifiedCoarse * 3.0 + 0.22 {
                return
            }
            guard let v = refineAndVerifyNative(
                coarseOverlap: cand.overlap, radius: searchRadius,
                previous: prevNative, next: nextNative, globalAnchors: globalAnchors,
                xRange: nativeXRange, leadPx: cand.leadPx, trailPx: cand.trailPx
            ) else { return }
            let leadS = max(0, min(h - 1, (cand.leadPx * h + frameH / 2) / frameH))
            let trailS = max(0, min(h - 1, (cand.trailPx * h + frameH / 2) / frameH))
            let ovS = max(leadS + trailS + 1, min(h - 1, (v.overlap * h + frameH / 2) / frameH))
            let uniCoarse: Double
            if ovS - leadS - trailS > 0, h - ovS + leadS >= 0 {
                uniCoarse = coarseBandScore(
                    previous: pS, next: nS, xRange: xRange,
                    prevStartY: h - ovS + leadS, nextStartY: leadS, rowCount: ovS - leadS - trailS
                )
            } else {
                uniCoarse = cand.coarseScore
            }
            let verified = VerifiedCandidate(
                overlap: v.overlap, leadPx: cand.leadPx, trailPx: cand.trailPx,
                uniformCoarse: uniCoarse, fgScore: v.fgScore, trimmedMaxFg: v.trimmedMaxFg,
                fullScore: v.fullScore, combinedScore: v.combined,
                fgCount: v.fgCount, richRows: v.richRows, verticalBands: v.verticalBands, verticalSpan: v.verticalSpan,
                phaseIdx: v.phaseIdx, usedAnchors: v.usedAnchors,
                hasSticky: cand.hasSticky, source: cand.source
            )
            verifiedList.append(verified)
            if verified.meetsViabilityGate(frameH: frameH) {
                if v.combined < bestVerifiedComb { bestVerifiedComb = v.combined }
                if uniCoarse.isFinite, uniCoarse < bestVerifiedCoarse { bestVerifiedCoarse = uniCoarse }
            }
        }

        for cand in prunedCandidates { verifyCandidate(cand) }

        // 6. Apple Vision multi-band fallback oracle ONLY if no verified candidate passes basic viability
        let hasViableCandidate = verifiedList.contains { $0.meetsViabilityGate(frameH: frameH) }
        let upwardAlreadyProven = bestUpDeltaPx != nil && bestUpScore < 0.048
        if !hasViableCandidate, !upwardAlreadyProven {
            let hintLead = scaledTrim(stat.leading, sampleHeight: h, frameHeight: frameH)
            let hintTrail = scaledTrim(stat.trailing, sampleHeight: h, frameHeight: frameH)
            for vCand in visionFallbackCandidates(
                previous: previous.image, next: next.image,
                xRange: nativeXRange, leadPx: hintLead, trailPx: hintTrail
            ) {
                verifyCandidate(Candidate(
                    overlap: vCand.overlap, leadPx: hintLead, trailPx: hintTrail,
                    coarseScore: Double(1 - vCand.confidence),
                    hasSticky: hintLead > 0 || hintTrail > 0, source: vCand.source
                ))
            }
        }

        guard !verifiedList.isEmpty else {
            return (bestUpDeltaPx != nil && bestUpScore < 0.055)
                ? (.scrolledUp, collectDiagnostics ? StitchDiagnostics(
                    decision: "scrolledUp", anchorCount: globalAnchors.count, chosenOverlap: nil, scrollDelta: nil,
                    confidence: 0, peakRatio: 0, psr: 0, seamY: nil, candidates: []
                ) : nil)
                : rejected("noVerifiedCandidates", anchors: globalAnchors.count)
        }

        let minCoarse = verifiedList.map(\.uniformCoarse).filter(\.isFinite).min() ?? 0
        for i in verifiedList.indices {
            let v = verifiedList[i]
            let activeOv = max(1, v.overlap - v.leadPx - v.trailPx)
            let activeH = max(1, frameH - v.leadPx - v.trailPx)
            let activeFrac = Double(activeOv) / Double(activeH)
            let shortPenalty = activeFrac < 0.35 ? (0.35 - activeFrac) * 0.045 : 0.0
            let coarsePenalty = v.uniformCoarse.isFinite ? 0.06 * max(0.0, v.uniformCoarse - minCoarse) : 0.04
            verifiedList[i].rankScore = v.combinedScore + coarsePenalty + shortPenalty
        }

        let viableCandidates = verifiedList.filter { $0.meetsViabilityGate(frameH: frameH) }
        let selectionPool = viableCandidates.isEmpty ? verifiedList : viableCandidates
        let bestPlain = selectionPool.filter { !$0.hasSticky }.min { $0.rankScore < $1.rankScore }
        let bestSticky = selectionPool.filter { $0.hasSticky }.min { $0.rankScore < $1.rankScore }

        let chosen: VerifiedCandidate?
        if let sticky = bestSticky, let plain = bestPlain {
            chosen = (plain.rankScore <= sticky.rankScore + 0.006) ? plain : sticky
        } else {
            chosen = bestPlain ?? bestSticky
        }

        func diagnosticSummaries() -> [StitchDiagnostics.CandidateSummary] {
            guard collectDiagnostics else { return [] }
            return verifiedList.prefix(12).map { v in
                StitchDiagnostics.CandidateSummary(
                    overlap: v.overlap, leadPx: v.leadPx, trailPx: v.trailPx,
                    coarseScore: v.uniformCoarse, fgScore: v.fgScore, trimmedMaxFg: v.trimmedMaxFg,
                    fullScore: v.fullScore, combinedScore: v.combinedScore, rankScore: v.rankScore,
                    fgCount: v.fgCount, phase: (Double(v.phaseIdx) - 2.0) * 0.25,
                    source: "\(v.source)", hasSticky: v.hasSticky
                )
            }
        }

        guard let best = chosen else {
            return (bestUpDeltaPx != nil && bestUpScore < 0.055)
                ? (.scrolledUp, nil)
                : rejected("noChosenCandidate", anchors: globalAnchors.count, cands: diagnosticSummaries())
        }

        // 7. Reject upward scroll / rubber-band bounce if upward match is genuine and strictly better than downward
        if bestUpDeltaPx != nil, bestUpScore < 0.055, bestUpScore + 0.005 < best.combinedScore {
            return (.scrolledUp, collectDiagnostics ? StitchDiagnostics(
                decision: "scrolledUp", anchorCount: globalAnchors.count, chosenOverlap: best.overlap, scrollDelta: nil,
                confidence: 0, peakRatio: 0, psr: 0, seamY: nil, candidates: diagnosticSummaries()
            ) : nil)
        }

        // 8. Peak uniqueness / PSR check across local neighborhood + distinct comparable verified candidates
        let activeOv = max(1, best.overlap - best.leadPx - best.trailPx)
        let activeH = max(1, frameH - best.leadPx - best.trailPx)
        let isShortOverlap = activeOv < min(220, activeH / 4)

        let uniqueness = computePeakUniqueness(
            bestOverlap: best.overlap,
            bestCombined: best.combinedScore,
            bestRank: best.rankScore,
            bestPhaseIdx: best.phaseIdx,
            bestFgCount: best.fgCount,
            isShortOverlap: isShortOverlap,
            leadPx: best.leadPx,
            trailPx: best.trailPx,
            anchorRows: best.usedAnchors,
            otherCandidates: verifiedList.map { ($0.overlap, $0.fgCount, $0.rankScore) },
            previous: prevNative,
            next: nextNative,
            xRange: nativeXRange
        )

        let viable = best.meetsViabilityGate(frameH: frameH)
        let passesGate: Bool
        let rejectReason: String
        if !viable {
            passesGate = false
            rejectReason = "viabilityGate"
        } else if isShortOverlap {
            passesGate = uniqueness.ratio >= 1.50 && uniqueness.psr >= 1.6
            rejectReason = "shortOverlapUniqueness"
        } else if best.fgCount >= 24 {
            passesGate = uniqueness.ratio >= 1.30 && uniqueness.psr >= 1.2
            rejectReason = "normalUniqueness"
        } else {
            passesGate = uniqueness.ratio >= 1.80 && uniqueness.psr >= 2.0
            rejectReason = "sparseUniqueness"
        }

        guard passesGate else {
            return rejected(rejectReason, anchors: best.usedAnchors.count, cands: diagnosticSummaries(), peakRatio: uniqueness.ratio, psr: uniqueness.psr)
        }

        let scrollDelta = frameH - best.overlap
        guard scrollDelta > 0 else {
            return (.stationary, collectDiagnostics ? StitchDiagnostics(
                decision: "stationary", anchorCount: best.usedAnchors.count, chosenOverlap: best.overlap, scrollDelta: 0,
                confidence: 1, peakRatio: uniqueness.ratio, psr: uniqueness.psr, seamY: nil, candidates: diagnosticSummaries()
            ) : nil)
        }

        // 9. Exact 1:1 native pixel verification of both sticky header (`leadingTrim`) and sticky footer (`trailingTrim`)
        let hintLead = max(best.leadPx, scaledTrim(stat.leading, sampleHeight: h, frameHeight: frameH))
        let verifiedLead = exactStickyHeaderTrimNative(
            hintTrim: hintLead, scrollDelta: scrollDelta,
            previous: prevNative, next: nextNative, xRange: nativeXRange
        )
        let hintTrail = max(best.trailPx, scaledTrim(stat.trailing, sampleHeight: h, frameHeight: frameH))
        let verifiedTrail = exactStickyFooterTrimNative(
            hintTrim: hintTrail, scrollDelta: scrollDelta,
            previous: prevNative, next: nextNative, xRange: nativeXRange
        )

        let fitConf = max(0.0, min(1.0, 1.0 - best.combinedScore * 2.2))
        let ratioMargin = min(1.0, max(0.0, (uniqueness.ratio - 1.25) / 0.85))
        let psrMargin = min(1.0, max(0.0, (uniqueness.psr - 1.4) / 4.2))
        let uniqConf = 0.45 + 0.55 * min(1.0, 0.65 * ratioMargin + 0.35 * psrMargin)
        let confidence = Float(max(0.0, min(1.0, fitConf * uniqConf)))

        let aligned = FrameAlignment(
            overlap: best.overlap,
            scrollDelta: scrollDelta,
            trailingTrim: verifiedTrail,
            leadingTrim: verifiedLead,
            confidence: confidence,
            source: best.source
        )
        let diag = collectDiagnostics ? StitchDiagnostics(
            decision: "aligned", anchorCount: best.usedAnchors.count, chosenOverlap: best.overlap,
            scrollDelta: scrollDelta, confidence: confidence, peakRatio: uniqueness.ratio, psr: uniqueness.psr,
            seamY: nil, candidates: diagnosticSummaries()
        ) : nil
        return (.aligned(aligned), diag)
    }

    static func fixedEdgeAwareOverlap(previous: GrayFrame, next: GrayFrame) -> (rows: Int, score: Double)? {
        let xRange = 0..<min(previous.width, next.width)
        let stat = stationaryEdgeInsets(previous: previous, next: next, xRange: xRange)
        return edgeAwareSearch(
            previous: previous, next: next, xRange: xRange,
            detectedLeading: stat.leading, detectedTrailing: stat.trailing
        ).map { ($0.rows, $0.score) }
    }

    static func analyze(_ frames: [CGImage]) throws -> StitchAnalysis {
        guard let first = frames.first else { return StitchAnalysis(overlaps: [], outputHeight: 0) }
        guard frames.allSatisfy({ $0.width == first.width && $0.height == first.height }) else {
            throw StitchError.mismatchedFrames
        }
        try validateOutputSize(width: first.width, height: first.height)
        guard frames.count > 1 else { return StitchAnalysis(overlaps: [], outputHeight: first.height) }

        var overlaps: [Int] = []
        var trims: [Int] = []
        var leads: [Int] = []
        var outH = first.height
        var prev = PreparedStitchFrame(first)
        for i in 1..<frames.count {
            let next = PreparedStitchFrame(frames[i])
            guard let m = alignment(previous: prev, next: next) else {
                throw StitchError.insufficientOverlap(frame: i + 1)
            }
            overlaps.append(m.overlap)
            trims.append(m.trailingTrim)
            leads.append(m.leadingTrim)
            outH += m.scrollDelta
            try validateOutputSize(width: first.width, height: outH)
            prev = next
        }
        return StitchAnalysis(overlaps: overlaps, trailingTrims: trims, leadingTrims: leads, outputHeight: outH)
    }

    static func stitch(_ frames: [CGImage]) throws -> CGImage {
        guard let first = frames.first else { throw StitchError.renderingFailed }
        guard frames.allSatisfy({ $0.width == first.width && $0.height == first.height }) else {
            throw StitchError.mismatchedFrames
        }
        try validateOutputSize(width: first.width, height: first.height)
        if frames.count == 1 { return first }

        var accumulator = IncrementalStitchAccumulator()
        var prev = PreparedStitchFrame(first)
        try accumulator.appendFirst(prev)
        for i in 1..<frames.count {
            let next = PreparedStitchFrame(frames[i])
            guard let align = alignment(previous: prev, next: next) else {
                throw StitchError.insufficientOverlap(frame: i + 1)
            }
            try accumulator.appendNext(next, alignment: align, allowInteriorRewind: true, requireCleanSeam: true)
            prev = next
        }
        return try accumulator.render()
    }

    static func stitch(
        _ frames: [CGImage],
        overlaps: [Int],
        trailingTrims: [Int]? = nil,
        leadingTrims: [Int]? = nil
    ) throws -> CGImage {
        guard let first = frames.first else { throw StitchError.renderingFailed }
        guard frames.allSatisfy({ $0.width == first.width && $0.height == first.height }),
              overlaps.count == max(0, frames.count - 1) else {
            throw StitchError.mismatchedFrames
        }
        var accumulator = IncrementalStitchAccumulator()
        try accumulator.appendFirst(PreparedStitchFrame(first))
        for i in 1..<frames.count {
            let ov = overlaps[i - 1]
            guard ov >= 0, ov <= frames[i].height else { throw StitchError.renderingFailed }
            guard ov < frames[i].height else { continue }
            let trail = (trailingTrims?.indices.contains(i - 1) == true) ? trailingTrims![i - 1] : 0
            let lead = (leadingTrims?.indices.contains(i - 1) == true) ? leadingTrims![i - 1] : 0
            let align = FrameAlignment(
                overlap: ov,
                scrollDelta: frames[i].height - ov,
                trailingTrim: trail,
                leadingTrim: lead,
                confidence: 1,
                source: .pixelFallback
            )
            try accumulator.appendNext(PreparedStitchFrame(frames[i]), alignment: align, allowInteriorRewind: true, requireCleanSeam: false)
        }
        return try accumulator.render()
    }

    static func newContentSegment(
        from frame: CGImage,
        overlap: Int,
        trailingTrim: Int = 0,
        previousTrailingTrim: Int? = nil
    ) throws -> CGImage {
        guard overlap >= 0, overlap < frame.height, trailingTrim >= 0 else {
            throw StitchError.renderingFailed
        }
        let clampedNext = min(trailingTrim, overlap)
        let clampedPrev = min(max(0, previousTrailingTrim ?? clampedNext), overlap)
        let startY = overlap - clampedPrev
        let endY = (previousTrailingTrim != nil && clampedPrev > clampedNext)
            ? (frame.height - clampedNext)
            : (startY + (frame.height - overlap))
        let segH = endY - startY
        guard startY >= 0, endY <= frame.height, segH > 0 else {
            throw StitchError.renderingFailed
        }
        if let fast = PixelOps.copyStrip(from: frame, startY: startY, height: segH) { return fast }
        guard let cropped = frame.cropping(to: CGRect(x: 0, y: startY, width: frame.width, height: segH)),
              let ctx = PixelOps.rgbaContext(width: cropped.width, height: cropped.height, colorSpace: frame.colorSpace) else {
            throw StitchError.renderingFailed
        }
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
        guard let img = ctx.makeImage() else { throw StitchError.renderingFailed }
        return img
    }

    static func render(segments: [CGImage]) throws -> CGImage {
        guard let first = segments.first, segments.allSatisfy({ $0.width == first.width }) else {
            throw StitchError.mismatchedFrames
        }
        let outH = try segments.reduce(0) { h, s in
            let n = h + s.height
            try validateOutputSize(width: first.width, height: n)
            return n
        }
        if segments.count == 1 { return first }
        if let fast = PixelOps.stitchSlices(segments.map { ($0, 0, $0.height) }, totalHeight: outH) { return fast }
        guard let ctx = PixelOps.rgbaContext(width: first.width, height: outH, colorSpace: first.colorSpace) else {
            throw StitchError.renderingFailed
        }
        var consumed = 0
        for s in segments {
            ctx.draw(s, in: CGRect(x: 0, y: outH - consumed - s.height, width: s.width, height: s.height))
            consumed += s.height
        }
        guard let out = ctx.makeImage() else { throw StitchError.renderingFailed }
        return out
    }

    // MARK: - Rolling Interior Minimum-Energy Seam Selection

    /// Picks the cleanest interior seam row `startY` in `next` (`minSeamY...maxSeamY`), placing the cut
    /// simultaneously below `next`'s top sticky chrome / top fade zone and well above `previous`'s bottom
    /// floating buttons (`↓`), FABs, sticky footers, and CSS bottom fade-out masks, while avoiding text strokes.
    static func chooseOptimalInteriorSeam(
        previous: PreparedStitchFrame,
        next: PreparedStitchFrame,
        overlap: Int,
        leadingTrim: Int,
        minSeamY: Int,
        maxSeamY: Int
    ) -> Int {
        chooseCleanInteriorSeam(
            previous: previous, next: next, overlap: overlap,
            leadingTrim: leadingTrim, minSeamY: minSeamY, maxSeamY: maxSeamY
        ) ?? maxSeamY
    }

    static func chooseCleanInteriorSeam(
        previous: PreparedStitchFrame,
        next: PreparedStitchFrame,
        overlap: Int,
        leadingTrim: Int,
        minSeamY: Int,
        maxSeamY: Int
    ) -> Int? {
        guard maxSeamY > minSeamY,
              let pView = previous.nativeView ?? PixelOps.NativeView(previous.image),
              let nView = next.nativeView ?? PixelOps.NativeView(next.image) else {
            return maxSeamY
        }
        let frameH = min(pView.height, nView.height)
        let frameW = min(pView.width, nView.width)
        let delta = frameH - overlap
        guard delta > 0, frameW >= 16 else { return maxSeamY }

        let segs = min(16, max(1, frameW / 32))
        let stepX = max(2, frameW / 360)
        let colsPerSeg = max(2, (frameW / segs) / stepX)
        let pPtr = pView.ptr, nPtr = nView.ptr
        let pBPR = pView.bytesPerRow, nBPR = nView.bytesPerRow
        let pR = pView.rO, pG = pView.gO, pB = pView.bO
        let nR = nView.rO, nG = nView.gO, nB = nView.bO

        @inline(__always)
        func rowErrorAndGrad(_ ny: Int) -> (mean: Double, maxSeg: Double, gradMean: Double, gradPeak: Double) {
            let py = ny + delta
            guard ny >= 0, ny < frameH, py >= 0, py < frameH else { return (1, 1, 1, 1) }
            let pRow = py * pBPR, nRow = ny * nBPR
            let pUp = max(0, py - 1) * pBPR, pDn = min(frameH - 1, py + 1) * pBPR
            let nUp = max(0, ny - 1) * nBPR, nDn = min(frameH - 1, ny + 1) * nBPR
            var total = 0, count = 0, peakSeg = 0.0
            var gradSum = 0, peakGrad = 0

            for s in 0..<segs {
                let sx0 = (s * frameW) / segs
                let sx1 = max(sx0 + 1, ((s + 1) * frameW) / segs)
                let span = sx1 - sx0
                var segDiff = 0
                var segGrad = 0
                for k in 0..<colsPerSeg {
                    let x = sx0 + ((k * 2 + 1) * span) / (colsPerSeg * 2)
                    let pi = pRow + x * 4, ni = nRow + x * 4
                    let nr = Int(nPtr[ni + nR]), ng = Int(nPtr[ni + nG]), nb = Int(nPtr[ni + nB])
                    let pr0 = Int(pPtr[pi + pR]), pg0 = Int(pPtr[pi + pG]), pb0 = Int(pPtr[pi + pB])
                    let prU = Int(pPtr[pUp + x * 4 + pR]), pgU = Int(pPtr[pUp + x * 4 + pG]), pbU = Int(pPtr[pUp + x * 4 + pB])
                    let prD = Int(pPtr[pDn + x * 4 + pR]), pgD = Int(pPtr[pDn + x * 4 + pG]), pbD = Int(pPtr[pDn + x * 4 + pB])

                    let d0 = abs(pr0 - nr) + abs(pg0 - ng) + abs(pb0 - nb)
                    let dU = abs(((pr0 + prU) >> 1) - nr) + abs(((pg0 + pgU) >> 1) - ng) + abs(((pb0 + pbU) >> 1) - nb)
                    let dD = abs(((pr0 + prD) >> 1) - nr) + abs(((pg0 + pgD) >> 1) - ng) + abs(((pb0 + pbD) >> 1) - nb)
                    segDiff += min(d0, min(dU, dD))

                    let xl = max(0, x - stepX)
                    let nxGrad = abs(ng - Int(nPtr[nRow + xl * 4 + nG]))
                    let nyGrad = max(abs(ng - Int(nPtr[nUp + x * 4 + nG])), abs(ng - Int(nPtr[nDn + x * 4 + nG])))
                    let pxGrad = abs(pg0 - Int(pPtr[pRow + xl * 4 + pG]))
                    let pyGrad = max(abs(pg0 - Int(pPtr[pUp + x * 4 + pG])), abs(pg0 - Int(pPtr[pDn + x * 4 + pG])))
                    let g = max(max(nxGrad, nyGrad), max(pxGrad, pyGrad))
                    segGrad += g
                    if g > peakGrad { peakGrad = g }
                }
                total += segDiff
                gradSum += segGrad
                count += colsPerSeg
                let segNorm = Double(segDiff) / Double(colsPerSeg * 765)
                if segNorm > peakSeg { peakSeg = segNorm }
            }
            let c = max(1, count)
            return (
                Double(total) / Double(c * 765),
                peakSeg,
                Double(gradSum) / Double(c * 255),
                Double(peakGrad) / 255.0
            )
        }

        // Lazy row stroke gradient cache computed only on touched rows in [minSeamY - 2 ... maxSeamY + 2].
        let gCols = min(frameW / 2, 320)
        var rowGradCache: [Int: Double] = [:]
        rowGradCache.reserveCapacity(128)

        @inline(__always)
        func singleRowGradScore(_ y: Int) -> Double {
            if let cached = rowGradCache[y] { return cached }
            let py = y + delta
            guard y >= 0, y < frameH, py >= 0, py < frameH, gCols >= 4 else {
                rowGradCache[y] = 1.0
                return 1.0
            }
            let nRow = y * nBPR, nUp = max(0, y - 1) * nBPR, nDn = min(frameH - 1, y + 1) * nBPR
            let pRow = py * pBPR, pUp = max(0, py - 1) * pBPR, pDn = min(frameH - 1, py + 1) * pBPR
            var gSum = 0
            var gHit = 0
            for k in 0..<gCols {
                let x = (k * frameW) / gCols
                let xl = max(0, x - 2)
                let ng = Int(nPtr[nRow + x * 4 + nG])
                let pg = Int(pPtr[pRow + x * 4 + pG])
                let nGVal = max(abs(ng - Int(nPtr[nRow + xl * 4 + nG])),
                                max(abs(ng - Int(nPtr[nUp + x * 4 + nG])), abs(ng - Int(nPtr[nDn + x * 4 + nG]))))
                let pGVal = max(abs(pg - Int(pPtr[pRow + xl * 4 + pG])),
                                max(abs(pg - Int(pPtr[pUp + x * 4 + pG])), abs(pg - Int(pPtr[pDn + x * 4 + pG]))))
                let g = max(nGVal, pGVal)
                gSum += g
                if g >= 14 { gHit += 1 }
            }
            let meanG = Double(gSum) / Double(gCols * 255)
            let hitFrac = Double(gHit) / Double(gCols)
            let score = meanG * 0.7 + hitFrac * 0.6
            rowGradCache[y] = score
            return score
        }

        @inline(__always)
        func bandStrokePenalty(_ y: Int) -> Double {
            var peak = 0.0
            for ry in max(0, y - 2)...min(frameH - 1, y + 2) {
                let v = singleRowGradScore(ry)
                if v > peak { peak = v }
            }
            return peak
        }

        let defaultTopClearance = max(leadingTrim + (leadingTrim > 0 ? min(24, frameH / 32) : 0), min(180, (frameH * 20) / 100))
        let defaultBottomClearance = min(380, (frameH * 36) / 100)

        var safeLow = max(minSeamY, min(maxSeamY, defaultTopClearance))
        var safeHigh = min(maxSeamY, max(minSeamY, overlap - defaultBottomClearance))

        let scanStep = max(4, frameH / 90)
        var probeTop = minSeamY
        while probeTop < min(maxSeamY, frameH / 2) {
            let err = rowErrorAndGrad(probeTop)
            if err.maxSeg > 0.038 {
                safeLow = max(safeLow, min(maxSeamY, probeTop + scanStep * 2))
                probeTop += scanStep
            } else {
                break
            }
        }
        var probeBot = maxSeamY
        while probeBot > max(minSeamY, overlap - (frameH * 55) / 100) {
            let err = rowErrorAndGrad(probeBot)
            if err.maxSeg > 0.038 {
                safeHigh = min(safeHigh, max(minSeamY, probeBot - scanStep * 2))
                probeBot -= scanStep
            } else {
                break
            }
        }

        let idealY: Int
        if safeLow <= safeHigh {
            idealY = safeLow + ((safeHigh - safeLow) * 2) / 5
        } else {
            idealY = minSeamY + ((maxSeamY - minSeamY) * 20) / 56
        }

        let primaryLo = safeLow <= safeHigh ? safeLow : minSeamY
        let primaryHi = safeLow <= safeHigh ? safeHigh : maxSeamY
        var bestY = idealY
        var bestCost = Double.greatestFiniteMagnitude
        var bestMean = 1.0
        var bestMaxSeg = 1.0
        var bestBandGrad = 1.0

        func scanWindow(lo: Int, hi: Int, requireWhitespace: Bool) {
            guard hi >= lo else { return }
            let step = (hi - lo) > 160 ? 2 : 1
            var localBestY = lo
            var localBestCost = Double.greatestFiniteMagnitude
            var y = lo
            while y <= hi {
                let stroke = bandStrokePenalty(y)
                if requireWhitespace, stroke > 0.008 {
                    y += step
                    continue
                }
                let err = rowErrorAndGrad(y)
                if requireWhitespace, (err.mean > 0.015 || err.maxSeg > 0.040 || err.gradMean > 0.008) {
                    y += step
                    continue
                }
                let cost = err.mean + err.maxSeg * 2.2 + stroke * 0.85 + err.gradMean * 0.45 + Double(abs(y - idealY)) * 0.00008
                if cost < localBestCost {
                    localBestCost = cost
                    localBestY = y
                }
                if cost < bestCost {
                    bestCost = cost
                    bestY = y
                    bestMean = err.mean
                    bestMaxSeg = err.maxSeg
                    bestBandGrad = stroke
                }
                y += step
            }
            if step > 1, localBestCost.isFinite {
                for refineY in [localBestY - 1, localBestY + 1] where refineY >= lo && refineY <= hi {
                    let stroke = bandStrokePenalty(refineY)
                    if requireWhitespace, stroke > 0.008 { continue }
                    let err = rowErrorAndGrad(refineY)
                    if requireWhitespace, (err.mean > 0.015 || err.maxSeg > 0.040 || err.gradMean > 0.008) { continue }
                    let cost = err.mean + err.maxSeg * 2.2 + stroke * 0.85 + err.gradMean * 0.45 + Double(abs(refineY - idealY)) * 0.00008
                    if cost < bestCost {
                        bestCost = cost
                        bestY = refineY
                        bestMean = err.mean
                        bestMaxSeg = err.maxSeg
                        bestBandGrad = stroke
                    }
                }
            }
        }

        scanWindow(lo: primaryLo, hi: primaryHi, requireWhitespace: false)

        // If the nominal safe interior window landed directly across dark strokes/glyphs (common on compact viewports),
        // expand into surrounding padding ONLY for rows that are provably pure low-gradient background AND low error.
        if bestBandGrad > 0.015 {
            let relaxLo = max(minSeamY, max(leadingTrim + 58, min(frameH / 10, 72)))
            let relaxHi = min(maxSeamY, max(relaxLo, overlap - max(74, defaultBottomClearance / 2)))
            if relaxLo < primaryLo {
                scanWindow(lo: relaxLo, hi: min(relaxHi, primaryLo), requireWhitespace: true)
            }
            if relaxHi > primaryHi {
                scanWindow(lo: max(relaxLo, primaryHi), hi: relaxHi, requireWhitespace: true)
            }
        }

        guard bestMean <= 0.065, bestMaxSeg <= 0.18 else { return nil }
        return bestY
    }

    // MARK: - 2D Stationary Region Detection (Sidebars + Scrollbar + Sticky Header/Footer)

    private static func activeColumnRange(previous: GrayFrame, next: GrayFrame, frameWidth: Int) -> Range<Int> {
        let w = min(previous.width, next.width), h = min(previous.height, next.height)
        guard w >= 12, h >= 32 else { return 0..<w }

        let scrollbarCols = frameWidth >= 320 ? max(1, Int(ceil(24.0 * Double(w) / Double(frameWidth)))) : 0
        let rightLimit = max(w / 2, w - scrollbarCols)

        let y0 = h / 6, y1 = max(y0 + 1, (h * 5) / 6), rows = y1 - y0
        var colDiff = [Double](repeating: 0, count: w)
        var colStruct = [Double](repeating: 0, count: w)
        let span = Double(rows * 255)
        previous.bytes.withUnsafeBufferPointer { pB in next.bytes.withUnsafeBufferPointer { nB in
            for x in 0..<rightLimit {
                var dSum = 0, sSum = 0
                for y in y0..<y1 {
                    let idx = y * w + x, a = Int(pB[idx]), b = Int(nB[idx])
                    dSum += abs(a - b)
                    let pUp = y > 0 ? Int(pB[(y - 1) * w + x]) : a
                    let nUp = y > 0 ? Int(nB[(y - 1) * w + x]) : b
                    sSum += max(abs(a - pUp), abs(b - nUp))
                }
                colDiff[x] = Double(dSum) / span
                colStruct[x] = Double(sSum) / span
            }
        }}

        let sortedDiffs = colDiff[0..<rightLimit].sorted()
        let p80Diff = sortedDiffs[min(sortedDiffs.count - 1, (sortedDiffs.count * 4) / 5)]
        guard p80Diff >= 0.008 else { return 0..<rightLimit }

        let maxSide = (rightLimit * 48) / 100
        var leftInset = 0, structuredLeft = 0
        for x in 0..<maxSide {
            if colDiff[x] <= min(0.004, p80Diff * 0.15) {
                leftInset = x + 1
                if colStruct[x] >= 0.004 { structuredLeft += 1 }
            } else { break }
        }
        if leftInset < 3 || structuredLeft < 2 { leftInset = 0 }

        var rightInset = 0, structuredRight = 0
        for o in 0..<maxSide {
            let x = rightLimit - 1 - o
            guard x > leftInset + max(6, w / 3) else { break }
            if colDiff[x] <= min(0.004, p80Diff * 0.15) {
                rightInset = o + 1
                if colStruct[x] >= 0.004 { structuredRight += 1 }
            } else { break }
        }
        if rightInset < 3 || structuredRight < 2 { rightInset = 0 }

        let lo = leftInset, hi = rightLimit - rightInset
        return (hi - lo >= max(6, w / 3)) ? lo..<hi : 0..<rightLimit
    }

    private static func stationaryEdgeInsets(previous: GrayFrame, next: GrayFrame, xRange: Range<Int>) -> (leading: Int, trailing: Int) {
        let w = min(previous.width, next.width), h = min(previous.height, next.height)
        let x0 = max(1, xRange.lowerBound), x1 = min(w, xRange.upperBound)
        guard x1 - x0 >= 4, h >= 48 else { return (0, 0) }
        var rowDiff = [Double](repeating: 0, count: h)
        var rowStruct = [Double](repeating: 0, count: h)
        let span = Double((x1 - x0) * 255)
        previous.bytes.withUnsafeBufferPointer { pB in next.bytes.withUnsafeBufferPointer { nB in
            previous.gradX.withUnsafeBufferPointer { pG in next.gradX.withUnsafeBufferPointer { nG in
                for y in 0..<h {
                    let r = y * w, pR = max(0, y - 1) * w, nR = min(h - 1, y + 1) * w
                    var dSum = 0, sSum = 0
                    for x in x0..<x1 {
                        let a = Int(pB[r + x]), b = Int(nB[r + x])
                        dSum += abs(a - b)
                        let vA = max(abs(a - Int(pB[pR + x])), abs(a - Int(pB[nR + x])))
                        let vB = max(abs(b - Int(nB[pR + x])), abs(b - Int(nB[nR + x])))
                        sSum += max(max(Int(pG[r + x]), Int(nG[r + x])), max(vA, vB))
                    }
                    rowDiff[y] = Double(dSum) / span
                    rowStruct[y] = Double(sSum) / span
                }
            }}
        }}
        let m0 = h / 4, m1 = max(m0 + 1, (h * 3) / 4)
        var cDiff = 0.0, cCnt = 0
        for y in m0..<m1 where rowStruct[y] >= 0.005 || rowDiff[y] >= 0.012 {
            cDiff += rowDiff[y]
            cCnt += 1
        }
        guard cCnt > 0, cDiff / Double(cCnt) >= 0.008 else { return (0, 0) }
        func scan(_ bottom: Bool) -> Int {
            var raw = 0, budget = 2
            for o in 0..<(h / 3) {
                let y = bottom ? h - 1 - o : o
                if rowDiff[y] <= 0.014 {
                    raw = o + 1
                } else if rowDiff[y] <= 0.032, budget > 0 {
                    budget -= 1
                    raw = o + 1
                } else {
                    break
                }
            }
            while raw > 0, rowStruct[bottom ? h - raw : raw - 1] < 0.009 { raw -= 1 }
            let range = bottom ? (h - raw)..<h : 0..<raw
            let structRows = range.reduce(0) { $0 + (rowStruct[$1] >= 0.009 ? 1 : 0) }
            return (raw >= 6 && structRows >= max(3, raw / 8)) ? raw : 0
        }
        return (scan(false), scan(true))
    }

    // MARK: - Windowed-NCC Bidirectional Multi-Band FFT & Coarse Scoring

    private static func fftBidirectionalCandidates(
        previous: GrayFrame, next: GrayFrame, xRange: Range<Int>,
        leading: Int, trailing: Int, minOverlap: Int, maxOverlap: Int, topK: Int
    ) -> (downwardOverlaps: [Int], upwardDeltas: [Int]) {
        let h = min(previous.height, next.height), activeH = h - leading - trailing
        guard activeH >= 16 else { return ([], []) }
        let xStart = max(1, xRange.lowerBound)
        let xEnd = min(min(previous.width, next.width), xRange.upperBound)
        let activeW = xEnd - xStart
        guard activeW >= 2 else { return ([], []) }

        let bands = min(6, max(1, activeW / 6))
        var n = 1
        while n < activeH * 2 { n <<= 1 }
        let half = n >> 1
        let log2n = vDSP_Length(n.trailingZeroBitCount)
        guard let fft = FFTCache.shared.setup(log2n: log2n) else { return ([], []) }

        let minD = max(1, h - maxOverlap)
        let maxD = min(activeH - 6, h - minOverlap)
        let maxU = min(activeH - max(12, activeH / 4), (activeH * 2) / 3)

        var downBandScores = [[Float]](repeating: [Float](repeating: -2, count: max(0, maxD + 1)), count: bands)
        var upBandScores = [[Float]](repeating: [Float](repeating: -2, count: max(0, maxU + 1)), count: bands)
        var validBands: [Int] = []

        var work = [Float](repeating: 0, count: n * 5)
        var prefA = [Float](repeating: 0, count: activeH + 1)
        var prefA2 = [Float](repeating: 0, count: activeH + 1)
        var prefB = [Float](repeating: 0, count: activeH + 1)
        var prefB2 = [Float](repeating: 0, count: activeH + 1)
        let invFFTScale = 1.0 / Float(4 * n)

        work.withUnsafeMutableBufferPointer { buf in
            let b = buf.baseAddress!
            let sigA = b, sigB = b + n
            let ar = b + n * 2, ai = ar + half
            let br = b + n * 3, bi = br + half
            let orp = b + n * 4, oip = orp + half
            let pw = previous.width, nw = next.width

            previous.bytes.withUnsafeBufferPointer { pB in next.bytes.withUnsafeBufferPointer { nB in
                previous.gradX.withUnsafeBufferPointer { pGX in next.gradX.withUnsafeBufferPointer { nGX in
                    previous.gradY.withUnsafeBufferPointer { pGY in next.gradY.withUnsafeBufferPointer { nGY in
                        for band in 0..<bands {
                            let bx0 = xStart + (band * activeW) / bands
                            let bx1 = xStart + ((band + 1) * activeW) / bands
                            guard bx1 > bx0 else { continue }
                            memset(sigA, 0, n * 4)
                            memset(sigB, 0, n * 4)

                            var mA: Float = 0, mB: Float = 0
                            for i in 0..<activeH {
                                let y = leading + i, rP = y * pw, rN = y * nw
                                var sa = 0, sb = 0
                                for x in bx0..<bx1 {
                                    sa += Int(pB[rP + x]) + Int(pGX[rP + x]) * 3 + Int(pGY[rP + x]) * 2
                                    sb += Int(nB[rN + x]) + Int(nGX[rN + x]) * 3 + Int(nGY[rN + x]) * 2
                                }
                                sigA[i] = Float(sa)
                                sigB[i] = Float(sb)
                                mA += sigA[i]
                                mB += sigB[i]
                            }
                            mA /= Float(activeH)
                            mB /= Float(activeH)

                            var vA: Float = 0, vB: Float = 0
                            prefA[0] = 0; prefA2[0] = 0; prefB[0] = 0; prefB2[0] = 0
                            for i in 0..<activeH {
                                let za = sigA[i] - mA
                                let zb = sigB[i] - mB
                                sigA[i] = za
                                sigB[i] = zb
                                vA += za * za
                                vB += zb * zb
                                prefA[i + 1] = prefA[i] + za
                                prefA2[i + 1] = prefA2[i] + za * za
                                prefB[i + 1] = prefB[i] + zb
                                prefB2[i + 1] = prefB2[i] + zb * zb
                            }
                            guard vA > 1e-3, vB > 1e-3 else { continue }
                            validBands.append(band)

                            var sA = DSPSplitComplex(realp: ar, imagp: ai)
                            var sB = DSPSplitComplex(realp: br, imagp: bi)
                            var sO = DSPSplitComplex(realp: orp, imagp: oip)
                            sigA.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &sA, 1, vDSP_Length(half)) }
                            sigB.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &sB, 1, vDSP_Length(half)) }
                            vDSP_fft_zrip(fft, &sA, 1, log2n, FFTDirection(kFFTDirection_Forward))
                            vDSP_fft_zrip(fft, &sB, 1, log2n, FFTDirection(kFFTDirection_Forward))
                            vDSP_zvmul(&sB, 1, &sA, 1, &sO, 1, vDSP_Length(half), -1)
                            sO.realp[0] = sA.realp[0] * sB.realp[0]
                            sO.imagp[0] = sA.imagp[0] * sB.imagp[0]
                            vDSP_fft_zrip(fft, &sO, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                            sigA.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ztoc(&sO, 1, $0, 2, vDSP_Length(half)) }

                            // Exact Windowed Pearson NCC over overlapping segment L = activeH - d
                            if minD <= maxD {
                                for d in minD...maxD {
                                    let len = activeH - d
                                    guard len >= 6 else { continue }
                                    let fL = Float(len)
                                    let sumA = prefA[activeH] - prefA[d]
                                    let sumA2 = prefA2[activeH] - prefA2[d]
                                    let sumB = prefB[len]
                                    let sumB2 = prefB2[len]
                                    let varA = sumA2 - (sumA * sumA) / fL
                                    let varB = sumB2 - (sumB * sumB) / fL
                                    guard varA > 1e-3, varB > 1e-3 else { continue }
                                    let cov = sigA[d] * invFFTScale - (sumA * sumB) / fL
                                    let ncc = max(-1, min(1, cov / sqrt(varA * varB)))
                                    downBandScores[band][d] = ncc
                                }
                            }
                            if maxU >= 2 {
                                for u in 2...maxU {
                                    let len = activeH - u
                                    guard len >= 6 else { continue }
                                    let fL = Float(len)
                                    let sumA = prefA[len]
                                    let sumA2 = prefA2[len]
                                    let sumB = prefB[activeH] - prefB[u]
                                    let sumB2 = prefB2[activeH] - prefB2[u]
                                    let varA = sumA2 - (sumA * sumA) / fL
                                    let varB = sumB2 - (sumB * sumB) / fL
                                    guard varA > 1e-3, varB > 1e-3 else { continue }
                                    let cov = sigA[n - u] * invFFTScale - (sumA * sumB) / fL
                                    let ncc = max(-1, min(1, cov / sqrt(varA * varB)))
                                    upBandScores[band][u] = ncc
                                }
                            }
                        }
                    }}
                }}
            }}
        }

        guard !validBands.isEmpty else { return ([], []) }

        // Trimmed multi-band aggregation: drop worst outlier band (immune to floating `↓` button / FAB in any band!)
        func aggregate(_ perBand: [[Float]], index: Int, overlapLen: Int) -> Float {
            var vals: [Float] = []
            vals.reserveCapacity(validBands.count)
            for b in validBands {
                let v = perBand[b][index]
                if v > -1.5 { vals.append(v) }
            }
            guard !vals.isEmpty else { return -2 }
            vals.sort()
            let dropLow = vals.count >= 4 ? 1 : 0
            var sum: Float = 0
            for i in dropLow..<vals.count { sum += vals[i] }
            let meanNCC = sum / Float(vals.count - dropLow)
            return meanNCC * pow(Float(max(6, overlapLen)) / Float(activeH), 0.14)
        }

        var downPeaks: [Int] = []
        if minD <= maxD {
            let scored = (minD...maxD)
                .map { d in (overlap: h - d, value: aggregate(downBandScores, index: d, overlapLen: activeH - d)) }
                .filter { $0.value > 0.05 }
                .sorted { $0.value > $1.value }
            downPeaks.reserveCapacity(topK)
            for item in scored where downPeaks.allSatisfy({ abs($0 - item.overlap) >= 3 }) {
                downPeaks.append(item.overlap)
                if downPeaks.count >= topK { break }
            }
        }

        var upPeaks: [Int] = []
        if maxU >= 2 {
            let scoredUp = (2...maxU)
                .map { u in (delta: u, value: aggregate(upBandScores, index: u, overlapLen: activeH - u)) }
                .filter { $0.value > 0.12 }
                .sorted { $0.value > $1.value }
            for item in scoredUp where upPeaks.allSatisfy({ abs($0 - item.delta) >= 3 }) {
                upPeaks.append(item.delta)
                if upPeaks.count >= 2 { break }
            }
        }
        return (downPeaks, upPeaks)
    }

    private static func coarseBandScore(
        previous: GrayFrame, next: GrayFrame, xRange: Range<Int>,
        prevStartY: Int, nextStartY: Int, rowCount: Int
    ) -> Double {
        let x0 = max(1, xRange.lowerBound)
        let x1 = min(min(previous.width, next.width) - 1, xRange.upperBound)
        guard rowCount > 0, prevStartY >= 0, nextStartY >= 0,
              prevStartY + rowCount <= previous.height, nextStartY + rowCount <= next.height,
              x1 > x0 else { return .greatestFiniteMagnitude }

        // Soft interior row windowing when overlap is tall so top/bottom scroll-fade gradients don't skew coarse ranking
        let fadePad = rowCount >= 48 ? min(10, rowCount / 7) : 0
        let effNextStart = nextStartY + fadePad
        let effEndY = nextStartY + rowCount - fadePad
        let delta = prevStartY - nextStartY
        let pw = previous.width, nw = next.width
        let blocks = min(8, max(1, (x1 - x0) / 6))
        var blockPix = [Int](repeating: 0, count: blocks)
        var blockEdge = [Int](repeating: 0, count: blocks)
        var blockEnergy = [Int](repeating: 0, count: blocks)
        var blockCount = [Int](repeating: 0, count: blocks)

        previous.bytes.withUnsafeBufferPointer { pB in next.bytes.withUnsafeBufferPointer { nB in
            previous.gradX.withUnsafeBufferPointer { pG in next.gradX.withUnsafeBufferPointer { nG in
                @inline(__always) func compare(_ y: Int) {
                    let py = delta + y, pR = py * pw, nR = y * nw
                    let pUp = max(0, py - 1) * pw, pDn = min(previous.height - 1, py + 1) * pw
                    let spanW = x1 - x0
                    for x in x0..<x1 {
                        let bIdx = min(blocks - 1, ((x - x0) * blocks) / spanW)
                        let b = Int(nB[nR + x])
                        let a0 = Int(pB[pR + x]), aUp = Int(pB[pUp + x]), aDn = Int(pB[pDn + x])
                        let d0 = abs(a0 - b)
                        let d1 = abs(((a0 + aUp) >> 1) - b)
                        let d2 = abs(((a0 + aDn) >> 1) - b)
                        blockPix[bIdx] += min(d0, min(d1, d2))

                        let hB = Int(nG[nR + x])
                        let hA = Int(pG[pR + x])
                        let hMid = max(Int(pG[pUp + x]), Int(pG[pDn + x]))
                        let ed = min(abs(hA - hB), abs(((hA + hMid) >> 1) - hB))
                        blockEdge[bIdx] += ed
                        blockEnergy[bIdx] += max(hA, hB)
                        blockCount[bIdx] += 1
                    }
                }
                let active = next.activeRows
                var lo = 0, hi = active.count
                while lo < hi { let m = (lo + hi) >> 1; if active[m] < effNextStart { lo = m + 1 } else { hi = m } }
                let sIdx = lo; hi = active.count
                while lo < hi { let m = (lo + hi) >> 1; if active[m] < effEndY { lo = m + 1 } else { hi = m } }
                if lo - sIdx >= 8 {
                    let step = max(1, (lo - sIdx) / 72); var i = sIdx
                    while i < lo { compare(active[i]); i += step }
                } else {
                    let effCount = max(1, effEndY - effNextStart)
                    let step = max(1, effCount / 64); var y = effNextStart
                    while y < effEndY { compare(y); y += step }
                }
            }}
        }}

        var blockScores: [Double] = []
        blockScores.reserveCapacity(blocks)
        for i in 0..<blocks where blockCount[i] > 0 {
            let pNorm = Double(blockPix[i]) / Double(blockCount[i] * 255)
            let eNorm = blockEnergy[i] > 0 ? min(1.0, Double(blockEdge[i]) / Double(blockEnergy[i])) : pNorm
            blockScores.append(pNorm * 0.35 + eNorm * 0.65)
        }
        guard !blockScores.isEmpty else { return .greatestFiniteMagnitude }
        blockScores.sort()
        let keep = blockScores.count >= 4 ? blockScores.count - 1 : blockScores.count
        var sum = 0.0
        for i in 0..<keep { sum += blockScores[i] }
        return sum / Double(keep)
    }

    private static func edgeAwareSearch(
        previous: GrayFrame, next: GrayFrame, xRange: Range<Int>,
        detectedLeading: Int, detectedTrailing: Int
    ) -> (rows: Int, score: Double, leading: Int, trailing: Int)? {
        let h = min(previous.height, next.height)
        let maxOv = max(max(12, h / 16), h - 4)
        let minComp = max(20, h / 12)
        let maxInset = min(h / 3, max(0, maxOv - minComp))
        guard maxInset >= 4 else { return nil }
        let step = max(2, h / 16)
        let oneSided = Array(stride(from: step, through: maxInset, by: step))
        let cL = min(maxInset, max(0, detectedLeading)), cT = min(maxInset, max(0, detectedTrailing))
        let profiles: [(Int, Int)] =
            (cL >= 4 && cT >= 4 && cL + cT <= maxOv - minComp) ? [(cL, cT)] :
            cT >= 4 ? [(0, cT)] + oneSided.filter { $0 + cT <= maxOv - minComp }.map { ($0, cT) } :
            cL >= 4 ? [(cL, 0)] + oneSided.filter { abs($0 - cL) >= step }.map { ($0, 0) } :
            oneSided.map { ($0, 0) }

        var best: (rows: Int, score: Double, leading: Int, trailing: Int)?
        for (idx, (l, t)) in profiles.enumerated() {
            let minOv = max(max(12, h / 16), l + t + max(12, min(24, h / 12)))
            guard minOv <= maxOv else { continue }
            let fft = fftBidirectionalCandidates(
                previous: previous, next: next, xRange: xRange,
                leading: l, trailing: t, minOverlap: minOv, maxOverlap: maxOv, topK: 6
            )
            var bestR = minOv, bestS = Double.greatestFiniteMagnitude
            var seen = Set<Int>()
            func eval(_ ov: Int) {
                guard ov >= minOv, ov <= maxOv, seen.insert(ov).inserted else { return }
                let s = coarseBandScore(
                    previous: previous, next: next, xRange: xRange,
                    prevStartY: h - ov + l, nextStartY: l, rowCount: ov - l - t
                )
                if s < bestS { bestS = s; bestR = ov }
            }
            for c in fft.downwardOverlaps { eval(c - 1); eval(c); eval(c + 1) }
            if bestS >= 0.14 { var ov = minOv; while ov <= maxOv { eval(ov); ov += max(1, h / 32) } }
            for d in -2...2 { eval(bestR + d) }
            let unv = max(0, l - cL) + max(0, t - cT)
            let ver = l + t - unv
            let uncov = max(0, cL - l) + max(0, cT - t)
            let score = bestS + (Double(unv) * 0.008 + Double(ver) * 0.0015 + Double(uncov) * 0.006) / Double(h)
            if score < (best?.score ?? .greatestFiniteMagnitude) { best = (bestR, score, l, t) }
            if idx == 0, (cL >= 4 || cT >= 4), bestS < 0.06 { break }
        }
        return best
    }

    // MARK: - Restored Apple Vision Multi-Band Registration Fallback Oracle

    private static func visionFallbackCandidates(
        previous: CGImage, next: CGImage,
        xRange: Range<Int>, leadPx: Int, trailPx: Int
    ) -> [(overlap: Int, confidence: Float, source: FrameAlignment.Source)] {
        let frameH = previous.height
        let cropX = max(0, xRange.lowerBound)
        let cropW = min(previous.width - cropX, xRange.upperBound - xRange.lowerBound)
        let cropY = max(0, leadPx)
        let cropH = frameH - cropY - max(0, trailPx)
        guard cropW >= 48, cropH >= 64 else { return [] }

        let activeRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
        guard let prevActive = previous.cropping(to: activeRect),
              let nextActive = next.cropping(to: activeRect) else { return [] }

        let maxAnalysisW = 720
        let aW = min(maxAnalysisW, cropW)
        let scale = CGFloat(aW) / CGFloat(cropW)
        let aH = max(1, Int((CGFloat(cropH) * scale).rounded()))
        guard scale > 0,
              let prevScaled = PixelOps.resizedRGBA(prevActive, width: aW, height: aH),
              let nextScaled = PixelOps.resizedRGBA(nextActive, width: aW, height: aH) else { return [] }

        struct Obs { let ty: CGFloat; let conf: Float }
        func register(_ cur: CGImage, _ tgt: CGImage) -> Obs? {
            let req = VNTranslationalImageRegistrationRequest(targetedCGImage: tgt)
            let handler = VNImageRequestHandler(cgImage: cur, options: [:])
            try? handler.perform([req])
            guard let obs = req.results?.first as? VNImageTranslationAlignmentObservation else { return nil }
            let tx = obs.alignmentTransform.tx, ty = obs.alignmentTransform.ty
            guard abs(tx) <= 5, ty > 0.5, ty <= CGFloat(aH) * 0.95, obs.confidence >= 0.25 else { return nil }
            return Obs(ty: ty, conf: obs.confidence)
        }

        var results: [(overlap: Int, confidence: Float, source: FrameAlignment.Source)] = []
        let bandCount = 4
        let bandH = min(aH, max(64, aH / 3))
        let maxBandY = max(0, aH - bandH)
        if maxBandY > 0 {
            var bandObs: [Obs] = []
            for idx in 0..<bandCount {
                let by = Int((CGFloat(maxBandY) * CGFloat(idx) / CGFloat(bandCount - 1)).rounded())
                let r = CGRect(x: 0, y: by, width: aW, height: bandH)
                if let pB = prevScaled.cropping(to: r), let nB = nextScaled.cropping(to: r), let o = register(nB, pB) {
                    bandObs.append(o)
                }
            }
            if let bestCluster = bandObs.map({ c in bandObs.filter { abs($0.ty - c.ty) <= 4 } }).max(by: { $0.count < $1.count }),
               bestCluster.count >= 2 {
                let meanTy = bestCluster.reduce(CGFloat(0)) { $0 + $1.ty } / CGFloat(bestCluster.count)
                let meanConf = bestCluster.reduce(Float(0)) { $0 + $1.conf } / Float(bestCluster.count)
                let deltaPx = Int((meanTy / scale).rounded())
                if deltaPx >= 1, deltaPx < frameH {
                    results.append((frameH - deltaPx, meanConf, .visionBands))
                }
            }
        }

        if let full = register(nextScaled, prevScaled) {
            let deltaPx = Int((full.ty / scale).rounded())
            if deltaPx >= 1, deltaPx < frameH,
               !results.contains(where: { abs($0.overlap - (frameH - deltaPx)) <= 4 }) {
                results.append((frameH - deltaPx, full.conf, .visionFullFrame))
            }
        }
        return results
    }

    // MARK: - Native 1:1 Pixel Refinement & Stationary-Overlay-Immune Seam Verification

    private static func buildUnifiedNativeAnchorRows(
        sample: GrayFrame, frameHeight: Int, minY: Int, maxY: Int, targetRows: Int
    ) -> [Int] {
        guard maxY > minY else { return [] }
        let span = maxY - minY
        if span <= targetRows { return Array(minY..<maxY) }

        let sH = sample.height
        let strataCount = min(12, max(4, span / 48))
        let perStratum = max(4, targetRows / strataCount)
        var chosen: [Int] = []
        chosen.reserveCapacity(targetRows + strataCount)

        for stratum in 0..<strataCount {
            let loY = minY + (stratum * span) / strataCount
            let hiY = minY + ((stratum + 1) * span) / strataCount
            guard hiY > loY else { continue }
            let sMin = max(0, (loY * sH) / frameHeight)
            let sMax = min(sH, (hiY * sH + frameHeight - 1) / frameHeight)
            var rich: [Int] = []
            if sMax > sMin {
                let maxE = (sMin..<sMax).reduce(0) { max($0, sample.rowEnergy[$1]) }
                let thresh = max(8, maxE / 6)
                for sy in sMin..<sMax where sample.rowEnergy[sy] >= thresh {
                    let ny = min(hiY - 1, max(loY, (sy * frameHeight + frameHeight / 2) / sH))
                    rich.append(ny)
                }
            }
            if !rich.isEmpty {
                let step = max(1, rich.count / perStratum)
                var i = 0, added = 0
                while i < rich.count && added < perStratum {
                    if chosen.last != rich[i] { chosen.append(rich[i]); added += 1 }
                    i += step
                }
            } else {
                let step = max(1, (hiY - loY) / max(1, perStratum / 2))
                var ny = loY
                while ny < hiY {
                    if chosen.last != ny { chosen.append(ny) }
                    ny += step
                }
            }
        }
        return chosen
    }

    private static func selectNativeAnchorRows(
        sample: GrayFrame, frameHeight: Int, minY: Int, maxY: Int, maxRows: Int
    ) -> [Int] {
        buildUnifiedNativeAnchorRows(sample: sample, frameHeight: frameHeight, minY: minY, maxY: maxY, targetRows: maxRows)
    }

    private struct NativeEval {
        let fgScore, trimmedMaxFg, fullScore, combined: Double
        let fgCount, richRows, verticalBands, verticalSpan, phaseIdx: Int
    }

    /// Evaluates vertical shift `prevY = nextY + delta + phase` at 1:1 native pixel resolution across subpixel phases
    /// (`phaseMode`: `halfStepTwoPhase` scans `{0, +0.5}`, `allFivePhases` sweeps `{-0.5, -0.25, 0, +0.25, +0.5}`,
    /// or `fixed(idx)` evaluates a single phase), weighting foreground residuals by gradient magnitude.
    private enum PhaseScanMode {
        case halfStepTwoPhase
        case allFivePhases
        case fixed(Int)
    }

    private static func evaluateNativeShift(
        delta: Int, previous: PixelOps.NativeView, next: PixelOps.NativeView,
        nextRows: [Int], xRange: Range<Int>, phaseMode: PhaseScanMode = .allFivePhases, sampleColsLimit: Int = 144
    ) -> NativeEval {
        let w = xRange.upperBound - xRange.lowerBound
        guard w >= 8, !nextRows.isEmpty else {
            return NativeEval(fgScore: 1, trimmedMaxFg: 1, fullScore: 1, combined: 1, fgCount: 0, richRows: 0, verticalBands: 0, verticalSpan: 0, phaseIdx: 2)
        }
        let sampleCols = min(w, sampleColsLimit)
        let colBlocks = min(8, max(1, sampleCols / 12))
        let rowBands = nextRows.count >= 6 ? 3 : (nextRows.count >= 2 ? 2 : 1)
        let totalCells = colBlocks * rowBands
        let checkStationaryMask = abs(delta) >= 6

        let phaseIndices: [Int] = switch phaseMode {
        case .halfStepTwoPhase: [2, 4]
        case .allFivePhases: [0, 1, 2, 3, 4]
        case let .fixed(idx): [idx]
        }
        let phaseCount = phaseIndices.count

        var bFullErr = [Int](repeating: 0, count: phaseCount * totalCells)
        var bFgErr = [Int](repeating: 0, count: phaseCount * totalCells)
        var bFullCnt = [Int](repeating: 0, count: totalCells)
        var bFgCnt = [Int](repeating: 0, count: totalCells)
        var pWeightedFgErr = [Int](repeating: 0, count: phaseCount)
        var totalFgWeight = 0

        var bandHasFg = [Bool](repeating: false, count: rowBands)
        var richRowCount = 0
        var firstRichY = Int.max
        var lastRichY = -1

        let pPtr = previous.ptr, nPtr = next.ptr
        let pBPR = previous.bytesPerRow, nBPR = next.bytesPerRow
        let pR = previous.rO, pG = previous.gO, pB = previous.bO
        let nR = next.rO, nG = next.gO, nB = next.bO
        let maxX = min(previous.width, next.width) - 1
        let rowCount = nextRows.count

        for (rIdx, ny) in nextRows.enumerated() {
            let py = ny + delta
            guard py >= 0, py < previous.height, ny >= 0, ny < next.height else { continue }
            let rBand = (rIdx * rowBands) / rowCount
            let bandBase = rBand * colBlocks
            var rowFgHit = 0
            let pRow = py * pBPR, nRow = ny * nBPR
            let pUp1 = max(0, py - 1) * pBPR, pDn1 = min(previous.height - 1, py + 1) * pBPR
            let pUpRow = max(0, py - 2) * pBPR, pDnRow = min(previous.height - 1, py + 2) * pBPR
            let nUpRow = max(0, ny - 2) * nBPR, nDnRow = min(next.height - 1, ny + 2) * nBPR
            let pZeroRow = ny * pBPR
            let pZeroUp = max(0, ny - 2) * pBPR, pZeroDn = min(previous.height - 1, ny + 2) * pBPR
            let nPrevPosRow = py * nBPR
            let nPrevPosUp = max(0, py - 2) * nBPR, nPrevPosDn = min(next.height - 1, py + 2) * nBPR

            for c in 0..<sampleCols {
                let x = xRange.lowerBound + (c * w) / sampleCols
                let cellIdx = bandBase + (c * colBlocks) / sampleCols
                let pi = pRow + x * 4, ni = nRow + x * 4

                let nr = Int(nPtr[ni + nR]), ng = Int(nPtr[ni + nG]), nb = Int(nPtr[ni + nB])
                let pr0 = Int(pPtr[pi + pR]), pg0 = Int(pPtr[pi + pG]), pb0 = Int(pPtr[pi + pB])
                let nr4 = nr << 2, ng4 = ng << 2, nb4 = nb << 2
                let d0 = abs((pr0 << 2) - nr4) + abs((pg0 << 2) - ng4) + abs((pb0 << 2) - nb4)

                let xl = max(0, x - 2), xr = min(maxX, x + 2)
                let nGrad = abs(ng - Int(nPtr[nRow + xl * 4 + nG])) + abs(ng - Int(nPtr[nRow + xr * 4 + nG]))
                    + abs(ng - Int(nPtr[nUpRow + x * 4 + nG])) + abs(ng - Int(nPtr[nDnRow + x * 4 + nG]))
                let pGrad = abs(pg0 - Int(pPtr[pRow + xl * 4 + pG])) + abs(pg0 - Int(pPtr[pRow + xr * 4 + pG]))
                    + abs(pg0 - Int(pPtr[pUpRow + x * 4 + pG])) + abs(pg0 - Int(pPtr[pDnRow + x * 4 + pG]))

                if checkStationaryMask, d0 >= 168 {
                    var masked = false
                    if nGrad >= 20 {
                        let pzi = pZeroRow + x * 4
                        let zDiff = abs(Int(pPtr[pzi + pR]) - nr) + abs(Int(pPtr[pzi + pG]) - ng) + abs(Int(pPtr[pzi + pB]) - nb)
                        if zDiff <= 14 {
                            let pzLum = Int(pPtr[pzi + pG])
                            let pzGrad = abs(pzLum - Int(pPtr[pZeroRow + xl * 4 + pG])) + abs(pzLum - Int(pPtr[pZeroRow + xr * 4 + pG]))
                                + abs(pzLum - Int(pPtr[pZeroUp + x * 4 + pG])) + abs(pzLum - Int(pPtr[pZeroDn + x * 4 + pG]))
                            if pzGrad >= 20 { masked = true }
                        }
                    }
                    if !masked, pGrad >= 20, py < next.height {
                        let nzi = nPrevPosRow + x * 4
                        let zDiff = abs(Int(nPtr[nzi + nR]) - pr0) + abs(Int(nPtr[nzi + nG]) - pg0) + abs(Int(nPtr[nzi + nB]) - pb0)
                        if zDiff <= 14 {
                            let nzLum = Int(nPtr[nzi + nG])
                            let nzGrad = abs(nzLum - Int(nPtr[nPrevPosRow + xl * 4 + nG])) + abs(nzLum - Int(nPtr[nPrevPosRow + xr * 4 + nG]))
                                + abs(nzLum - Int(nPtr[nPrevPosUp + x * 4 + nG])) + abs(nzLum - Int(nPtr[nPrevPosDn + x * 4 + nG]))
                            if nzGrad >= 20 { masked = true }
                        }
                    }
                    if masked { continue }
                }

                bFullCnt[cellIdx] += 1
                let maxGrad = max(nGrad, pGrad)
                let isFg = maxGrad >= 16
                let fgWeight = isFg ? min(128, max(16, maxGrad)) : 0
                if isFg {
                    bFgCnt[cellIdx] += 1
                    rowFgHit += 1
                    totalFgWeight += fgWeight
                    bandHasFg[rBand] = true
                    if ny < firstRichY { firstRichY = ny }
                    if ny > lastRichY { lastRichY = ny }
                }

                switch phaseMode {
                case .halfStepTwoPhase:
                    let prD = Int(pPtr[pDn1 + x * 4 + pR]), pgD = Int(pPtr[pDn1 + x * 4 + pG]), pbD = Int(pPtr[pDn1 + x * 4 + pB])
                    let d4 = abs(((pr0 + prD) << 1) - nr4) + abs(((pg0 + pgD) << 1) - ng4) + abs(((pb0 + pbD) << 1) - nb4)
                    bFullErr[cellIdx] += d0
                    bFullErr[totalCells + cellIdx] += d4
                    if isFg {
                        bFgErr[cellIdx] += d0
                        bFgErr[totalCells + cellIdx] += d4
                        pWeightedFgErr[0] += fgWeight * d0
                        pWeightedFgErr[1] += fgWeight * d4
                    }
                case let .fixed(pIdx):
                    let df: Int
                    switch pIdx {
                    case 0:
                        let prU = Int(pPtr[pUp1 + x * 4 + pR]), pgU = Int(pPtr[pUp1 + x * 4 + pG]), pbU = Int(pPtr[pUp1 + x * 4 + pB])
                        df = abs(((prU + pr0) << 1) - nr4) + abs(((pgU + pg0) << 1) - ng4) + abs(((pbU + pb0) << 1) - nb4)
                    case 1:
                        let prU = Int(pPtr[pUp1 + x * 4 + pR]), pgU = Int(pPtr[pUp1 + x * 4 + pG]), pbU = Int(pPtr[pUp1 + x * 4 + pB])
                        df = abs((prU + pr0 * 3) - nr4) + abs((pgU + pg0 * 3) - ng4) + abs((pbU + pb0 * 3) - nb4)
                    case 2:
                        df = d0
                    case 3:
                        let prD = Int(pPtr[pDn1 + x * 4 + pR]), pgD = Int(pPtr[pDn1 + x * 4 + pG]), pbD = Int(pPtr[pDn1 + x * 4 + pB])
                        df = abs((pr0 * 3 + prD) - nr4) + abs((pg0 * 3 + pgD) - ng4) + abs((pb0 * 3 + pbD) - nb4)
                    default:
                        let prD = Int(pPtr[pDn1 + x * 4 + pR]), pgD = Int(pPtr[pDn1 + x * 4 + pG]), pbD = Int(pPtr[pDn1 + x * 4 + pB])
                        df = abs(((pr0 + prD) << 1) - nr4) + abs(((pg0 + pgD) << 1) - ng4) + abs(((pb0 + pbD) << 1) - nb4)
                    }
                    bFullErr[cellIdx] += df
                    if isFg {
                        bFgErr[cellIdx] += df
                        pWeightedFgErr[0] += fgWeight * df
                    }
                case .allFivePhases:
                    let prU = Int(pPtr[pUp1 + x * 4 + pR]), pgU = Int(pPtr[pUp1 + x * 4 + pG]), pbU = Int(pPtr[pUp1 + x * 4 + pB])
                    let prD = Int(pPtr[pDn1 + x * 4 + pR]), pgD = Int(pPtr[pDn1 + x * 4 + pG]), pbD = Int(pPtr[pDn1 + x * 4 + pB])
                    let diffs = (
                        abs(((prU + pr0) << 1) - nr4) + abs(((pgU + pg0) << 1) - ng4) + abs(((pbU + pb0) << 1) - nb4),
                        abs((prU + pr0 * 3) - nr4) + abs((pgU + pg0 * 3) - ng4) + abs((pbU + pb0 * 3) - nb4),
                        d0,
                        abs((pr0 * 3 + prD) - nr4) + abs((pg0 * 3 + pgD) - ng4) + abs((pb0 * 3 + pbD) - nb4),
                        abs(((pr0 + prD) << 1) - nr4) + abs(((pg0 + pgD) << 1) - ng4) + abs(((pb0 + pbD) << 1) - nb4)
                    )
                    bFullErr[cellIdx] += diffs.0
                    bFullErr[totalCells + cellIdx] += diffs.1
                    bFullErr[2 * totalCells + cellIdx] += diffs.2
                    bFullErr[3 * totalCells + cellIdx] += diffs.3
                    bFullErr[4 * totalCells + cellIdx] += diffs.4
                    if isFg {
                        bFgErr[cellIdx] += diffs.0; pWeightedFgErr[0] += fgWeight * diffs.0
                        bFgErr[totalCells + cellIdx] += diffs.1; pWeightedFgErr[1] += fgWeight * diffs.1
                        bFgErr[2 * totalCells + cellIdx] += diffs.2; pWeightedFgErr[2] += fgWeight * diffs.2
                        bFgErr[3 * totalCells + cellIdx] += diffs.3; pWeightedFgErr[3] += fgWeight * diffs.3
                        bFgErr[4 * totalCells + cellIdx] += diffs.4; pWeightedFgErr[4] += fgWeight * diffs.4
                    }
                }
            }
            if rowFgHit >= 2 { richRowCount += 1 }
        }

        let bandsCovered = bandHasFg.reduce(0) { $0 + ($1 ? 1 : 0) }
        let span = lastRichY >= firstRichY ? (lastRichY - firstRichY) : 0
        let totalFg = bFgCnt.reduce(0, +)
        guard bFullCnt.contains(where: { $0 > 0 }) else {
            return NativeEval(fgScore: 1, trimmedMaxFg: 1, fullScore: 1, combined: 1, fgCount: 0, richRows: 0, verticalBands: 0, verticalSpan: 0, phaseIdx: 2)
        }

        let minFgPerCell = rowBands == 3 ? 2 : 4
        var bestResult = NativeEval(fgScore: 1, trimmedMaxFg: 1, fullScore: 1, combined: .greatestFiniteMagnitude, fgCount: totalFg, richRows: richRowCount, verticalBands: bandsCovered, verticalSpan: span, phaseIdx: phaseIndices[0])

        for pSlot in 0..<phaseCount {
            let cellOffset = pSlot * totalCells
            var fullScores: [Double] = []
            var fgScores: [Double] = []
            fullScores.reserveCapacity(totalCells)
            fgScores.reserveCapacity(totalCells)
            for i in 0..<totalCells {
                if bFullCnt[i] > 0 {
                    fullScores.append(Double(bFullErr[cellOffset + i]) / Double(bFullCnt[i] * 3060))
                }
                if bFgCnt[i] >= minFgPerCell {
                    fgScores.append(Double(bFgErr[cellOffset + i]) / Double(bFgCnt[i] * 3060))
                }
            }
            guard !fullScores.isEmpty else { continue }
            let fullAvg = fullScores.reduce(0, +) / Double(fullScores.count)

            let fgCellAvg: Double
            let trimmedMaxFg: Double
            if !fgScores.isEmpty {
                fgScores.sort()
                let dropFg = (rowBands == 3 && fgScores.count >= 20) ? 1 : 0
                let keepFg = fgScores.count - dropFg
                fgCellAvg = fgScores[0..<keepFg].reduce(0, +) / Double(keepFg)
                trimmedMaxFg = fgScores[keepFg - 1]
            } else {
                fgCellAvg = 1.0
                trimmedMaxFg = 1.0
            }

            let weightedFg = totalFgWeight > 0 ? (Double(pWeightedFgErr[pSlot]) / Double(totalFgWeight * 3060)) : 1.0
            let fgCombined = weightedFg * 0.60 + fgCellAvg * 0.40
            let combined = fgCombined * 0.72 + fullAvg * 0.28
            if combined < bestResult.combined {
                bestResult = NativeEval(
                    fgScore: fgCombined,
                    trimmedMaxFg: trimmedMaxFg,
                    fullScore: fullAvg,
                    combined: combined,
                    fgCount: totalFg,
                    richRows: richRowCount,
                    verticalBands: bandsCovered,
                    verticalSpan: span,
                    phaseIdx: phaseIndices[pSlot]
                )
            }
        }
        return bestResult
    }

    private static func refineAndVerifyNative(
        coarseOverlap: Int, radius: Int, previous: PixelOps.NativeView?, next: PixelOps.NativeView?,
        globalAnchors: [Int], xRange: Range<Int>, leadPx: Int, trailPx: Int
    ) -> (overlap: Int, fgScore: Double, trimmedMaxFg: Double, fullScore: Double, combined: Double, fgCount: Int, richRows: Int, verticalBands: Int, verticalSpan: Int, phaseIdx: Int, usedAnchors: [Int])? {
        guard let previous, let next else { return nil }
        let frameH = min(previous.height, next.height)
        let lower = max(max(12, leadPx + trailPx + 12), coarseOverlap - radius)
        let upper = min(frameH - 1, coarseOverlap + radius)
        guard lower <= upper else { return nil }

        let validNextEnd = lower - trailPx
        guard validNextEnd - leadPx >= 12 else { return nil }

        let rawSpan = validNextEnd - leadPx
        var anchorRows: [Int]
        if rawSpan >= 260 {
            let fadeTop = min(60, rawSpan / 10)
            let fadeBot = min(76, rawSpan / 8)
            let interior = globalAnchors.filter { $0 >= leadPx + fadeTop && $0 < validNextEnd - fadeBot }
            anchorRows = interior.count >= 20 ? interior : globalAnchors.filter { $0 >= leadPx && $0 < validNextEnd }
        } else {
            anchorRows = globalAnchors.filter { $0 >= leadPx && $0 < validNextEnd }
            if anchorRows.count < 12, rawSpan >= 20 {
                let denseLo = leadPx + min(4, rawSpan / 6)
                let denseHi = validNextEnd - min(4, rawSpan / 6)
                let step = max(2, (denseHi - denseLo) / 14)
                var merged = Set(anchorRows)
                var ry = denseLo
                while ry < denseHi {
                    merged.insert(ry)
                    ry += step
                }
                anchorRows = merged.sorted()
            }
        }
        guard !anchorRows.isEmpty else { return nil }

        // Stage 1: locate best integer basin on strided anchor rows & lighter columns (~4x faster),
        // Stage 2: polish `[bestOv - 1 ... bestOv + 1]` on ALL unified `anchorRows` & 5 quarter phases so scores are 100% comparable!
        let coarseRows: [Int]
        if anchorRows.count > 32 {
            coarseRows = stride(from: 0, to: anchorRows.count, by: 2).map { anchorRows[$0] }
        } else {
            coarseRows = anchorRows
        }
        var bestOv = coarseOverlap
        var bestCoarseComb = Double.greatestFiniteMagnitude
        for cand in lower...upper {
            let delta = frameH - cand
            let ev = evaluateNativeShift(
                delta: delta, previous: previous, next: next,
                nextRows: coarseRows, xRange: xRange, phaseMode: .halfStepTwoPhase, sampleColsLimit: 72
            )
            if ev.combined < bestCoarseComb { bestCoarseComb = ev.combined; bestOv = cand }
        }
        guard bestCoarseComb.isFinite else { return nil }

        let polishCenter = bestOv
        var bestEval = NativeEval(fgScore: 1, trimmedMaxFg: 1, fullScore: 1, combined: .greatestFiniteMagnitude, fgCount: 0, richRows: 0, verticalBands: 0, verticalSpan: 0, phaseIdx: 2)
        var bestPolishRank = Double.greatestFiniteMagnitude
        for cand in max(lower, polishCenter - 1)...min(upper, polishCenter + 1) {
            let delta = frameH - cand
            let ev = evaluateNativeShift(
                delta: delta, previous: previous, next: next,
                nextRows: anchorRows, xRange: xRange, phaseMode: .allFivePhases, sampleColsLimit: 104
            )
            let rank = ev.combined + Double(abs(ev.phaseIdx - 2)) * 1e-6
            if rank < bestPolishRank {
                bestPolishRank = rank
                bestEval = ev
                bestOv = cand
            }
        }
        guard bestEval.combined.isFinite else { return nil }
        // Apply unbiased round-to-even when optimal subpixel phase lands cleanly on a half-pixel midpoint (+/-0.5).
        let roundedOv: Int
        if abs(bestEval.phaseIdx - 2) == 2 {
            let subpixelDelta = Double(frameH - bestOv) + (Double(bestEval.phaseIdx) - 2.0) * 0.25
            let evenOv = frameH - Int(subpixelDelta.rounded(.toNearestOrEven))
            roundedOv = (evenOv >= lower && evenOv <= upper) ? evenOv : bestOv
        } else {
            roundedOv = bestOv
        }
        return (roundedOv, bestEval.fgScore, bestEval.trimmedMaxFg, bestEval.fullScore, bestEval.combined, bestEval.fgCount, bestEval.richRows, bestEval.verticalBands, bestEval.verticalSpan, bestEval.phaseIdx, anchorRows)
    }

    private static func computePeakUniqueness(
        bestOverlap: Int,
        bestCombined: Double,
        bestRank: Double,
        bestPhaseIdx: Int,
        bestFgCount: Int,
        isShortOverlap: Bool,
        leadPx: Int,
        trailPx: Int,
        anchorRows: [Int],
        otherCandidates: [(overlap: Int, fgCount: Int, rankScore: Double)],
        previous: PixelOps.NativeView?,
        next: PixelOps.NativeView?,
        xRange: Range<Int>
    ) -> (ratio: Double, psr: Double) {
        guard let previous, let next, !anchorRows.isEmpty else { return (1.0, 0.0) }
        let frameH = min(previous.height, next.height)
        let minValidOv = max(12, leadPx + trailPx + 12)
        var localScores: [Double] = []
        localScores.reserveCapacity(8)
        for offset in [-12, -9, -6, -4, 4, 6, 9, 12] {
            let testOv = bestOverlap + offset
            guard testOv >= minValidOv, testOv < frameH else { continue }
            let ev = evaluateNativeShift(
                delta: frameH - testOv,
                previous: previous,
                next: next,
                nextRows: anchorRows,
                xRange: xRange,
                phaseMode: .fixed(bestPhaseIdx),
                sampleColsLimit: 96
            )
            localScores.append(ev.combined)
        }
        guard !localScores.isEmpty else { return (1.0, 0.0) }

        let minLocal = localScores.min() ?? 1.0
        let localMean = localScores.reduce(0, +) / Double(localScores.count)
        let localVar = localScores.reduce(0.0) { $0 + ($1 - localMean) * ($1 - localMean) } / Double(localScores.count)
        let psr = (localMean - bestCombined) / max(0.005, sqrt(localVar))

        let localRatio = minLocal / max(0.007, bestCombined)
        let minOtherRank = otherCandidates
            .filter { cand in
                guard abs(cand.overlap - bestOverlap) >= 6 else { return false }
                if isShortOverlap { return true }
                return cand.overlap >= min((bestOverlap * 2) / 3, frameH / 4) || cand.fgCount * 2 >= bestFgCount
            }
            .map(\.rankScore)
            .min() ?? 1.0
        let candRatio = minOtherRank / max(0.007, bestRank)
        return (min(localRatio, candRatio), psr)
    }

    private static func verifyNativeUpward(
        upDeltaPx: Int, radius: Int, previous: PixelOps.NativeView?, next: PixelOps.NativeView?,
        nextSample: GrayFrame, xRange: Range<Int>, leadPx: Int, trailPx: Int
    ) -> (delta: Int, score: Double) {
        guard let previous, let next else { return (upDeltaPx, .greatestFiniteMagnitude) }
        let frameH = min(previous.height, next.height)
        let lower = max(2, upDeltaPx - radius), upper = min(frameH - leadPx - trailPx - 16, upDeltaPx + radius)
        guard lower <= upper else { return (upDeltaPx, .greatestFiniteMagnitude) }
        let validNextStart = leadPx + upper
        let validNextEnd = frameH - trailPx
        guard validNextEnd - validNextStart >= 16 else { return (upDeltaPx, .greatestFiniteMagnitude) }
        let anchorRows = selectNativeAnchorRows(sample: nextSample, frameHeight: frameH, minY: validNextStart, maxY: validNextEnd, maxRows: 36)
        var bestU = upDeltaPx, bestScore = Double.greatestFiniteMagnitude
        for u in lower...upper {
            let ev = evaluateNativeShift(delta: -u, previous: previous, next: next, nextRows: anchorRows, xRange: xRange, phaseMode: .halfStepTwoPhase)
            if ev.fgCount >= 20, ev.fgScore < 0.055, ev.trimmedMaxFg < 0.10, ev.fullScore < 0.035, ev.combined < 0.048, ev.combined < bestScore {
                bestScore = ev.combined
                bestU = u
            }
        }
        return (bestU, bestScore)
    }

    // MARK: - 1:1 Native Sticky Header & Sticky Footer Boundary Verification

    private static func exactStickyHeaderTrimNative(
        hintTrim: Int, scrollDelta: Int, previous: PixelOps.NativeView?, next: PixelOps.NativeView?, xRange: Range<Int>
    ) -> Int {
        guard hintTrim >= 12, let previous, let next else { return 0 }
        let frameH = min(previous.height, next.height)
        let w = xRange.upperBound - xRange.lowerBound
        guard frameH >= 48, w >= 16 else { return 0 }

        let maxScan = min(frameH / 3, max(hintTrim + 24, frameH / 4))
        let cols = min(w, 96)
        let pPtr = previous.ptr, nPtr = next.ptr
        let pBPR = previous.bytesPerRow, nBPR = next.bytesPerRow
        let pR = previous.rO, pG = previous.gO, pB = previous.bO
        let nR = next.rO, nG = next.gO, nB = next.bO

        var raw = 0, missBudget = 2
        for y in 0..<maxScan {
            let pRow = y * pBPR, nRow = y * nBPR
            var diffSum = 0
            for c in 0..<cols {
                let x = xRange.lowerBound + (c * w) / cols
                let pi = pRow + x * 4, ni = nRow + x * 4
                diffSum += abs(Int(pPtr[pi + pR]) - Int(nPtr[ni + nR]))
                    + abs(Int(pPtr[pi + pG]) - Int(nPtr[ni + nG]))
                    + abs(Int(pPtr[pi + pB]) - Int(nPtr[ni + nB]))
            }
            let rowMAE = Double(diffSum) / Double(cols * 765)
            if rowMAE <= 0.012 {
                raw = y + 1
            } else if rowMAE <= 0.030, missBudget > 0 {
                missBudget -= 1
                raw = y + 1
            } else {
                break
            }
        }
        guard raw >= 12 else { return 0 }

        var exact = raw
        while exact > 0 {
            let y = exact - 1
            let nRow = y * nBPR
            let nDn = min(frameH - 1, y + 1) * nBPR
            var gradSum = 0
            for c in 1..<cols {
                let x = xRange.lowerBound + (c * w) / cols
                let xl = xRange.lowerBound + ((c - 1) * w) / cols
                let lum = Int(nPtr[nRow + x * 4 + nG])
                gradSum += abs(lum - Int(nPtr[nRow + xl * 4 + nG])) + abs(lum - Int(nPtr[nDn + x * 4 + nG]))
            }
            if Double(gradSum) / Double(max(1, cols - 1) * 510) >= 0.008 { break }
            exact -= 1
        }
        guard exact >= 12 else { return 0 }

        let step = max(1, exact / 24)
        let headerRows = Array(stride(from: 0, to: exact, by: step))
        let statEval = evaluateNativeShift(delta: 0, previous: previous, next: next, nextRows: headerRows, xRange: xRange, phaseMode: .fixed(2))
        guard statEval.fgCount >= 16, statEval.fullScore < 0.022, statEval.fgScore < 0.055 else { return 0 }

        let scrolledRows = headerRows.filter { $0 + scrollDelta < frameH }
        if scrolledRows.count >= 4 {
            let scrolledEval = evaluateNativeShift(delta: scrollDelta, previous: previous, next: next, nextRows: scrolledRows, xRange: xRange, phaseMode: .halfStepTwoPhase)
            if scrolledEval.fullScore < 0.025 && scrolledEval.fgScore < 0.06 { return 0 }
        }
        return exact
    }

    private static func exactStickyFooterTrimNative(
        hintTrim: Int, scrollDelta: Int, previous: PixelOps.NativeView?, next: PixelOps.NativeView?, xRange: Range<Int>
    ) -> Int {
        guard hintTrim >= 12, let previous, let next else { return 0 }
        let frameH = min(previous.height, next.height)
        let w = xRange.upperBound - xRange.lowerBound
        guard frameH >= 48, w >= 16 else { return 0 }

        let maxScan = min(frameH / 3, max(hintTrim + 24, frameH / 4))
        let cols = min(w, 96)
        let pPtr = previous.ptr, nPtr = next.ptr
        let pBPR = previous.bytesPerRow, nBPR = next.bytesPerRow
        let pR = previous.rO, pG = previous.gO, pB = previous.bO
        let nR = next.rO, nG = next.gO, nB = next.bO

        var raw = 0, missBudget = 2
        for o in 0..<maxScan {
            let y = frameH - 1 - o
            let pRow = y * pBPR, nRow = y * nBPR
            var diffSum = 0
            for c in 0..<cols {
                let x = xRange.lowerBound + (c * w) / cols
                let pi = pRow + x * 4, ni = nRow + x * 4
                diffSum += abs(Int(pPtr[pi + pR]) - Int(nPtr[ni + nR]))
                    + abs(Int(pPtr[pi + pG]) - Int(nPtr[ni + nG]))
                    + abs(Int(pPtr[pi + pB]) - Int(nPtr[ni + nB]))
            }
            let rowMAE = Double(diffSum) / Double(cols * 765)
            if rowMAE <= 0.012 {
                raw = o + 1
            } else if rowMAE <= 0.030, missBudget > 0 {
                missBudget -= 1
                raw = o + 1
            } else {
                break
            }
        }
        guard raw >= 12 else { return 0 }

        var exact = raw
        while exact > 0 {
            let y = frameH - exact
            let nRow = y * nBPR
            let nUp = max(0, y - 1) * nBPR
            var gradSum = 0
            for c in 1..<cols {
                let x = xRange.lowerBound + (c * w) / cols
                let xl = xRange.lowerBound + ((c - 1) * w) / cols
                let lum = Int(nPtr[nRow + x * 4 + nG])
                gradSum += abs(lum - Int(nPtr[nRow + xl * 4 + nG])) + abs(lum - Int(nPtr[nUp + x * 4 + nG]))
            }
            if Double(gradSum) / Double(max(1, cols - 1) * 510) >= 0.008 { break }
            exact -= 1
        }
        guard exact >= 12 else { return 0 }

        let startY = frameH - exact
        let step = max(1, exact / 24)
        let footerRows = Array(stride(from: startY, to: frameH, by: step))
        let statEval = evaluateNativeShift(delta: 0, previous: previous, next: next, nextRows: footerRows, xRange: xRange, phaseMode: .fixed(2))
        guard statEval.fgCount >= 20, statEval.fullScore < 0.02, statEval.fgScore < 0.05 else { return 0 }

        let scrolledNextRows = footerRows.compactMap { $0 - scrollDelta >= 0 ? $0 - scrollDelta : nil }
        if scrolledNextRows.count >= 4 {
            let scrolledEval = evaluateNativeShift(delta: scrollDelta, previous: previous, next: next, nextRows: scrolledNextRows, xRange: xRange, phaseMode: .halfStepTwoPhase)
            if scrolledEval.fullScore < 0.025 && scrolledEval.fgScore < 0.06 { return 0 }
        }
        return exact
    }

    private static func frameDiff(_ a: GrayFrame, _ b: GrayFrame) -> Double {
        let count = min(a.bytes.count, b.bytes.count)
        guard count > 0 else { return 1 }
        let step = max(1, count / 1024)
        var total = 0, n = 0, i = 0
        a.bytes.withUnsafeBufferPointer { pa in b.bytes.withUnsafeBufferPointer { pb in
            while i < count { total += abs(Int(pa[i]) - Int(pb[i])); n += 1; i += step }
        }}
        return Double(total) / Double(n * 255)
    }

    private static func scaledTrim(_ trim: Int, sampleHeight: Int, frameHeight: Int) -> Int {
        guard trim > 0, sampleHeight > 0 else { return 0 }
        return min(frameHeight / 3, max(0, Int((Double(trim) * Double(frameHeight) / Double(sampleHeight)).rounded())))
    }
}

private final class FFTCache: @unchecked Sendable {
    static let shared = FFTCache()
    private let lock = NSLock()
    private var setups: [vDSP_Length: FFTSetup] = [:]
    func setup(log2n: vDSP_Length) -> FFTSetup? {
        lock.withLock {
            if let existing = setups[log2n] { return existing }
            guard let created = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
            setups[log2n] = created
            return created
        }
    }
}

private enum PixelOps {
    final class NativeView: @unchecked Sendable {
        private let ownedData: CFData?
        private let ownedBuffer: UnsafeMutablePointer<UInt8>?
        let ptr: UnsafePointer<UInt8>
        let bytesPerRow, width, height, rO, gO, bO: Int

        init?(_ image: CGImage) {
            if let raw = UncroppedRawView(image) {
                self.ownedData = raw.data; self.ownedBuffer = nil; self.ptr = raw.ptr
                self.bytesPerRow = raw.bytesPerRow; self.width = raw.width; self.height = raw.height
                self.rO = raw.rO; self.gO = raw.gO; self.bO = raw.bO
                return
            }
            let w = image.width, h = image.height
            guard w > 0, h > 0 else { return nil }
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h * 4)
            guard let ctx = CGContext(
                data: buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                buf.deallocate()
                return nil
            }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            self.ownedData = nil; self.ownedBuffer = buf; self.ptr = UnsafePointer(buf)
            self.bytesPerRow = w * 4; self.width = w; self.height = h
            self.rO = 0; self.gO = 1; self.bO = 2
        }

        deinit { ownedBuffer?.deallocate() }
    }

    struct UncroppedRawView {
        let data: CFData, ptr: UnsafePointer<UInt8>, bytesPerRow, width, height, rO, gO, bO: Int
        init?(_ image: CGImage) {
            guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
                  let data = image.dataProvider?.data, let ptr = CFDataGetBytePtr(data),
                  CFDataGetLength(data) == image.bytesPerRow * image.height else { return nil }
            let a = image.alphaInfo
            let little = image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder32Little
            let first = a == .premultipliedFirst || a == .first || a == .noneSkipFirst
            (rO, gO, bO) = switch (little, first) {
            case (true, true): (2, 1, 0)
            case (false, false): (0, 1, 2)
            case (false, true): (1, 2, 3)
            case (true, false): (3, 2, 1)
            }
            self.data = data; self.ptr = ptr
            bytesPerRow = image.bytesPerRow; width = image.width; height = image.height
        }
    }

    static func rgbaContext(width: Int, height: Int, colorSpace: CGColorSpace?) -> CGContext? {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    static func resizedRGBA(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0,
              let ctx = rgbaContext(width: width, height: height, colorSpace: image.colorSpace) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    static func sampleGray(from image: CGImage, width targetW: Int, height targetH: Int) -> [UInt8] {
        guard targetW > 0, targetH > 0 else { return [] }
        if let raw = UncroppedRawView(image), raw.height >= targetH {
            let strideY = max(1, raw.height / targetH)
            var out = [UInt8](repeating: 0, count: targetW * targetH)
            out.withUnsafeMutableBufferPointer { dst in
                for y in 0..<targetH {
                    let sy0 = min(raw.height - 1, y * strideY)
                    let syEnd = min(raw.height, sy0 + strideY)
                    let dstRow = y * targetW
                    for x in 0..<targetW {
                        let sx0 = (x * raw.width) / targetW
                        let sxEnd = max(sx0 + 1, ((x + 1) * raw.width) / targetW)
                        let xStep = max(1, (sxEnd - sx0) / 4)
                        var sum = 0, cnt = 0
                        for sy in sy0..<syEnd {
                            let rowOff = sy * raw.bytesPerRow
                            var sx = sx0
                            while sx < sxEnd {
                                let p = rowOff + sx * 4
                                sum += (Int(raw.ptr[p + raw.rO]) + (Int(raw.ptr[p + raw.gO]) << 1) + Int(raw.ptr[p + raw.bO])) >> 2
                                cnt += 1
                                sx += xStep
                            }
                        }
                        dst[dstRow + x] = UInt8(sum / max(1, cnt))
                    }
                }
            }
            return out
        }
        var storage = [UInt8](repeating: 0, count: targetW * targetH)
        storage.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: targetW, height: targetH, bitsPerComponent: 8, bytesPerRow: targetW,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        }
        return storage
    }

    static func copyStrip(from image: CGImage, startY: Int, height: Int) -> CGImage? {
        guard startY >= 0, height > 0, startY + height <= image.height else { return nil }
        if let fast = stitchSlices([(image, startY, height)], totalHeight: height) { return fast }
        guard let cropped = image.cropping(to: CGRect(x: 0, y: startY, width: image.width, height: height)),
              let ctx = rgbaContext(width: cropped.width, height: cropped.height, colorSpace: image.colorSpace) else {
            return nil
        }
        ctx.interpolationQuality = .none
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
        return ctx.makeImage()
    }

    static func stitchSlices(_ slices: [(image: CGImage, startY: Int, height: Int)], totalHeight: Int) -> CGImage? {
        guard totalHeight > 0, let first = slices.first?.image, UncroppedRawView(first) != nil else { return nil }
        let info = first.bitmapInfo, width = first.width, rowBytes = width * 4
        var views: [(UncroppedRawView, Int, Int)] = []
        views.reserveCapacity(slices.count)
        for s in slices {
            guard s.image.width == width, s.image.bitmapInfo == info,
                  s.image.colorSpace?.name == first.colorSpace?.name || s.image.colorSpace == first.colorSpace,
                  s.startY >= 0, s.height > 0, s.startY + s.height <= s.image.height,
                  let v = UncroppedRawView(s.image) else { return nil }
            views.append((v, s.startY, s.height))
        }
        var buffer = Data(count: rowBytes * totalHeight)
        buffer.withUnsafeMutableBytes { dstRaw in
            guard let dst = dstRaw.baseAddress else { return }
            var offset = 0
            for (v, startY, h) in views {
                if v.bytesPerRow == rowBytes {
                    memcpy(dst.advanced(by: offset), v.ptr.advanced(by: startY * v.bytesPerRow), rowBytes * h)
                    offset += rowBytes * h
                } else {
                    for y in 0..<h {
                        memcpy(dst.advanced(by: offset), v.ptr.advanced(by: (startY + y) * v.bytesPerRow), rowBytes)
                        offset += rowBytes
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: buffer as CFData) else { return nil }
        return CGImage(
            width: width, height: totalHeight, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
            space: first.colorSpace ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }
}
