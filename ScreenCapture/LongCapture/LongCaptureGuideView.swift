import AppKit

enum LongCaptureMaskEdge: Equatable { case top, bottom, left, right }

struct LongCaptureMaskDescriptor { let frame: CGRect; let innerEdge: LongCaptureMaskEdge }

enum LongCaptureLayout {
    static func maskDescriptors(screenFrame: CGRect, selectionFrame: CGRect) -> [LongCaptureMaskDescriptor] {
        let s = selectionFrame.intersection(screenFrame)
        return [
            LongCaptureMaskDescriptor(frame: CGRect(x: screenFrame.minX, y: s.maxY, width: screenFrame.width, height: max(0, screenFrame.maxY - s.maxY)), innerEdge: .top),
            LongCaptureMaskDescriptor(frame: CGRect(x: screenFrame.minX, y: screenFrame.minY, width: screenFrame.width, height: max(0, s.minY - screenFrame.minY)), innerEdge: .bottom),
            LongCaptureMaskDescriptor(frame: CGRect(x: screenFrame.minX, y: s.minY, width: max(0, s.minX - screenFrame.minX), height: s.height), innerEdge: .left),
            LongCaptureMaskDescriptor(frame: CGRect(x: s.maxX, y: s.minY, width: max(0, screenFrame.maxX - s.maxX), height: s.height), innerEdge: .right)
        ].filter { $0.frame.width >= 1 && $0.frame.height >= 1 }
    }

    static func previewFrame(visibleFrame: CGRect, selectionFrame: CGRect) -> CGRect? {
        let gap: CGFloat = 12, desiredW = min(selectionFrame.width, visibleFrame.width * 0.48), minUseful = min(240, desiredW)
        let rightSpace = visibleFrame.maxX - selectionFrame.maxX - gap, leftSpace = selectionFrame.minX - visibleFrame.minX - gap
        let (x, width): (CGFloat, CGFloat)
        if rightSpace >= minUseful { width = min(desiredW, rightSpace); x = selectionFrame.maxX + gap }
        else if leftSpace >= minUseful { width = min(desiredW, leftSpace); x = selectionFrame.minX - width - gap }
        else { return nil }
        let h = min(selectionFrame.height, visibleFrame.height - 16)
        return CGRect(x: x, y: min(max(selectionFrame.maxY - h, visibleFrame.minY + 8), visibleFrame.maxY - h - 8), width: width, height: h)
    }

    static func actionBarFrame(visibleFrame: CGRect, selectionFrame: CGRect) -> CGRect {
        let h: CGFloat = 62, prefW = min(max(356, selectionFrame.width * 0.74), min(500, visibleFrame.width - 16))
        let cx = min(max(selectionFrame.midX - prefW / 2, visibleFrame.minX + 8), visibleFrame.maxX - prefW - 8)
        let belowY = selectionFrame.minY - h - 8, aboveY = selectionFrame.maxY + 8
        let rSpace = visibleFrame.maxX - selectionFrame.maxX - 8, lSpace = selectionFrame.minX - visibleFrame.minX - 8
        if belowY >= visibleFrame.minY { return CGRect(x: cx, y: belowY, width: prefW, height: h) }
        if aboveY + h <= visibleFrame.maxY { return CGRect(x: cx, y: aboveY, width: prefW, height: h) }
        if rSpace >= 220 { return CGRect(x: selectionFrame.maxX + 8, y: max(visibleFrame.minY + 8, selectionFrame.minY), width: min(prefW, rSpace), height: h) }
        if lSpace >= 220 { let w = min(prefW, lSpace); return CGRect(x: selectionFrame.minX - w - 8, y: max(visibleFrame.minY + 8, selectionFrame.minY), width: w, height: h) }
        let cw = min(380, max(240, min(visibleFrame.width - 16, max(240, selectionFrame.width - 16))))
        let ix = min(max(selectionFrame.maxX - cw - 8, visibleFrame.minX + 8), visibleFrame.maxX - cw - 8)
        return CGRect(x: ix, y: max(visibleFrame.minY + 8, selectionFrame.minY + 8), width: cw, height: h)
    }
}

final class LongCaptureMaskView: NSView {
    private let innerEdge: LongCaptureMaskEdge
    private let sizeText: String?

    init(frame: CGRect, innerEdge: LongCaptureMaskEdge, sizeText: String? = nil) {
        self.innerEdge = innerEdge; self.sizeText = sizeText; super.init(frame: frame)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.48).setFill(); bounds.fill()
        CaptureAppearance.selectionColor.setFill()
        let t: CGFloat = 3
        let edge: CGRect = switch innerEdge {
        case .top: CGRect(x: 0, y: 0, width: bounds.width, height: t)
        case .bottom: CGRect(x: 0, y: bounds.maxY - t, width: bounds.width, height: t)
        case .left: CGRect(x: bounds.maxX - t, y: 0, width: t, height: bounds.height)
        case .right: CGRect(x: 0, y: 0, width: t, height: bounds.height)
        }
        edge.fill()
        guard let sizeText, bounds.width >= 230, bounds.height >= 34 else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white]
        let text = "  \(sizeText)  ·  滚动页面开始采集  ", tSize = text.size(withAttributes: attrs)
        let badge = CGRect(x: 8, y: innerEdge == .top ? 7 : bounds.maxY - 35, width: min(tSize.width + 10, bounds.width - 16), height: 28)
        CaptureAppearance.selectionColor.withAlphaComponent(0.95).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 7, yRadius: 7).fill()
        text.draw(at: CGPoint(x: badge.minX + 5, y: badge.midY - tSize.height / 2), withAttributes: attrs)
    }
}
