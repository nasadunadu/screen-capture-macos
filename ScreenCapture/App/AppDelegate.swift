import AppKit
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let captureShortcutIDs: ClosedRange<UInt32> = 1...7
    private var hotKeys: HotKeyManager?
    private var cancellables: Set<AnyCancellable> = []
    private var isRecordingShortcut = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("Global capture shortcut listener")
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.setActivationPolicy(.regular)
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"), let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
        hotKeys = HotKeyManager()
        Self.observeShortcuts(settings: .shared) { [weak self] in self?.registerShortcuts() }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: .shortcutRecordingDidStart).sink { [weak self] _ in
            self?.isRecordingShortcut = true
            self?.hotKeys?.unregister(ids: self?.captureShortcutIDs ?? 1...7)
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: .shortcutRecordingDidEnd).sink { [weak self] _ in
            self?.isRecordingShortcut = false
            self?.registerShortcuts()
        }.store(in: &cancellables)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        ScreenCapturePermission.handleApplicationDidBecomeActive()
    }

    static func observeShortcuts(settings: AppSettings, onChange: @escaping () -> Void) -> AnyCancellable {
        let primary = Publishers.CombineLatest4(settings.$normalShortcut, settings.$longCaptureShortcut, settings.$windowShortcut, settings.$fullScreenShortcut)
        let secondary = Publishers.CombineLatest3(settings.$previousAreaShortcut, settings.$presetAreaShortcut, settings.$delayedFullScreenShortcut)
        return primary.combineLatest(secondary).receive(on: DispatchQueue.main).sink { _ in onChange() }
    }

    private func registerShortcuts() {
        guard !isRecordingShortcut else { return }
        hotKeys?.unregister(ids: captureShortcutIDs)
        let s = AppSettings.shared
        let bindings: [(UInt32, KeyboardShortcutDefinition?, CaptureMode)] = [
            (1, s.normalShortcut, .region), (2, s.longCaptureShortcut, .longCapture),
            (3, s.windowShortcut, .window), (4, s.fullScreenShortcut, .fullScreen),
            (5, s.previousAreaShortcut, .previousArea), (6, s.presetAreaShortcut, .presetArea),
            (7, s.delayedFullScreenShortcut, .delayedFullScreen)
        ]
        let failures = bindings.compactMap { id, shortcut, mode -> String? in
            guard let shortcut else { return nil }
            let ok = hotKeys?.register(id: id, keyCode: shortcut.key.keyCode, modifiers: shortcut.modifiers) {
                CaptureCoordinator.shared.begin(mode)
            } ?? false
            return ok ? nil : mode.title
        }
        s.setShortcutRegistrationFailures(failures)
    }
}
