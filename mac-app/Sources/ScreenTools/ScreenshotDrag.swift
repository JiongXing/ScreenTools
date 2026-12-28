import SwiftUI

@MainActor
final class ScreenshotActions: NSObject, ObservableObject {
    @Published var pendingDeletion: URL?
    @Published var toastID: UUID?

    var didSave: (URL) -> Void = { _ in }

    func edit(_ url: URL) {
        ScreenshotEditor.open(url, didSave: didSave)
    }

    @objc private func editImage(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { edit(url) }
    }

    func copyImage(_ url: URL, pasteboard: NSPasteboard = .general) {
        let success = ImageOutput.copyScreenshot(url, pasteboard: pasteboard)
        toastID = success ? UUID() : nil
        if !success { NSSound.beep() }
    }

    // 菜单打开时固定图片地址，避免操作期间预览或历史变化导致目标错位。
    func menu(for url: URL) -> NSMenu {
        let menu = NSMenu()
        for (title, symbol, action) in [
            ("编辑", "pencil", #selector(editImage)),
            ("用默认应用打开", "arrow.up.forward.app", #selector(openImage)),
            ("在 Finder 中显示", "folder", #selector(revealImage)),
            ("复制", "doc.on.doc", #selector(copyItem)),
            ("删除", "trash", #selector(deleteItem))
        ] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        return menu
    }

    @objc private func openImage(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { NSWorkspace.shared.open(url) }
    }

    @objc private func revealImage(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    @objc private func copyItem(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { copyImage(url) }
    }

    @objc private func deleteItem(_ item: NSMenuItem) {
        pendingDeletion = item.representedObject as? URL
    }
}

extension View {
    func screenshotImage(_ url: URL, actions: ScreenshotActions, select: (() -> Void)? = nil) -> some View {
        overlay(ScreenshotDragSource(url: url, actions: actions, select: select))
            .help("右键查看操作，双击编辑，⌘C 复制当前预览，拖动分享原图")
    }
}

/// 直接提供 Finder 使用的本地文件 URL。仅允许复制，拖出后保留原文件。
private struct ScreenshotDragSource: NSViewRepresentable {
    let url: URL
    let actions: ScreenshotActions
    let select: (() -> Void)?

    func makeNSView(context: Context) -> Source {
        let source = Source()
        source.select = select
        return source
    }

    func updateNSView(_ view: Source, context: Context) {
        view.url = url
        view.select = select
        view.actions = actions
        view.setAccessibilityElement(false)
    }

    final class Source: NSView, NSDraggingSource {
        var url: URL?
        var select: (() -> Void)?
        weak var actions: ScreenshotActions?
        private var monitor: Any?

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let url else { return nil }
            return actions?.menu(for: url)
        }

        // 仅大图在窗口内时接管 ⌘C，缩略图、文本框和其他窗口保留系统行为。
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil, select == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, window.isKeyWindow, event.window === window,
                      !self.isHiddenOrHasHiddenAncestor, !(window.firstResponder is NSText),
                      !HotKeySpec.isRecording, event.charactersIgnoringModifiers == "c",
                      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                      let url = self.url, let actions = self.actions else { return event }
                actions.copyImage(url)
                return nil
            }
        }

        private var press: (point: CGPoint, url: URL)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            press = url.map { (event.locationInWindow, $0) }
        }

        override func mouseUp(with event: NSEvent) {
            defer { press = nil }
            guard let press, press.url == url, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            select?()
            if event.clickCount == 2 { actions?.edit(press.url) }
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
