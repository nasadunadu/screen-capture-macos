import AppKit
import Foundation

enum AnnotationTool: String, CaseIterable, Identifiable {
    case select, rectangle, ellipse, line, arrow, pen, text, mosaic, spotlight
    var id: String { rawValue }
    var title: String {
        switch self {
        case .select: "选择"; case .rectangle: "矩形"; case .ellipse: "椭圆"; case .line: "直线"
        case .arrow: "箭头"; case .pen: "画笔"; case .text: "文字"; case .mosaic: "打码"; case .spotlight: "聚光"
        }
    }
    var systemImage: String {
        switch self {
        case .select: "cursorarrow"; case .rectangle: "rectangle"; case .ellipse: "oval"; case .line: "line.diagonal"
        case .arrow: "arrow.up.right"; case .pen: "pencil.tip"; case .text: "character.cursor.ibeam"
        case .mosaic: "checkerboard.rectangle"; case .spotlight: "square.inset.filled"
        }
    }
    var toolbarAssetName: String {
        switch self {
        case .select: "toolbar_select"; case .rectangle: "toolbar_rectangle"; case .ellipse: "toolbar_ellipse"; case .line: "toolbar_line"
        case .arrow: "toolbar_arrow"; case .pen: "toolbar_pen"; case .text: "toolbar_text"; case .mosaic: "toolbar_mosaic"; case .spotlight: "toolbar_ellipse"
        }
    }
    var supportsColor: Bool { self != .select && self != .spotlight && self != .mosaic }
    var supportsLineWidth: Bool { supportsColor }
    var hasStyleOptions: Bool { supportsLineWidth || self == .spotlight || self == .mosaic }
}

struct AnnotationStyle {
    static let defaultLineWidth: CGFloat = 3
    static let defaultMosaicStrength: CGFloat = 12
    static let defaultMosaicBrushWidth: CGFloat = 24
    var color: NSColor = .systemRed
    var lineWidth: CGFloat = AnnotationStyle.defaultLineWidth
    var opacity: CGFloat = 1
    var filled = false, spotlightEllipse = true
    var mosaicEffect: MosaicEffect = .pixelate
    var mosaicShape: MosaicShape = .rectangle
    var mosaicStrength: CGFloat = AnnotationStyle.defaultMosaicStrength
    var mosaicBrushWidth: CGFloat = AnnotationStyle.defaultMosaicBrushWidth
}

struct AnnotationArrowGeometry {
    let points: [CGPoint]
    var bounds: CGRect { CGRect.enclosing(points) }

    static func make(start: CGPoint, end: CGPoint, lineWidth: CGFloat) -> AnnotationArrowGeometry? {
        let dx = end.x - start.x, dy = end.y - start.y, len = hypot(dx, dy)
        guard len > 0.5, len.isFinite else { return nil }
        let w = min(18, max(1, lineWidth.isFinite ? lineWidth : AnnotationStyle.defaultLineWidth))
        let ux = dx / len, uy = dy / len, px = -uy, py = ux
        let headLen = min(len * 0.42, max(18, max(min(54, len * 0.15), w * 5)))
        let headHalf = min(len * 0.24, max(headLen * 0.5, w * 2.4))
        let shaftHalf = min(headHalf * 0.38, max(0.75, w * 0.9))
        let bx = end.x - ux * headLen, by = end.y - uy * headLen
        func off(_ a: CGFloat) -> CGPoint { CGPoint(x: bx + px * a, y: by + py * a) }
        return AnnotationArrowGeometry(points: [start, off(shaftHalf), off(headHalf), end, off(-headHalf), off(-shaftHalf)])
    }
}

struct AnnotationElement: Identifiable {
    let id: UUID
    var tool: AnnotationTool
    var start, end: CGPoint
    var points: [CGPoint]
    var text: String
    var style: AnnotationStyle

    init(id: UUID = UUID(), tool: AnnotationTool, start: CGPoint, end: CGPoint, points: [CGPoint] = [], text: String = "", style: AnnotationStyle) {
        self.id = id; self.tool = tool; self.start = start; self.end = end; self.points = points; self.text = text; self.style = style
    }

    var textFont: NSFont { .systemFont(ofSize: max(16, style.lineWidth * 4), weight: .semibold) }

    var bounds: CGRect {
        if tool == .arrow, let geo = AnnotationArrowGeometry.make(start: start, end: end, lineWidth: style.lineWidth) { return geo.bounds }
        if tool == .mosaic, style.mosaicShape == .brush, !points.isEmpty {
            let half = RedactionRenderer.clampedBrushWidth(style.mosaicBrushWidth) / 2
            return CGRect.enclosing(points, fallback: start).insetBy(dx: -half, dy: -half)
        }
        if !points.isEmpty { return CGRect.enclosing(points, fallback: start) }
        if tool == .text {
            let s = (text as NSString).size(withAttributes: [.font: textFont])
            return CGRect(x: start.x, y: start.y - 2, width: max(40, ceil(s.width) + 8), height: max(24, ceil(s.height) + 4))
        }
        return CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: max(1, abs(end.x - start.x)), height: max(1, abs(end.y - start.y)))
    }

    mutating func translate(by d: CGSize) {
        start.x += d.width; start.y += d.height; end.x += d.width; end.y += d.height
        for i in points.indices { points[i].x += d.width; points[i].y += d.height }
    }
}

@MainActor
final class AnnotationDocument: ObservableObject {
    @Published var tool: AnnotationTool = .select
    @Published var style = AnnotationStyle()
    @Published private(set) var oneShotColor: NSColor?
    @Published private(set) var elements: [AnnotationElement] = []
    @Published var selectedElementID: UUID?

    private var undoStack: [[AnnotationElement]] = [], redoStack: [[AnnotationElement]] = []
    private var isAdjustingLineWidth = false, lineWidthHasSnapshot = false
    private var isAdjustingMosaic = false, mosaicHasSnapshot = false

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var nextDrawingColor: NSColor { oneShotColor ?? style.color }
    var drawingStyle: AnnotationStyle { var s = style; s.color = nextDrawingColor; return s }
    var activeColor: NSColor { selectedElement?.tool.supportsColor == true ? selectedElement!.style.color : style.color }
    var activeLineWidth: CGFloat { selectedElement?.tool.supportsLineWidth == true ? selectedElement!.style.lineWidth : style.lineWidth }
    var activeMosaicEffect: MosaicEffect { selectedElement?.tool == .mosaic ? selectedElement!.style.mosaicEffect : style.mosaicEffect }
    var activeMosaicShape: MosaicShape { style.mosaicShape }
    var selectedMosaicIsBrush: Bool { selectedElement?.tool == .mosaic && selectedElement?.style.mosaicShape == .brush }
    var activeMosaicStrength: CGFloat { selectedElement?.tool == .mosaic ? selectedElement!.style.mosaicStrength : style.mosaicStrength }
    var activeMosaicBrushWidth: CGFloat { selectedElement?.tool == .mosaic && selectedElement?.style.mosaicShape == .brush ? selectedElement!.style.mosaicBrushWidth : style.mosaicBrushWidth }
    private var selectedElement: AnnotationElement? { selectedElementID.flatMap(element(id:)) }

    func beginMutation() { undoStack.append(elements); if undoStack.count > 60 { undoStack.removeFirst() }; redoStack.removeAll() }
    func append(_ el: AnnotationElement) { elements.append(el); selectedElementID = el.id; objectWillChange.send() }
    func update(_ el: AnnotationElement) { guard let i = elements.firstIndex(where: { $0.id == el.id }) else { return }; elements[i] = el; objectWillChange.send() }
    func element(id: UUID) -> AnnotationElement? { elements.first { $0.id == id } }
    func setOneShotColor(_ color: NSColor) { oneShotColor = color }
    func clearOneShotColor() { oneShotColor = nil }
    func consumeDrawingStyle() -> AnnotationStyle { let s = drawingStyle; oneShotColor = nil; return s }
    func beginLineWidthAdjustment() { isAdjustingLineWidth = true; lineWidthHasSnapshot = false }
    func endLineWidthAdjustment() { isAdjustingLineWidth = false; lineWidthHasSnapshot = false }
    func beginMosaicAdjustment() { isAdjustingMosaic = true; mosaicHasSnapshot = false }
    func endMosaicAdjustment() { isAdjustingMosaic = false; mosaicHasSnapshot = false }

    func discardEmptyCreation(id: UUID) {
        guard let i = elements.firstIndex(where: { $0.id == id }) else { return }
        elements.remove(at: i); if selectedElementID == id { selectedElementID = nil }
        if !undoStack.isEmpty { _ = undoStack.popLast() }
        objectWillChange.send()
    }

    func setColor(_ color: NSColor) {
        style.color = color; oneShotColor = nil
        guard let id = selectedElementID, let i = elements.firstIndex(where: { $0.id == id }),
              elements[i].tool.supportsColor, !elements[i].style.color.isVisuallyEqual(to: color) else { return }
        beginMutation(); elements[i].style.color = color; objectWillChange.send()
    }

    func setLineWidth(_ width: CGFloat) {
        let clamped = min(18, max(1, width.isFinite ? width : AnnotationStyle.defaultLineWidth))
        style.lineWidth = clamped
        guard let id = selectedElementID, let i = elements.firstIndex(where: { $0.id == id }),
              elements[i].tool.supportsLineWidth, elements[i].style.lineWidth != clamped else { return }
        if !isAdjustingLineWidth || !lineWidthHasSnapshot { beginMutation(); lineWidthHasSnapshot = true }
        elements[i].style.lineWidth = clamped; objectWillChange.send()
    }

    func setMosaicEffect(_ effect: MosaicEffect) {
        style.mosaicEffect = effect
        guard let id = selectedElementID, let i = elements.firstIndex(where: { $0.id == id }),
              elements[i].tool == .mosaic, elements[i].style.mosaicEffect != effect else {
            objectWillChange.send(); return
        }
        beginMutation(); elements[i].style.mosaicEffect = effect; objectWillChange.send()
    }

    func setMosaicShape(_ shape: MosaicShape) {
        style.mosaicShape = shape
        objectWillChange.send()
    }

    func setMosaicStrength(_ strength: CGFloat) {
        let clamped = RedactionRenderer.clampedStrength(strength)
        style.mosaicStrength = clamped
        guard let id = selectedElementID, let i = elements.firstIndex(where: { $0.id == id }),
              elements[i].tool == .mosaic, elements[i].style.mosaicStrength != clamped else {
            objectWillChange.send(); return
        }
        if !isAdjustingMosaic || !mosaicHasSnapshot { beginMutation(); mosaicHasSnapshot = true }
        elements[i].style.mosaicStrength = clamped; objectWillChange.send()
    }

    func setMosaicBrushWidth(_ width: CGFloat) {
        let clamped = RedactionRenderer.clampedBrushWidth(width)
        style.mosaicBrushWidth = clamped
        guard let id = selectedElementID, let i = elements.firstIndex(where: { $0.id == id }),
              elements[i].tool == .mosaic, elements[i].style.mosaicShape == .brush,
              elements[i].style.mosaicBrushWidth != clamped else {
            objectWillChange.send(); return
        }
        if !isAdjustingMosaic || !mosaicHasSnapshot { beginMutation(); mosaicHasSnapshot = true }
        elements[i].style.mosaicBrushWidth = clamped; objectWillChange.send()
    }

    func removeSelected() {
        guard let id = selectedElementID, elements.contains(where: { $0.id == id }) else { return }
        beginMutation(); elements.removeAll { $0.id == id }; selectedElementID = nil; objectWillChange.send()
    }

    func undo() { guard let prev = undoStack.popLast() else { return }; redoStack.append(elements); elements = prev; selectedElementID = nil; objectWillChange.send() }
    func redo() { guard let next = redoStack.popLast() else { return }; undoStack.append(elements); elements = next; selectedElementID = nil; objectWillChange.send() }
}

private extension CGRect {
    static func enclosing(_ points: [CGPoint], fallback: CGPoint = .zero) -> CGRect {
        let xs = points.map(\.x), ys = points.map(\.y)
        let minX = xs.min() ?? fallback.x, minY = ys.min() ?? fallback.y
        return CGRect(x: minX, y: minY, width: max(1, (xs.max() ?? minX) - minX), height: max(1, (ys.max() ?? minY) - minY))
    }
}

extension NSColor {
    func isVisuallyEqual(to other: NSColor) -> Bool {
        if isEqual(other) { return true }
        guard let a = usingColorSpace(.sRGB), let b = other.usingColorSpace(.sRGB) else { return false }
        return abs(a.redComponent - b.redComponent) < 0.004 && abs(a.greenComponent - b.greenComponent) < 0.004
            && abs(a.blueComponent - b.blueComponent) < 0.004 && abs(a.alphaComponent - b.alphaComponent) < 0.004
    }
}
