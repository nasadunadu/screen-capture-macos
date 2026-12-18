import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @State private var permissionGranted = ScreenCapturePermission.isGranted

    var body: some View {
        TabView {
            captureSettings.tabItem { Label("截图", systemImage: "viewfinder") }
            annotationSettings.tabItem { Label("标注", systemImage: "pencil.and.outline") }
            exportSettings.tabItem { Label("保存", systemImage: "square.and.arrow.down") }
            generalSettings.tabItem { Label("通用", systemImage: "gearshape") }
        }
        .frame(width: 760, height: 560).padding(14)
        .onAppear { permissionGranted = ScreenCapturePermission.isGranted }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissionGranted = ScreenCapturePermission.isGranted
        }
    }

    private var captureSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("截图模式与快捷键").font(.headline)
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    Text("截图模式").frame(width: 170, alignment: .leading)
                    Text("快捷键").frame(width: 150, alignment: .center)
                    Text("偏好设置").frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 14).frame(height: 30)
                Divider()
                shortcutRow("普通截图", binding: requiredBinding($settings.normalShortcut), desc: "拖动选择截图区域")
                shortcutRow("窗口截图", binding: $settings.windowShortcut, desc: "自动识别光标窗口")
                shortcutRow("全屏截图", binding: $settings.fullScreenShortcut, desc: "当前显示器")
                shortcutRow("上次区域", binding: $settings.previousAreaShortcut, desc: "重复使用上次选区")
                shortcutRow("预设区域", binding: $settings.presetAreaShortcut, desc: "\(Int(settings.presetWidth)) × \(Int(settings.presetHeight))")
                shortcutRow("延时全屏", binding: $settings.delayedFullScreenShortcut, desc: "延时 \(Int(settings.delaySeconds)) 秒")
                shortcutRow("滚动长图", binding: requiredBinding($settings.longCaptureShortcut), desc: "选择区域后开始滚动")
            }
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.72))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.separator.opacity(0.7)))

            HStack {
                Text("点击快捷键框后直接按组合键；Delete 清除，Esc 取消。修改后立即生效。").font(.callout).foregroundStyle(.secondary)
                Spacer(); Button("重置") { settings.resetShortcuts() }
            }
            if settings.hasDuplicateShortcuts { Label("存在重复快捷键，请重新录入", systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange) }
            if let message = settings.shortcutRegistrationError { Label(message, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red) }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 12) {
                GridRow {
                    Text("预设区域").frame(width: 110, alignment: .leading)
                    HStack {
                        TextField("宽", value: Binding(get: { settings.presetWidth }, set: { settings.setPresetWidth($0) }), format: .number).frame(width: 90)
                        Text("×")
                        TextField("高", value: Binding(get: { settings.presetHeight }, set: { settings.setPresetHeight($0) }), format: .number).frame(width: 90)
                        Text("pt").foregroundStyle(.secondary)
                    }
                }
                GridRow {
                    Text("延时全屏")
                    HStack {
                        Slider(value: Binding(get: { settings.delaySeconds }, set: { settings.setDelaySeconds($0) }), in: 1...10, step: 1).frame(width: 260)
                        Text("\(Int(settings.delaySeconds)) 秒").frame(width: 48, alignment: .trailing)
                    }
                }
                GridRow {
                    Text("截图效果")
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("截图中包含光标", isOn: $settings.captureCursor)
                        Toggle("划屏选区后自动将光标移至确认对勾", isOn: $settings.snapPointerToConfirm)
                    }
                }
            }
            Spacer(minLength: 0)
        }.padding(20)
    }

    private func shortcutRow(_ title: String, binding: Binding<KeyboardShortcutDefinition?>, desc: String) -> some View {
        HStack(spacing: 14) {
            Text(title).frame(width: 170, alignment: .leading)
            ShortcutRecorderView(shortcut: binding).frame(width: 150, height: 30)
            Text(desc).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.horizontal, 14).frame(height: 42).contentShape(Rectangle())
    }

    private func requiredBinding(_ b: Binding<KeyboardShortcutDefinition>) -> Binding<KeyboardShortcutDefinition?> {
        Binding(get: { b.wrappedValue }, set: { if let v = $0 { b.wrappedValue = v } })
    }

    private var annotationSettings: some View {
        Form {
            Section("内置工具") {
                Text("矩形、椭圆、直线、箭头、画笔、文字").foregroundStyle(.secondary)
                Text("工具快捷键：1–6 · 选择：V · 撤销：⌘Z · 重做：⇧⌘Z · 删除：⌫").foregroundStyle(.secondary)
            }
            Section("截图效果") {
                HStack {
                    Text("圆角")
                    Slider(value: Binding(get: { settings.cornerRadius }, set: { settings.setCornerRadius($0) }), in: 0...32, step: 1)
                    Text("\(Int(settings.cornerRadius)) pt").frame(width: 48, alignment: .trailing)
                }
                Toggle("导出时添加阴影", isOn: $settings.shadowEnabled)
            }
        }.formStyle(.grouped)
    }

    private var exportSettings: some View {
        Form {
            Section("完成动作") {
                Picker("默认动作", selection: $settings.defaultAction) { ForEach(DefaultExportAction.allCases) { Text($0.title).tag($0) } }
                Toggle("保存文件时同时复制到剪贴板", isOn: $settings.copyAfterSave)
                Toggle("完成时播放声音", isOn: $settings.playSound)
            }
            Section("图片") {
                Picker("格式", selection: $settings.format) { ForEach(ExportFormat.allCases) { Text($0.title).tag($0) } }
                if settings.format == .jpeg {
                    HStack {
                        Text("JPEG 质量")
                        Slider(value: Binding(get: { settings.jpegQuality }, set: { settings.setJPEGQuality($0) }), in: 0.5...1)
                        Text("\(Int(settings.jpegQuality * 100))%")
                    }
                }
                Toggle("强制导出为 sRGB（跨平台兼容）", isOn: $settings.forceSRGBExport)
                Text("关闭时在广色域屏自动保留原生 Display P3 色彩，所见即所得。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("保存位置") {
                HStack {
                    Text(settings.saveDirectory).lineLimit(1).truncationMode(.middle)
                    Spacer(); Button("选择…") { settings.chooseSaveDirectory() }
                }
            }
        }.formStyle(.grouped)
    }

    private var generalSettings: some View {
        Form {
            Section("启动") { Toggle("登录时启动", isOn: Binding(get: { settings.launchAtLogin }, set: { settings.setLaunchAtLogin($0) })) }
            Section("屏幕录制权限") {
                HStack {
                    Image(systemName: permissionGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(permissionGranted ? .green : .orange)
                    Text(permissionGranted ? "已授权" : "尚未授权"); Spacer()
                    Button("重新检测") { permissionGranted = ScreenCapturePermission.isGranted }
                    Button("打开系统设置") { ScreenCapturePermission.openSystemSettings() }
                }
                Text("所有截图像素与拼接处理均完全在本机离线完成，不会向任何外部服务器上传数据。").font(.callout).foregroundStyle(.secondary)
            }
            Section("关于") {
                HStack { Text("版本"); Spacer(); Text(appVersion).foregroundStyle(.secondary).textSelection(.enabled) }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("开源主页与更新")
                        Text("如果这款免费无广告工具帮到了你，欢迎在 GitHub 点亮 ⭐ Star 支持项目").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let url = URL(string: "https://github.com/nasadunadu/screen-capture-macos") { Link("⭐ GitHub 点亮 Star", destination: url).buttonStyle(.borderedProminent) }
                }
            }
        }.formStyle(.grouped)
    }

    private var appVersion: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        if let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, !b.isEmpty { return "\(v) (Build \(b))" }
        return v
    }
}
