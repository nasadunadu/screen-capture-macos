import CoreGraphics

enum SelectionHandle: CaseIterable, Equatable {
    case bottomLeft, bottom, bottomRight, left, right, topLeft, top, topRight

    func point(in rect: CGRect) -> CGPoint {
        switch self {
        case .bottomLeft:  CGPoint(x: rect.minX, y: rect.minY)
        case .bottom:      CGPoint(x: rect.midX, y: rect.minY)
        case .bottomRight: CGPoint(x: rect.maxX, y: rect.minY)
        case .left:        CGPoint(x: rect.minX, y: rect.midY)
        case .right:       CGPoint(x: rect.maxX, y: rect.midY)
        case .topLeft:     CGPoint(x: rect.minX, y: rect.maxY)
        case .top:         CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight:    CGPoint(x: rect.maxX, y: rect.maxY)
        }
    }
}

enum SelectionGeometry {
    static func cursorRect(_ rect: CGRect, inside bounds: CGRect) -> CGRect? {
        guard rect.size.width > 0, rect.size.height > 0,
              rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite else { return nil }
        let clipped = rect.intersection(bounds)
        return (!clipped.isNull && clipped.width >= 1 && clipped.height >= 1) ? clipped : nil
    }

    static func handle(at point: CGPoint, in rect: CGRect, tolerance: CGFloat = 10) -> SelectionHandle? {
        SelectionHandle.allCases.first {
            let p = $0.point(in: rect)
            return abs(p.x - point.x) <= tolerance && abs(p.y - point.y) <= tolerance
        }
    }

    static func moved(rect: CGRect, by delta: CGSize, inside bounds: CGRect) -> CGRect {
        guard rect.width <= bounds.width, rect.height <= bounds.height else { return rect.intersection(bounds) }
        return CGRect(
            x: min(max(rect.minX + delta.width, bounds.minX), bounds.maxX - rect.width),
            y: min(max(rect.minY + delta.height, bounds.minY), bounds.maxY - rect.height),
            width: rect.width, height: rect.height
        )
    }

    static func resized(rect: CGRect, handle: SelectionHandle, to rawPoint: CGPoint, inside bounds: CGRect, minimumSize: CGFloat = 6) -> CGRect {
        let p = CGPoint(x: min(max(rawPoint.x, bounds.minX), bounds.maxX), y: min(max(rawPoint.y, bounds.minY), bounds.maxY))
        var minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
        switch handle {
        case .bottomLeft, .left, .topLeft:     minX = min(p.x, maxX - minimumSize)
        case .bottomRight, .right, .topRight:  maxX = max(p.x, minX + minimumSize)
        case .bottom, .top: break
        }
        switch handle {
        case .bottomLeft, .bottom, .bottomRight: minY = min(p.y, maxY - minimumSize)
        case .topLeft, .top, .topRight:          maxY = max(p.y, minY + minimumSize)
        case .left, .right: break
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).intersection(bounds)
    }
}
