import AppKit
import SwiftUI

enum SelectionResult { case region(RegionSelectionResult), window(WindowCandidate) }
enum RegionSelectionAction: Equatable { case edit(initialTool: AnnotationTool?), defaultExport, saveAs, longCapture }

struct RegionSelectionResult {
    let rect: CGRect
    let image: CGImage
    let style: AnnotationStyle
    let action: RegionSelectionAction
}

@MainActor
final class SelectionOverlayController: NSObject {
    private let snapshot: DisplaySnapshot
    private let mode: CaptureMode
    private var panel: EditorPanel?
    private weak var selectionView: SelectionOverlayView?
    private let document = AnnotationDocument()
    private let toolbarState = AnnotationToolbarPresentationState()
    var onResult: ((SelectionResult) -> Void)?
    var onCancel: (() -> Void)?

    init(snapshot: DisplaySnapshot, mode: CaptureMode) {
        self.snapshot = snapshot; self.mode = mode; super.init()
    }

    func present() {
        let frame = snapshot.screen.frame
        let panel = EditorPanel.makeOverlay(frame: frame, styleMask: [.borderless])
        panel.acceptsMouseMovedEvents = true
        let view = SelectionOverlayView(frame: CGRect(origin: .zero, size: frame.size), snapshot: snapshot, mode: mode, document: document, toolbarPresentationState: toolbarState)
        let defaultAction: RegionSelectionAction = mode == .longCapture ? .longCapture : .defaultExport
        view.onResult = { [weak self] in self?.finish(with: $0) }
        view.onConfirm = { [weak self] in guard let self else { return }; selectionView?.complete(action: defaultAction, style: document.style) }
        view.onCancel = { [weak self] in self?.cancel() }
        let toolbar = AnnotationToolbarView(
            document: document, presentationState: toolbarState, supportsLongCapture: mode != .longCapture,
            allowsAnnotation: mode != .longCapture,
            onLongCapture: { [weak self] in self?.selectionView?.complete(action: .longCapture, style: self?.document.style ?? AnnotationStyle()) },
            onSave: { [weak self] in guard let self else { return }; selectionView?.complete(action: defaultAction, style: document.style) },
            onSaveAs: { [weak self] in self?.selectionView?.complete(action: .saveAs, style: self?.document.style ?? AnnotationStyle()) },
            onCancel: { [weak self] in self?.cancel() }
        )
        view.installToolbar(NSHostingView(rootView: toolbar))
        panel.contentView = view
        self.panel = panel; selectionView = view
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil); panel.makeFirstResponder(view)
    }

    func selectPreset(size: CGSize) {
        let canvas = snapshot.screen.frame.size, p = NSEvent.mouseLocation
        let w = min(size.width, canvas.width), h = min(size.height, canvas.height)
        let rect = CGRect(
            x: min(max(0, p.x - snapshot.screen.frame.minX - w / 2), canvas.width - w),
            y: min(max(0, p.y - snapshot.screen.frame.minY - h / 2), canvas.height - h),
            width: w, height: h
        )
        guard let img = CaptureGeometry.crop(image: snapshot.image, selection: rect, canvasSize: canvas) else { cancel(); return }
        finish(with: .region(RegionSelectionResult(rect: rect, image: img, style: document.style, action: .edit(initialTool: nil))))
    }

    func selectPrevious(rect: CGRect) {
        let clamped = rect.intersection(CGRect(origin: .zero, size: snapshot.screen.frame.size))
        guard clamped.width > 4, clamped.height > 4,
              let img = CaptureGeometry.crop(image: snapshot.image, selection: clamped, canvasSize: snapshot.screen.frame.size) else {
            present(); return
        }
        finish(with: .region(RegionSelectionResult(rect: clamped, image: img, style: document.style, action: .edit(initialTool: nil))))
    }

    private func finish(with result: SelectionResult) { teardown(); onResult?(result) }
    func cancel() { teardown(); onCancel?() }

    private func teardown() {
        AnnotationColorPanelPresenter.shared.dismiss()
        let p = panel; panel = nil
        selectionView?.tearDownSubviews(); selectionView = nil
        EditorPanel.retire(p)
    }
}

@MainActor
final class SelectionOverlayView: NSView {
    private enum DragOp: Equatable { case creating, moving, resizing(SelectionHandle) }

    private let screen: NSScreen
    private let sourceImage: CGImage
    private let windows: [WindowCandidate]
    private let mode: CaptureMode
    private let document: AnnotationDocument
    private let toolbarState: AnnotationToolbarPresentationState
    private let backgroundLayer = CALayer(), dimLayer = CAShapeLayer()
    private var selection: CGRect = .zero, selectionAtDragStart: CGRect = .zero
    private var dragOrigin: CGPoint?, dragOp: DragOp?, hoveredWindow: WindowCandidate?
    private weak var annotationCanvas: AnnotationCanvasView?
    private var toolbarHost: NSView?, cachedToolbarSize: CGSize?
    var onResult: ((SelectionResult) -> Void)?
    var onConfirm, onCancel: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    convenience init(frame: CGRect, snapshot: DisplaySnapshot, mode: CaptureMode, document: AnnotationDocument, toolbarPresentationState: AnnotationToolbarPresentationState = AnnotationToolbarPresentationState()) {
        self.init(frame: frame, image: snapshot.image, screen: snapshot.screen, windows: snapshot.windows, mode: mode, document: document, toolbarPresentationState: toolbarPresentationState)
    }

    init(frame: CGRect, image: CGImage, screen: NSScreen, windows: [WindowCandidate], mode: CaptureMode, document: AnnotationDocument, toolbarPresentationState: AnnotationToolbarPresentationState = AnnotationToolbarPresentationState()) {
        self.screen = screen; self.sourceImage = image; self.windows = windows
        self.mode = mode; self.document = document; self.toolbarState = toolbarPresentationState
        super.init(frame: frame)
        wantsLayer = true
        backgroundLayer.contents = image; backgroundLayer.contentsGravity = .resize; backgroundLayer.frame = bounds; backgroundLayer.zPosition = -2
        dimLayer.fillRule = .evenOdd; dimLayer.fillColor = NSColor.black.withAlphaComponent(0.48).cgColor; dimLayer.frame = bounds; dimLayer.zPosition = -1
        layer?.addSublayer(backgroundLayer); layer?.addSublayer(dimLayer)
        updateDimMask()
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .inVisibleRect], owner: self, userInfo: nil))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard mode != .window, selection.width >= 6, selection.height >= 6 else { return super.hitTest(point) }
        if let toolbarHost, !toolbarHost.isHidden, toolbarHost.frame.contains(point) { return super.hitTest(point) }
        if shadowControlFrame(for: selection).contains(point) { return self }
        if document.elements.isEmpty, SelectionGeometry.handle(at: point, in: selection) != nil { return self }
        if document.tool == .select, document.elements.isEmpty, selection.contains(point) { return self }
        return super.hitTest(point)
    }

    override func resetCursorRects() {}

    override func draw(_ dirtyRect: NSRect) {
        let visible = activeSelectionRect
        guard visible.width > 0, visible.height > 0 else {
            let hint = mode == .window
                ? "移动光标并点击窗口 · Esc 取消"
                : (mode == .longCapture ? "拖动选择长截图区域 · 松开后可调整 · 回车开始滚动 · Esc 取消" : "拖动选择截图区域 · 松开后可调整 · Esc 取消")
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor.white]
            let s = hint.size(withAttributes: attrs)
            drawBadge(hint, in: CGRect(x: bounds.midX - s.width / 2 - 14, y: bounds.midY - 19, width: s.width + 28, height: 38),
                      fill: NSColor.black.withAlphaComponent(0.72), radius: 9, attrs: attrs, centered: true)
            return
        }
        let border = NSBezierPath(rect: visible.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 2; CaptureAppearance.selectionColor.setStroke(); border.stroke()
        drawCornerBrackets(for: visible)
        if mode != .window { drawSelectionHeader(for: visible) }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard mode == .window else {
            if document.tool == .select, document.elements.isEmpty, selection.width >= 6, selection.contains(p) { NSCursor.openHand.set() }
            else if selection.width >= 6 { NSCursor.arrow.set() }
            return
        }
        let next = windows.first { $0.localFrame.contains(p) }
        if next?.window.windowID != hoveredWindow?.window.windowID { hoveredWindow = next; updateDimMask(); needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if mode == .window { if let hoveredWindow { onResult?(.window(hoveredWindow)) }; return }
        if selection.width >= 6, selection.height >= 6, shadowControlFrame(for: selection).contains(p) {
            AppSettings.shared.shadowEnabled.toggle(); needsDisplay = true; return
        }
        if annotationCanvas != nil, !document.elements.isEmpty { return }
        dragOrigin = p; selectionAtDragStart = selection; annotationCanvas?.isHidden = true
        if document.elements.isEmpty, selection.width >= 6, selection.height >= 6, let h = SelectionGeometry.handle(at: p, in: selection) {
            dragOp = .resizing(h)
        } else if document.tool == .select, document.elements.isEmpty, selection.width >= 6, selection.height >= 6, selection.contains(p) {
            dragOp = .moving; NSCursor.closedHand.set()
        } else {
            dragOp = .creating; selection = CGRect(origin: p, size: .zero); selectionAtDragStart = selection
        }
        updateDimMask(); needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let o = dragOrigin, let dragOp, mode != .window else { return }
        let p = convert(event.locationInWindow, from: nil)
        switch dragOp {
        case .creating: selection = CGRect(x: min(o.x, p.x), y: min(o.y, p.y), width: abs(p.x - o.x), height: abs(p.y - o.y)).intersection(bounds)
        case .moving:   NSCursor.closedHand.set(); selection = SelectionGeometry.moved(rect: selectionAtDragStart, by: CGSize(width: p.x - o.x, height: p.y - o.y), inside: bounds)
        case let .resizing(h): selection = SelectionGeometry.resized(rect: selectionAtDragStart, handle: h, to: p, inside: bounds)
        }
        updateDimMask()
        if dragOp != .creating { layoutToolbar(for: selection) }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard mode != .window else { return }
        let wasCreating = (dragOp == .creating)
        selection = selection.integral.intersection(bounds)
        if selection.width < 6 || selection.height < 6 { selection = .zero }
        dragOrigin = nil; dragOp = nil; updateDimMask(); needsDisplay = true
        if selection.width >= 6, selection.height >= 6 {
            if mode != .longCapture { installAnnotationCanvas() }
            let toolbarGlobalFrame = layoutToolbar(for: selection)
            if wasCreating, AppSettings.shared.snapPointerToConfirm, window != nil, let toolbarGlobalFrame {
                let target = AnnotationEditorLayout.confirmButtonCenter(in: toolbarGlobalFrame)
                let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
                let quartz = CaptureGeometry.quartzPoint(fromAppKit: target, primaryScreenHeight: primaryHeight)
                CGWarpMouseCursorPosition(quartz)
                CGAssociateMouseAndMouseCursorPosition(1)
                NSCursor.arrow.set()
            } else if document.tool == .select {
                NSCursor.openHand.set()
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?() }
        else if event.keyCode == 36 || event.keyCode == 76 { onConfirm?() }
        else { super.keyDown(with: event) }
    }

    func installToolbar(_ toolbar: NSView) {
        toolbar.removeFromSuperview(); toolbar.frame = .zero; toolbar.autoresizingMask = []
        addSubview(toolbar, positioned: .above, relativeTo: nil)
        toolbarHost = toolbar; cachedToolbarSize = nil; toolbar.isHidden = true
    }

    func keepToolbarVisible() { toolbarHost?.isHidden = false }

    func tearDownSubviews() {
        annotationCanvas?.removeFromSuperview(); annotationCanvas = nil
        toolbarHost?.removeFromSuperview(); toolbarHost = nil; cachedToolbarSize = nil
    }

    func complete(action: RegionSelectionAction, style: AnnotationStyle) {
        let fixed = selection.integral.intersection(bounds)
        guard fixed.width >= 6, fixed.height >= 6,
              let cropped = CaptureGeometry.crop(image: sourceImage, selection: fixed, canvasSize: bounds.size) else { return }
        let img = action == .longCapture ? cropped : (annotationCanvas?.renderedImage() ?? cropped)
        onResult?(.region(RegionSelectionResult(rect: fixed, image: img, style: style, action: action)))
    }

    private var activeSelectionRect: CGRect { mode == .window ? (hoveredWindow?.localFrame ?? .zero) : selection }

    private func updateDimMask() {
        let path = CGMutablePath(); path.addRect(bounds)
        let cut = activeSelectionRect; if cut.width > 0, cut.height > 0 { path.addRect(cut) }
        CATransaction.begin(); CATransaction.setDisableActions(true); dimLayer.path = path; CATransaction.commit()
    }

    @discardableResult
    private func layoutToolbar(for localRect: CGRect) -> CGRect? {
        guard mode != .window, let toolbarHost else { return nil }
        let desired = cachedToolbarSize ?? {
            let f = toolbarHost.fittingSize; let s = CGSize(width: ceil(f.width), height: max(40, ceil(f.height)))
            if s.width > 10 { cachedToolbarSize = s }; return s
        }()
        let layout = AnnotationEditorLayout.toolbarLayout(visibleFrame: screen.visibleFrame, selectionFrame: localRect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY), desiredSize: desired)
        toolbarState.placement = layout.placement
        toolbarHost.frame = layout.frame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY).integral
        keepToolbarVisible()
        return layout.frame
    }

    private func installAnnotationCanvas() {
        guard document.elements.isEmpty else { annotationCanvas?.isHidden = false; return }
        let fixed = selection.integral.intersection(bounds), canvasFrame = fixed.insetBy(dx: 2, dy: 2)
        guard fixed.width >= 6, fixed.height >= 6, canvasFrame.width >= 2, canvasFrame.height >= 2,
              let img = CaptureGeometry.crop(image: sourceImage, selection: fixed, canvasSize: bounds.size) else { return }
        annotationCanvas?.removeFromSuperview()
        let canvas = AnnotationCanvasView(image: img, frame: canvasFrame, document: document)
        canvas.allowsRegionMovement = true
        canvas.onConfirm = { [weak self] in self?.onConfirm?() }
        canvas.onCancel = { [weak self] in self?.onCancel?() }
        canvas.onInteraction = { [weak self] in self?.toolbarState.dismissPopovers(); self?.keepToolbarVisible() }
        if let toolbarHost { addSubview(canvas, positioned: .below, relativeTo: toolbarHost) } else { addSubview(canvas) }
        annotationCanvas = canvas; window?.makeFirstResponder(canvas)
    }

    private func drawCornerBrackets(for r: CGRect) {
        let len: CGFloat = 19, o: CGFloat = 5.5
        let l = r.minX - o, ri = r.maxX + o, b = r.minY - o, t = r.maxY + o
        let path = NSBezierPath(); path.lineWidth = 6; path.lineCapStyle = .square; path.lineJoinStyle = .miter
        for (p1, p2, p3) in [
            (CGPoint(x: l + len, y: t), CGPoint(x: l, y: t), CGPoint(x: l, y: t - len)),
            (CGPoint(x: ri - len, y: t), CGPoint(x: ri, y: t), CGPoint(x: ri, y: t - len)),
            (CGPoint(x: l, y: b + len), CGPoint(x: l, y: b), CGPoint(x: l + len, y: b)),
            (CGPoint(x: ri - len, y: b), CGPoint(x: ri, y: b), CGPoint(x: ri, y: b + len))
        ] { path.move(to: p1); path.line(to: p2); path.line(to: p3) }
        CaptureAppearance.selectionColor.setStroke(); path.stroke()
    }

    private func selectionHeaderFrame(for r: CGRect) -> CGRect {
        let w = min(238, max(184, r.width)), h: CGFloat = 34
        let x = min(max(r.minX, bounds.minX + 2), bounds.maxX - w - 2)
        let y = r.maxY + 5 + h <= bounds.maxY - 2 ? r.maxY + 5 : max(bounds.minY + 2, r.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private func shadowControlFrame(for r: CGRect) -> CGRect {
        let h = selectionHeaderFrame(for: r); return CGRect(x: h.maxX - 88, y: h.minY, width: 88, height: h.height)
    }

    private func drawSelectionHeader(for r: CGRect) {
        let header = selectionHeaderFrame(for: r)
        drawBadge("\(Int(r.width)) × \(Int(r.height))", in: header, fill: CaptureAppearance.selectionColor, radius: 6,
                  attrs: [.font: NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.white], centered: false)
        drawBadge(AppSettings.shared.shadowEnabled ? "✓  阴影" : "○  阴影", in: shadowControlFrame(for: r),
                  fill: NSColor.black.withAlphaComponent(0.10), radius: 6,
                  attrs: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.white], centered: true)
    }

    private func drawBadge(_ text: String, in rect: CGRect, fill: NSColor, radius: CGFloat, attrs: [NSAttributedString.Key: Any], centered: Bool) {
        fill.setFill(); NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        let size = text.size(withAttributes: attrs)
        let x = centered ? rect.midX - size.width / 2 : rect.minX + 11
        text.draw(at: CGPoint(x: x, y: rect.midY - size.height / 2), withAttributes: attrs)
    }
}
