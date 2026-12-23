import AppKit
import SwiftUI

final class LongCapturePreviewView: NSView {
    private var segments: [LongCapturePreviewSegment] = []
    private let fallbackScale: CGFloat

    init(frame: CGRect, displayScale: CGFloat) {
        self.fallbackScale = max(1, displayScale)
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isOpaque: Bool { false }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsScale = max(1, window?.backingScaleFactor ?? fallbackScale)
        needsDisplay = true
    }

    func update(segments: [LongCapturePreviewSegment]) {
        self.segments = segments
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let scale = max(1, window?.backingScaleFactor ?? fallbackScale)
        render(into: ctx, dirtyRect: dirtyRect, scale: scale)
    }

    func render(into ctx: CGContext, dirtyRect: CGRect, scale: CGFloat) {
        ctx.clear(dirtyRect)

        guard !segments.isEmpty, bounds.width > 0, bounds.height > 0 else { return }

        let viewW = bounds.width
        let viewH = bounds.height
        let effectiveScale = max(1, scale)

        let rawHeights: [CGFloat] = segments.map { segment in
            guard segment.image.width > 0 else { return 0 }
            return viewW * CGFloat(segment.image.height) / CGFloat(segment.image.width)
        }
        let totalHeight = rawHeights.reduce(0, +)
        guard totalHeight > 0 else { return }

        ctx.saveGState()
        ctx.clip(to: bounds)
        ctx.interpolationQuality = .high

        if totalHeight <= viewH {
            var cursorFromTop: CGFloat = 0
            for (segment, rawHeight) in zip(segments, rawHeights) {
                guard rawHeight > 0 else { continue }
                let nextCursor = cursorFromTop + rawHeight
                let snappedTop = ((viewH - cursorFromTop) * effectiveScale).rounded() / effectiveScale
                let snappedBottom = ((viewH - nextCursor) * effectiveScale).rounded() / effectiveScale
                let drawHeight = max(1 / effectiveScale, snappedTop - snappedBottom)
                let rect = CGRect(x: 0, y: snappedBottom, width: viewW, height: drawHeight)
                if rect.intersects(dirtyRect) {
                    ctx.draw(segment.image, in: rect)
                }
                cursorFromTop = nextCursor
            }
        } else {
            var cursorFromBottom: CGFloat = 0
            for idx in stride(from: segments.count - 1, through: 0, by: -1) {
                let rawHeight = rawHeights[idx]
                guard rawHeight > 0 else { continue }
                let nextCursor = cursorFromBottom + rawHeight
                let snappedBottom = (cursorFromBottom * effectiveScale).rounded() / effectiveScale
                let snappedTop = (nextCursor * effectiveScale).rounded() / effectiveScale
                let drawHeight = max(1 / effectiveScale, snappedTop - snappedBottom)
                let rect = CGRect(x: 0, y: snappedBottom, width: viewW, height: drawHeight)
                if rect.intersects(dirtyRect) {
                    ctx.draw(segments[idx].image, in: rect)
                }
                cursorFromBottom = nextCursor
                if cursorFromBottom >= viewH {
                    break
                }
            }
        }

        ctx.restoreGState()
    }
}

struct LongCaptureActionBarView: View {
    static let actionButtonAssetNames: [String] = ["toolbar_save_as", "toolbar_cancel", "toolbar_confirm"]

    private enum ButtonRole {
        case normal, destructive, confirm
    }

    private static let confirmTint = Color(red: 0.18, green: 0.62, blue: 0.27)

    @ObservedObject var session: LongCaptureSession
    @State private var hoveredButton: String?

    var body: some View {
        let isError = session.errorMessage != nil
        let accent = isError ? Color.red : CaptureAppearance.accentSwiftUI
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(accent.opacity(0.14)).frame(width: 24, height: 24)
                    if isError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(accent)
                    } else {
                        ToolbarAssetIcon(name: "toolbar_long_capture", size: 16)
                    }
                }
                Text(session.errorMessage ?? session.status)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isError ? Color.red : Color.primary.opacity(0.88))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1, height: 18)

            HStack(spacing: 3) {
                actionButton(
                    id: "saveAs",
                    asset: "toolbar_save_as",
                    iconSize: 18,
                    enabled: session.canComplete,
                    role: .normal,
                    help: "保存到本地",
                    action: session.saveAs
                )
                actionButton(
                    id: "cancel",
                    asset: "toolbar_cancel",
                    iconSize: 17,
                    enabled: !session.isExporting,
                    role: .destructive,
                    help: "取消长截图 Esc",
                    action: session.cancel
                )
                actionButton(
                    id: "confirm",
                    asset: "toolbar_confirm",
                    iconSize: 18,
                    enabled: session.canComplete,
                    role: .confirm,
                    help: "完成长截图",
                    action: session.finish
                )
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .floatingGlassChrome(cornerRadius: 13)
        .padding(8)
    }

    private func actionButton(
        id: String,
        asset: String,
        iconSize: CGFloat,
        enabled: Bool,
        role: ButtonRole,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredButton == id && enabled
        let fill: Color = if !hovered {
            .clear
        } else {
            switch role {
            case .normal: Color.primary.opacity(0.07)
            case .destructive: Color.red.opacity(0.12)
            case .confirm: Self.confirmTint.opacity(0.14)
            }
        }

        return Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(fill)
                if hovered, role == .confirm {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Self.confirmTint.opacity(0.36), lineWidth: 1)
                }
                ToolbarAssetIcon(name: asset, size: iconSize)
            }
            .frame(width: 34, height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.38)
        .onHover { inside in
            if inside {
                hoveredButton = id
            } else if hoveredButton == id {
                hoveredButton = nil
            }
        }
        .help(help)
    }
}
