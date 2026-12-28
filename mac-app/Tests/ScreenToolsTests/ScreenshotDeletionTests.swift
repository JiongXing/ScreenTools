import AppKit
import XCTest
@testable import ScreenTools

final class ScreenshotDeletionTests: XCTestCase {
    @MainActor
    func testMenuKeepsClickedFileWhenPreviewChanges() throws {
        let actions = ScreenshotActions()
        let clicked = URL(fileURLWithPath: "/tmp/clicked.png")
        let menu = actions.menu(for: clicked)
        XCTAssertEqual(menu.items.map(\.title), ["编辑", "用默认应用打开", "在 Finder 中显示", "复制", "删除"])
        XCTAssertTrue(menu.items.allSatisfy { $0.representedObject as? URL == clicked })
        let other = actions.menu(for: URL(fileURLWithPath: "/tmp/other.png"))
        XCTAssertNotEqual(other.items.first?.representedObject as? URL, clicked)
        menu.performActionForItem(at: 4)
        XCTAssertEqual(actions.pendingDeletion, clicked)
    }

    func testOnlySelectedFileAndFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["a.png", "b.jpg", "c.png"].map { root.appendingPathComponent($0) }
        for url in urls { try Data([1]).write(to: url) }
        XCTAssertThrowsError(try ScreenshotDeletion.removing(urls[1], from: urls) { _ in
            throw CocoaError(.fileWriteNoPermission)
        })
        let remaining = try ScreenshotDeletion.removing(urls[1], from: urls) { file in
            XCTAssertEqual(file, urls[1])
            try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("trashed"))
        }
        XCTAssertEqual(remaining, [urls[0], urls[2]])
        XCTAssertEqual(try ScreenshotDeletion.removing(urls[1], from: urls), remaining)
        XCTAssertEqual(try ScreenshotDeletion.removing(urls[0], from: []), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[0].path))
        XCTAssertThrowsError(try ScreenshotDeletion.removing(root, from: [root]) { _ in XCTFail() })
    }

    @MainActor
    func testMissingFileClearsLastDesktopRecord() throws {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".png")
        try Data([1]).write(to: url)
        defaults.set([url.path], forKey: "desktopHistory")
        let capture = DesktopCapture(dimmer: ScreenDimmer(), defaults: defaults)
        XCTAssertEqual(capture.history, [url])
        try FileManager.default.removeItem(at: url)
        try capture.deleteScreenshot(url)
        XCTAssertTrue(capture.history.isEmpty)
        XCTAssertEqual(defaults.stringArray(forKey: "desktopHistory"), [])
    }
}
