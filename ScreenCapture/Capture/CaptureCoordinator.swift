import AppKit
import Carbon.HIToolbox

@MainActor
final class CaptureCoordinator {
    static let shared = CaptureCoordinator()

    private let service = ScreenCaptureService()
    private var selectionController: SelectionOverlayController?
    private var editorController: AnnotationEditorController?
    private var longCaptureSession: LongCaptureSession?
    private var captureTask: Task<Void, Never>?
    private var workflowGate = CaptureWorkflowGate()
    private let previousRectKey = "previousSelectionRect"
    private let escapeHotKeyID: UInt32 = 9_000

    private init() {}

    func begin(_ mode: CaptureMode) {
        guard let token = acquireWorkflow() else { NSSound.beep(); return }
        runWorkflow(token: token) { [self] in
            if mode == .delayedFullScreen {
                try await Task.sleep(nanoseconds: UInt64(AppSettings.validDelaySeconds(AppSettings.shared.delaySeconds) * 1_000_000_000))
            }
            let snapshot = try await service.captureDisplay(includeWindows: mode == .window)
            guard !Task.isCancelled, workflowGate.isActive(token) else { finishWorkflow(token); return }
            captureTask = nil
            switch mode {
            case .fullScreen, .delayedFullScreen:
                presentEditor(image: snapshot.image, globalFrame: snapshot.screen.frame, context: nil, token: token)
            case .presetArea:
                presentSelection(snapshot: snapshot, mode: .region, token: token) {
                    $0.selectPreset(size: CGSize(width: AppSettings.shared.presetWidth, height: AppSettings.shared.presetHeight))
                }
            case .previousArea:
                if let stored = UserDefaults.standard.string(forKey: previousRectKey) {
                    presentSelection(snapshot: snapshot, mode: .region, token: token) { $0.selectPrevious(rect: NSRectFromString(stored)) }
                } else { presentSelection(snapshot: snapshot, mode: .region, token: token) }
            case .window, .longCapture, .region:
                presentSelection(snapshot: snapshot, mode: mode, token: token)
            }
        }
    }

    func startLongCapture(_ context: CaptureContext) { startLongCapture(context, token: nil) }

    private func runWorkflow(token: CaptureWorkflowToken, _ body: @escaping @MainActor () async throws -> Void) {
        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await body() }
            catch is CancellationError { finishWorkflow(token) }
            catch { if finishWorkflow(token) { show(error) } }
        }
    }

    private func presentSelection(snapshot: DisplaySnapshot, mode: CaptureMode, token: CaptureWorkflowToken, afterPresent: ((SelectionOverlayController) -> Void)? = nil) {
        let c = SelectionOverlayController(snapshot: snapshot, mode: mode)
        c.onResult = { [weak self] in self?.selectionController = nil; self?.handle(result: $0, snapshot: snapshot, token: token) }
        c.onCancel = { [weak self] in self?.selectionController = nil; self?.finishWorkflow(token) }
        selectionController = c
        if let afterPresent { afterPresent(c) } else { c.present() }
    }

    private func handle(result: SelectionResult, snapshot: DisplaySnapshot, token: CaptureWorkflowToken) {
        guard workflowGate.isActive(token) else { return }
        switch result {
        case let .region(sel):
            UserDefaults.standard.set(NSStringFromRect(sel.rect), forKey: previousRectKey)
            let global = sel.rect.offsetBy(dx: snapshot.screen.frame.minX, dy: snapshot.screen.frame.minY)
            let ctx = CaptureContext(snapshot: snapshot, selectionRect: sel.rect, globalFrame: global)
            switch sel.action {
            case let .edit(tool): presentEditor(image: sel.image, globalFrame: global, context: ctx, token: token, initialTool: tool, initialStyle: sel.style)
            case .defaultExport:  export(image: sel.image, saveAs: false, scale: snapshot.screen.backingScaleFactor, token: token)
            case .saveAs:         export(image: sel.image, saveAs: true, scale: snapshot.screen.backingScaleFactor, token: token)
            case .longCapture:    startLongCapture(ctx, token: token)
            }
        case let .window(candidate):
            runWorkflow(token: token) { [self] in
                let img = try await service.captureWindow(candidate)
                guard !Task.isCancelled, workflowGate.isActive(token) else { finishWorkflow(token); return }
                captureTask = nil; presentEditor(image: img, globalFrame: candidate.globalFrame, context: nil, token: token)
            }
        }
    }

    private func export(image: CGImage, saveAs: Bool, scale: CGFloat, token: CaptureWorkflowToken) {
        runWorkflow(token: token) { [self] in
            _ = saveAs ? try await ImageExporter.shared.saveAs(image: image, scale: scale) : try await ImageExporter.shared.performDefaultAction(image: image, scale: scale)
            captureTask = nil; finishWorkflow(token)
        }
    }

    private func presentEditor(image: CGImage, globalFrame: CGRect, context: CaptureContext?, token: CaptureWorkflowToken, initialTool: AnnotationTool? = nil, initialStyle: AnnotationStyle? = nil) {
        guard workflowGate.isActive(token) else { return }
        let ed = AnnotationEditorController(image: image, globalFrame: globalFrame, context: context, initialTool: initialTool, initialStyle: initialStyle)
        ed.onClose = { [weak self] in self?.editorController = nil; self?.finishWorkflow(token) }
        ed.onLongCapture = { [weak self] in self?.startLongCapture($0) }
        editorController = ed
    }

    private func startLongCapture(_ context: CaptureContext, token requested: CaptureWorkflowToken?) {
        guard longCaptureSession == nil else { return }
        let token: CaptureWorkflowToken
        if let requested, workflowGate.isActive(requested) { token = requested }
        else if let acquired = acquireWorkflow() { token = acquired } else { return }
        let s = LongCaptureSession(context: context, service: service)
        s.onFinish = { [weak self] in self?.longCaptureSession = nil; self?.finishWorkflow(token) }
        longCaptureSession = s; s.start()
    }

    private func acquireWorkflow() -> CaptureWorkflowToken? {
        guard let token = workflowGate.acquire() else { return nil }
        resumeEscapeHotKeyIfNeeded()
        return token
    }

    func suspendEscapeHotKey() {
        HotKeyManager.active?.unregister(id: escapeHotKeyID)
    }

    func resumeEscapeHotKeyIfNeeded() {
        guard workflowGate.isActive else { return }
        _ = HotKeyManager.active?.register(id: escapeHotKeyID, keyCode: UInt32(kVK_Escape), modifiers: 0) { [weak self] in self?.cancelActiveWorkflow() }
    }

    @discardableResult
    private func finishWorkflow(_ token: CaptureWorkflowToken) -> Bool {
        guard workflowGate.release(token) else { return false }
        captureTask = nil; HotKeyManager.active?.unregister(id: escapeHotKeyID); return true
    }

    private func cancelActiveWorkflow() {
        guard let token = workflowGate.activeToken else { return }
        captureTask?.cancel(); captureTask = nil
        if let selectionController { selectionController.cancel() }
        else if let editorController { editorController.close() }
        else if let longCaptureSession { longCaptureSession.cancel() }
        else { finishWorkflow(token) }
    }

    private func show(_ error: Error) {
        if let err = error as? CaptureServiceError, err.needsPermissionRecovery {
            let a = NSAlert(); a.alertStyle = .warning; a.messageText = "需要屏幕录制权限"
            a.informativeText = "请在“隐私与安全性 → 屏幕与系统音频录制”中允许 Screen Capture。授权后返回应用即可重新检测。"
            a.addButton(withTitle: "打开系统设置"); a.addButton(withTitle: "稍后")
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn { ScreenCapturePermission.openSystemSettings() }
            return
        }
        let a = NSAlert(error: error); a.addButton(withTitle: "知道了"); a.runModal()
    }
}
