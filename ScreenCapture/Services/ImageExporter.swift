import AppKit
import ImageIO
import UniformTypeIdentifiers

struct ImageExportPlan: Equatable {
    let writesFile, copiesToClipboard: Bool

    static func defaultAction(_ action: DefaultExportAction, copyAfterSave: Bool) -> ImageExportPlan {
        switch action {
        case .clipboard: ImageExportPlan(writesFile: false, copiesToClipboard: true)
        case .file:      ImageExportPlan(writesFile: true, copiesToClipboard: copyAfterSave)
        case .both:      ImageExportPlan(writesFile: true, copiesToClipboard: true)
        }
    }
}

@MainActor
final class ImageExporter {
    static let shared = ImageExporter()

    private let settings: AppSettings
    private let copyImage: @MainActor (CGImage, CGFloat) -> Void
    private let applyEffects: @Sendable (CGImage, ExportOptions) -> CGImage
    private let now: () -> Date
    private let chooseSaveDestination: @MainActor (ExportOptions, String) -> URL?
    private var reservedDestinations: Set<URL> = []
    private let formatter: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian); f.dateFormat = "yyyy-MM-dd_HH-mm-ss"; return f
    }()

    init(
        settings: AppSettings = .shared,
        copyImage: (@MainActor (CGImage) -> Void)? = nil,
        applyEffects: @escaping @Sendable (CGImage, ExportOptions) -> CGImage = { ImageEffects.apply(to: $0, options: $1) },
        now: @escaping () -> Date = Date.init,
        chooseSaveDestination: (@MainActor (ExportOptions, String) -> URL?)? = nil
    ) {
        self.settings = settings
        self.copyImage = copyImage.map { fn in { img, _ in fn(img) } } ?? { ImageExporter.copyProcessedImage($0, scale: $1) }
        self.applyEffects = applyEffects
        self.now = now
        self.chooseSaveDestination = chooseSaveDestination ?? { ImageExporter.presentSavePanel(options: $0, defaultFilename: $1) }
    }

    func performDefaultAction(image: CGImage, scale: CGFloat? = nil) async throws -> URL? {
        try Task.checkCancellation()
        let resolvedScale = Self.normalizedScale(scale ?? NSScreen.main?.backingScaleFactor ?? 2)
        let options = settings.exportOptions
        let plan = ImageExportPlan.defaultAction(settings.defaultAction, copyAfterSave: options.copyAfterSave)
        let dest = plan.writesFile ? nextAvailableURL(options: options) : nil
        if let dest { reservedDestinations.insert(dest) }
        defer { if let dest { reservedDestinations.remove(dest) } }
        let processed = try await process(image, options: options, destination: dest, scale: resolvedScale)
        try Task.checkCancellation()
        if plan.copiesToClipboard { copyImage(processed, resolvedScale) }
        if options.playSound { NSSound(named: "Glass")?.play() }
        return dest
    }

    func saveAs(image: CGImage, scale: CGFloat? = nil) async throws -> URL? {
        try Task.checkCancellation()
        let resolvedScale = Self.normalizedScale(scale ?? NSScreen.main?.backingScaleFactor ?? 2)
        let options = settings.exportOptions
        let defaultFilename = "ScreenCapture_\(formatter.string(from: now())).\(options.format.fileExtension)"
        guard let url = chooseSaveDestination(options, defaultFilename) else { return nil }
        try Task.checkCancellation()
        let processed = try await process(image, options: options, destination: url, scale: resolvedScale)
        try Task.checkCancellation()
        if options.copyAfterSave { copyImage(processed, resolvedScale) }
        if options.playSound { NSSound(named: "Glass")?.play() }
        return url
    }

    @MainActor
    private static func presentSavePanel(options: ExportOptions, defaultFilename: String) -> URL? {
        CaptureCoordinator.shared.suspendEscapeHotKey()
        defer { CaptureCoordinator.shared.resumeEscapeHotKeyIfNeeded() }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [options.format == .png ? .png : .jpeg]
        panel.nameFieldStringValue = defaultFilename
        panel.directoryURL = options.directoryURL
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private func process(_ image: CGImage, options: ExportOptions, destination: URL?, scale: CGFloat) async throws -> CGImage {
        let applyEffects = self.applyEffects
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let processed = applyEffects(image, options)
            try Task.checkCancellation()
            if let destination {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try Self.encodedData(for: processed, options: options, scale: scale)
                try Task.checkCancellation()
                try data.write(to: destination, options: .atomic)
            }
            return processed
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value; try Task.checkCancellation(); return result
        } onCancel: { worker.cancel() }
    }

    nonisolated static func normalizedScale(_ scale: CGFloat) -> CGFloat {
        (scale.isFinite && scale >= 1) ? scale : 1
    }

    nonisolated static func logicalSize(for image: CGImage, scale: CGFloat) -> NSSize {
        let s = normalizedScale(scale)
        return NSSize(width: CGFloat(image.width) / s, height: CGFloat(image.height) / s)
    }

    nonisolated static func pasteboardImage(for image: CGImage, scale: CGFloat) -> NSImage {
        let size = logicalSize(for: image, scale: scale)
        let rep = NSBitmapImageRep(cgImage: image)
        rep.size = size
        let nsImage = NSImage(size: size)
        nsImage.addRepresentation(rep)
        return nsImage
    }

    nonisolated static func pngData(for image: CGImage, scale: CGFloat) -> Data? {
        let s = normalizedScale(scale)
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        let dpi = 72.0 * s
        let props: CFDictionary = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ] as CFDictionary
        CGImageDestinationAddImage(dest, image, props)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private static func copyProcessedImage(_ image: CGImage, scale: CGFloat) {
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        let nsImage = pasteboardImage(for: image, scale: scale)
        if let png = pngData(for: image, scale: scale) {
            item.setData(png, forType: .png)
        }
        if let tiff = nsImage.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        if !item.types.isEmpty {
            pb.writeObjects([item])
        } else {
            pb.writeObjects([nsImage])
        }
    }

    private func nextAvailableURL(options: ExportOptions) -> URL {
        let base = "ScreenCapture_\(formatter.string(from: now()))", ext = options.format.fileExtension
        var url = options.directoryURL.appendingPathComponent(base).appendingPathExtension(ext), suffix = 2
        while reservedDestinations.contains(url) || FileManager.default.fileExists(atPath: url.path) {
            url = options.directoryURL.appendingPathComponent("\(base)_\(suffix)").appendingPathExtension(ext); suffix += 1
        }
        return url
    }

    nonisolated static func encodedData(for image: CGImage, options: ExportOptions, scale: CGFloat = 1) throws -> Data {
        let data = NSMutableData(), type: UTType = options.format == .png ? .png : .jpeg
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { throw ExportError.encodingFailed }
        let target = options.format == .jpeg ? ImageEffects.flattenOpaque(image) : image
        let dpi = 72.0 * normalizedScale(scale)
        var propDict: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        if options.format == .jpeg {
            propDict[kCGImageDestinationLossyCompressionQuality] = options.jpegQuality
        }
        CGImageDestinationAddImage(dest, target, propDict as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ExportError.encodingFailed }
        return data as Data
    }
}

enum ExportError: LocalizedError {
    case encodingFailed
    var errorDescription: String? { "无法编码截图图片。" }
}
