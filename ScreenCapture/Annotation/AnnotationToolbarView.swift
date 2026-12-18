import SwiftUI

@MainActor
final class AnnotationToolbarPresentationState: ObservableObject {
    @Published var placement: AnnotationToolbarPlacement = .belowSelection
    @Published private(set) var dismissToken: UInt = 0
    func dismissPopovers() { dismissToken &+= 1 }
}

extension AnnotationToolbarPlacement {
    var popoverArrowEdge: Edge { self == .belowSelection ? .top : .bottom }
}

extension View {
    func floatingGlassChrome(cornerRadius: CGFloat = 11.5) -> some View {
        background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.white)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color(red: 0.06, green: 0.09, blue: 0.16).opacity(0.10), lineWidth: 0.9)
        )
        .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
        .environment(\.colorScheme, .light)
    }
}

struct ToolbarAssetIcon: View {
    let name: String
    var size: CGFloat = 20

    var body: some View {
        Image(name)
            .renderingMode(.original)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
    }
}

struct AnnotationToolbarView: View {
    static let primaryTools: [AnnotationTool] = [.rectangle, .ellipse, .line, .arrow, .pen, .text, .mosaic]
    static let allToolbarIconAssetNames: [String] = [
        "toolbar_select", "toolbar_rectangle", "toolbar_ellipse", "toolbar_line",
        "toolbar_arrow", "toolbar_pen", "toolbar_text", "toolbar_mosaic", "toolbar_long_capture",
        "toolbar_undo", "toolbar_save_as", "toolbar_cancel", "toolbar_confirm"
    ]
    static let lineWidthPresets: [CGFloat] = [2, 4, 8, 14]
    static let mosaicStrengthPresets: [CGFloat] = [6, 12, 18, 28]
    static let mosaicBrushWidthPresets: [CGFloat] = [14, 22, 32, 46]

    @ObservedObject var document: AnnotationDocument
    @ObservedObject var presentationState: AnnotationToolbarPresentationState
    let supportsLongCapture: Bool
    let allowsAnnotation: Bool
    let onLongCapture, onSave, onSaveAs, onCancel: () -> Void
    @State private var optionsTool: AnnotationTool?
    @State private var hoveredItem: String?

    init(
        document: AnnotationDocument,
        presentationState: AnnotationToolbarPresentationState = AnnotationToolbarPresentationState(),
        supportsLongCapture: Bool,
        allowsAnnotation: Bool = true,
        onLongCapture: @escaping () -> Void, onSave: @escaping () -> Void,
        onSaveAs: @escaping () -> Void, onCancel: @escaping () -> Void
    ) {
        self.document = document; self.presentationState = presentationState
        self.supportsLongCapture = supportsLongCapture; self.allowsAnnotation = allowsAnnotation
        self.onLongCapture = onLongCapture; self.onSave = onSave; self.onSaveAs = onSaveAs; self.onCancel = onCancel
    }

    var body: some View {
        Group {
            if allowsAnnotation {
                HStack(spacing: 5) {
                    HStack(spacing: 2.5) {
                        selectToolButton
                        ForEach(Self.primaryTools, content: toolButton)
                    }
                    divider
                    HStack(spacing: 2.5) {
                        GlobalColorButton(
                            document: document, arrowEdge: presentationState.placement.popoverArrowEdge,
                            dismissToken: presentationState.dismissToken, isHovered: hoveredItem == "color",
                            onHover: { setHover("color", $0) }, onWillOpen: { optionsTool = nil }
                        )
                        if supportsLongCapture {
                            longCaptureButton
                        }
                    }
                    divider
                    HStack(spacing: 2.5) {
                        actionButton("undo", asset: "toolbar_undo", help: "撤销 ⌘Z", enabled: document.canUndo) { optionsTool = nil; document.undo() }
                        actionButton("saveAs", asset: "toolbar_save_as", help: "另存为") { optionsTool = nil; onSaveAs() }
                        actionButton("cancel", asset: "toolbar_cancel", help: "取消 Esc", destructive: true) { optionsTool = nil; onCancel() }
                    }
                    confirmButton(help: "按默认动作完成 Return")
                }
            } else {
                HStack(spacing: 6) {
                    HStack(spacing: 6) {
                        ToolbarAssetIcon(name: "toolbar_long_capture", size: 20)
                        Text("开始滚动长截图")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(0.88))
                    }
                    .padding(.horizontal, 6)
                    divider
                    actionButton("cancel", asset: "toolbar_cancel", help: "取消 Esc", destructive: true) { optionsTool = nil; onCancel() }
                    confirmButton(help: "开始滚动长截图 Return")
                }
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 5.5).floatingGlassChrome(cornerRadius: 12.5)
        .onChange(of: document.tool) { _, t in if optionsTool != t { optionsTool = nil } }
        .onChange(of: presentationState.dismissToken) { _, _ in optionsTool = nil }
    }

    private static let flatAccent = Color(red: 0.23, green: 0.36, blue: 0.86)
    private static let flatConfirm = Color(red: 0.18, green: 0.62, blue: 0.27)

    private func confirmButton(help: String) -> some View {
        let hovered = hoveredItem == "confirm"
        return Button { optionsTool = nil; onSave() } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(hovered ? Self.flatConfirm.opacity(0.14) : .clear)
                if hovered {
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(Self.flatConfirm.opacity(0.36), lineWidth: 1)
                }
                ToolbarAssetIcon(name: "toolbar_confirm", size: 20)
            }.frame(width: 36, height: 36).contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { setHover("confirm", $0) }.help(help)
    }

    private var selectToolButton: some View {
        let activeForEditing = document.tool == .select && !document.elements.isEmpty
        let hovered = hoveredItem == AnnotationTool.select.id
        return Button {
            optionsTool = nil
            document.tool = .select
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(activeForEditing ? Self.flatAccent.opacity(0.14) : (hovered ? Color.primary.opacity(0.07) : .clear))
                if activeForEditing {
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous).strokeBorder(Self.flatAccent.opacity(0.45), lineWidth: 1)
                }
                ToolbarAssetIcon(name: AnnotationTool.select.toolbarAssetName, size: 19)
                if activeForEditing {
                    VStack { Spacer(); Capsule().fill(Self.flatAccent).frame(width: 10, height: 2).padding(.bottom, 3) }
                }
            }.frame(width: 34, height: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { setHover(AnnotationTool.select.id, $0) }
        .help("选择与移动 V")
    }

    private var divider: some View { Rectangle().fill(Color.primary.opacity(0.14)).frame(width: 1, height: 20).padding(.horizontal, 0.5) }

    private var longCaptureButton: some View {
        let hovered = hoveredItem == "longCapture"
        return Button { optionsTool = nil; onLongCapture() } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(hovered ? Color.primary.opacity(0.07) : .clear)
                ToolbarAssetIcon(name: "toolbar_long_capture", size: 20)
            }.frame(width: 36, height: 36).contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { setHover("longCapture", $0) }.help("滚动长截图")
    }

    private func toolButton(_ tool: AnnotationTool) -> some View {
        let selected = document.tool == tool, hovered = hoveredItem == tool.id, presented = optionsTool == tool
        let indicator: Color = (selected && document.oneShotColor != nil) ? Color(nsColor: document.nextDrawingColor) : Self.flatAccent
        let pointsUp = (presentationState.placement == .aboveSelection) != presented
        return Button {
            let cur = document.tool
            if cur != tool { document.tool = tool; document.selectedElementID = nil }
            optionsTool = Self.optionsToolAfterSelecting(tool, currentTool: cur, presentedTool: optionsTool)
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(selected ? Self.flatAccent.opacity(presented ? 0.20 : 0.13) : (hovered ? Color.primary.opacity(0.07) : .clear))
                if selected { RoundedRectangle(cornerRadius: 8.5, style: .continuous).strokeBorder(Self.flatAccent.opacity(presented ? 0.62 : 0.44), lineWidth: 1) }
                ToolbarAssetIcon(name: tool.toolbarAssetName, size: 20)
                if selected {
                    VStack { Spacer(); Capsule().fill(indicator).frame(width: 10, height: 2).padding(.bottom, 3) }
                    if tool.hasStyleOptions {
                        VStack { Spacer(); HStack { Spacer(); Image(systemName: pointsUp ? "chevron.up" : "chevron.down").font(.system(size: 6, weight: .bold))
                            .foregroundStyle(Self.flatAccent.opacity(presented || hovered ? 0.95 : 0.60)).padding(.trailing, 3).padding(.bottom, 3) } }
                    }
                }
            }.frame(width: 36, height: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { setHover(tool.id, $0) }
        .help(toolHelpText(for: tool, selected: selected, presented: presented))
        .popover(isPresented: Binding(get: { optionsTool == tool }, set: { if !$0, optionsTool == tool { optionsTool = nil } }),
                 arrowEdge: presentationState.placement.popoverArrowEdge) { StyleOptionsPopover(document: document, tool: tool) }
    }

    private func toolHelpText(for tool: AnnotationTool, selected: Bool, presented: Bool) -> String {
        guard tool.hasStyleOptions else { return tool.title }
        if presented { return "\(tool.title) · 再点一次收起样式" }
        if selected {
            return tool == .mosaic ? "打码 · 再点一次切换样式与强度" : "\(tool.title) · 再点一次调整粗细与颜色"
        }
        return tool == .mosaic ? "打码 M" : tool.title
    }

    static func optionsToolAfterSelecting(_ tool: AnnotationTool, currentTool: AnnotationTool, presentedTool: AnnotationTool?) -> AnnotationTool? {
        guard tool.hasStyleOptions, currentTool == tool else { return nil }
        return presentedTool == tool ? nil : tool
    }

    private func actionButton(_ id: String, asset: String, help: String, enabled: Bool = true, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        let hovered = hoveredItem == id && enabled
        return Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous).fill(hovered ? (destructive ? Color.red.opacity(0.12) : Color.primary.opacity(0.07)) : .clear)
                ToolbarAssetIcon(name: asset, size: 19)
            }.frame(width: 36, height: 36).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.30).onHover { setHover(id, $0) }.help(help)
    }

    private func setHover(_ id: String, _ inside: Bool) { if inside { hoveredItem = id } else if hoveredItem == id { hoveredItem = nil } }
}

private struct GlobalColorButton: View {
    @ObservedObject var document: AnnotationDocument
    let arrowEdge: Edge; let dismissToken: UInt; let isHovered: Bool
    let onHover: (Bool) -> Void; let onWillOpen: () -> Void
    @State private var isPresented = false
    private let colors: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemBlue, .systemPurple, .white, .black]

    var body: some View {
        Button { if !isPresented { onWillOpen() }; isPresented.toggle() } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous).fill(isHovered || isPresented ? Color.primary.opacity(0.07) : .clear)
                Circle().strokeBorder(Color(red: 0.39, green: 0.45, blue: 0.55).opacity(0.45), lineWidth: 1.5).frame(width: 22, height: 22)
                Circle().fill(Color(nsColor: document.style.color)).frame(width: 15, height: 15)
            }.frame(width: 36, height: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover(perform: onHover).help("全局标注颜色").accessibilityLabel("全局标注颜色")
        .onChange(of: dismissToken) { _, _ in isPresented = false }
        .popover(isPresented: $isPresented, arrowEdge: arrowEdge) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("全局默认颜色").font(.system(size: 12.5, weight: .semibold)); Spacer()
                    ColorPicker("", selection: Binding(get: { Color(nsColor: document.style.color) }, set: { document.setColor(NSColor($0)) }), supportsOpacity: false).labelsHidden().help("自定义全局颜色")
                }
                HStack(spacing: 7) {
                    ForEach(Array(colors.enumerated()), id: \.offset) { _, c in
                        ColorSwatch(color: c, selected: document.style.color.isVisuallyEqual(to: c), size: 24) { document.setColor(c); isPresented = false }
                    }
                }
            }.padding(11).frame(width: 266)
        }
    }
}

private struct StyleOptionsPopover: View {
    @ObservedObject var document: AnnotationDocument
    let tool: AnnotationTool
    private let commonColors: [NSColor] = [.systemRed, .systemPink, .systemBlue, .systemYellow, .systemGreen]
    private let dots: [CGFloat] = [4.5, 7, 10, 13]
    private let mosaicSquares: [CGFloat] = [5, 7.5, 10, 13]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(tool.title).font(.system(size: 12.5, weight: .semibold))
                if tool.supportsLineWidth {
                    Text("\(Int(document.activeLineWidth.rounded())) px").font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(Color.primary.opacity(0.06)))
                } else if tool == .mosaic {
                    Text(mosaicBadgeText).font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                Spacer(minLength: 4)
                if tool == .rectangle || tool == .ellipse { modeToggle("描边", "填充", binding: styleBinding(\.filled)) }
                else if tool == .spotlight { modeToggle("矩形", "椭圆", binding: styleBinding(\.spotlightEllipse)) }
                else if tool == .mosaic {
                    modeToggle("框选", "涂抹", binding: Binding(
                        get: { document.activeMosaicShape == .brush },
                        set: { document.setMosaicShape($0 ? .brush : .rectangle) }
                    ))
                }
            }
            if tool == .mosaic {
                mosaicOptionsContent
            }
            if tool.supportsLineWidth {
                HStack(spacing: 6) {
                    ForEach(Array(AnnotationToolbarView.lineWidthPresets.enumerated()), id: \.offset) { i, w in
                        let hit = Int(document.activeLineWidth.rounded()) == Int(w.rounded())
                        Button { document.setLineWidth(w) } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hit ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                                if hit { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1) }
                                Circle().fill(Color(nsColor: document.nextDrawingColor)).frame(width: dots[min(i, 3)], height: dots[min(i, 3)])
                            }.frame(width: 24, height: 24)
                        }.buttonStyle(.plain).help("线宽 \(Int(w)) px")
                    }
                    Slider(value: Binding(get: { Double(document.activeLineWidth) }, set: { document.setLineWidth(CGFloat($0)) }), in: 1...18, step: 1,
                           onEditingChanged: { $0 ? document.beginLineWidthAdjustment() : document.endLineWidthAdjustment() }).controlSize(.small)
                }
                Divider().opacity(0.6)
                HStack(spacing: 6) {
                    Text("本次").font(.system(size: 11.5, weight: .medium)).foregroundStyle(document.oneShotColor == nil ? Color.secondary : .accentColor).help("仅影响下一次绘制，不改全局默认色")
                    ForEach(Array(commonColors.enumerated()), id: \.offset) { _, c in
                        ColorSwatch(color: c, selected: document.nextDrawingColor.isVisuallyEqual(to: c), size: 22) { document.setOneShotColor(c) }
                    }
                    Button { [weak document] in
                        guard let document else { return }
                        AnnotationColorPanelPresenter.shared.present(color: document.nextDrawingColor) { [weak document] in document?.setOneShotColor($0) }
                    } label: {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(LinearGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .pink, .red], startPoint: .leading, endPoint: .trailing))
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(.white.opacity(0.75), lineWidth: 1)).frame(width: 28, height: 19)
                    }.buttonStyle(.plain).help("自由选择下一笔颜色（不改全局默认色）")
                    if document.oneShotColor != nil {
                        Spacer(minLength: 2)
                        Button { document.clearOneShotColor() } label: {
                            Image(systemName: "arrow.uturn.backward").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                                .frame(width: 20, height: 20).background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(0.06)))
                        }.buttonStyle(.plain).help("恢复工具条全局默认颜色")
                    }
                }
            }
        }.padding(11).frame(width: 256)
    }

    private var mosaicBadgeText: String {
        switch document.activeMosaicEffect {
        case .pixelate: "\(Int(document.activeMosaicStrength.rounded())) px"
        case .blur: "模糊 \(Int(document.activeMosaicStrength.rounded()))"
        case .solidBlack: "纯黑遮挡"
        case .solidWhite: "纯白遮挡"
        }
    }

    @ViewBuilder
    private var mosaicOptionsContent: some View {
        HStack(spacing: 6) {
            Text("效果").font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
            HStack(spacing: 2) {
                ForEach(MosaicEffect.allCases, id: \.self) { effect in
                    let on = document.activeMosaicEffect == effect
                    Button { document.setMosaicEffect(effect) } label: {
                        Text(effect.title)
                            .font(.system(size: 11, weight: on ? .semibold : .regular))
                            .lineLimit(1)
                            .foregroundStyle(on ? Color.accentColor : .secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 3)
                            .background {
                                if on {
                                    RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.accentColor.opacity(0.16))
                                }
                            }
                    }.buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 6.5, style: .continuous).fill(Color.primary.opacity(0.06)))
        }
        if !document.activeMosaicEffect.isSolid {
            HStack(spacing: 6) {
                Text("强度").font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                ForEach(Array(AnnotationToolbarView.mosaicStrengthPresets.enumerated()), id: \.offset) { i, val in
                    let hit = Int(document.activeMosaicStrength.rounded()) == Int(val.rounded())
                    Button { document.setMosaicStrength(val) } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hit ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                            if hit { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1) }
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Color(red: 0.23, green: 0.36, blue: 0.86))
                                .frame(width: mosaicSquares[min(i, 3)], height: mosaicSquares[min(i, 3)])
                        }.frame(width: 24, height: 24)
                    }.buttonStyle(.plain).help("强度 \(Int(val))")
                }
                Slider(
                    value: Binding(get: { Double(document.activeMosaicStrength) }, set: { document.setMosaicStrength(CGFloat($0)) }),
                    in: 4...36,
                    step: 2,
                    onEditingChanged: { $0 ? document.beginMosaicAdjustment() : document.endMosaicAdjustment() }
                ).controlSize(.small)
            }
        }
        if document.activeMosaicShape == .brush || document.selectedMosaicIsBrush {
            Divider().opacity(0.6)
            HStack(spacing: 6) {
                Text("笔刷").font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                ForEach(Array(AnnotationToolbarView.mosaicBrushWidthPresets.enumerated()), id: \.offset) { i, w in
                    let hit = Int(document.activeMosaicBrushWidth.rounded()) == Int(w.rounded())
                    Button { document.setMosaicBrushWidth(w) } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hit ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                            if hit { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1) }
                            Circle()
                                .fill(Color(red: 0.23, green: 0.36, blue: 0.86))
                                .frame(width: dots[min(i, 3)], height: dots[min(i, 3)])
                        }.frame(width: 24, height: 24)
                    }.buttonStyle(.plain).help("笔刷 \(Int(w)) px")
                }
                Slider(
                    value: Binding(get: { Double(document.activeMosaicBrushWidth) }, set: { document.setMosaicBrushWidth(CGFloat($0)) }),
                    in: 8...64,
                    step: 2,
                    onEditingChanged: { $0 ? document.beginMosaicAdjustment() : document.endMosaicAdjustment() }
                ).controlSize(.small)
            }
        }
    }

    private func modeToggle(_ a: String, _ b: String, binding: Binding<Bool>) -> some View {
        HStack(spacing: 2) {
            ForEach([(a, false), (b, true)], id: \.0) { title, val in
                let on = binding.wrappedValue == val
                Button { binding.wrappedValue = val } label: {
                    Text(title).font(.system(size: 11, weight: on ? .semibold : .regular)).foregroundStyle(on ? Color.accentColor : .secondary)
                        .padding(.horizontal, 6.5).padding(.vertical, 2.5)
                        .background { if on { RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.accentColor.opacity(0.16)) } }
                }.buttonStyle(.plain)
            }
        }.padding(2).background(RoundedRectangle(cornerRadius: 6.5, style: .continuous).fill(Color.primary.opacity(0.06)))
    }

    private func styleBinding(_ kp: WritableKeyPath<AnnotationStyle, Bool>) -> Binding<Bool> {
        Binding(get: { document.style[keyPath: kp] }, set: { document.style[keyPath: kp] = $0; document.objectWillChange.send() })
    }
}

private struct ColorSwatch: View {
    let color: NSColor; let selected: Bool; let size: CGFloat; let action: () -> Void
    var body: some View {
        Button(action: action) {
            Circle().fill(Color(nsColor: color)).overlay(Circle().stroke(selected ? Color.accentColor : Color.secondary.opacity(0.4), lineWidth: selected ? 2.5 : 1)).padding(2).frame(width: size, height: size)
        }.buttonStyle(.plain).help(color.zhName).accessibilityLabel(color.zhName)
    }
}

@MainActor
final class AnnotationColorPanelPresenter: NSObject {
    static let shared = AnnotationColorPanelPresenter()
    private var onChange: ((NSColor) -> Void)?

    func present(color: NSColor, onChange: @escaping (NSColor) -> Void) {
        self.onChange = onChange
        let p = NSColorPanel.shared; p.showsAlpha = false; p.mode = .wheel; p.color = color
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        p.setTarget(self); p.setAction(#selector(colorDidChange(_:)))
        NSApp.activate(ignoringOtherApps: true); p.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        guard onChange != nil else { return }
        onChange = nil; let p = NSColorPanel.shared; p.setTarget(nil); p.setAction(nil); p.orderOut(nil)
    }

    @objc private func colorDidChange(_ sender: NSColorPanel) { onChange?(sender.color) }
}

private extension NSColor {
    var zhName: String {
        switch self {
        case .systemRed: "红色"; case .systemPink: "粉色"; case .systemOrange: "橙色"; case .systemYellow: "黄色"
        case .systemGreen: "绿色"; case .systemBlue: "蓝色"; case .systemPurple: "紫色"; case .white: "白色"; default: "黑色"
        }
    }
}
