import AppKit
import CoreGraphics
import Foundation

enum ScreenCapturePermission {
    @MainActor private static var runtimeAccessConfirmed = false
    @MainActor private static var awaitingSystemSettingsReturn = false
    @MainActor private static var requestGate = ScreenCapturePermissionRequestGate()

    static let systemSettingsURLs = [
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    ].compactMap(URL.init(string:))

    @MainActor static var isGranted: Bool { runtimeAccessConfirmed || CGPreflightScreenCaptureAccess() }

    @MainActor @discardableResult
    static func request() -> Bool {
        let granted = isGranted
        guard requestGate.shouldRequest(isGranted: granted) else { return granted }
        return CGRequestScreenCaptureAccess()
    }

    @MainActor static func markAccessConfirmed() { runtimeAccessConfirmed = true }

    @MainActor static func openSystemSettings() {
        awaitingSystemSettingsReturn = true
        for url in systemSettingsURLs where NSWorkspace.shared.open(url) { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    @MainActor static func handleApplicationDidBecomeActive() {
        guard awaitingSystemSettingsReturn else { return }
        awaitingSystemSettingsReturn = false
        guard !isGranted else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, error in
            if error == nil { DispatchQueue.main.async { NSApp.terminate(nil) } }
        }
    }
}

struct ScreenCapturePermissionRequestGate {
    private(set) var didRequest = false

    mutating func shouldRequest(isGranted: Bool) -> Bool {
        guard !isGranted, !didRequest else { return false }
        didRequest = true
        return true
    }
}
