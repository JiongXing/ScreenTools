import XCTest
import AppKit
import Carbon
@testable import ScreenTools

final class DesktopTests: XCTestCase {
    @MainActor
    func testCopySelectedScreenshotPreservesOriginalData() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        for (ext, format, type) in [("png", NSBitmapImageRep.FileType.png, NSPasteboard.PasteboardType.png),
                                    ("jpg", .jpeg, NSPasteboard.PasteboardType("public.jpeg"))] {
            let file = dir.appendingPathComponent("selected." + ext)
            let data = try XCTUnwrap(bitmap.representation(using: format, properties: [:]))
            try data.write(to: file)
            XCTAssertTrue(ImageOutput.copyScreenshot(file, pasteboard: board))
            XCTAssertEqual(board.data(forType: type), data)
            try FileManager.default.removeItem(at: file)
            XCTAssertFalse(ImageOutput.copyScreenshot(file, pasteboard: board))
            XCTAssertEqual(board.data(forType: type), data)
        }
    }

    func testIndependentScreenshotFolders() throws {
        let name = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        store.set("/tmp/old", forKey: Settings.phoneFolderKey)
        Settings.migrateFolders(in: store)
        store.set("/tmp/phone", forKey: Settings.phoneFolderKey)
        Settings.migrateFolders(in: store)
        XCTAssertEqual(store.string(forKey: Settings.desktopFolderKey), "/tmp/old/电脑截图")
        store.set("/tmp/mac", forKey: Settings.desktopFolderKey)
        XCTAssertEqual(store.string(forKey: Settings.phoneFolderKey), "/tmp/phone")
        store.removeObject(forKey: Settings.desktopFolderKey)
        Settings.migrateFolders(in: store)
        XCTAssertNil(store.object(forKey: Settings.desktopFolderKey))
        XCTAssertEqual(Settings.folder(nil, fallback: Settings.desktopDefault).path, Settings.downloads.path)
    }

    private func image(_ scale: Int) -> CGImage {
        let n = scale * 400
        let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        c.setFillColor(CGColor(gray: 1, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: n, height: n))
        c.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: n, height: n / 2))
        return c.makeImage()!
    }

    @MainActor
    func testCropMarksAndPNG() throws {
        for scale in [1, 2] {
            var shot = DesktopImage(image: image(scale), size: CGSize(width: 400, height: 400),
                                    selection: CGRect(x: 50, y: 250, width: 200, height: 100))
            XCTAssertEqual(shot.pixels.minY, CGFloat(50 * scale))
            shot.marks = [
                DesktopMark(tool: .box, start: CGPoint(x: 90, y: 330), end: CGPoint(x: 60, y: 300)),
                DesktopMark(tool: .arrow, start: CGPoint(x: 120, y: 300), end: CGPoint(x: 200, y: 300)),
                DesktopMark(tool: .cover, start: CGPoint(x: 70, y: 340), end: CGPoint(x: 100, y: 320))
            ]
            let data = try shot.png()
            let rep = try XCTUnwrap(NSBitmapImageRep(data: data))
            XCTAssertEqual(rep.pixelsWide, scale * 200)
            XCTAssertEqual(rep.pixelsHigh, scale * 100)
            func pixel(_ x: Int, _ y: Int) throws -> NSColor {
                try XCTUnwrap(rep.colorAt(x: x * scale, y: y * scale)?.usingColorSpace(.sRGB))
            }
            XCTAssertGreaterThan(try pixel(1, 1).redComponent, 0.9)
            XCTAssertLessThan(try pixel(25, 20).redComponent, 0.02)
            for p in [(10, 30), (100, 50)] {
                XCTAssertGreaterThan(try pixel(p.0, p.1).redComponent, 0.9)
                XCTAssertLessThan(try pixel(p.0, p.1).greenComponent, 0.3)
            }
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            XCTAssertTrue(ImageOutput.copyToPasteboard(data, format: .png, pasteboard: pasteboard))
            XCTAssertEqual(pasteboard.data(forType: .png), data)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = try ImageOutput.saveDesktop(data, under: root)
            XCTAssertEqual(url.deletingLastPathComponent().path, root.path)
            XCTAssertNotEqual(try ImageOutput.saveDesktop(data, under: root), url)
            XCTAssertEqual(try Data(contentsOf: url), data)
            XCTAssertThrowsError(try ImageOutput.saveDesktop(data, under: url))
        }
    }

    @MainActor
    func testCanvas() throws {
        _ = NSApplication.shared
        let view = DesktopCanvas(size: CGSize(width: 400, height: 400), image: image(1))
        let window = NSPanel(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.orderOut(nil) }
        func event(_ type: NSEvent.EventType, _ x: Int, _ y: Int) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        func drag(_ x: Int, _ y: Int, _ u: Int, _ v: Int) {
            view.mouseDown(with: event(.leftMouseDown, x, y))
            view.mouseDragged(with: event(.leftMouseDragged, u, v))
            view.mouseUp(with: event(.leftMouseUp, u, v))
        }
        drag(350, 380, 50, 100)
        XCTAssertEqual(view.shot.selection, CGRect(x: 50, y: 100, width: 300, height: 280))
        let bar = try XCTUnwrap(view.subviews.first)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.bounds.contains(bar.frame))
        XCTAssertGreaterThan(bar.frame.width, 200)
        for button in bar.subviews.prefix(3) {
            (button as? NSButton)?.performClick(nil)
            drag(60, 150, 290, 170)
        }
        XCTAssertEqual(view.shot.marks.map(\.tool), [.box, .arrow, .cover])
        drag(1, 1, 22, 22)
        XCTAssertEqual(view.shot.marks.count, 3)
        for _ in 0..<3 { view.undoMark() }
        drag(10, 10, 500, 500)
        XCTAssertEqual(view.shot.selection, CGRect(x: 10, y: 10, width: 390, height: 390))
        var done = false
        view.finish = { done = $0 != nil }
        view.complete()
        XCTAssertTrue(done)
    }

    @MainActor
    func testHotKeyPreferences() throws {
        _ = NSApplication.shared
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let key = DesktopHotKey(defaults: defaults)
        defer { key.stop() }
        XCTAssertEqual(key.spec.display, "⇧⌘X")
        key.start()
        XCTAssertTrue(key.enabled)
        XCTAssertNotEqual(key.status, .failed)
        let custom = HotKeySpec(keyCode: kVK_ANSI_J, modifiers: controlKey | shiftKey | optionKey | cmdKey, label: "J")
        key.change(custom)
        XCTAssertEqual(key.status, .active)
        key.change(HotKeySpec(keyCode: kVK_ANSI_R, modifiers: controlKey | optionKey | cmdKey, label: "R"))
        XCTAssertEqual(key.spec, custom)
        XCTAssertNotNil(key.warning)
        let second = DesktopHotKey(defaults: defaults)
        defer { second.stop() }
        second.start()
        XCTAssertEqual(second.status, .conflict)
        XCTAssertTrue(defaults.bool(forKey: "desktopEnabled"))
        key.stop()
        second.start()
        XCTAssertEqual(second.status, .active)
        second.setEnabled(false)
        key.start()
        XCTAssertEqual(key.status, .disabled)
        XCTAssertEqual(key.spec, custom)
    }

    @MainActor
    func testLiveDisplays() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SCREENTOOLS_LIVE_DESKTOP"] == "1")
        _ = NSApplication.shared
        XCTAssertTrue(CGPreflightScreenCaptureAccess())
        let frames = try await DesktopFrames.capture()
        XCTAssertEqual(frames.count, NSScreen.screens.count)
        for (screen, image) in frames {
            print("desktop frame", screen.frame, image.width, image.height)
            XCTAssertEqual(CGFloat(image.width), screen.frame.width * screen.backingScaleFactor)
            XCTAssertEqual(CGFloat(image.height), screen.frame.height * screen.backingScaleFactor)
            let canvas = DesktopCanvas(size: screen.frame.size, image: image)
            let panel = DesktopPanel(screen: screen, canvas: canvas)
            XCTAssertEqual(panel.frame, screen.frame)
            XCTAssertEqual(canvas.bounds.size, screen.frame.size)
            panel.close()
        }
    }
}

extension DesktopTests {
    @MainActor
    func testLiveSession() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SCREENTOOLS_LIVE_DESKTOP"] == "1")
        _ = NSApplication.shared
        try XCTSkipUnless(CGPreflightScreenCaptureAccess())
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let board = NSPasteboard.withUniqueName()
        let dimmer = ScreenDimmer()
        let controller = DesktopCapture(dimmer: dimmer, defaults: defaults, pasteboard: board) { root }
        defer {
            controller.cancel()
            dimmer.restore()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
            board.releaseGlobally()
        }
        func panels() -> [DesktopPanel] {
            NSApp.windows.compactMap { $0 as? DesktopPanel }.filter(\.isVisible)
        }
        func begin() async throws {
            controller.start()
            controller.start()
            for _ in 0..<100 where panels().isEmpty { try await Task.sleep(nanoseconds: 30_000_000) }
            XCTAssertEqual(panels().count, NSScreen.screens.count)
        }
        func key(_ code: UInt16) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code)!
            XCTAssertTrue(controller.handle(event))
        }
        board.setString("untouched", forType: .string)
        try await begin()
        key(53)
        XCTAssertTrue(panels().isEmpty)
        XCTAssertEqual(board.string(forType: .string), "untouched")
        XCTAssertTrue(controller.history.isEmpty)
        try await begin()
        let panel = try XCTUnwrap(panels().max(by: { $0.frame.minX < $1.frame.minX }))
        let canvas = try XCTUnwrap(panel.contentView as? DesktopCanvas)
        func mouse(_ type: NSEvent.EventType, _ n: Int) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: CGPoint(x: n, y: n), modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        canvas.mouseDown(with: mouse(.leftMouseDown, 100))
        canvas.mouseUp(with: mouse(.leftMouseUp, 200))
        // 完全遮盖后再验证文件和剪贴板，避免输出真实屏幕内容。
        let cover = try XCTUnwrap(canvas.subviews.first?.subviews[2] as? NSButton)
        cover.performClick(nil)
        canvas.mouseDown(with: mouse(.leftMouseDown, 100))
        canvas.mouseUp(with: mouse(.leftMouseUp, 200))
        guard canvas.shot.marks.last?.tool == .cover else { XCTFail("未遮挡"); return }
        key(36)
        for _ in 0..<100 where controller.busy { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(panels().isEmpty)
        let url = try XCTUnwrap(controller.history.first)
        XCTAssertEqual(try Data(contentsOf: url), board.data(forType: .png))
        let reopened = DesktopCapture(dimmer: dimmer, defaults: defaults)
        XCTAssertEqual(reopened.history, [url])
        try FileManager.default.removeItem(at: url)
        reopened.reload()
        XCTAssertTrue(reopened.history.isEmpty)
        try await begin()
        dimmer.toggle()
        XCTAssertTrue(panels().isEmpty)
        XCTAssertTrue(dimmer.isDimmed)
        XCTAssertEqual(NSApp.windows.filter { $0 is DimWindow && $0.isVisible }.count, NSScreen.screens.count)
        dimmer.restore()
        XCTAssertFalse(NSApp.windows.contains { $0 is DimWindow && $0.isVisible })
    }
}
