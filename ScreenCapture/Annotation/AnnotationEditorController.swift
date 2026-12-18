import AppKit
import SwiftUI

struct CaptureContext {
    let snapshot: DisplaySnapshot
    let selectionRect, globalFrame: CGRect
}

final class EditorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
        isReleasedWhenClosed = false; isRestorable = false; hidesOnDeactivate = false; animationBehavior = .none
    }

    @MainActor
    static func makeOverlay(frame: CGRect, styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel], ignoresMouseEvents: Bool = false, hasShadow: Bool = false) -> EditorPanel {
        let p = EditorPanel(contentRect: frame, styleMask: styleMask, backing: .buffered, defer: false)
        p.level = .screenSaver; p.backgroundColor = .clear; p.isOpaque = false
        p.hasShadow = hasShadow; p.ignoresMouseEvents = ignoresMouseEvents
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return p
    }

    @MainActor
    static func retire(_ panel: NSPanel?) {
        guard let panel else { return }
        if let sheet = panel.attachedSheet { panel.endSheet(sheet, returnCode: .cancel) }
        (panel.childWindows ?? []).forEach { panel.removeChildWindow($0) }
        panel.parent?.removeChildWindow(panel); panel.orderOut(nil); panel.contentView = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { withExtendedLifetime(panel) {} }
    }

    @MainActor
    static func retire(_ panels: [NSPanel]) { panels.forEach { retire($0) } }
}

private final class AnnotationDimmingView: NSView {
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) { NSColor.black.withAlphaComponent(0.48).setFill(); dirtyRect.fill() }
}

@MainActor
final class AnnotationEditorRootView: NSView {
    private var toolbar: NSView?
    func addCanvas(_ canvas: NSView) { canvas.removeFromSuperview(); addSubview(canvas, positioned: .below, relativeTo: toolbar) }
    func installToolbar(_ toolbar: NSView, frame: CGRect) {
        toolbar.removeFromSuperview(); toolbar.frame = frame.integral; toolbar.autoresizingMask = []
        addSubview(toolbar, positioned: .above, relativeTo: nil); self.toolbar = toolbar; toolbar.isHidden = false
    }
    func keepToolbarVisible() { toolbar?.isHidden = false }
}

@MainActor
final class AnnotationEditorController: NSObject {
    private let image: CGImage
    private let document = AnnotationDocument()
    private let context: CaptureContext?
    private let toolbarState = AnnotationToolbarPresentationState()
    private var backingScale: CGFloat = 2
    private var dimmingPanels: [NSPanel] = []
    private var canvasPanel: EditorPanel?, canvas: AnnotationCanvasView?, exportTask: Task<Void, Never>?
    var onClose: (() -> Void)?
    var onLongCapture: ((CaptureContext) -> Void)?

    init(image: CGImage, globalFrame: CGRect, context: CaptureContext?, initialTool: AnnotationTool? = nil, initialStyle: AnnotationStyle? = nil) {
        self.image = image; self.context = context
        if let initialTool { document.tool = initialTool }
        if let initialStyle { document.style = initialStyle }
        super.init(); present(globalFrame: globalFrame)
    }

    func close() {
        AnnotationColorPanelPresenter.shared.dismiss()
        exportTask?.cancel(); exportTask = nil
        EditorPanel.retire(dimmingPanels); dimmingPanels.removeAll()
        EditorPanel.retire(canvasPanel); canvasPanel = nil; canvas = nil
        onClose?()
    }

    private func present(globalFrame requested: CGRect) {
        let screen = NSScreen.screens.first { $0.frame.intersects(requested) } ?? NSScreen.main
        backingScale = context?.snapshot.screen.backingScaleFactor ?? screen?.backingScaleFactor ?? 2
        let vis = screen?.visibleFrame ?? requested
        let frame = AnnotationEditorLayout.fittedCanvasFrame(
            requested: requested,
            imageSize: CGSize(width: image.width, height: image.height),
            visibleFrame: vis
        )

        if let screen {
            dimmingPanels = AnnotationEditorLayout.dimmingFrames(screenFrame: screen.frame, selectionFrame: frame).map { r in
                let p = EditorPanel.makeOverlay(frame: r, ignoresMouseEvents: true)
                p.contentView = AnnotationDimmingView(frame: CGRect(origin: .zero, size: r.size)); p.orderFront(nil); return p
            }
        }
        let host = NSHostingView(rootView: AnnotationToolbarView(
            document: document, presentationState: toolbarState, supportsLongCapture: context != nil,
            onLongCapture: { [weak self] in guard let self, let ctx = context else { return }; close(); onLongCapture?(ctx) },
            onSave: { [weak self] in self?.export(saveAs: false) },
            onSaveAs: { [weak self] in self?.export(saveAs: true) },
            onCancel: { [weak self] in self?.close() }
        ))
        let fit = host.fittingSize
        let layout = AnnotationEditorLayout.toolbarLayout(visibleFrame: vis, selectionFrame: frame, desiredSize: CGSize(width: ceil(fit.width), height: max(40, ceil(fit.height))))
        toolbarState.placement = layout.placement
        let rootFrame = frame.union(layout.frame)
        let panel = EditorPanel.makeOverlay(frame: rootFrame, hasShadow: true)
        let root = AnnotationEditorRootView(frame: CGRect(origin: .zero, size: rootFrame.size))
        let canvas = AnnotationCanvasView(image: image, frame: frame.offsetBy(dx: -rootFrame.minX, dy: -rootFrame.minY), document: document)
        canvas.onConfirm = { [weak self] in self?.export(saveAs: false) }
        canvas.onCancel = { [weak self] in self?.close() }
        canvas.onInteraction = { [weak self] in self?.toolbarState.dismissPopovers(); (self?.canvasPanel?.contentView as? AnnotationEditorRootView)?.keepToolbarVisible() }
        root.addCanvas(canvas); root.installToolbar(host, frame: layout.frame.offsetBy(dx: -rootFrame.minX, dy: -rootFrame.minY))
        panel.contentView = root; panel.makeKeyAndOrderFront(nil)
        self.canvasPanel = panel; self.canvas = canvas
        NSApp.activate(ignoringOtherApps: true); panel.makeKey(); root.keepToolbarVisible()
    }

    private func export(saveAs: Bool) {
        guard exportTask == nil, let rendered = canvas?.renderedImage() else { return }
        let scale = backingScale
        exportTask = Task { @MainActor [weak self] in
            do {
                let url = saveAs ? try await ImageExporter.shared.saveAs(image: rendered, scale: scale) : try await ImageExporter.shared.performDefaultAction(image: rendered, scale: scale)
                guard !Task.isCancelled else { return }
                self?.exportTask = nil; if !saveAs || url != nil { self?.close() }
            } catch is CancellationError { self?.exportTask = nil }
            catch { self?.exportTask = nil; NSAlert(error: error).runModal() }
        }
    }
}
