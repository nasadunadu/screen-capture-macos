import AppKit
import Foundation
import ServiceManagement

enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case png, jpeg
    var id: String { rawValue }
    var title: String { self == .png ? "PNG" : "JPEG" }
    var fileExtension: String { self == .png ? "png" : "jpg" }
}

enum DefaultExportAction: String, CaseIterable, Identifiable, Sendable {
    case clipboard, file, both
    var id: String { rawValue }
    var title: String { self == .clipboard ? "复制到剪贴板" : (self == .file ? "保存到文件" : "保存并复制") }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var format: ExportFormat { didSet { defaults.set(format.rawValue, forKey: "exportFormat") } }
    @Published private(set) var jpegQuality: Double
    @Published var saveDirectory: String { didSet { defaults.set(saveDirectory, forKey: "saveDirectory") } }
    @Published var copyAfterSave: Bool { didSet { defaults.set(copyAfterSave, forKey: "copyAfterSave") } }
    @Published var playSound: Bool { didSet { defaults.set(playSound, forKey: "playSound") } }
    @Published var forceSRGBExport: Bool { didSet { defaults.set(forceSRGBExport, forKey: "forceSRGBExport") } }
    @Published var captureCursor: Bool { didSet { defaults.set(captureCursor, forKey: "captureCursor") } }
    @Published var snapPointerToConfirm: Bool { didSet { defaults.set(snapPointerToConfirm, forKey: "snapPointerToConfirm") } }
    @Published private(set) var cornerRadius: Double
    @Published var shadowEnabled: Bool { didSet { defaults.set(shadowEnabled, forKey: "shadowEnabled") } }
    @Published private(set) var delaySeconds: Double
    @Published private(set) var presetWidth: Double
    @Published private(set) var presetHeight: Double
    @Published var defaultAction: DefaultExportAction { didSet { defaults.set(defaultAction.rawValue, forKey: "defaultAction") } }
    @Published var normalShortcut: KeyboardShortcutDefinition { didSet { persist(normalShortcut, key: "normalShortcut") } }
    @Published var longCaptureShortcut: KeyboardShortcutDefinition { didSet { persist(longCaptureShortcut, key: "longCaptureShortcut") } }
    @Published var windowShortcut: KeyboardShortcutDefinition? { didSet { persist(windowShortcut, key: "windowShortcut") } }
    @Published var fullScreenShortcut: KeyboardShortcutDefinition? { didSet { persist(fullScreenShortcut, key: "fullScreenShortcut") } }
    @Published var previousAreaShortcut: KeyboardShortcutDefinition? { didSet { persist(previousAreaShortcut, key: "previousAreaShortcut") } }
    @Published var presetAreaShortcut: KeyboardShortcutDefinition? { didSet { persist(presetAreaShortcut, key: "presetAreaShortcut") } }
    @Published var delayedFullScreenShortcut: KeyboardShortcutDefinition? { didSet { persist(delayedFullScreenShortcut, key: "delayedFullScreenShortcut") } }
    @Published private(set) var launchAtLogin = false
    @Published private(set) var shortcutRegistrationError: String?

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let dl = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        format = ExportFormat(rawValue: defaults.string(forKey: "exportFormat") ?? "png") ?? .png
        jpegQuality = Self.validJPEGQuality(defaults.object(forKey: "jpegQuality") as? Double ?? 0.92)
        saveDirectory = defaults.string(forKey: "saveDirectory") ?? dl.path
        copyAfterSave = defaults.object(forKey: "copyAfterSave") as? Bool ?? true
        playSound = defaults.object(forKey: "playSound") as? Bool ?? false
        forceSRGBExport = defaults.object(forKey: "forceSRGBExport") as? Bool ?? false
        captureCursor = defaults.object(forKey: "captureCursor") as? Bool ?? false
        snapPointerToConfirm = defaults.object(forKey: "snapPointerToConfirm") as? Bool ?? true
        cornerRadius = Self.validCornerRadius(defaults.object(forKey: "cornerRadius") as? Double ?? 0)
        shadowEnabled = defaults.object(forKey: "shadowEnabled") as? Bool ?? false
        delaySeconds = Self.validDelaySeconds(defaults.object(forKey: "delaySeconds") as? Double ?? 3)
        presetWidth = Self.validPresetDimension(defaults.object(forKey: "presetWidth") as? Double ?? 400)
        presetHeight = Self.validPresetDimension(defaults.object(forKey: "presetHeight") as? Double ?? 300)
        defaultAction = DefaultExportAction(rawValue: defaults.string(forKey: "defaultAction") ?? "clipboard") ?? .clipboard
        normalShortcut = Self.decodeShortcut(defaults, key: "normalShortcut") ?? .normalDefault
        longCaptureShortcut = Self.decodeShortcut(defaults, key: "longCaptureShortcut") ?? .longCaptureDefault
        windowShortcut = Self.decodeShortcut(defaults, key: "windowShortcut")
        fullScreenShortcut = Self.decodeShortcut(defaults, key: "fullScreenShortcut")
        previousAreaShortcut = Self.decodeShortcut(defaults, key: "previousAreaShortcut")
        presetAreaShortcut = Self.decodeShortcut(defaults, key: "presetAreaShortcut")
        delayedFullScreenShortcut = Self.decodeShortcut(defaults, key: "delayedFullScreenShortcut")
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setJPEGQuality(_ v: Double)  { update(&jpegQuality, to: Self.validJPEGQuality(v), key: "jpegQuality") }
    func setCornerRadius(_ v: Double) { update(&cornerRadius, to: Self.validCornerRadius(v), key: "cornerRadius") }
    func setDelaySeconds(_ v: Double) { update(&delaySeconds, to: Self.validDelaySeconds(v), key: "delaySeconds") }
    func setPresetWidth(_ v: Double)  { update(&presetWidth, to: Self.validPresetDimension(v), key: "presetWidth") }
    func setPresetHeight(_ v: Double) { update(&presetHeight, to: Self.validPresetDimension(v), key: "presetHeight") }

    var exportOptions: ExportOptions {
        ExportOptions(format: format, jpegQuality: CGFloat(jpegQuality), directoryURL: URL(fileURLWithPath: saveDirectory, isDirectory: true),
                      copyAfterSave: copyAfterSave, playSound: playSound, cornerRadius: CGFloat(cornerRadius), shadowEnabled: shadowEnabled, forceSRGB: forceSRGBExport)
    }

    nonisolated static func validJPEGQuality(_ v: Double) -> Double     { clamp(v, in: 0.5...1, fallback: 0.92) }
    nonisolated static func validCornerRadius(_ v: Double) -> Double    { clamp(v, in: 0...64, fallback: 0) }
    nonisolated static func validDelaySeconds(_ v: Double) -> Double    { clamp(v, in: 1...10, fallback: 3) }
    nonisolated static func validPresetDimension(_ v: Double) -> Double { clamp(v, in: 16...10_000, fallback: 400) }
    private nonisolated static func clamp(_ v: Double, in r: ClosedRange<Double>, fallback: Double) -> Double { v.isFinite ? min(max(v, r.lowerBound), r.upperBound) : fallback }

    func setLaunchAtLogin(_ enabled: Bool) {
        do { enabled ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister(); launchAtLogin = enabled }
        catch { launchAtLogin = SMAppService.mainApp.status == .enabled; NSSound.beep() }
    }

    func chooseSaveDirectory() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = false
        p.directoryURL = URL(fileURLWithPath: saveDirectory, isDirectory: true)
        if p.runModal() == .OK, let url = p.url { saveDirectory = url.path }
    }

    func resetShortcuts() {
        normalShortcut = .normalDefault; longCaptureShortcut = .longCaptureDefault
        windowShortcut = nil; fullScreenShortcut = nil; previousAreaShortcut = nil; presetAreaShortcut = nil; delayedFullScreenShortcut = nil
    }

    func setShortcutRegistrationFailures(_ modes: [String]) {
        shortcutRegistrationError = modes.isEmpty ? nil : "以下快捷键与系统或其他应用冲突：\(modes.joined(separator: "、"))"
    }

    var hasDuplicateShortcuts: Bool {
        let all = [normalShortcut, longCaptureShortcut, windowShortcut, fullScreenShortcut, previousAreaShortcut, presetAreaShortcut, delayedFullScreenShortcut].compactMap { $0 }
        return Set(all).count != all.count
    }

    private func update(_ target: inout Double, to validated: Double, key: String) {
        guard target != validated else { return }; target = validated; defaults.set(validated, forKey: key)
    }

    private func persist(_ shortcut: KeyboardShortcutDefinition?, key: String) {
        guard let shortcut else { defaults.removeObject(forKey: key); return }
        if let data = try? JSONEncoder().encode(shortcut) { defaults.set(data, forKey: key) }
    }

    private static func decodeShortcut(_ defaults: UserDefaults, key: String) -> KeyboardShortcutDefinition? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(KeyboardShortcutDefinition.self, from: $0) }
    }
}
