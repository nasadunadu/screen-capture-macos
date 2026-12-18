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
    @ObservedObject var session: LongCaptureSession

    var body: some View {
        let isError = session.errorMessage != nil
        let accent = isError ? Color.red : CaptureAppearance.accentSwiftUI
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(accent.opacity(0.14)).frame(width: 24, height: 24)
                    if isError {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(accent)
                    } else {
                        ToolbarAssetIcon(name: "toolbar_long_capture", size: 16)
                    }
                }
                Text(session.errorMessage ?? session.status).lineLimit(1).font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isError ? Color.red : Color.primary.opacity(0.88))
            }.frame(maxWidth: .infinity, alignment: .leading)

            Button(action: session.cancel) {
                ToolbarAssetIcon(name: "toolbar_cancel", size: 17)
                    .frame(width: 32, height: 32)
            }.buttonStyle(.plain).help("取消长截图")

            Button(action: session.finish) {
                ToolbarAssetIcon(name: "toolbar_confirm", size: 18)
                    .frame(width: 34, height: 32)
            }.buttonStyle(.plain).disabled(session.frameCount == 0).opacity(session.frameCount == 0 ? 0.38 : 1).help("完成长截图")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .floatingGlassChrome(cornerRadius: 13)
        .padding(8)
    }
}
