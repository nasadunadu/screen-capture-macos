import AppKit
import Combine

@MainActor
final class AnnotationCanvasView: NSView, NSTextFieldDelegate {
    static let keyboardTools: [AnnotationTool] = [.rectangle, .ellipse, .line, .arrow, .pen, .text, .mosaic]

    private struct RedactionCacheKey: Hashable {
        let effect: MosaicEffect
        let strengthTenths: Int
        let scaleTenths: Int
    }

    let sourceImage: CGImage
    let document: AnnotationDocument
    var onConfirm, onCancel, onInteraction: (() -> Void)?
    var allowsRegionMovement = false

    private let backgroundLayer = CALayer()
    private var activeElementID, editingElementID: UUID?
    private var activeWasCreated = false, activeDidMutate = false, isPointerInside = false
    private var lastDragPoint: CGPoint?
    private var editingField: NSTextField?
    private var cancellables: Set<AnyCancellable> = []
    private var redactionCache: [RedactionCacheKey: CGImage] = [:]
    private var redactionCacheOrder: [RedactionCacheKey] = []

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(image: CGImage, frame: CGRect, document: AnnotationDocument) {
        self.sourceImage = image; self.document = document
        super.init(frame: frame)
        wantsLayer = true; layer?.backgroundColor = NSColor.clear.cgColor
        backgroundLayer.contents = image; backgroundLayer.contentsGravity = .resizeAspect
        backgroundLayer.frame = bounds; backgroundLayer.zPosition = -1
        layer?.addSublayer(backgroundLayer)
        document.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.needsDisplay = true } }.store(in: &cancellables)
        document.$tool.removeDuplicates().sink { [weak self] t in DispatchQueue.main.async { self?.applyCursor(for: t) } }.store(in: &cancellables)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self, userInfo: nil))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true); backgroundLayer.frame = bounds; CATransaction.commit()
    }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.makeFirstResponder(self) }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, isPointerInside { isPointerInside = false; NSCursor.arrow.set() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func mouseEntered(with event: NSEvent) { isPointerInside = true; applyCursor(for: document.tool) }
    override func mouseExited(with event: NSEvent) { isPointerInside = false; NSCursor.arrow.set() }
    override func draw(_ dirtyRect: NSRect) { drawAnnotations(in: bounds, showSelection: true) }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey(); window?.makeFirstResponder(self); onInteraction?()
        let p = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2, let hit = hitTestElement(at: p), hit.tool == .text { startTextEditing(element: hit, at: hit.start); return }
        if document.tool == .select {
            let hit = hitTestElement(at: p)
            document.selectedElementID = hit?.id; activeElementID = hit?.id; activeWasCreated = false; activeDidMutate = false; lastDragPoint = p
            needsDisplay = true; return
        }
        if document.tool == .text { startTextEditing(element: nil, at: p); return }
        document.beginMutation()
        let drawStyle = document.tool.supportsColor ? document.consumeDrawingStyle() : document.style
        let initialPoints = (document.tool == .pen || (document.tool == .mosaic && drawStyle.mosaicShape == .brush)) ? [p] : []
        let el = AnnotationElement(tool: document.tool, start: p, end: p, points: initialPoints, style: drawStyle)
        activeElementID = el.id; activeWasCreated = true; activeDidMutate = true; document.append(el)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let id = activeElementID, var el = document.element(id: id) else { return }
        if document.tool == .select {
            guard let last = lastDragPoint else { return }
            let dx = p.x - last.x, dy = p.y - last.y
            guard dx != 0 || dy != 0 else { return }
            if !activeDidMutate { document.beginMutation(); activeDidMutate = true }
            el.translate(by: CGSize(width: dx, height: dy)); lastDragPoint = p
        } else if el.tool == .pen || (el.tool == .mosaic && el.style.mosaicShape == .brush) {
            if let last = el.points.last, hypot(p.x - last.x, p.y - last.y) < 1.5 { return }
            el.points.append(p); el.end = p
        } else { el.end = p }
        document.update(el)
    }

    override func mouseUp(with event: NSEvent) {
        if activeWasCreated, let id = activeElementID, let el = document.element(id: id) {
            let isFreehand = el.tool == .pen || (el.tool == .mosaic && el.style.mosaicShape == .brush)
            if !isFreehand, hypot(el.end.x - el.start.x, el.end.y - el.start.y) < 2 {
                document.discardEmptyCreation(id: id)
            }
        }
        activeElementID = nil; activeWasCreated = false; activeDidMutate = false; lastDragPoint = nil
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            event.modifierFlags.contains(.shift) ? document.redo() : document.undo(); return
        }
        switch event.keyCode {
        case 51, 117: document.removeSelected()
        case 36, 76:  onConfirm?()
        case 53:      onCancel?()
        default:
            let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if ch == "v" || ch == "0" { document.tool = .select }
            else if ch == "m" { document.tool = .mosaic }
            else if let v = Int(ch), Self.keyboardTools.indices.contains(v - 1) { document.tool = Self.keyboardTools[v - 1] }
            else { super.keyDown(with: event) }
        }
    }

    func renderedImage() -> CGImage? {
        finishTextEditing()
        if document.elements.isEmpty { return sourceImage }
        let w = sourceImage.width, h = sourceImage.height
        let space = sourceImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        cg.draw(sourceImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        let ns = NSGraphicsContext(cgContext: cg, flipped: false)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ns
        cg.scaleBy(x: CGFloat(w) / max(bounds.width, 1), y: CGFloat(h) / max(bounds.height, 1))
        drawAnnotations(in: bounds, showSelection: false)
        ns.flushGraphics(); NSGraphicsContext.restoreGraphicsState()
        return cg.makeImage()
    }

    private func drawAnnotations(in rect: CGRect, showSelection: Bool) {
        for el in document.elements { draw(element: el, in: rect) }
        if showSelection, activeWasCreated, let id = activeElementID, let el = document.element(id: id),
           el.tool == .mosaic, el.style.mosaicShape == .rectangle, el.bounds.width >= 2, el.bounds.height >= 2 {
            let guide = NSBezierPath(roundedRect: el.bounds, xRadius: 3, yRadius: 3)
            NSColor.white.withAlphaComponent(0.85).setStroke(); guide.lineWidth = 2; guide.stroke()
            guide.setLineDash([4, 3], count: 2, phase: 0)
            NSColor.controlAccentColor.setStroke(); guide.lineWidth = 1; guide.stroke()
        } else if showSelection, let id = document.selectedElementID, let el = document.element(id: id) {
            let p = NSBezierPath(rect: el.bounds.insetBy(dx: -5, dy: -5))
            p.setLineDash([5, 4], count: 2, phase: 0); p.lineWidth = 1; NSColor.controlAccentColor.setStroke(); p.stroke()
        }
    }

    private func cachedRedactedImage(effect: MosaicEffect, strength: CGFloat, canvas: CGRect) -> CGImage? {
        guard !effect.isSolid else { return nil }
        let sx = CGFloat(sourceImage.width) / max(canvas.width, 1)
        let sy = CGFloat(sourceImage.height) / max(canvas.height, 1)
        let pixelScale = max(1, (sx + sy) * 0.5)
        let clamped = RedactionRenderer.clampedStrength(strength)
        let key = RedactionCacheKey(
            effect: effect,
            strengthTenths: Int((clamped * 10).rounded()),
            scaleTenths: Int((pixelScale * 10).rounded())
        )
        if let hit = redactionCache[key] { return hit }
        guard let generated = RedactionRenderer.redactedImage(
            from: sourceImage,
            effect: effect,
            strength: clamped,
            pixelScale: pixelScale
        ) else { return nil }
        redactionCache[key] = generated
        redactionCacheOrder.append(key)
        if redactionCacheOrder.count > 8 {
            let evicted = redactionCacheOrder.removeFirst()
            redactionCache.removeValue(forKey: evicted)
        }
        return generated
    }

    private func applyCursor(for tool: AnnotationTool) {
        guard isPointerInside else { return }
        if AnnotationPrecisionCursor.isUsed(for: tool) { AnnotationPrecisionCursor.cursor.set() }
        else if allowsRegionMovement, tool == .select, document.elements.isEmpty { NSCursor.openHand.set() }
        else { NSCursor.arrow.set() }
    }

    private func draw(element el: AnnotationElement, in canvas: CGRect) {
        let color = el.style.color.withAlphaComponent(el.style.opacity)
        color.setStroke(); color.setFill()
        switch el.tool {
        case .rectangle, .ellipse:
            let p = el.tool == .rectangle ? NSBezierPath(roundedRect: el.bounds, xRadius: 3, yRadius: 3) : NSBezierPath(ovalIn: el.bounds)
            p.lineWidth = el.style.lineWidth; el.style.filled ? p.fill() : p.stroke()
        case .line:
            let p = NSBezierPath(); p.move(to: el.start); p.line(to: el.end)
            p.lineWidth = el.style.lineWidth; p.lineCapStyle = .round; p.stroke()
        case .arrow:
            guard let pts = AnnotationArrowGeometry.make(start: el.start, end: el.end, lineWidth: el.style.lineWidth)?.points, let first = pts.first else { return }
            let p = NSBezierPath(); p.move(to: first); pts.dropFirst().forEach { p.line(to: $0) }; p.close(); p.fill()
        case .pen:
            guard let first = el.points.first else { return }
            let p = NSBezierPath(); p.move(to: first); el.points.dropFirst().forEach { p.line(to: $0) }
            p.lineWidth = el.style.lineWidth; p.lineCapStyle = .round; p.lineJoinStyle = .round; p.stroke()
        case .text:
            el.text.draw(at: el.start, withAttributes: [.font: el.textFont, .foregroundColor: color])
        case .mosaic:
            guard let cg = NSGraphicsContext.current?.cgContext,
                  let clip = RedactionRenderer.clipPath(for: el) else { return }
            cg.saveGState()
            cg.addPath(clip)
            if let fillColor = RedactionRenderer.solidColor(for: el.style.mosaicEffect) {
                cg.setFillColor(fillColor.cgColor)
                cg.fillPath(using: .winding)
            } else if let redacted = cachedRedactedImage(effect: el.style.mosaicEffect, strength: el.style.mosaicStrength, canvas: canvas) {
                cg.clip(using: .winding)
                cg.draw(redacted, in: canvas)
            }
            cg.restoreGState()
        case .spotlight:
            let ov = NSBezierPath(rect: canvas)
            ov.append(el.style.spotlightEllipse ? NSBezierPath(ovalIn: el.bounds) : NSBezierPath(rect: el.bounds))
            ov.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(min(0.8, max(0.15, el.style.opacity * 0.65))).setFill(); ov.fill()
        case .select: break
        }
    }

    private func hitTestElement(at p: CGPoint) -> AnnotationElement? {
        document.elements.reversed().first { $0.bounds.insetBy(dx: -10, dy: -10).contains(p) }
    }

    private func startTextEditing(element: AnnotationElement?, at p: CGPoint) {
        editingField?.removeFromSuperview(); editingElementID = element?.id
        let w = min(220, max(60, bounds.width - 8)), h: CGFloat = 32
        let field = NSTextField(frame: CGRect(x: min(max(4, p.x), max(4, bounds.width - w - 4)), y: min(max(4, p.y), max(4, bounds.height - h - 4)), width: w, height: h))
        field.stringValue = element?.text ?? ""; field.placeholderString = "输入文字"; field.isBordered = true
        field.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.95)
        let st = element?.style ?? document.drawingStyle
        field.textColor = st.color; field.font = NSFont.systemFont(ofSize: max(16, st.lineWidth * 4), weight: .semibold)
        field.delegate = self; addSubview(field); editingField = field; window?.makeFirstResponder(field)
    }

    func controlTextDidEndEditing(_ obj: Notification) { finishTextEditing() }

    private func finishTextEditing() {
        guard let field = editingField else { return }
        editingField = nil
        let val = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !val.isEmpty {
            document.beginMutation()
            if let id = editingElementID, var el = document.element(id: id) {
                el.text = val; document.update(el); document.selectedElementID = el.id
            } else {
                document.append(AnnotationElement(tool: .text, start: field.frame.origin, end: field.frame.origin, text: val, style: document.consumeDrawingStyle()))
            }
        }
        field.removeFromSuperview(); editingElementID = nil; window?.makeFirstResponder(self)
    }
}
