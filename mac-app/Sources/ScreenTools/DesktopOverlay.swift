import AppKit

final class DesktopPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    init(screen: NSScreen, canvas: DesktopCanvas) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isFloatingPanel = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hasShadow = false
        contentView = canvas
        setFrame(screen.frame, display: false)
    }
}

final class DesktopCanvas: NSView {
    var begin: () -> Bool = { true }
    var finish: (DesktopImage?) -> Void = { _ in }
    private(set) var shot: DesktopImage
    private var tool: DesktopMark.Tool?
    private var anchor: CGPoint?
    private var pending: DesktopMark?
    // 保留原先 150% 时的工具栏大小，选区和标注始终使用屏幕坐标。
    private let uiFactor = UIScale.shared.factor / 1.5
    private let bar = NSView()
    private var buttons: [NSButton] = []

    init(size: CGSize, image: CGImage) {
        shot = DesktopImage(image: image, size: size, selection: .zero)
        super.init(frame: NSRect(origin: .zero, size: size))
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(white: 0.13, alpha: 0.98).cgColor
        bar.layer?.cornerRadius = 10 * uiFactor
        bar.appearance = NSAppearance(named: .darkAqua)
        let items = [("rectangle", "矩形"), ("arrow.up.right", "箭头"), ("square.fill", "纯色遮挡"),
                     ("arrow.uturn.backward", "撤销 ⌘Z"), ("xmark", "取消 Esc"), ("checkmark", "完成 Enter")]
        bar.setFrameSize(NSSize(width: CGFloat(items.count * 38 + 8) * uiFactor, height: 42 * uiFactor))
        for (index, item) in items.enumerated() {
            let button = NSButton(image: NSImage(systemSymbolName: item.0, accessibilityDescription: item.1)!,
                                  target: self, action: #selector(press))
            button.isBordered = false
            button.toolTip = item.1
            button.tag = index
            button.symbolConfiguration = .init(pointSize: 14 * uiFactor, weight: .regular)
            button.frame = NSRect(x: CGFloat(6 + index * 38) * uiFactor, y: 5 * uiFactor,
                                  width: 34 * uiFactor, height: 32 * uiFactor)
            button.contentTintColor = index == 5 ? .systemGreen : .white
            buttons.append(button)
            bar.addSubview(button)
        }
        bar.isHidden = true
        addSubview(bar)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    @objc private func press(_ sender: NSButton) {
        switch sender.tag {
        case 3: undoMark()
        case 4: finish(nil)
        case 5: complete()
        default:
            let choice = DesktopMark.Tool(rawValue: sender.tag)
            tool = tool == choice ? nil : choice
            updateBar()
        }
    }

    func undoMark() {
        guard anchor == nil else { return }
        _ = shot.marks.popLast()
        updateBar()
        needsDisplay = true
    }

    func complete() {
        if anchor == nil && !shot.selection.isEmpty { finish(shot) }
    }

    func clear() {
        shot.selection = .zero
        tool = nil
        bar.isHidden = true
        needsDisplay = true
    }

    private func updateBar() {
        let rect = shot.selection
        bar.isHidden = rect.isEmpty || anchor != nil
        guard !bar.isHidden else { return }
        for i in 0..<3 { buttons[i].contentTintColor = tool?.rawValue == i ? .systemTeal : .white }
        buttons[3].isEnabled = !shot.marks.isEmpty
        let size = bar.frame.size
        let x = max(0, min(rect.maxX, bounds.maxX) - size.width)
        var y = rect.minY - size.height - 8
        if y < 0 { y = rect.maxY + 8 }
        if y + size.height > bounds.height { y = 8 }
        bar.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private func point(_ event: NSEvent, inside rect: CGRect) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: min(rect.maxX, max(rect.minX, p.x.rounded())),
                       y: min(rect.maxY, max(rect.minY, p.y.rounded())))
    }

    override func mouseDown(with event: NSEvent) {
        let p = point(event, inside: bounds)
        if !bar.isHidden && bar.frame.contains(p) { return }
        if shot.selection.contains(p) {
            if event.clickCount == 2 { complete(); return }
            guard tool != nil else { return }
        } else {
            guard shot.marks.isEmpty, begin() else { return }
            clear()
        }
        anchor = p
        updateBar()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        let end = point(event, inside: tool == nil ? bounds : shot.selection)
        let mark = DesktopMark(tool: tool ?? .box, start: anchor, end: end)
        if tool == nil { shot.selection = mark.rect } else { pending = mark }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard anchor != nil else { return }
        mouseDragged(with: event)
        if let mark = pending, mark.start != mark.end, mark.tool == .arrow || !mark.rect.isEmpty {
            shot.marks.append(mark)
        }
        pending = nil
        anchor = nil
        updateBar()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        c.draw(shot.image, in: bounds)
        let rect = shot.selection
        c.addRect(bounds)
        c.addRect(rect)
        c.setFillColor(CGColor(gray: 0, alpha: 0.48))
        c.fillPath(using: .evenOdd)
        guard !rect.isEmpty else {
            label("拖动选择截图区域 · Esc 取消", at: CGPoint(x: bounds.midX - 100, y: 56))
            return
        }
        c.saveGState()
        c.clip(to: rect)
        shot.marks.forEach { $0.draw(in: c) }
        pending?.draw(in: c)
        c.restoreGState()
        c.setStrokeColor(NSColor.systemTeal.cgColor)
        c.stroke(rect, width: 1.5)
        let px = shot.pixels
        label("\(Int(px.width)) × \(Int(px.height))", at: CGPoint(x: max(6, min(rect.minX, bounds.width - 130 * uiFactor)),
                  y: min(bounds.height - 25 * uiFactor, rect.maxY + 4)))
    }

    private func label(_ string: String, at p: CGPoint) {
        let text = NSAttributedString(string: string, attributes: [.font: NSFont.systemFont(ofSize: 13 * uiFactor),
                                                                  .foregroundColor: NSColor.white])
        let rect = CGRect(origin: p, size: text.size())
        NSColor(white: 0.1, alpha: 0.88).setFill()
        NSBezierPath(roundedRect: rect.insetBy(dx: -6 * uiFactor, dy: -3 * uiFactor), xRadius: 5, yRadius: 5).fill()
        text.draw(at: p)
    }
}
