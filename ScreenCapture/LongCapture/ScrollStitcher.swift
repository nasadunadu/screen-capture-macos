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
        let maxTrim = max(0, overlap - 1)
        let clampedDetected = min(max(0, detectedTrim), maxTrim)
        let prevTrim = min(activeTrim, maxTrim)

        if clampedDetected > prevTrim {
            lowerStreak = 0
            pendingLowerTrim = 0
            return Transition(tailTrimDelta: clampedDetected - prevTrim, previousTrim: prevTrim, nextTrim: clampedDetected)
        } else if clampedDetected < prevTrim {
            lowerStreak += 1
            pendingLowerTrim = lowerStreak == 1 ? clampedDetected : max(pendingLowerTrim, clampedDetected)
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
    private var footerTracker = StickyFooterTracker()

    var isEmpty: Bool { strips.isEmpty }

    mutating func reset() {
        strips.removeAll()
        previousPrepared = nil
        outputHeight = 0
        frameCount = 0
        footerTracker.reset()
    }

    mutating func appendFirst(_ prepared: PreparedStitchFrame) throws {
        let w = prepared.image.width, h = prepared.image.height
        try ScrollStitcher.validateOutputSize(width: w, height: h)
        strips = [Strip(image: prepared.image, startY: 0, height: h)]
        outputHeight = h
        previousPrepared = prepared
        frameCount = 1
        footerTracker.reset()
    }

    mutating func appendNext(
        _ prepared: PreparedStitchFrame,
        alignment: FrameAlignment,
        allowInteriorRewind: Bool = true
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

        var candidateTracker = footerTracker
        let transition = candidateTracker.nextTransition(detectedTrim: alignment.trailingTrim, overlap: ov)
        let prevFooterTrim = transition.previousTrim
        let maxAvailTrim = availableTailTrim()

        let requiredFooterTrim: Int
        let nextFooterTrim: Int
        if transition.tailTrimDelta > 0 {
            let actual = min(transition.tailTrimDelta, maxAvailTrim)
            candidateTracker.recordTailTrimmed(actual, baseTrim: prevFooterTrim)
            requiredFooterTrim = actual
            nextFooterTrim = candidateTracker.activeTrim
        } else {
            requiredFooterTrim = 0
            nextFooterTrim = transition.nextTrim
        }

        let baseSeamY = max(0, min(frameH, ov - prevFooterTrim))
        let endY = max(1, min(frameH, frameH - min(nextFooterTrim, ov)))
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
            startY = ScrollStitcher.chooseOptimalInteriorSeam(
                previous: prev,
                next: prepared,
                overlap: ov,
                leadingTrim: alignment.leadingTrim,
                minSeamY: minSeamY,
                maxSeamY: maxSeamY
            )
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
        guard previous.image.width == next.image.width, previous.image.height == next.image.height,
              previous.image.width > 0, previous.image.height > 0 else { return .noOverlap }
        let pS = previous.sample, nS = next.sample
        let frameH = previous.image.height, frameW = previous.image.width

        if previous.signature.distance(to: next.signature) < 0.00045,
           previous.signature.maxCellDelta(to: next.signature) < 4,
           frameDiff(pS, nS) < 0.00055 {
            return .stationary
        }
        guard pS.detailScore >= 0.00035, nS.detailScore >= 0.00035 else { return .noOverlap }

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
                leading: l, trailing: t, minOverlap: minOv, maxOverlap: maxOv, topK: 8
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
            // Probe micro-scrolls near maxOv (handles 2px–45px 60fps continuous smooth scrolling)
            for d in 1...min(12, h - minOv) { eval(h - d) }
            scored.sort { $0.score < $1.score }
            if let best = scored.first, best.score >= 0.13 {
                var ov = minOv
                let step = max(1, h / 56)
                while ov <= maxOv { eval(ov); ov += step }
                scored.sort { $0.score < $1.score }
            }

            var picked = 0
            for item in scored {
                let ovPx = min(frameH - 1, max(1, Int((Double(item.ov) * Double(frameH) / Double(h)).rounded())))
                if candidates.contains(where: { abs($0.overlap - ovPx) <= 6 && $0.leadPx == leadPx && $0.trailPx == trailPx }) { continue }
                candidates.append(Candidate(
                    overlap: ovPx, leadPx: leadPx, trailPx: trailPx,
                    coarseScore: item.score, hasSticky: l > 0 || t > 0, source: .pixelFallback
                ))
                picked += 1
                if picked >= 5 { break }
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

        // 5. Native 1:1 pixel refinement + stationary-overlay-immune foreground verification
        let searchRadius = max(4, Int(ceil(Double(frameH) / Double(h))) + 2)
        struct Verified {
            let overlap, leadPx, trailPx: Int
            let fgScore, trimmedMaxFg, fullScore, combinedScore: Double
            let fgCount: Int
            let hasSticky: Bool
            let source: FrameAlignment.Source
        }
        var bestPlain: Verified?
        var bestSticky: Verified?

        func verifyCandidate(_ cand: Candidate) {
            if !cand.hasSticky, let p = bestPlain,
               p.fgCount >= 80, p.fgScore < 0.015, p.trimmedMaxFg < 0.035, p.fullScore < 0.010 {
                return
            }
            guard let v = refineAndVerifyNative(
                coarseOverlap: cand.overlap, radius: searchRadius,
                previous: prevNative, next: nextNative, nextSample: nS,
                xRange: nativeXRange, leadPx: cand.leadPx, trailPx: cand.trailPx
            ) else { return }
            let verified = Verified(
                overlap: v.overlap, leadPx: cand.leadPx, trailPx: cand.trailPx,
                fgScore: v.fgScore, trimmedMaxFg: v.trimmedMaxFg,
                fullScore: v.fullScore, combinedScore: v.combined,
                fgCount: v.fgCount, hasSticky: cand.hasSticky, source: cand.source
            )
            if cand.hasSticky {
                if bestSticky == nil || verified.combinedScore < bestSticky!.combinedScore { bestSticky = verified }
            } else {
                if bestPlain == nil || verified.combinedScore < bestPlain!.combinedScore { bestPlain = verified }
            }
        }

        for cand in candidates { verifyCandidate(cand) }

        // 6. Restored Apple Vision (VNTranslationalImageRegistrationRequest) multi-band fallback oracle
        //    Runs ONLY as a rescue when NEITHER `bestPlain` NOR `bestSticky` already passed the native acceptance gate.
        func meetsPrimaryGate(_ v: Verified?) -> Bool {
            guard let v else { return false }
            return v.fgCount >= 24 && v.fgScore < 0.078 && v.trimmedMaxFg < 0.138 && v.fullScore < 0.044 && v.combinedScore < 0.064
        }
        let primaryPassed = meetsPrimaryGate(bestPlain) || meetsPrimaryGate(bestSticky)
        let upwardAlreadyProven = bestUpDeltaPx != nil && bestUpScore < 0.048
        if !primaryPassed, !upwardAlreadyProven {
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

        let chosen: Verified?
        if let plain = bestPlain, plain.fgCount >= 24, plain.fgScore < 0.045, plain.fullScore < 0.025 {
            chosen = plain
        } else if let sticky = bestSticky, let plain = bestPlain {
            chosen = (sticky.combinedScore + 0.012 < plain.combinedScore) ? sticky : plain
        } else {
            chosen = bestPlain ?? bestSticky
        }

        guard let best = chosen else {
            return (bestUpDeltaPx != nil && bestUpScore < 0.055) ? .scrolledUp : .noOverlap
        }

        // 7. Reject upward scroll / rubber-band bounce if upward match is genuine and strictly better than downward
        if bestUpDeltaPx != nil, bestUpScore < 0.055, bestUpScore + 0.005 < best.combinedScore {
            return .scrolledUp
        }

        // 8. Strict Native Seam Acceptance Gate — ZERO false positives on periodic code/tables, adaptive rescue for truly sparse diagrams.
        if best.fgCount >= 24 {
            guard best.fgScore < 0.078,
                  best.trimmedMaxFg < 0.138,
                  best.fullScore < 0.044,
                  best.combinedScore < 0.064 else { return .noOverlap }
        } else if best.fgCount >= 10 {
            guard best.fgScore < 0.036,
                  best.trimmedMaxFg < 0.065,
                  best.fullScore < 0.016,
                  best.combinedScore < 0.026,
                  isSharpNativeLocalMinimum(
                      overlap: best.overlap, previous: prevNative, next: nextNative,
                      nextSample: nS, xRange: nativeXRange, leadPx: best.leadPx, trailPx: best.trailPx,
                      bestCombined: best.combinedScore
                  ) else { return .noOverlap }
        } else {
            return .noOverlap
        }

        let scrollDelta = frameH - best.overlap
        guard scrollDelta > 0 else { return .stationary }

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
        let confidence = Float(max(0.0, min(1.0, 1.0 - best.combinedScore * 2.4)))
        return .aligned(FrameAlignment(
            overlap: best.overlap,
            scrollDelta: scrollDelta,
            trailingTrim: verifiedTrail,
            leadingTrim: verifiedLead,
            confidence: confidence,
            source: best.source
        ))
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
            try accumulator.appendNext(next, alignment: align, allowInteriorRewind: true)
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
            try accumulator.appendNext(PreparedStitchFrame(frames[i]), alignment: align, allowInteriorRewind: true)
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
    /// floating buttons (`↓`), FABs, sticky footers, and CSS bottom fade-out masks.
    static func chooseOptimalInteriorSeam(
        previous: PreparedStitchFrame,
        next: PreparedStitchFrame,
        overlap: Int,
        leadingTrim: Int,
        minSeamY: Int,
        maxSeamY: Int
    ) -> Int {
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
        let colsPerSeg = max(2, min(12, frameW / (segs * 2)))
        let pPtr = pView.ptr, nPtr = nView.ptr
        let pBPR = pView.bytesPerRow, nBPR = nView.bytesPerRow
        let pR = pView.rO, pG = pView.gO, pB = pView.bO
        let nR = nView.rO, nG = nView.gO, nB = nView.bO

        @inline(__always)
        func rowError(_ ny: Int) -> (mean: Double, maxSeg: Double) {
            let py = ny + delta
            guard ny >= 0, ny < frameH, py >= 0, py < frameH else { return (1, 1) }
            let pRow = py * pBPR, nRow = ny * nBPR
            var total = 0, count = 0, peakSeg = 0.0
            for s in 0..<segs {
                let sx0 = (s * frameW) / segs
                let sx1 = max(sx0 + 1, ((s + 1) * frameW) / segs)
                let span = sx1 - sx0
                var segDiff = 0
                for k in 0..<colsPerSeg {
                    let x = sx0 + ((k * 2 + 1) * span) / (colsPerSeg * 2)
                    let pi = pRow + x * 4, ni = nRow + x * 4
                    segDiff += abs(Int(pPtr[pi + pR]) - Int(nPtr[ni + nR]))
                        + abs(Int(pPtr[pi + pG]) - Int(nPtr[ni + nG]))
                        + abs(Int(pPtr[pi + pB]) - Int(nPtr[ni + nB]))
                }
                total += segDiff
                count += colsPerSeg
                let segNorm = Double(segDiff) / Double(colsPerSeg * 765)
                if segNorm > peakSeg { peakSeg = segNorm }
            }
            return (Double(total) / Double(max(1, count) * 765), peakSeg)
        }

        // Default clearances: top 20% of `next` (sticky headers, top pills, top scroll-fade),
        // bottom 36% of `previous` (`overlap - y >= bottomClearance`, clearing floating `↓` buttons, FABs & bottom fade).
        let defaultTopClearance = max(leadingTrim + (leadingTrim > 0 ? min(24, frameH / 32) : 0), min(180, (frameH * 20) / 100))
        let defaultBottomClearance = min(380, (frameH * 36) / 100)

        var safeLow = max(minSeamY, min(maxSeamY, defaultTopClearance))
        var safeHigh = min(maxSeamY, max(minSeamY, overlap - defaultBottomClearance))

        // Dynamically expand top/bottom clearances if a taller floating overlay or deeper fade mask is detected.
        let scanStep = max(4, frameH / 90)
        var probeTop = minSeamY
        while probeTop < min(maxSeamY, frameH / 2) {
            let err = rowError(probeTop)
            if err.maxSeg > 0.038 {
                safeLow = max(safeLow, min(maxSeamY, probeTop + scanStep * 2))
                probeTop += scanStep
            } else {
                break
            }
        }
        var probeBot = maxSeamY
        while probeBot > max(minSeamY, overlap - (frameH * 55) / 100) {
            let err = rowError(probeBot)
            if err.maxSeg > 0.038 {
                safeHigh = min(safeHigh, max(minSeamY, probeBot - scanStep * 2))
                probeBot -= scanStep
            } else {
                break
            }
        }

        let idealY: Int
        if safeLow <= safeHigh {
            // Bias slightly toward upper-middle of clean window so maximum dirty bottom tail is discarded.
            idealY = safeLow + ((safeHigh - safeLow) * 2) / 5
        } else {
            // Fast scroll with compact overlap: allocate 36% clearance to top, 64% clearance to bottom.
            idealY = minSeamY + ((maxSeamY - minSeamY) * 20) / 56
        }

        let searchLo = max(minSeamY, idealY - 56)
        let searchHi = min(maxSeamY, idealY + 56)
        var bestY = idealY
        var bestCost = Double.greatestFiniteMagnitude
        var bestMean = 1.0
        var bestMaxSeg = 1.0

        var y = searchLo
        while y <= searchHi {
            let err = rowError(y)
            let cost = err.mean + err.maxSeg * 2.2 + Double(abs(y - idealY)) * 0.00008
            if cost < bestCost {
                bestCost = cost
                bestY = y
                bestMean = err.mean
                bestMaxSeg = err.maxSeg
            }
            y += 2
        }
        for refineY in [bestY - 1, bestY + 1] where refineY >= searchLo && refineY <= searchHi {
            let err = rowError(refineY)
            let cost = err.mean + err.maxSeg * 2.2 + Double(abs(refineY - idealY)) * 0.00008
            if cost < bestCost {
                bestCost = cost
                bestY = refineY
                bestMean = err.mean
                bestMaxSeg = err.maxSeg
            }
        }

        // Only rewind into interior if `previous` and `next` genuinely match there
        // (protects synthetic dummy-image tests that pass arbitrary non-matching frames to `stitch(_:overlaps:)`).
        guard bestMean <= 0.065, bestMaxSeg <= 0.18 else { return maxSeamY }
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

    private static func selectNativeAnchorRows(
        sample: GrayFrame, frameHeight: Int, minY: Int, maxY: Int, maxRows: Int
    ) -> [Int] {
        guard maxY > minY else { return [] }
        let span = maxY - minY
        if span <= maxRows { return Array(minY..<maxY) }

        func pickRichRows(loY: Int, hiY: Int) -> [Int] {
            guard hiY > loY else { return [] }
            let sH = sample.height
            let sMin = max(0, (loY * sH) / frameHeight)
            let sMax = min(sH, (hiY * sH + frameHeight - 1) / frameHeight)
            guard sMax > sMin else { return [] }
            let maxE = (sMin..<sMax).reduce(0) { max($0, sample.rowEnergy[$1]) }
            let thresh = max(8, maxE / 8)
            var cands: [Int] = []
            for sy in sMin..<sMax where sample.rowEnergy[sy] >= thresh {
                let ny = min(hiY - 1, max(loY, (sy * frameHeight + frameHeight / 2) / sH))
                cands.append(ny)
            }
            guard cands.count >= 10 else { return [] }
            var out: [Int] = []
            out.reserveCapacity(maxRows)
            let step = max(1, cands.count / maxRows)
            var i = 0
            while i < cands.count && out.count < maxRows {
                out.append(cands[i])
                i += step
            }
            return out
        }

        // Prefer interior rows clear of top/bottom scroll-fade gradient masks whenever the interior has rich texture;
        // automatically fall back to the full `[minY..<maxY]` span on big-whitespace pages.
        if span >= 140 {
            let topPad = min(72, span / 6)
            let botPad = min(88, span / 5)
            let interior = pickRichRows(loY: minY + topPad, hiY: maxY - botPad)
            if interior.count >= 12 { return interior }
        }

        let fullRich = pickRichRows(loY: minY, hiY: maxY)
        if !fullRich.isEmpty { return fullRich }

        let step = max(1, span / maxRows)
        return Array(stride(from: minY, to: maxY, by: step).prefix(maxRows))
    }

    private struct NativeEval {
        let fgScore, trimmedMaxFg, fullScore, combined: Double
        let fgCount: Int
    }

    /// Evaluates integer vertical shift `prevY = nextY + delta` at 1:1 native pixel resolution.
    /// Uses an 8x3 (24-cell) 2D spatial grid: drops up to 2 localized 2D cells (immune to FAB + blinking widget + `↓` button),
    /// while refusing to drop an entire vertical column of mismatched line numbers / order IDs on periodic pages!
    private static func evaluateNativeShift(
        delta: Int, previous: PixelOps.NativeView, next: PixelOps.NativeView,
        nextRows: [Int], xRange: Range<Int>
    ) -> NativeEval {
        let w = xRange.upperBound - xRange.lowerBound
        guard w >= 8, !nextRows.isEmpty else {
            return NativeEval(fgScore: 1, trimmedMaxFg: 1, fullScore: 1, combined: 1, fgCount: 0)
        }
        let sampleCols = min(w, 240)
        let colBlocks = min(8, max(1, sampleCols / 16))
        let rowBands = nextRows.count >= 12 ? 3 : 1
        let totalCells = colBlocks * rowBands
        let checkStationaryMask = abs(delta) >= 6

        var bFullErr = [Int](repeating: 0, count: totalCells)
        var bFullCnt = [Int](repeating: 0, count: totalCells)
        var bFgErr = [Int](repeating: 0, count: totalCells)
        var bFgCnt = [Int](repeating: 0, count: totalCells)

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
            let pRow = py * pBPR, nRow = ny * nBPR
            let pUpRow = max(0, py - 2) * pBPR, pDnRow = min(previous.height - 1, py + 2) * pBPR
            let nUpRow = max(0, ny - 2) * nBPR, nDnRow = min(next.height - 1, ny + 2) * nBPR
            let pZeroRow = ny * pBPR
            let pZeroUp = max(0, ny - 2) * pBPR, pZeroDn = min(previous.height - 1, ny + 2) * pBPR

            for c in 0..<sampleCols {
                let x = xRange.lowerBound + (c * w) / sampleCols
                let cellIdx = bandBase + (c * colBlocks) / sampleCols
                let pi = pRow + x * 4, ni = nRow + x * 4
                let dr = abs(Int(pPtr[pi + pR]) - Int(nPtr[ni + nR]))
                let dg = abs(Int(pPtr[pi + pG]) - Int(nPtr[ni + nG]))
                let db = abs(Int(pPtr[pi + pB]) - Int(nPtr[ni + nB]))
                let diff = dr + dg + db

                let xl = max(0, x - 2), xr = min(maxX, x + 2)
                let nLum = Int(nPtr[ni + nG]), pLum = Int(pPtr[pi + pG])
                let nGrad = abs(nLum - Int(nPtr[nRow + xl * 4 + nG])) + abs(nLum - Int(nPtr[nRow + xr * 4 + nG]))
                    + abs(nLum - Int(nPtr[nUpRow + x * 4 + nG])) + abs(nLum - Int(nPtr[nDnRow + x * 4 + nG]))
                let pGrad = abs(pLum - Int(pPtr[pRow + xl * 4 + pG])) + abs(pLum - Int(pPtr[pRow + xr * 4 + pG]))
                    + abs(pLum - Int(pPtr[pUpRow + x * 4 + pG])) + abs(pLum - Int(pPtr[pDnRow + x * 4 + pG]))

                // Mask out structured viewport-stationary overlay pixels (`prev[x, ny] == next[x, ny]` with strong 2D edges)
                if checkStationaryMask, nGrad >= 20, diff >= 42 {
                    let pzi = pZeroRow + x * 4
                    let zeroDiff = abs(Int(pPtr[pzi + pR]) - Int(nPtr[ni + nR]))
                        + abs(Int(pPtr[pzi + pG]) - Int(nPtr[ni + nG]))
                        + abs(Int(pPtr[pzi + pB]) - Int(nPtr[ni + nB]))
                    if zeroDiff <= 14 {
                        let pzLum = Int(pPtr[pzi + pG])
                        let pzGrad = abs(pzLum - Int(pPtr[pZeroRow + xl * 4 + pG])) + abs(pzLum - Int(pPtr[pZeroRow + xr * 4 + pG]))
                            + abs(pzLum - Int(pPtr[pZeroUp + x * 4 + pG])) + abs(pzLum - Int(pPtr[pZeroDn + x * 4 + pG]))
                        if pzGrad >= 20 { continue }
                    }
                }

                bFullErr[cellIdx] += diff
                bFullCnt[cellIdx] += 1
                if max(nGrad, pGrad) >= 16 {
                    bFgErr[cellIdx] += diff
                    bFgCnt[cellIdx] += 1
                }
            }
        }

        let minFgPerCell = rowBands == 3 ? 2 : 4
        var fullScores: [Double] = [], fgScores: [Double] = [], totalFg = 0
        fullScores.reserveCapacity(totalCells); fgScores.reserveCapacity(totalCells)
        for i in 0..<totalCells {
            if bFullCnt[i] > 0 { fullScores.append(Double(bFullErr[i]) / Double(bFullCnt[i] * 765)) }
            if bFgCnt[i] >= minFgPerCell {
                fgScores.append(Double(bFgErr[i]) / Double(bFgCnt[i] * 765))
                totalFg += bFgCnt[i]
            }
        }
        guard !fullScores.isEmpty else {
            return NativeEval(fgScore: 1, trimmedMaxFg: 1, fullScore: 1, combined: 1, fgCount: 0)
        }
        fullScores.sort()
        let dropFull = rowBands == 3 ? (fullScores.count >= 12 ? 2 : (fullScores.count >= 5 ? 1 : 0)) : (fullScores.count >= 5 ? 1 : 0)
        let keepFull = fullScores.count - dropFull
        let fullAvg = fullScores[0..<keepFull].reduce(0, +) / Double(keepFull)

        let fgAvg: Double
        let trimmedMaxFg: Double
        if !fgScores.isEmpty {
            fgScores.sort()
            let dropFg = rowBands == 3 ? (fgScores.count >= 10 ? 2 : (fgScores.count >= 4 ? 1 : 0)) : (fgScores.count >= 4 ? 1 : 0)
            let keepFg = fgScores.count - dropFg
            fgAvg = fgScores[0..<keepFg].reduce(0, +) / Double(keepFg)
            trimmedMaxFg = fgScores[keepFg - 1]
        } else {
            fgAvg = 1.0
            trimmedMaxFg = 1.0
        }
        return NativeEval(
            fgScore: fgAvg, trimmedMaxFg: trimmedMaxFg, fullScore: fullAvg,
            combined: fgAvg * 0.72 + fullAvg * 0.28, fgCount: totalFg
        )
    }

    private static func refineAndVerifyNative(
        coarseOverlap: Int, radius: Int, previous: PixelOps.NativeView?, next: PixelOps.NativeView?,
        nextSample: GrayFrame, xRange: Range<Int>, leadPx: Int, trailPx: Int
    ) -> (overlap: Int, fgScore: Double, trimmedMaxFg: Double, fullScore: Double, combined: Double, fgCount: Int)? {
        guard let previous, let next else { return nil }
        let frameH = min(previous.height, next.height)
        let lower = max(max(12, leadPx + trailPx + 12), coarseOverlap - radius)
        let upper = min(frameH - 1, coarseOverlap + radius)
        guard lower <= upper else { return nil }

        let validNextEnd = lower - trailPx
        guard validNextEnd - leadPx >= 12 else { return nil }
        let anchorRows = selectNativeAnchorRows(
            sample: nextSample, frameHeight: frameH,
            minY: leadPx, maxY: validNextEnd, maxRows: 44
        )
        guard !anchorRows.isEmpty else { return nil }

        var bestOv = coarseOverlap
        var bestEval = NativeEval(fgScore: 1, trimmedMaxFg: 1, fullScore: 1, combined: .greatestFiniteMagnitude, fgCount: 0)
        for cand in lower...upper {
            let delta = frameH - cand
            let ev = evaluateNativeShift(delta: delta, previous: previous, next: next, nextRows: anchorRows, xRange: xRange)
            if ev.combined < bestEval.combined { bestEval = ev; bestOv = cand }
        }
        guard bestEval.combined.isFinite else { return nil }
        return (bestOv, bestEval.fgScore, bestEval.trimmedMaxFg, bestEval.fullScore, bestEval.combined, bestEval.fgCount)
    }

    private static func isSharpNativeLocalMinimum(
        overlap: Int, previous: PixelOps.NativeView?, next: PixelOps.NativeView?,
        nextSample: GrayFrame, xRange: Range<Int>, leadPx: Int, trailPx: Int, bestCombined: Double
    ) -> Bool {
        guard let previous, let next else { return false }
        let frameH = min(previous.height, next.height)
        let validNextEnd = max(leadPx + 12, overlap - trailPx)
        let anchorRows = selectNativeAnchorRows(sample: nextSample, frameHeight: frameH, minY: leadPx, maxY: validNextEnd, maxRows: 32)
        guard !anchorRows.isEmpty else { return false }
        let delta = frameH - overlap
        var neighborScore = 0.0, checks = 0
        for offset in [-10, 10] {
            let testOv = overlap + offset
            guard testOv >= 12, testOv < frameH else { continue }
            let ev = evaluateNativeShift(delta: delta - offset, previous: previous, next: next, nextRows: anchorRows, xRange: xRange)
            neighborScore += ev.combined
            checks += 1
        }
        guard checks > 0 else { return false }
        return (neighborScore / Double(checks)) > max(bestCombined * 2.2, bestCombined + 0.025)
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
            let ev = evaluateNativeShift(delta: -u, previous: previous, next: next, nextRows: anchorRows, xRange: xRange)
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
        let statEval = evaluateNativeShift(delta: 0, previous: previous, next: next, nextRows: headerRows, xRange: xRange)
        guard statEval.fgCount >= 16, statEval.fullScore < 0.022, statEval.fgScore < 0.055 else { return 0 }

        let scrolledRows = headerRows.filter { $0 + scrollDelta < frameH }
        if scrolledRows.count >= 4 {
            let scrolledEval = evaluateNativeShift(delta: scrollDelta, previous: previous, next: next, nextRows: scrolledRows, xRange: xRange)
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
        let statEval = evaluateNativeShift(delta: 0, previous: previous, next: next, nextRows: footerRows, xRange: xRange)
        guard statEval.fgCount >= 20, statEval.fullScore < 0.02, statEval.fgScore < 0.05 else { return 0 }

        let scrolledNextRows = footerRows.compactMap { $0 - scrollDelta >= 0 ? $0 - scrollDelta : nil }
        if scrolledNextRows.count >= 4 {
            let scrolledEval = evaluateNativeShift(delta: scrollDelta, previous: previous, next: next, nextRows: scrolledNextRows, xRange: xRange)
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
