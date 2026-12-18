import AppKit
import CoreGraphics

enum AnnotationToolbarPlacement: Equatable { case belowSelection, aboveSelection }

enum AnnotationEditorLayout {
    struct ToolbarLayout: Equatable { let frame: CGRect; let placement: AnnotationToolbarPlacement }

    static func dimmingFrames(screenFrame: CGRect, selectionFrame: CGRect) -> [CGRect] {
        let sel = selectionFrame.intersection(screenFrame)
        guard !sel.isNull, !sel.isEmpty else { return [screenFrame] }
        return LongCaptureLayout.maskDescriptors(screenFrame: screenFrame, selectionFrame: sel).map(\.frame)
    }

    /// Fits the editor canvas inside the visible screen area while strictly preserving image aspect ratio.
    static func fittedCanvasFrame(
        requested: CGRect,
        imageSize: CGSize,
        visibleFrame: CGRect,
        toolbarReserve: CGFloat = 70,
        bottomInset: CGFloat = 60
    ) -> CGRect {
        let maxW = max(1, visibleFrame.width)
        let maxH = max(1, visibleFrame.height - toolbarReserve)
        let hasValidImage = imageSize.width.isFinite && imageSize.height.isFinite && imageSize.width > 0 && imageSize.height > 0
        let reqW = requested.width.isFinite && requested.width > 0 ? requested.width : (hasValidImage ? imageSize.width : maxW)
        let reqH = requested.height.isFinite && requested.height > 0 ? requested.height : (hasValidImage ? imageSize.height : maxH)

        // Preserve exact image aspect ratio whenever the image size is valid.
        let baseW: CGFloat
        let baseH: CGFloat
        if hasValidImage {
            let aspect = imageSize.width / imageSize.height
            let reqAspect = reqW / max(1, reqH)
            if abs(aspect - reqAspect) / max(aspect, 0.001) > 0.02 {
                // Re-project requested bounding box to match the true image aspect ratio.
                if reqW / aspect <= reqH {
                    baseW = reqW; baseH = reqW / aspect
                } else {
                    baseH = reqH; baseW = reqH * aspect
                }
            } else {
                baseW = reqW; baseH = reqH
            }
        } else {
            baseW = reqW; baseH = reqH
        }

        let scale = min(1, min(maxW / max(1, baseW), maxH / max(1, baseH)))
        let fittedW = max(1, (baseW * scale).rounded())
        let fittedH = max(1, (baseH * scale).rounded())

        let centeredX = requested.midX - fittedW / 2
        let centeredY = requested.midY - fittedH / 2
        let minX = visibleFrame.minX
        let maxOriginX = max(minX, visibleFrame.maxX - fittedW)
        let maxOriginY = max(visibleFrame.minY, visibleFrame.maxY - fittedH)
        let minY = min(visibleFrame.minY + bottomInset, maxOriginY)
        return CGRect(
            x: min(max(centeredX, minX), maxOriginX),
            y: min(max(centeredY, minY), maxOriginY),
            width: fittedW,
            height: fittedH
        )
    }

    static func toolbarLayout(visibleFrame: CGRect, selectionFrame: CGRect, desiredSize: CGSize, gap: CGFloat = 8, margin: CGFloat = 12) -> ToolbarLayout {
        let w = min(desiredSize.width, max(1, visibleFrame.width - margin * 2))
        let h = min(desiredSize.height, max(1, visibleFrame.height - margin * 2))
        let x = min(max(selectionFrame.maxX - w, visibleFrame.minX + margin), visibleFrame.maxX - w - margin)
        let belowY = selectionFrame.minY - h - gap
        if belowY >= visibleFrame.minY + margin { return ToolbarLayout(frame: CGRect(x: x, y: belowY, width: w, height: h), placement: .belowSelection) }
        return ToolbarLayout(frame: CGRect(x: x, y: min(max(selectionFrame.maxY + gap, visibleFrame.minY + margin), visibleFrame.maxY - h - margin), width: w, height: h), placement: .aboveSelection)
    }

    static func toolbarFrame(visibleFrame: CGRect, selectionFrame: CGRect, desiredSize: CGSize, gap: CGFloat = 8, margin: CGFloat = 12) -> CGRect {
        toolbarLayout(visibleFrame: visibleFrame, selectionFrame: selectionFrame, desiredSize: desiredSize, gap: gap, margin: margin).frame
    }

    /// Center of the rightmost confirm (checkmark) button inside the toolbar's global AppKit frame.
    /// Toolbar horizontal padding is 7pt and confirm button width is 36pt -> 7 + 18 = 25pt from right edge.
    static func confirmButtonCenter(in toolbarFrame: CGRect, rightPadding: CGFloat = 7, confirmWidth: CGFloat = 36) -> CGPoint {
        CGPoint(x: toolbarFrame.maxX - rightPadding - confirmWidth / 2, y: toolbarFrame.midY)
    }
}

@MainActor
enum AnnotationPrecisionCursor {
    static let imageSize = CGSize(width: 30, height: 30)
    static let hotSpot = CGPoint(x: 15, y: 15)

    static let cursor: NSCursor = {
        let image = NSImage(size: imageSize, flipped: false) { _ in
            let c = hotSpot, gap: CGFloat = 4, end: CGFloat = 2, path = NSBezierPath()
            for (p1, p2) in [(CGPoint(x: end, y: c.y), CGPoint(x: c.x - gap, y: c.y)), (CGPoint(x: c.x + gap, y: c.y), CGPoint(x: imageSize.width - end, y: c.y)),
                             (CGPoint(x: c.x, y: end), CGPoint(x: c.x, y: c.y - gap)), (CGPoint(x: c.x, y: c.y + gap), CGPoint(x: c.x, y: imageSize.height - end))] {
                path.move(to: p1); path.line(to: p2)
            }
            path.lineCapStyle = .round
            NSColor.white.withAlphaComponent(0.92).setStroke(); path.lineWidth = 3; path.stroke()
            CaptureAppearance.selectionColor.setStroke(); path.lineWidth = 1.4; path.stroke()
            let dot = NSBezierPath(ovalIn: CGRect(x: c.x - 2, y: c.y - 2, width: 4, height: 4))
            NSColor.white.setFill(); dot.fill(); CaptureAppearance.selectionColor.setStroke(); dot.lineWidth = 1.25; dot.stroke()
            return true
        }
        image.isTemplate = false
        return NSCursor(image: image, hotSpot: hotSpot)
    }()

    static func isUsed(for tool: AnnotationTool) -> Bool { tool == .line || tool == .arrow || tool == .mosaic }
}
