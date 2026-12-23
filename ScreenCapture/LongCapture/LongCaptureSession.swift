import AppKit
import ImageIO
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

private final class ForensicsRecorder {
    static let maxEntries = 30
    private var stepIndex = 0
    private var recordedDirs: [URL] = []

    private lazy var baseDir: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return caches.appendingPathComponent("com.nasa.ScreenCapture/forensics", isDirectory: true)
    }()

    func record(
        previous: CGImage,
        next: CGImage,
        sequence: UInt64,
        diagnostics: StitchDiagnostics,
        seamY: Int?
    ) {
        guard LongCaptureForensics.isEnabled, let root = baseDir else { return }
        stepIndex += 1
        var payload = diagnostics
        payload.seamY = seamY
        let stepName = String(format: "step_%04d_seq_%llu", stepIndex, sequence)
        let dir = root.appendingPathComponent(stepName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(payload)
            try data.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
            Self.writePNG(previous, to: dir.appendingPathComponent("prev.png"))
            Self.writePNG(next, to: dir.appendingPathComponent("next.png"))
            recordedDirs.append(dir)
            while recordedDirs.count > Self.maxEntries {
                let oldest = recordedDirs.removeFirst()
                var resultingURL: NSURL?
                try? FileManager.default.trashItem(at: oldest, resultingItemURL: &resultingURL)
            }
        } catch {
            // Forensics capture is purely diagnostic and must never disrupt live capture.
        }
    }

    func reset() {
        stepIndex = 0
        recordedDirs.removeAll()
    }

    private static func writePNG(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }
}

private actor LiveStitchWorker {
    private var accumulator = IncrementalStitchAccumulator()
    private var previewBuilder = LongCapturePreviewBuilder()
    private var lastAcceptedSequence: UInt64 = 0
    private var consecutiveFailures = 0
    private let forensics = ForensicsRecorder()

    struct UIUpdate: Sendable {
        let previewSegments: [LongCapturePreviewSegment]?
        let frameCount: Int
        let status: String
        let errorMessage: String?
    }

    func processNextStep(
        from buffer: FrameIngressBuffer,
        previewViewport: LongCapturePreviewViewport?,
        forcePreview: Bool
    ) -> UIUpdate? {
        let batch = buffer.peekEntries(maxCount: 4)
        guard !batch.entries.isEmpty else { return nil }

        if accumulator.isEmpty {
            let firstEntry = batch.entries[0]
            buffer.consume(count: 1)
            let prepared = PreparedStitchFrame(firstEntry.image)
            do {
                try accumulator.appendFirst(prepared)
                lastAcceptedSequence = firstEntry.sequence
                consecutiveFailures = 0
                return UIUpdate(
                    previewSegments: previewViewport.map { buildPreviewSegments(viewport: $0) },
                    frameCount: accumulator.frameCount,
                    status: "高清首帧已就绪，请在选区内向下滚动",
                    errorMessage: nil
                )
            } catch {
                return UIUpdate(
                    previewSegments: nil,
                    frameCount: accumulator.frameCount,
                    status: "首帧初始化异常，正在重试…",
                    errorMessage: error.localizedDescription
                )
            }
        }

        guard let previous = accumulator.previousPrepared else { return nil }
        let expectedW = previous.image.width, expectedH = previous.image.height
        if batch.entries[0].image.width != expectedW || batch.entries[0].image.height != expectedH {
            buffer.consume(count: 1)
            return UIUpdate(
                previewSegments: nil,
                frameCount: accumulator.frameCount,
                status: "采集尺寸发生异常，已跳过一帧",
                errorMessage: nil
            )
        }

        let minDelta = max(4, expectedH / 200)
        var preparedCache: [Int: PreparedStitchFrame] = [:]
        func prepared(at index: Int) -> PreparedStitchFrame {
            if let existing = preparedCache[index] { return existing }
            let created = PreparedStitchFrame(batch.entries[index].image)
            preparedCache[index] = created
            return created
        }

        var chosenIndex: Int?
        var chosenOutcome: AlignmentOutcome?

        // Multi-gear greedy furthest-safe hop: ONLY hop across contiguous uncompacted stream frames
        // (`sequence - lastAcceptedSequence <= 3`) when overlap remains >= 62% of viewport height
        // AND safely exceeds any active sticky footer trim + minimum body margin.
        let activeTailTrim = accumulator.currentTailTrim
        let minBodyMargin = max(24, expectedH / 20)
        let safeHopMinOverlap = max((expectedH * 62) / 100, activeTailTrim + minBodyMargin)
        let collectForensics = LongCaptureForensics.isEnabled
        if batch.entries.count >= 2 {
            for candidateIdx in stride(from: min(batch.entries.count - 1, 3), through: 1, by: -1) {
                let entry = batch.entries[candidateIdx]
                guard entry.sequence > lastAcceptedSequence,
                      entry.sequence - lastAcceptedSequence <= 3,
                      entry.image.width == expectedW,
                      entry.image.height == expectedH else { continue }
                let candPrep = prepared(at: candidateIdx)
                let outcome = ScrollStitcher.alignmentOutcome(previous: previous, next: candPrep)
                if case let .aligned(align) = outcome,
                   align.scrollDelta >= minDelta,
                   align.overlap >= safeHopMinOverlap,
                   align.confidence >= 0.90 {
                    chosenIndex = candidateIdx
                    chosenOutcome = outcome
                    break
                }
            }
        }

        let finalIdx = chosenIndex ?? 0
        let finalEntry = batch.entries[finalIdx]
        let finalPrep = prepared(at: finalIdx)
        let diagResult: (outcome: AlignmentOutcome, diagnostics: StitchDiagnostics?) = collectForensics
            ? ScrollStitcher.alignmentOutcomeWithDiagnostics(previous: previous, next: finalPrep)
            : (chosenOutcome ?? ScrollStitcher.alignmentOutcome(previous: previous, next: finalPrep), nil)
        let finalOutcome = diagResult.outcome
        buffer.consume(count: finalIdx + 1)

        switch finalOutcome {
        case .stationary:
            return nil
        case .scrolledUp:
            if let diag = diagResult.diagnostics {
                forensics.record(previous: previous.image, next: finalPrep.image, sequence: finalEntry.sequence, diagnostics: diag, seamY: nil)
            }
            return UIUpdate(
                previewSegments: nil,
                frameCount: accumulator.frameCount,
                status: "检测到向上回滚，继续向下滚动将自动衔接",
                errorMessage: nil
            )
        case .noOverlap:
            if let diag = diagResult.diagnostics {
                forensics.record(previous: previous.image, next: finalPrep.image, sequence: finalEntry.sequence, diagnostics: diag, seamY: nil)
            }
            consecutiveFailures += 1
            let msg = consecutiveFailures >= 3
                ? "滚动过快超出重叠区，请稍向上回滚一点自动衔接"
                : "正在识别快速滚动的衔接位置…"
            return UIUpdate(
                previewSegments: nil,
                frameCount: accumulator.frameCount,
                status: msg,
                errorMessage: nil
            )
        case let .aligned(alignment):
            guard alignment.scrollDelta >= minDelta else { return nil }
            do {
                try accumulator.appendNext(finalPrep, alignment: alignment, allowInteriorRewind: true, requireCleanSeam: true)
                if let diag = diagResult.diagnostics {
                    forensics.record(previous: previous.image, next: finalPrep.image, sequence: finalEntry.sequence, diagnostics: diag, seamY: accumulator.lastSeamY)
                }
                lastAcceptedSequence = finalEntry.sequence
                consecutiveFailures = 0
                let remaining = max(0, batch.totalPending - (finalIdx + 1))
                let statusText = (remaining == 0 && !batch.didCompact)
                    ? "已拼接 \(accumulator.frameCount) 帧，继续滚动或完成"
                    : "正在高速跟随滚动，已拼接 \(accumulator.frameCount) 帧"
                let previews: [LongCapturePreviewSegment]? = if let previewViewport, (forcePreview || remaining == 0) {
                    buildPreviewSegments(viewport: previewViewport)
                } else {
                    nil
                }
                return UIUpdate(
                    previewSegments: previews,
                    frameCount: accumulator.frameCount,
                    status: statusText,
                    errorMessage: nil
                )
            } catch {
                if let diag = diagResult.diagnostics {
                    forensics.record(previous: previous.image, next: finalPrep.image, sequence: finalEntry.sequence, diagnostics: diag, seamY: nil)
                }
                return UIUpdate(
                    previewSegments: nil,
                    frameCount: accumulator.frameCount,
                    status: "当前帧已跳过，正在自动继续衔接",
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    func flushPreview(viewport: LongCapturePreviewViewport) -> [LongCapturePreviewSegment] {
        buildPreviewSegments(viewport: viewport)
    }

    func hasContent() -> Bool {
        !accumulator.isEmpty
    }

    func renderFinalImage() throws -> CGImage {
        try accumulator.render()
    }

    func reset() {
        accumulator.reset()
        previewBuilder.reset()
        lastAcceptedSequence = 0
        consecutiveFailures = 0
        forensics.reset()
    }

    private func buildPreviewSegments(viewport: LongCapturePreviewViewport) -> [LongCapturePreviewSegment] {
        previewBuilder.buildSegments(from: accumulator.strips, viewport: viewport)
    }
}

@MainActor
final class LongCaptureSession: ObservableObject {
    @Published private(set) var frameCount = 0
    @Published private(set) var status = "正在初始化连续采集…"
    @Published private(set) var errorMessage: String?
    @Published private(set) var isExporting = false
    @Published private(set) var hasReadyImage = false

    var canComplete: Bool { !isExporting && (frameCount > 0 || hasReadyImage) }

    private let context: CaptureContext
    private let service: ScreenCaptureService
    private let exporter: ImageExporter
    private let ingressBuffer = FrameIngressBuffer()
    private let stitchWorker = LiveStitchWorker()

    private var captureStream: RegionCaptureStream?
    private var startupTask, workerTask, generationTask: Task<Void, Never>?
    private var guidePanels: [EditorPanel] = []
    private var previewPanel, actionPanel: EditorPanel?
    private var previewView: LongCapturePreviewView?
    private var previewViewport: LongCapturePreviewViewport?
    private var cachedFinalImage: CGImage?
    private var isRunning = false, isFinishing = false, isClosed = false
    var onFinish: (() -> Void)?

    init(context: CaptureContext, service: ScreenCaptureService, exporter: ImageExporter = .shared) {
        self.context = context
        self.service = service
        self.exporter = exporter
    }

    func start() {
        presentInterface()
        isRunning = true
        status = "正在准备 60fps 高清采集…"
        startWorkerLoop()

        let buffer = ingressBuffer
        startupTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: 20_000_000)
                guard isRunning, !Task.isCancelled else { return }
                let stream = try await service.startRegionCaptureStream(
                    snapshot: context.snapshot,
                    selection: context.selectionRect,
                    onFrame: { frame in
                        buffer.enqueue(frame)
                    },
                    onError: { [weak self] err in
                        Task { @MainActor [weak self] in self?.receiveStreamError(err) }
                    }
                )
                guard isRunning else {
                    await stream.stop()
                    return
                }
                captureStream = stream
                startupTask = nil
                if frameCount == 0 {
                    status = "准备就绪，请在选区内向下滚动"
                }
            } catch {
                if !Task.isCancelled { receiveStreamError(error) }
            }
        }
    }

    func finish() {
        complete(saveAs: false)
    }

    func saveAs() {
        complete(saveAs: true)
    }

    private func complete(saveAs: Bool) {
        guard !isClosed, !isFinishing else { return }
        guard cachedFinalImage != nil || frameCount > 0 || !ingressBuffer.isEmpty else { cancel(); return }
        isRunning = false
        isFinishing = true
        isExporting = true
        errorMessage = nil
        status = "正在生成长图…"
        startupTask?.cancel()
        startupTask = nil
        let stream = captureStream
        captureStream = nil
        let buffer = ingressBuffer
        let worker = stitchWorker
        let activeWorkerTask = workerTask

        generationTask = Task { [weak self] in
            await stream?.stop()
            buffer.finish()
            await activeWorkerTask?.value
            do {
                guard let self, !isClosed, !Task.isCancelled else { return }
                self.workerTask = nil
                let image: CGImage
                if let existing = cachedFinalImage {
                    image = existing
                } else {
                    guard await worker.hasContent() else { cancel(); return }
                    let rendered = try await worker.renderFinalImage()
                    guard !isClosed, !Task.isCancelled else { return }
                    cachedFinalImage = rendered
                    hasReadyImage = true
                    image = rendered
                }

                let scale = context.snapshot.screen.backingScaleFactor
                if saveAs {
                    setPanelsVisible(false)
                    let savedURL = try await exporter.saveAs(image: image, scale: scale)
                    guard !isClosed, !Task.isCancelled else { return }
                    generationTask = nil
                    isExporting = false
                    if savedURL != nil {
                        close()
                    } else {
                        isFinishing = false
                        setPanelsVisible(true)
                        status = "长图已就绪（共 \(max(1, frameCount)) 帧），可保存到本地或完成"
                    }
                } else {
                    _ = try await exporter.performDefaultAction(image: image, scale: scale)
                    guard !isClosed, !Task.isCancelled else { return }
                    generationTask = nil
                    isExporting = false
                    close()
                }
            } catch is CancellationError {
                self?.generationTask = nil
                self?.isExporting = false
            } catch {
                guard let self, !isClosed, !Task.isCancelled else { return }
                generationTask = nil
                isFinishing = false
                isExporting = false
                setPanelsVisible(true)
                errorMessage = error.localizedDescription
                status = saveAs ? "保存失败，可重试保存或完成" : "生成失败，可重试完成或取消"
                NSSound.beep()
            }
        }
    }

    func cancel() {
        guard !isClosed else { return }
        isRunning = false
        ingressBuffer.cancelAndClear()
        [startupTask, generationTask, workerTask].forEach { $0?.cancel() }
        startupTask = nil; generationTask = nil; workerTask = nil
        let stream = captureStream
        captureStream = nil
        Task { await stream?.stop() }
        close()
    }

    private func startWorkerLoop() {
        guard workerTask == nil else { return }
        let buffer = ingressBuffer
        let worker = stitchWorker
        let previewViewport = self.previewViewport

        workerTask = Task.detached(priority: .userInitiated) { [weak self] in
            var lastPreviewPublish = 0.0
            var needsDeferredPreviewFlush = false

            while !Task.isCancelled {
                if buffer.isEmpty {
                    if needsDeferredPreviewFlush, let previewViewport {
                        let previews = await worker.flushPreview(viewport: previewViewport)
                        needsDeferredPreviewFlush = false
                        lastPreviewPublish = CACurrentMediaTime()
                        await MainActor.run { [weak self] in
                            guard let self, !self.isClosed else { return }
                            self.previewView?.update(segments: previews)
                        }
                    }
                    let hasMore = await buffer.waitForFrames()
                    if !hasMore && buffer.isEmpty { break }
                    if buffer.isEmpty { break }
                }

                let now = CACurrentMediaTime()
                let allowPreviewNow = previewViewport != nil && (now - lastPreviewPublish >= 0.060)
                guard let update = await worker.processNextStep(
                    from: buffer,
                    previewViewport: previewViewport,
                    forcePreview: allowPreviewNow
                ) else {
                    continue
                }

                if update.previewSegments != nil {
                    lastPreviewPublish = CACurrentMediaTime()
                    needsDeferredPreviewFlush = false
                } else if previewViewport != nil, update.frameCount > 0 {
                    needsDeferredPreviewFlush = true
                }

                let maxReached = update.frameCount >= 1_500
                if maxReached { buffer.finish() }

                await MainActor.run { [weak self] in
                    guard let self, !self.isClosed else { return }
                    self.frameCount = update.frameCount
                    if let previews = update.previewSegments {
                        self.previewView?.update(segments: previews)
                    }
                    if let err = update.errorMessage {
                        self.errorMessage = err
                        NSSound.beep()
                    } else if update.frameCount > 0 {
                        self.errorMessage = nil
                    }
                    self.status = maxReached ? "已达到最大帧数，请点击完成生成长图" : update.status
                }

                if maxReached { break }
            }
        }
    }

    private func receiveStreamError(_ error: Error) {
        guard isRunning else { return }
        isRunning = false
        captureStream = nil
        ingressBuffer.finish()
        errorMessage = error.localizedDescription
        status = "连续采集已停止"
        NSSound.beep()
    }

    private func presentInterface() {
        let s = context.snapshot.screen, sf = s.frame, vis = s.visibleFrame
        let sel = context.globalFrame.intersection(sf)
        let sizeText = "\(Int(context.selectionRect.width)) × \(Int(context.selectionRect.height))"
        let topH = max(0, sf.maxY - sel.maxY), botH = max(0, sel.minY - sf.minY)
        guidePanels = LongCaptureLayout.maskDescriptors(screenFrame: sf, selectionFrame: sel).map { d in
            let label = (d.innerEdge == .top && topH >= 34) || (d.innerEdge == .bottom && topH < 34 && botH >= 34) ? sizeText : nil
            let p = EditorPanel.makeOverlay(frame: d.frame, ignoresMouseEvents: true)
            p.contentView = LongCaptureMaskView(frame: CGRect(origin: .zero, size: d.frame.size), innerEdge: d.innerEdge, sizeText: label)
            p.orderFrontRegardless()
            return p
        }
        if let rawFrame = LongCaptureLayout.previewFrame(visibleFrame: vis, selectionFrame: context.globalFrame) {
            let isRightSide = rawFrame.minX >= context.globalFrame.maxX
            let alignedX = isRightSide
                ? ceil(rawFrame.minX)
                : max(ceil(vis.minX), floor(rawFrame.minX))
            let maxWidth = isRightSide
                ? max(1, floor(vis.maxX - alignedX))
                : max(1, floor(rawFrame.maxX - alignedX))
            let alignedY = max(ceil(vis.minY), floor(rawFrame.minY))
            let maxHeight = max(1, floor(vis.maxY - alignedY))
            let f = CGRect(
                x: alignedX,
                y: alignedY,
                width: max(1, min(floor(rawFrame.width), maxWidth)),
                height: max(1, min(floor(rawFrame.height), maxHeight))
            )
            let displayScale = max(1, s.backingScaleFactor)
            let p = EditorPanel.makeOverlay(frame: f, ignoresMouseEvents: true)
            let canvas = LongCapturePreviewView(
                frame: CGRect(origin: .zero, size: f.size),
                displayScale: displayScale
            )
            p.contentView = canvas
            p.orderFrontRegardless()
            previewPanel = p
            previewView = canvas
            previewViewport = LongCapturePreviewViewport(
                logicalSize: f.size,
                backingScaleFactor: displayScale
            )
        }
        let bar = EditorPanel.makeOverlay(frame: LongCaptureLayout.actionBarFrame(visibleFrame: vis, selectionFrame: context.globalFrame))
        bar.contentView = NSHostingView(rootView: LongCaptureActionBarView(session: self))
        bar.orderFrontRegardless()
        actionPanel = bar
    }

    private func setPanelsVisible(_ visible: Bool) {
        if visible {
            guidePanels.forEach { $0.orderFrontRegardless() }
            previewPanel?.orderFrontRegardless()
            actionPanel?.orderFrontRegardless()
        } else {
            guidePanels.forEach { $0.orderOut(nil) }
            previewPanel?.orderOut(nil)
            actionPanel?.orderOut(nil)
        }
    }

    private func close() {
        guard !isClosed else { return }
        isClosed = true
        isExporting = false
        hasReadyImage = false
        cachedFinalImage = nil
        ingressBuffer.cancelAndClear()
        [startupTask, workerTask].forEach { $0?.cancel() }
        startupTask = nil; workerTask = nil
        EditorPanel.retire(guidePanels); guidePanels.removeAll()
        EditorPanel.retire(previewPanel); previewPanel = nil
        previewView = nil
        previewViewport = nil
        EditorPanel.retire(actionPanel); actionPanel = nil
        frameCount = 0
        let worker = stitchWorker
        Task { await worker.reset() }
        onFinish?()
    }
}
