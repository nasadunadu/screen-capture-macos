import AppKit
import ImageIO
import XCTest
@testable import ScreenCapture

final class ImageExporterTests: XCTestCase {
    @MainActor
    func testCancellationDuringProcessingDoesNotWriteFileOrClipboard() async throws {
        let suite = "ScreenCaptureTests.Export.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = AppSettings(defaults: defaults)
        settings.saveDirectory = directory.path
        settings.defaultAction = .both
        let started = expectation(description: "Background image processing started")
        let resume = DispatchSemaphore(value: 0)
        var clipboardWrites = 0
        let exporter = ImageExporter(settings: settings, copyImage: { _ in clipboardWrites += 1 }, applyEffects: { image, _ in
            started.fulfill()
            _ = resume.wait(timeout: .now() + 5)
            return image
        })
        let image = try makeImage()
        let task = Task { try await exporter.performDefaultAction(image: image) }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        resume.signal()
        do {
            _ = try await task.value
            XCTFail("Cancelled export must throw CancellationError")
        } catch is CancellationError {
        }
        XCTAssertEqual(clipboardWrites, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @MainActor
    func testConcurrentExportsDoNotOverwriteOneAnother() async throws {
        let suite = "ScreenCaptureTests.Export.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = AppSettings(defaults: defaults)
        settings.saveDirectory = directory.path
        settings.defaultAction = .file
        settings.copyAfterSave = false
        let started = expectation(description: "Both exports are processing before either writes")
        started.expectedFulfillmentCount = 2
        let resume = DispatchSemaphore(value: 0)
        let exporter = ImageExporter(settings: settings, copyImage: { _ in XCTFail("Save only must not copy") }, applyEffects: { image, _ in
            started.fulfill()
            _ = resume.wait(timeout: .now() + 5)
            return image
        }, now: { Date(timeIntervalSince1970: 0) })
        let image = try makeImage()
        let first = Task { try await exporter.performDefaultAction(image: image) }
        let second = Task { try await exporter.performDefaultAction(image: image) }
        await fulfillment(of: [started], timeout: 5)
        resume.signal()
        resume.signal()
        let firstURL = try await first.value
        let secondURL = try await second.value
        XCTAssertNotEqual(firstURL, secondURL)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
    }

    private func makeImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try XCTUnwrap(context.makeImage())
    }

    func testClipboardPlanDoesNotWriteAFile() {
        XCTAssertEqual(
            ImageExportPlan.defaultAction(.clipboard, copyAfterSave: true),
            ImageExportPlan(writesFile: false, copiesToClipboard: true)
        )
    }

    func testFilePlanHonorsCopyAfterSave() {
        XCTAssertEqual(
            ImageExportPlan.defaultAction(.file, copyAfterSave: false),
            ImageExportPlan(writesFile: true, copiesToClipboard: false)
        )
        XCTAssertEqual(
            ImageExportPlan.defaultAction(.file, copyAfterSave: true),
            ImageExportPlan(writesFile: true, copiesToClipboard: true)
        )
    }

    func testSaveAndCopyPlanCopiesExactlyOnce() {
        XCTAssertEqual(
            ImageExportPlan.defaultAction(.both, copyAfterSave: true),
            ImageExportPlan(writesFile: true, copiesToClipboard: true)
        )
    }

    func testRetinaPasteboardImageAndPNGUseLogicalPointSizeAnd144DPI() throws {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(ctx.makeImage())

        let pbImage = ImageExporter.pasteboardImage(for: image, scale: 2)
        XCTAssertEqual(pbImage.size, NSSize(width: 200, height: 100))

        let png = try XCTUnwrap(ImageExporter.pngData(for: image, scale: 2))
        let src = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let dpiW = try XCTUnwrap(props[kCGImagePropertyDPIWidth] as? Double)
        let dpiH = try XCTUnwrap(props[kCGImagePropertyDPIHeight] as? Double)
        XCTAssertEqual(dpiW, 144, accuracy: 1.0)
        XCTAssertEqual(dpiH, 144, accuracy: 1.0)
    }

    @MainActor
    func testSaveAsWritesChosenFileAndHonorsCopyAfterSave() async throws {
        let suite = "ScreenCaptureTests.SaveAs.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let settings = AppSettings(defaults: defaults)
        settings.saveDirectory = directory.path
        settings.defaultAction = .clipboard
        settings.copyAfterSave = false

        var clipboardWrites = 0
        var suggestedNames: [String] = []
        let chosenURL = directory.appendingPathComponent("LongShot_Custom.png")
        let exporter = ImageExporter(
            settings: settings,
            copyImage: { _ in clipboardWrites += 1 },
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            chooseSaveDestination: { options, defaultFilename in
                XCTAssertEqual(options.directoryURL.standardizedFileURL, directory.standardizedFileURL)
                suggestedNames.append(defaultFilename)
                return chosenURL
            }
        )

        let image = try makeImage()
        let savedFirst = try await exporter.saveAs(image: image, scale: 2)
        XCTAssertEqual(savedFirst, chosenURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: chosenURL.path))
        XCTAssertEqual(clipboardWrites, 0)
        XCTAssertEqual(suggestedNames.count, 1)
        XCTAssertTrue(suggestedNames[0].hasPrefix("ScreenCapture_"))
        XCTAssertTrue(suggestedNames[0].hasSuffix(".png"))

        settings.copyAfterSave = true
        let secondURL = directory.appendingPathComponent("LongShot_WithCopy.png")
        let exporterWithCopy = ImageExporter(
            settings: settings,
            copyImage: { _ in clipboardWrites += 1 },
            chooseSaveDestination: { _, _ in secondURL }
        )
        let savedSecond = try await exporterWithCopy.saveAs(image: image, scale: 2)
        XCTAssertEqual(savedSecond, secondURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path))
        XCTAssertEqual(clipboardWrites, 1)
    }

    @MainActor
    func testSaveAsCancellationDoesNotWriteFileOrModifyClipboard() async throws {
        let suite = "ScreenCaptureTests.SaveAsCancel.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let settings = AppSettings(defaults: defaults)
        settings.saveDirectory = directory.path
        settings.copyAfterSave = true

        var clipboardWrites = 0
        let exporter = ImageExporter(
            settings: settings,
            copyImage: { _ in clipboardWrites += 1 },
            chooseSaveDestination: { _, _ in nil }
        )

        let saved = try await exporter.saveAs(image: try makeImage(), scale: 2)
        XCTAssertNil(saved)
        XCTAssertEqual(clipboardWrites, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}
