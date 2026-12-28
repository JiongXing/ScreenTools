import SwiftUI
import ImageIO

final class ScreenshotEditor: NSWindow {
    private static var current: ScreenshotEditor?
    private let source: URL
    private let didSave: (URL) -> Void
    private let canvas: ScreenshotCanvas
    private var exporting = false

    static func open(_ url: URL, didSave: @escaping (URL) -> Void) {
        if let current {
            current.makeKeyAndOrderFront(nil)
            if current.source == url || current.exporting { return }
            if current.canvas.edits.canUndo {
                let alert = NSAlert()
                alert.messageText = "放弃当前编辑并打开另一张截图？"
                alert.informativeText = "已保存的副本和原图都会保留。"
                alert.addButton(withTitle: "继续编辑")
                alert.addButton(withTitle: "放弃并打开")
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
        }
        guard let file = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(file, 0, nil) else {
            let alert = NSAlert()
            alert.messageText = "无法读取截图，请检查文件是否存在。"
            alert.runModal()
            return
        }
        current?.close()
        let editor = ScreenshotEditor(source: url, image: image, didSave: didSave)
        current = editor
        editor.center()
        editor.makeKeyAndOrderFront(nil)
    }

    init(source: URL, image: CGImage, didSave: @escaping (URL) -> Void) {
        self.source = source
        self.didSave = didSave
        canvas = ScreenshotCanvas(image: image)
        let visible = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1024, height: 768)
        let width = min(visible.width, max(S(472), image.width > image.height ? 650 : 1000))
        let height = min(visible.height - 40, image.width > image.height ? 680 : 850)
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        title = source.lastPathComponent
        contentMinSize = NSSize(width: min(width, S(468)), height: 300)
        let bar = NSHostingView(rootView: EditorBar(canvas: canvas) { [weak self] save in
            self?.export(save: save)
        })
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        contentView = root
        for view in [bar, canvas] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            view.leadingAnchor.constraint(equalTo: root.leadingAnchor).isActive = true
            view.trailingAnchor.constraint(equalTo: root.trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor),
            canvas.topAnchor.constraint(equalTo: bar.bottomAnchor),
            canvas.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
    }

    override func close() {
        if Self.current === self { Self.current = nil }
        super.close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == [.command, .shift], key == "+" {
            canvas.magnify(by: 1.25)
            return true
        }
        if flags == [.command, .shift], key == "z" {
            if !canvas.drawing { canvas.edits.redo() }
            return true
        }
        guard flags == .command else { return super.performKeyEquivalent(with: event) }
        switch key {
        case "z": if !canvas.drawing { canvas.edits.undo() }
        case "s": export(save: true)
        case "c": export(save: false)
        case "=", "+": canvas.magnify(by: 1.25)
        case "-": canvas.magnify(by: 0.8)
        case "0": if !canvas.drawing { canvas.fit() }
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: export(save: false, closeAfter: true)
        case 53:
            if canvas.drawing { canvas.cancelDrag() } else { close() }
        default: super.keyDown(with: event)
        }
    }

    private func export(save: Bool, closeAfter: Bool = false) {
        guard !canvas.drawing, !exporting else { return }
        exporting = true
        title = save ? "正在保存副本…" : "正在复制…"
        let revision = canvas.revision
        let shot = canvas.edits.shot
        let original = source
        Task {
            defer { exporting = false }
            do {
                let (data, url) = try await Task.detached(priority: .userInitiated) {
                    let data = try shot.png()
                    let url = save ? try ImageOutput.saveEdited(data, original: original) : nil
                    return (data, url)
                }.value
                if let url {
                    didSave(url)
                    title = "已保存副本 · " + url.lastPathComponent
                } else if ImageOutput.copyToPasteboard(data, format: .png) {
                    title = "已复制 · " + original.lastPathComponent
                    if closeAfter && revision == canvas.revision && !canvas.drawing { close() }
                } else {
                    title = "复制失败，请重试"
                }
            } catch {
                title = (save ? "保存失败 · " : "复制失败 · ") + error.localizedDescription
            }
        }
    }
}

private struct EditorBar: View {
    @ObservedObject var canvas: ScreenshotCanvas
    @ObservedObject private var scale = UIScale.shared
    let export: (Bool) -> Void

    private func tool(_ value: DesktopMark.Tool?, _ icon: String, _ name: String) -> some View {
        Button { canvas.tool = value } label: {
            Image(systemName: icon)
                .frame(width: S(28), height: S(27))
                .background(canvas.tool == value ? Color.accentColor.opacity(0.2) : .clear,
                            in: RoundedRectangle(cornerRadius: S(5)))
        }
        .help(name).accessibilityLabel(name)
    }

    var body: some View {
        HStack(spacing: S(6)) {
            tool(nil, "crop", "裁切，拖选后松开生效")
            tool(.box, "rectangle", "矩形")
            tool(.ellipse, "oval", "椭圆")
            tool(.arrow, "arrow.up.right", "箭头")
            tool(.cover, "rectangle.fill", "涂色框")
            Divider()
            ForEach([NSColor.systemRed, .systemYellow, .systemBlue, .systemGreen, .black], id: \.self) { color in
                Button { canvas.ink = color } label: {
                    Circle().fill(Color(nsColor: color))
                        .frame(width: S(13), height: S(13))
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.8))
                        .padding(S(2))
                        .overlay(Circle().strokeBorder(canvas.ink == color ? Color.primary : .clear, lineWidth: S(1)))
                }
                .help("标注颜色")
            }
            Divider()
            Button { canvas.edits.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!canvas.edits.canUndo).help("撤销 ⌘Z")
            Button { canvas.edits.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!canvas.edits.canRedo).help("重做 ⇧⌘Z")
            Spacer(minLength: 0)
            Button("保存副本") { export(true) }.help("保存 PNG 副本 ⌘S")
            Button { export(false) } label: {
                Text("复制").foregroundStyle(.white)
                    .padding(.horizontal, S(10)).padding(.vertical, S(4))
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: S(6)))
            }
            .help("复制 ⌘C，回车复制并关闭")
        }
        .buttonStyle(.plain)
        .font(.ui(13))
        .padding(.horizontal, S(10))
        .frame(height: S(42))
    }
}
