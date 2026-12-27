import SwiftUI

extension View {
    func screenshotDrag(_ url: URL, select: (() -> Void)? = nil) -> some View {
        overlay(ScreenshotDragSource(url: url, select: select))
            .help("拖到其他应用以分享原图")
    }
}

/// 直接提供 Finder 使用的本地文件 URL。仅允许复制，拖出后保留原文件。
private struct ScreenshotDragSource: NSViewRepresentable {
    let url: URL
    let select: (() -> Void)?

    func makeNSView(context: Context) -> Source { Source() }

    func updateNSView(_ view: Source, context: Context) {
        view.url = url
        view.select = select
        view.setAccessibilityElement(false)
    }

    final class Source: NSView, NSDraggingSource {
        var url: URL?
        var select: (() -> Void)?
        private var press: (point: CGPoint, url: URL)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            press = url.map { (event.locationInWindow, $0) }
        }

        override func mouseUp(with event: NSEvent) {
            defer { press = nil }
            guard let press, press.url == url, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            select?()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let press, hypot(event.locationInWindow.x - press.point.x,
                                   event.locationInWindow.y - press.point.y) >= 4 else { return }
            self.press = nil
            guard press.url == url, FileManager.default.isReadableFile(atPath: press.url.path),
                  let image = NSImage(contentsOf: press.url), image.size.width > 0, image.size.height > 0 else { return }
            let item = NSDraggingItem(pasteboardWriter: press.url as NSURL)
            let scale = min(1, 120 / max(image.size.width, image.size.height))
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let point = convert(event.locationInWindow, from: nil)
            item.setDraggingFrame(CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                         width: size.width, height: size.height), contents: image)
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession,
                             sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    }
}
