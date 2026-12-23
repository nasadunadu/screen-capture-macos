# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

## [0.6.1]

### Added

- Added a dedicated **Save to Local (`toolbar_save_as`)** button directly to the scrolling long-capture floating action bar (`LongCaptureActionBarView` + `LongCaptureSession.saveAs()`), aligning the right-hand `Save → Cancel → Confirm` workflow with the regular screenshot toolbar.
- Cached the stitched full-resolution `CGImage` in `LongCaptureSession` before presenting `NSSavePanel` so dismissing or cancelling the save dialog restores the action bar cleanly without losing the stitched long capture or re-stitching frames.

### Fixed

- Elevated `NSSavePanel` above `.screenSaver`-level capture overlays (`ImageExporter.presentSavePanel`), temporarily hid long-capture mask and preview panels while choosing a destination, suspended the global workflow `Escape` hotkey while the modal save dialog is open, and honored `copyAfterSave` during explicit Save As exports.

## [0.6.0]

### Added

- Added the local privacy redaction engine (`RedactionRenderer`) supporting **Pixelate**, **Blur**, **Solid Black**, and **Solid White** modes across both **Rectangle** and **Brush** shapes while preserving Display P3 / sRGB color spaces and adjustable strength/brush width presets.
- Added flat, crisp high-DPI toolbar icon assets (`ToolbarIcons` `@1x`/`@2x`) and refined floating toolbar styling across light glass chrome.
- Added `LongCapturePreviewBuilder` for Retina-sharp live rolling side previews with horizontal width anchored to the preview container (`1.15x` native pass-through), GPU-safe `2,048 px` tile slicing, and bounded visible-window caching so preview sharpness never degrades as scroll height grows.
- Added opt-in scroll diagnostics (`LongCaptureForensics`, disabled by default) and expanded deterministic unit and real-world stress test coverage to 141 tests.

### Changed

- Upgraded scrolling capture stream ingestion to 60 fps (`RegionCaptureStream.framesPerSecond = 60`) with consistent BGRA / target color-space frame normalization (`normalizedFrameImage`) so Frame 0 and live stream frames never drift in color space.

### Fixed

- Rebuilt scrolling alignment (`ScrollStitcher`) with 1:1 native-pixel subpixel phase scanning (`-0.5` to `+0.5`), gradient-weighted foreground residual scoring, peak-uniqueness validation, and clean interior seam selection (`chooseCleanInteriorSeam`) to eliminate subpixel ghosting, mid-line text seam cuts, floating-action-button artifacts, and sticky-footer drift.
- Fixed live side preview blurriness during long captures by replacing whole-strip downscaling with tiled Retina rendering (`LongCaptureControlView` + `LongCapturePreviewBuilder`).

## [0.5.0] - 2026-10-31

### Changed

- Rebuilt the annotation floating toolbar with compact AI-era precision vector icons (`ToolbarVectorIcon`), tighter group spacing, hairline dividers, and a glassmorphic capsule shell.
- Support Apple Silicon (`arm64`) only while retaining macOS 14–26 compatibility and adding Xcode 27 validation. Intel Macs are no longer supported; historical v0.4.14 downloads remain unchanged.
- Validate with Xcode 27 and produce explicitly named `macos-arm64` packages instead of universal packages.
- Make nested color-picker callback ownership explicit for the Swift 6.4 compiler.

### Fixed

- Hardened `WindowServer` stability on macOS 26/27 by replacing per-window `SCContentFilter` exclusions with process-level `excludingApplications` and retiring overlay/editor `NSPanel` instances safely across display cycles (`EditorPanel.retire`).
- Eliminated scrolling-capture stalls and duplicate-band seams by decoupling fixed-header/footer overlap search from unmasked score gates, verifying stationary bottom edges with horizontal and vertical edge energy, incrementally trimming newly detected fixed footers from stitched output tails, and adding 1:1 native-pixel vertical seam refinement.
- Fixed slow-scroll signature drift and preserved bridge frames with two-step lookahead during fast-scroll queue compaction.

## [0.4.14] - 2026-09-12

### Changed

- Reduced the default annotation stroke width from 5 to 3, including invalid-width fallbacks.

## [0.4.13] - 2026-09-07

### Changed

- Initial region selection now leaves drawing tools inactive. A hand cursor lets users move the crop before explicitly selecting an annotation tool; corner resizing and direct confirmation remain available.

## [0.4.12] - 2026-09-05

### Fixed

- Propagated export cancellation to background processing and checked cancellation before clipboard updates, preventing cancelled processing from subsequently saving or copying its result.
- Reserved automatic export filenames while processing is in flight so overlapping exports in the same second cannot overwrite one another within the app's shared exporter.
- Deferred shortcut re-registration until published settings have finished updating, including when resetting optional shortcuts.
- Bounded long-capture frame delivery before image conversion, preventing a busy main actor from accumulating an unbounded queue of full-resolution images.

## [0.4.11] - 2026-09-04

### Changed

- Made the direct-distribution pipeline reproducible: notarized releases now produce a drag-and-drop DMG, fallback ZIP, and separate SHA-256 checksums, with packaging smoke-tested by CI.
- Added a repeatable Xcode cloud-signing path for uploading an archive and exporting the accepted notarized app.

### Fixed

- Rebuilt annotation presentation around one retained root view and window. The selection overlay and post-capture editor now keep the canvas and toolbar in one stable z-order tree, so drawing an arrow, shape, or line cannot hide the toolbar.
- Removed the previous two-panel toolbar lifecycle and stopped reordering toolbar subviews during mouse events.
- Removed AppKit cursor-rect mutations from the selection overlay. On macOS 26, `resetCursorRects()` could raise an Objective-C exception during a resize or first annotation stroke and terminate the app with `SIGABRT`.
- Removed cursor-rect invalidation calls from the drag lifecycle so selection updates no longer race the AppKit display-cycle tracker.
- Isolated Debug and Release bundle identities so local development builds cannot replace the screen-recording permission record of the Developer ID-signed app.
- Limited the native screen-recording consent request to once per process launch; later denied attempts use the recoverable settings flow without repeatedly invoking the system request API.
- Added a centered purple precision crosshair over the screenshot canvas whenever the line or arrow tool is active.
- Removed the unused spotlight tool from the visible toolbar and number-key workflow.
- Opened each drawing tool's thickness slider on its first click and added a live stroke preview to the style panel.
- Added a one-shot color row to the thickness card, with common swatches and a native free-color picker that does not change the global default color.
- Presented free color as a horizontal rainbow swatch and opened the native macOS color wheel directly when it is clicked.
- Added fixed-edge-aware long-capture matching so sticky page headers or footers no longer prevent otherwise valid scrolling content from being stitched.
- Reduced fixed-edge matching latency, handled pages with both a fixed header and footer, and removed repeated fixed footers from appended long-capture segments.
- Re-resolve the active ScreenCaptureKit display after screen topology or lock-state changes, preventing stale display identifiers from reporting that the pointer's display cannot be found.

## [0.4.10] - 2026-09-03

### Fixed

- Kept the selection-stage annotation toolbar inside the screenshot overlay so it remains visible after drawing an arrow, rectangle, line, or other annotation.
- Removed the separate toolbar-window z-order race that could hide the toolbar when the annotation canvas became key.
- Preserved toolbar positioning when the selection is adjusted or moved.

## [0.4.9] - 2026-09-03

### Fixed

- Kept the selection-stage annotation toolbar above the canvas after the first arrow, rectangle, line, or other drawing gesture.
- Added the current app version and build number to the Settings window.
- Added regression coverage for the selection-stage toolbar interaction callback.

## [0.4.8] - 2026-09-03

### Fixed

- Kept the annotation toolbar persistently above the canvas while drawing rectangles, arrows, lines, and other tools.
- Added a regression test covering toolbar z-order, child-window ownership, and deactivate behavior.

## [0.4.7] - 2026-09-03

### Added

- Initial native macOS project and first screenshot MVP scope.
- Standalone Dock app dashboard for direct functional testing.
- Editable global shortcuts with `Command-4` and `Command-5` defaults.
- Larger annotation toolbar with symmetric cancel/confirm actions anchored at the right edge.
- One-click long-capture action beside cancel/confirm, with a larger low-chrome preview and faster frame sampling.
- Custom blue click-hand app icon with reduced outer whitespace for better Dock visibility.
- Permission-denied recovery now opens the Screen Recording privacy pane and refreshes automatically on return.
- Dock icon is explicitly loaded at launch to prevent the generic placeholder from appearing after local updates.
- Screen-capture authorization now uses real ScreenCaptureKit access as the final check, relaunches once after stale permission changes, and uses stable development signing.
- Retina-native capture dimensions and direct high-resolution region sampling for crisp screenshots and faster long capture.
- Table-based shortcut preferences with click-to-record fields for every screenshot mode.
- Rounded macOS app-icon tile with transparent corners and a matching in-app brand mark.
- Rebuilt scrolling capture around one fixed native-pixel ScreenCaptureKit stream, eliminating first-frame Retina rounding mismatches.
- Added live Vision translation registration with five-band consensus, high-confidence and grayscale fallbacks, and deterministic final stitching.
- Corrected long-capture preview aspect ratios and now skips incomplete or unreliable frames instead of failing the entire result.
- Replaced the framed long-capture controller with an iShot-style split workspace: a click-through live viewport on the left, seamless stitched-content preview on the right, and a compact floating action bar.
- Prevented self-capture feedback and blue guide leakage by rebuilding the ScreenCaptureKit exclusion filter and moving all guide pixels outside the source rectangle.
- Improved first-frame sharpness with native display scale, best-resolution non-scaling capture, complete-frame validation, hidden cursor, and a short UI-settling delay.
- Reduced long-session memory use to the previous viewport plus accepted output segments, accumulated tiny scroll movements, and raised the safe frame limit.
- Added global `Escape` cancellation throughout long capture and final rendering without requiring Accessibility permission.
- Changed launch behavior to a silent menu-bar utility: no dashboard window, no Dock activation, and no foreground interruption until the user chooses an action.
- Restored regular Dock presence and the branded app icon while retaining silent, windowless launch.
- Made the menu-bar Settings action explicitly activate the app and open the native Settings scene.
- Added a clearly labeled annotation color palette with custom colors, selected-element recoloring, and undo support.
- Replaced the unlabeled line-width slider with a labeled numeric control that edits selected annotations and groups each drag into one undo step.
- Rebuilt arrows as a single filled tapered shape with a fine tail, widening shaft, and proportionally larger arrowhead.
- Kept the area outside the selected screenshot dimmed throughout annotation so the final capture boundary stays visually unambiguous.
- Rebuilt the annotation bar as a single-row, icon-only iShot-style control strip without OCR; repeated tool clicks reveal color and line-width options in a compact popover.
- Moved annotation color into one persistent global color control and removed the toolbar delete button while keeping keyboard deletion available.
- Removed the sequence-number and mosaic tools from both the visible toolbar and numeric tool shortcuts.
- Added a post-drag selection adjustment stage with four iShot-style corner rulers, invisible edge resize targets, interior movement, a live size/shadow control, and an immediately available action toolbar.
- Doubled the selection corner-ruler stroke and separated it from the selection border by 2 pt for clearer visual targeting.
- Changed the selection border and corner rulers to the fixed `#8839EF` purple accent.
- Activated the arrow tool as soon as the first region selection finishes, allowing the first drag inside the crop to draw immediately without another toolbar click.
- Added a privacy manifest declaring local-only preferences and no collected data.
- Added deterministic export-plan, long-capture pipeline, sticky-header, memory-budget, and alignment performance coverage.
- Added a direct-distribution release checklist for compatibility, Developer ID signing, notarization, Gatekeeper, GitHub, and rollback gates.

### Fixed

- Prevented stack-overflow crashes when dragging the corner-radius, JPEG-quality, delay, or preset-size controls by removing recursive property observers and validating through explicit setters.
- Delivered the first canvas drag immediately after choosing a toolbar tool instead of consuming it only to reactivate the canvas panel.
- Prevented overlapping screenshot workflows and stale asynchronous tasks from dismissing a newer capture.
- Extended global `Escape` cancellation across preparation, selection, annotation, and scrolling capture without being removed by shortcut updates.
- Serialized ScreenCaptureKit stream state to eliminate cross-thread access races under strict concurrency checking.
- Preserved an in-flight final scrolling frame when the user finishes immediately after scrolling.
- Rejected mismatched and low-information scrolling frames instead of resampling or accepting arbitrary seams.
- Added height and total-pixel safety limits before allocating a long-image canvas.
- Sanitized corrupted numeric preferences and invalid crop geometry before use.
- Committed active text edits before export and wired Return/Escape in the annotation canvas.
- Prevented an AppKit `addCursorRect` exception when a resize target touches a screen edge by clipping every cursor region to the overlay bounds.
- Removed duplicate image processing and clipboard writes from save-and-copy export, and moved image effects, encoding, and disk writes off the main thread.
- Bounded scrolling capture to a low-latency 30 fps stream, three-frame ScreenCaptureKit queue, ten pending analysis frames, and a 60-million-pixel output budget.
- Reduced overlap-search work with coarse scanning plus exact local refinement while retaining fast-scroll and sticky-header alignment accuracy.

### Changed

- Switched the Xcode project from one fixed signing-certificate hash to automatic signing for clone portability.
- Enabled complete Swift concurrency checking and removed the unused legacy dashboard view.
- Compacted the annotation toolbar and aligned its cancel/confirm end to the selected region's lower-right edge.
- Removed the sequence and mosaic implementations, stale settings copy, and unused Core Image rendering rather than leaving hidden dead code.
- Disabled code-coverage instrumentation in Release builds and enabled scheme-level analysis without building the test bundle in Release mode.
