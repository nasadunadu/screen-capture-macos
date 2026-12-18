import AppKit
import CoreGraphics
import CoreMedia
import ScreenCaptureKit

struct WindowCandidate {
    let window: SCWindow
    let globalFrame, localFrame: CGRect
    let title: String
}

struct DisplaySnapshot {
    let screen: NSScreen
    let display: SCDisplay
    let ownApplication: SCRunningApplication?
    let displayBounds: CGRect
    let image: CGImage
    let windows: [WindowCandidate]
}

struct ScreenDisplayCandidate: Equatable {
    let displayID: CGDirectDisplayID
    let frame: CGRect
}

enum ScreenDisplayMatcher {
    static func selectDisplayID(preferredID: CGDirectDisplayID?, preferredFrame: CGRect, currentScreens: [ScreenDisplayCandidate], availableDisplayIDs: [CGDirectDisplayID]) -> CGDirectDisplayID? {
        guard !availableDisplayIDs.isEmpty else { return nil }
        let available = Set(availableDisplayIDs)
        if let preferredID, available.contains(preferredID) { return preferredID }
        let matching = currentScreens.filter { available.contains($0.displayID) }
        if let best = matching.max(by: { $0.frame.overlapArea(preferredFrame) < $1.frame.overlapArea(preferredFrame) }),
           best.frame.overlapArea(preferredFrame) > 0 { return best.displayID }
        return matching.first?.displayID ?? availableDisplayIDs.first
    }
}

enum CaptureServiceError: LocalizedError {
    case permissionDenied, displayUnavailable, captureFailed
    var errorDescription: String? {
        switch self {
        case .permissionDenied: "需要屏幕录制权限才能截图。请在系统设置的隐私与安全性中允许 Screen Capture。"
        case .displayUnavailable: "找不到光标所在的显示器。"
        case .captureFailed: "系统没有返回可用的截图。"
        }
    }
    var needsPermissionRecovery: Bool { self == .permissionDenied }
}

@MainActor
final class ScreenCaptureService {
    func screenUnderPointer() -> NSScreen? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(p) } ?? NSScreen.main
    }

    func captureDisplay(on requestedScreen: NSScreen? = nil, includeWindows: Bool = true) async throws -> DisplaySnapshot {
        if !ScreenCapturePermission.isGranted { _ = ScreenCapturePermission.request() }
        guard let preferred = requestedScreen ?? screenUnderPointer() else { throw CaptureServiceError.displayUnavailable }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            ScreenCapturePermission.markAccessConfirmed()
        } catch { throw ScreenCapturePermission.isGranted ? error : CaptureServiceError.permissionDenied }

        let currentScreens = NSScreen.screens.compactMap { s in displayID(for: s).map { ScreenDisplayCandidate(displayID: $0, frame: s.frame) } }
        guard let targetID = ScreenDisplayMatcher.selectDisplayID(preferredID: displayID(for: preferred), preferredFrame: preferred.frame, currentScreens: currentScreens, availableDisplayIDs: content.displays.map(\.displayID)),
              let display = content.displays.first(where: { $0.displayID == targetID }),
              let screen = NSScreen.screens.first(where: { displayID(for: $0) == targetID })
                ?? NSScreen.screens.max(by: { $0.frame.overlapArea(preferred.frame) < $1.frame.overlapArea(preferred.frame) }) ?? NSScreen.main else {
            throw CaptureServiceError.displayUnavailable
        }
        let ownID = Bundle.main.bundleIdentifier, ownApp = content.applications.first { $0.bundleIdentifier == ownID }
        let filter = makeDisplayFilter(display: display, content: content, ownApp: ownApp)
        let cfg = makeConfig(logicalSize: screen.frame.size, scale: nativeScale(for: screen, displayID: targetID), showsCursor: AppSettings.shared.captureCursor, screen: screen)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        let bounds = CGDisplayBounds(targetID)
        let candidates: [WindowCandidate] = includeWindows ? content.windows.compactMap { w in
            guard w.isOnScreen, w.windowID != 0, w.owningApplication?.bundleIdentifier != ownID,
                  w.frame.width >= 40, w.frame.height >= 30, w.frame.intersects(bounds) else { return nil }
            let global = CaptureGeometry.appKitFrame(for: w.frame, displayBounds: bounds, screenFrame: screen.frame)
            return WindowCandidate(window: w, globalFrame: global, localFrame: CaptureGeometry.localFrame(globalFrame: global, on: screen), title: w.title ?? w.owningApplication?.applicationName ?? "窗口")
        } : []
        return DisplaySnapshot(screen: screen, display: display, ownApplication: ownApp, displayBounds: bounds, image: image, windows: candidates)
    }

    func captureWindow(_ candidate: WindowCandidate) async throws -> CGImage {
        let screen = NSScreen.screens.first { $0.frame.intersects(candidate.globalFrame) } ?? NSScreen.main
        let cfg = makeConfig(logicalSize: candidate.window.frame.size, scale: screen.map { nativeScale(for: $0) } ?? 2, showsCursor: AppSettings.shared.captureCursor, screen: screen)
        cfg.ignoreShadowsSingleWindow = false
        return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: candidate.window), configuration: cfg)
    }

    func captureRegion(snapshot: DisplaySnapshot, selection: CGRect) async throws -> CGImage {
        let (filter, cfg) = regionCapture(snapshot: snapshot, selection: selection)
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }

    func startRegionCaptureStream(snapshot: DisplaySnapshot, selection: CGRect, onFrame: @escaping RegionCaptureStream.FrameHandler, onError: @escaping RegionCaptureStream.ErrorHandler) async throws -> RegionCaptureStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == snapshot.display.displayID }) else { throw CaptureServiceError.displayUnavailable }
        let ownApp = content.applications.first { $0.bundleIdentifier == Bundle.main.bundleIdentifier } ?? snapshot.ownApplication
        let filter = makeDisplayFilter(display: display, content: content, ownApp: ownApp)
        let (_, cfg) = regionCapture(snapshot: snapshot, selection: selection, filter: filter)
        cfg.minimumFrameInterval = LongCapturePipelinePolicy.minimumFrameInterval
        cfg.queueDepth = LongCapturePipelinePolicy.queueDepth
        cfg.showsCursor = false
        let stream = RegionCaptureStream(filter: filter, configuration: cfg, frameHandler: onFrame, errorHandler: onError)
        // Seed Frame 0 BEFORE starting SCStream so initial static state strictly precedes any stream scroll frame
        // and uses the exact same normalized color space / BGRA layout.
        if let initialFrame = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
            let targetSpace = CGColorSpace(name: cfg.colorSpaceName)
                ?? CGColorSpace(name: CGColorSpace.sRGB)
                ?? CGColorSpaceCreateDeviceRGB()
            await onFrame(RegionCaptureStream.normalizedFrameImage(initialFrame, targetColorSpace: targetSpace))
        }
        try await stream.start()
        return stream
    }

    private func regionCapture(snapshot: DisplaySnapshot, selection: CGRect, filter supplied: SCContentFilter? = nil) -> (SCContentFilter, SCStreamConfiguration) {
        let filter = supplied ?? SCContentFilter(display: snapshot.display, excludingApplications: snapshot.ownApplication.map { [$0] } ?? [], exceptingWindows: [])
        let fixed = selection.integral.intersection(CGRect(origin: .zero, size: snapshot.screen.frame.size))
        let cfg = makeConfig(logicalSize: fixed.size, scale: nativeScale(for: snapshot.screen, displayID: snapshot.display.displayID), showsCursor: AppSettings.shared.captureCursor, screen: snapshot.screen)
        cfg.sourceRect = CGRect(x: fixed.minX, y: snapshot.screen.frame.height - fixed.maxY, width: fixed.width, height: fixed.height)
        return (filter, cfg)
    }

    private func makeDisplayFilter(display: SCDisplay, content: SCShareableContent, ownApp: SCRunningApplication?) -> SCContentFilter {
        if let ownApp { return SCContentFilter(display: display, excludingApplications: [ownApp], exceptingWindows: []) }
        return SCContentFilter(display: display, excludingWindows: content.windows.filter { $0.owningApplication?.bundleIdentifier == Bundle.main.bundleIdentifier })
    }

    nonisolated static func preferredColorSpaceName(supportsDisplayP3: Bool, forceSRGB: Bool) -> CFString {
        (!forceSRGB && supportsDisplayP3) ? CGColorSpace.displayP3 : CGColorSpace.sRGB
    }

    private func makeConfig(logicalSize: CGSize, scale: CGFloat, showsCursor: Bool, screen: NSScreen?) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration(), px = CaptureGeometry.nativePixelSize(logicalSize: logicalSize, scale: scale)
        cfg.width = Int(px.width); cfg.height = Int(px.height); cfg.showsCursor = showsCursor
        cfg.shouldBeOpaque = false; cfg.captureResolution = .best; cfg.scalesToFit = false
        cfg.preservesAspectRatio = true; cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = Self.preferredColorSpaceName(
            supportsDisplayP3: screen?.colorSpace?.cgColorSpace?.isWideGamutRGB ?? false,
            forceSRGB: AppSettings.shared.forceSRGBExport
        )
        return cfg
    }

    private func nativeScale(for screen: NSScreen, displayID: CGDirectDisplayID? = nil) -> CGFloat {
        if let id = displayID ?? self.displayID(for: screen), let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 {
            return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
        }
        return max(1, screen.backingScaleFactor)
    }

    private func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        let raw = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
        if let n = raw as? NSNumber, n.uint32Value != 0 { return n.uint32Value }
        if let id = raw as? CGDirectDisplayID, id != 0 { return id }
        return nil
    }
}

private extension CGRect {
    func overlapArea(_ other: CGRect) -> CGFloat {
        guard origin.x.isFinite, origin.y.isFinite, width.isFinite, height.isFinite,
              other.origin.x.isFinite, other.origin.y.isFinite, other.width.isFinite, other.height.isFinite else { return 0 }
        let i = intersection(other); return (i.isNull || i.isEmpty) ? 0 : i.width * i.height
    }
}
