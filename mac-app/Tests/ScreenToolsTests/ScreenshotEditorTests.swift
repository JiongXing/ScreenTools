import AppKit
import XCTest
@testable import ScreenTools

final class ScreenshotEditorTests: XCTestCase {
    private func sample() throws -> CGImage {
        let c = try XCTUnwrap(CGContext(data: nil, width: 300, height: 500, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        c.setFillColor(CGColor(gray: 1, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: 300, height: 500))
        return try XCTUnwrap(c.makeImage())
    }

    func testCropAfterCoverAndEllipseThenUndoRedo() throws {
        var edits = ScreenshotEdits(try sample())
        edits.commit(DesktopMark(tool: .cover, start: CGPoint(x: 60, y: 410),
                                 end: CGPoint(x: 120, y: 390)), crop: false)
        edits.commit(DesktopMark(tool: .box, start: CGPoint(x: 240, y: 440),
                                 end: CGPoint(x: 40, y: 320)), crop: true)
        edits.commit(DesktopMark(tool: .ellipse, start: CGPoint(x: 140, y: 340),
                                 end: CGPoint(x: 220, y: 400)), crop: false)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: edits.shot.png()))
        XCTAssertEqual(rep.pixelsWide, 200)
        XCTAssertEqual(rep.pixelsHigh, 120)
        let black = try XCTUnwrap(rep.colorAt(x: 30, y: 40)?.usingColorSpace(.sRGB))
        XCTAssertLessThan(black.brightnessComponent, 0.01)
        let red = try XCTUnwrap(rep.colorAt(x: 140, y: 40)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(red.redComponent, 0.9)
        XCTAssertLessThan(red.greenComponent, 0.3)
        edits.undo()
        edits.undo()
        XCTAssertEqual(edits.shot.selection.height, 500)
        XCTAssertEqual(edits.shot.marks.count, 1)
        edits.redo()
        XCTAssertEqual(edits.shot.selection.height, 120)
        edits.commit(DesktopMark(tool: .arrow, start: CGPoint(x: 60, y: 350),
                                 end: CGPoint(x: 120, y: 350)), crop: false)
        XCTAssertFalse(edits.canRedo)
    }

    func testSaveKeepsOriginalAndPriorCopies() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("test.jpg")
        try Data([1]).write(to: source)
        let first = try ImageOutput.saveEdited(Data([2]), original: source)
        let second = try ImageOutput.saveEdited(Data([3]), original: source)
        XCTAssertEqual(first.lastPathComponent, "test_edited.png")
        XCTAssertEqual(second.lastPathComponent, "test_edited_2.png")
        XCTAssertEqual(try Data(contentsOf: source), Data([1]))
        XCTAssertEqual(try Data(contentsOf: first), Data([2]))
    }

    @MainActor
    func testWindowAndZoomedDrag() throws {
        _ = NSApplication.shared
        let window = ScreenshotEditor(source: URL(fileURLWithPath: "/tmp/sample.png"),
                                      image: try sample(), didSave: { _ in })
        defer { window.close() }
        window.setContentSize(window.contentMinSize)
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(root.subviews.compactMap { $0 as? ScreenshotCanvas }.first)
        XCTAssertGreaterThan(canvas.frame.height, 200)
        XCTAssertGreaterThan(root.bounds.height - canvas.frame.height, 25)
        canvas.magnify(by: 2)
        func event(_ type: NSEvent.EventType, _ dx: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type,
                location: CGPoint(x: canvas.frame.midX + dx, y: canvas.frame.midY + dx),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try event(.leftMouseDown, 0))
        canvas.mouseUp(with: try event(.leftMouseUp, 60))
        let mark = try XCTUnwrap(canvas.edits.shot.marks.first)
        XCTAssertEqual(mark.start.x, 150, accuracy: 0.01)
        XCTAssertEqual(mark.start.y, 250, accuracy: 0.01)
        XCTAssertEqual(canvas.edits.shot.pixels.width, 300)
        XCTAssertEqual(canvas.edits.shot.pixels.height, 500)
    }

    @MainActor
    func testOutsideCropAndSelectedCoverColor() throws {
        _ = NSApplication.shared
        let window = ScreenshotEditor(source: URL(fileURLWithPath: "/tmp/sample.png"),
                                      image: try sample(), didSave: { _ in })
        defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(root.subviews.compactMap { $0 as? ScreenshotCanvas }.first)
        func drag(_ start: CGPoint, _ end: CGPoint) throws {
            func event(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(p, to: nil),
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            canvas.mouseDown(with: try event(.leftMouseDown, start))
            canvas.mouseDragged(with: try event(.leftMouseDragged, end))
            canvas.mouseUp(with: try event(.leftMouseUp, end))
        }
        let center = CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        let outside = CGPoint(x: 1, y: 1)
        try drag(outside, center)
        XCTAssertFalse(canvas.edits.canUndo)
        canvas.tool = nil
        try drag(outside, CGPoint(x: 3, y: center.y))
        XCTAssertFalse(canvas.edits.canUndo)
        try drag(outside, center)
        XCTAssertEqual(canvas.edits.shot.selection.origin, .zero)
        XCTAssertEqual(canvas.edits.shot.selection.width, 150, accuracy: 1)
        XCTAssertEqual(canvas.edits.shot.selection.height, 250, accuracy: 1)
        canvas.edits.undo()
        try drag(CGPoint(x: canvas.bounds.maxX - 1, y: canvas.bounds.maxY - 1), center)
        XCTAssertEqual(canvas.edits.shot.selection.maxX, 300)
        XCTAssertEqual(canvas.edits.shot.selection.maxY, 500)
        canvas.tool = .cover
        for ink in [NSColor.blue, .black] {
            canvas.ink = ink
            try drag(CGPoint(x: center.x - 20, y: center.y - 20),
                     CGPoint(x: center.x + 20, y: center.y + 20))
            let rep = try XCTUnwrap(NSBitmapImageRep(data: canvas.edits.shot.png()))
            let color = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            XCTAssertLessThan(color.redComponent, 0.02)
            XCTAssertEqual(color.blueComponent, ink == .black ? 0 : 1, accuracy: 0.02)
        }
    }
}
