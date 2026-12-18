import AppKit
import CoreGraphics
import Foundation
import SwiftUI

enum CaptureAppearance {
    static let selectionColor = NSColor(srgbRed: 136 / 255, green: 57 / 255, blue: 239 / 255, alpha: 1)
    static let accentSwiftUI = Color(red: 0.35, green: 0.27, blue: 0.91)
    static let confirmGradient = LinearGradient(
        colors: [Color(red: 0.37, green: 0.29, blue: 0.93), Color(red: 0.29, green: 0.21, blue: 0.84)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
}

enum CaptureMode: String, CaseIterable, Identifiable {
    case region, window, fullScreen, previousArea, presetArea, delayedFullScreen, longCapture
    var id: String { rawValue }
    var title: String {
        switch self {
        case .region: "区域截图"; case .window: "窗口截图"; case .fullScreen: "全屏截图"
        case .previousArea: "上次区域"; case .presetArea: "预设尺寸"; case .delayedFullScreen: "延时全屏"; case .longCapture: "长截图"
        }
    }
}

struct ExportOptions: Sendable {
    let format: ExportFormat
    let jpegQuality: CGFloat
    let directoryURL: URL
    let copyAfterSave, playSound: Bool
    let cornerRadius: CGFloat
    let shadowEnabled: Bool
    let forceSRGB: Bool

    init(
        format: ExportFormat,
        jpegQuality: CGFloat,
        directoryURL: URL,
        copyAfterSave: Bool,
        playSound: Bool,
        cornerRadius: CGFloat,
        shadowEnabled: Bool,
        forceSRGB: Bool = false
    ) {
        self.format = format
        self.jpegQuality = jpegQuality
        self.directoryURL = directoryURL
        self.copyAfterSave = copyAfterSave
        self.playSound = playSound
        self.cornerRadius = cornerRadius
        self.shadowEnabled = shadowEnabled
        self.forceSRGB = forceSRGB
    }
}

struct CaptureWorkflowToken: Equatable { fileprivate let value: UInt64 }

struct CaptureWorkflowGate {
    private var nextValue: UInt64 = 0
    private(set) var activeToken: CaptureWorkflowToken?
    var isActive: Bool { activeToken != nil }

    mutating func acquire() -> CaptureWorkflowToken? {
        guard activeToken == nil else { return nil }
        nextValue &+= 1; let token = CaptureWorkflowToken(value: nextValue); activeToken = token; return token
    }

    func isActive(_ token: CaptureWorkflowToken) -> Bool { activeToken == token }

    @discardableResult
    mutating func release(_ token: CaptureWorkflowToken) -> Bool {
        guard activeToken == token else { return false }; activeToken = nil; return true
    }
}

enum CaptureGeometry {
    static func nativePixelSize(logicalSize: CGSize, scale: CGFloat) -> CGSize {
        let w = logicalSize.width.isFinite && logicalSize.width > 0 ? logicalSize.width : 1
        let h = logicalSize.height.isFinite && logicalSize.height > 0 ? logicalSize.height : 1
        let s = scale.isFinite ? max(scale, 1) : 1
        return CGSize(width: max(1, ceil(w * s)), height: max(1, ceil(h * s)))
    }

    static func crop(image: CGImage, selection: CGRect, canvasSize: CGSize) -> CGImage? {
        guard canvasSize.width.isFinite, canvasSize.height.isFinite, canvasSize.width > 0, canvasSize.height > 0,
              selection.origin.x.isFinite, selection.origin.y.isFinite, selection.width.isFinite, selection.height.isFinite,
              selection.width > 0, selection.height > 0 else { return nil }
        let sx = CGFloat(image.width) / canvasSize.width, sy = CGFloat(image.height) / canvasSize.height
        let rect = CGRect(x: selection.minX * sx, y: (canvasSize.height - selection.maxY) * sy, width: selection.width * sx, height: selection.height * sy).integral
        let clamped = rect.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }
        return image.cropping(to: clamped)
    }

    static func appKitFrame(for screenCaptureFrame: CGRect, displayBounds: CGRect, screenFrame: CGRect) -> CGRect {
        CGRect(x: screenFrame.minX + (screenCaptureFrame.minX - displayBounds.minX),
               y: screenFrame.minY + displayBounds.height - (screenCaptureFrame.maxY - displayBounds.minY),
               width: screenCaptureFrame.width, height: screenCaptureFrame.height)
    }

    static func localFrame(globalFrame: CGRect, on screen: NSScreen) -> CGRect {
        globalFrame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
    }

    /// Converts an AppKit global screen point (bottom-left origin, Y up) to Quartz global coordinates (top-left origin of primary screen, Y down).
    static func quartzPoint(fromAppKit point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }
}
