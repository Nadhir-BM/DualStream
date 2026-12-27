import XCTest
import AppKit
import CoreVideo
import ImageIO
import DualStreamKit
@testable import DualStream

/// Controller PS / Share meaning on the Mac, the screenshot shortcut, and the screenshot file.
final class CaptureAndControllerTests: XCTestCase {

    // MARK: PS button outside a stream

    func testPSOutsideStreamStartsAGameOncePerPress() {
        var e = ControllerButtonEvents()
        XCTAssertEqual(e.update(buttons: [.psHome], inSession: false, now: 1), .idleHome)
        XCTAssertEqual(e.update(buttons: [.psHome, .cross], inSession: false, now: 1.1), .none, "still held: no second game")
        XCTAssertEqual(e.update(buttons: [], inSession: false, now: 1.2), .none)
        XCTAssertEqual(e.update(buttons: [.psHome], inSession: false, now: 2), .idleHome)
    }

    func testPSDuringStreamGoesToTheConsole() {
        var e = ControllerButtonEvents()
        XCTAssertEqual(e.update(buttons: [.psHome], inSession: true, now: 1), .none)
    }

    func testPSHeldWhenStreamEndsDoesNotRestartIt() {
        var e = ControllerButtonEvents()
        _ = e.update(buttons: [.psHome], inSession: true, now: 1)
        e.reset(held: [.psHome])
        XCTAssertEqual(e.update(buttons: [.psHome, .circle], inSession: false, now: 2), .none)
    }

    // MARK: Share during a stream

    func testShortShareIsAScreenshotAndNeverReachesTheConsole() {
        var e = ControllerButtonEvents()
        XCTAssertEqual(e.update(buttons: [.share], inSession: true, now: 10), .shareDown(10))
        XCTAssertFalse(e.shareForwarded)
        XCTAssertEqual(e.update(buttons: [], inSession: true, now: 10.2), .shortShare)
        XCTAssertFalse(e.shareForwarded)
    }

    func testLongShareGoesToTheConsoleWithoutScreenshot() {
        var e = ControllerButtonEvents()
        _ = e.update(buttons: [.share], inSession: true, now: 10)
        XCTAssertTrue(e.holdElapsed(since: 10))
        XCTAssertTrue(e.shareForwarded)
        XCTAssertFalse(e.holdElapsed(since: 10), "only once")
        XCTAssertEqual(e.update(buttons: [], inSession: true, now: 11), .none)
        XCTAssertFalse(e.shareForwarded)
    }

    func testOldTimerDoesNotForwardANewerPress() {
        var e = ControllerButtonEvents()
        _ = e.update(buttons: [.share], inSession: true, now: 10)
        _ = e.update(buttons: [], inSession: true, now: 10.1)
        _ = e.update(buttons: [.share], inSession: true, now: 10.3)
        XCTAssertFalse(e.holdElapsed(since: 10))
        XCTAssertFalse(e.shareForwarded)
    }

    func testShareOutsideStreamDoesNothing() {
        var e = ControllerButtonEvents()
        XCTAssertEqual(e.update(buttons: [.share], inSession: false, now: 1), .none)
        XCTAssertEqual(e.update(buttons: [], inSession: false, now: 1.1), .none)
    }

    func testControllerLeavingWithShareHeldTakesNoScreenshot() {
        var e = ControllerButtonEvents()
        _ = e.update(buttons: [.share], inSession: true, now: 1)
        e.controllerLeft(remaining: [])
        XCTAssertEqual(e.update(buttons: [], inSession: true, now: 2), .none)
    }

    func testRouterStripsShareUntilForwarded() {
        let router = InputRouter()
        let id = ObjectIdentifier(NSObject())
        router.controllerAdded(id)
        var state = DSGamepadState()
        state.buttons = [.share, .cross]
        router.controllerChanged(id, physical: state)
        XCTAssertFalse(router.mergedState().buttons.contains(.share))
        XCTAssertTrue(router.mergedState().buttons.contains(.cross))
    }

    // MARK: Shortcut

    private func key(_ chars: String, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 1)!
    }

    func testDefaultShortcutIsCommandShiftS() {
        let sc = CaptureShortcut.default
        XCTAssertEqual(sc.display, "⇧⌘S")
        XCTAssertTrue(sc.matches(key("S", [.command, .shift])))
        XCTAssertFalse(sc.matches(key("s", [.command])))
        XCTAssertFalse(sc.matches(key("s", [.command, .shift, .option])))
    }

    func testShortcutNeedsCommandControlOrOption() {
        XCTAssertNil(CaptureShortcut(event: key("s", [])))
        XCTAssertNil(CaptureShortcut(event: key("S", [.shift])))
        XCTAssertEqual(CaptureShortcut(event: key("p", [.control, .option]))?.display, "⌃⌥P")
    }

    func testShortcutSurvivesSaving() throws {
        var prefs = SettingsStore.StoredPreferences()
        prefs.screenshotShortcut = CaptureShortcut(key: "k", command: false, shift: false, option: true, control: true)
        prefs.screenshotFolderPath = "/tmp/x"
        prefs.showMenuBarIcon = false
        let back = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: JSONEncoder().encode(prefs))
        XCTAssertEqual(back.screenshotShortcut, prefs.screenshotShortcut)
        XCTAssertEqual(back.screenshotFolderPath, "/tmp/x")
        XCTAssertFalse(back.showMenuBarIcon)
        let old = try JSONDecoder().decode(SettingsStore.StoredPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(old.screenshotShortcut, .default)
        XCTAssertNil(old.screenshotFolderPath)
        XCTAssertTrue(old.showMenuBarIcon)
    }

    // MARK: File

    func testFileNames() {
        let date = DateComponents(calendar: Calendar.current, year: 2026, month: 12, day: 19, hour: 10, minute: 41, second: 32).date!
        XCTAssertEqual(ScreenshotWriter.fileName(console: "PS5-Nadhir", date: date, isHDR: false), "PS5-Nadhir 2026-12-19 à 10.41.32.png")
        XCTAssertEqual(ScreenshotWriter.fileName(console: "a/b:c", date: date, isHDR: true), "a-b-c 2026-12-19 à 10.41.32.heic")
        XCTAssertEqual(ScreenshotWriter.fileName(console: " ", date: date, isHDR: false), "DualStream 2026-12-19 à 10.41.32.png")
    }

    func testConsoleFolderNames() {
        let base = URL(fileURLWithPath: "/tmp/DualStream", isDirectory: true)
        XCTAssertEqual(ScreenshotWriter.consoleFolder(in: base, console: "PS5-Nadhir").lastPathComponent, "PS5-Nadhir")
        XCTAssertEqual(ScreenshotWriter.consoleFolder(in: base, console: "Salon/Bureau").lastPathComponent, "Salon-Bureau")
        XCTAssertEqual(ScreenshotWriter.consoleFolder(in: base, console: ".cachée").lastPathComponent, "cachée")
        XCTAssertEqual(ScreenshotWriter.consoleFolder(in: base, console: "  ").lastPathComponent, "DualStream")
    }

    private func frame(width: Int, height: Int, format: OSType) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, attrs, &pb), kCVReturnSuccess)
        let buffer = pb!
        CVPixelBufferLockBaseAddress(buffer, [])
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
            memset(base, plane == 0 ? 0x80 : 0x80, CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return buffer
    }

    func testWritesAFullSizePNGWithoutOverwriting() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ds-shot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let buffer = frame(width: 1920, height: 1080, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let a = try ScreenshotWriter.write(buffer, isHDR: false, console: "PS5-Nadhir", folder: folder, date: date)
        let b = try ScreenshotWriter.write(buffer, isHDR: false, console: "PS5-Nadhir", folder: folder, date: date)
        let c = try ScreenshotWriter.write(buffer, isHDR: false, console: "PS4-Ines", folder: folder, date: date)
        XCTAssertNotEqual(a, b)
        let photos = a.deletingLastPathComponent(), console = photos.deletingLastPathComponent()
        XCTAssertEqual(photos.lastPathComponent, L("Photos"))
        XCTAssertEqual(console.lastPathComponent, "PS5-Nadhir", "one folder per console")
        XCTAssertEqual(console.deletingLastPathComponent().standardizedFileURL, folder.standardizedFileURL)
        XCTAssertEqual(c.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, "PS4-Ines")
        XCTAssertTrue(b.lastPathComponent.hasSuffix(" (2).png"))
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(a as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 1920)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 1080)
    }

    func testWritesHDRAsTenBitHEIC() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ds-shot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let buffer = frame(width: 3840, height: 2160, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        let url = try ScreenshotWriter.write(buffer, isHDR: true, console: "PS5", folder: folder)
        XCTAssertEqual(url.pathExtension, "heic")
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 3840)
        XCTAssertEqual(props[kCGImagePropertyDepth] as? Int, 10)
    }
}
