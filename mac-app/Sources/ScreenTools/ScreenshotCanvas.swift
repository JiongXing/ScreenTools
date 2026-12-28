import SwiftUI

// 所有操作都使用原图左下角为原点的像素坐标。裁切只改变可见范围。
struct ScreenshotEdits {
    enum Change {
        case crop(CGRect, CGRect)
        case draw(DesktopMark)
    }

    private(set) var shot: DesktopImage
    private var past: [Change] = []
    private var future: [Change] = []
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }

    init(_ image: CGImage) {
        let size = CGSize(width: image.width, height: image.height)
        shot = DesktopImage(image: image, size: size, selection: CGRect(origin: .zero, size: size))
    }

    mutating func commit(_ mark: DesktopMark, crop: Bool) {
        guard mark.start != mark.end else { return }
        if crop {
            guard !mark.rect.isEmpty else { return }
            let next = mark.rect.integral.intersection(shot.selection)
            guard !next.isEmpty, next != shot.selection else { return }
            future = [.crop(shot.selection, next)]
        } else {
            guard mark.tool == .arrow || !mark.rect.isEmpty else { return }
            future = [.draw(mark)]
        }
        redo()
    }

    mutating func undo() {
        guard let change = past.popLast() else { return }
        switch change {
        case .crop(let previous, _): shot.selection = previous
        case .draw: shot.marks.removeLast()
        }
        future.append(change)
    }

    mutating func redo() {
        guard let change = future.popLast() else { return }
        switch change {
        case .crop(_, let next): shot.selection = next
        case .draw(let mark): shot.marks.append(mark)
        }
        past.append(change)
    }
}

final class ScreenshotCanvas: NSView, ObservableObject {
    private(set) var revision = UUID()
    @Published var tool: DesktopMark.Tool? = .box // nil 表示裁切
    @Published var ink = NSColor.systemRed
    @Published var edits: ScreenshotEdits {
        didSet {
            revision = UUID()
            if edits.shot.selection != oldValue.shot.selection { fit() }
            needsDisplay = true
        }
    }
    private var pending: DesktopMark? { didSet { needsDisplay = true } }
    var drawing: Bool { pending != nil }
    private var zoom: CGFloat = 1
    private var offset = CGPoint.zero
    private var crop: CGRect { edits.shot.selection }
    private var scale: CGFloat {
        max(0.001, min((bounds.width - 24) / crop.width, (bounds.height - 24) / crop.height)) * zoom
    }
    private var transform: CGAffineTransform {
        CGAffineTransform(translationX: bounds.midX + offset.x, y: bounds.midY + offset.y)
            .scaledBy(x: scale, y: scale).translatedBy(x: -crop.midX, y: -crop.midY)
    }

    init(image: CGImage) {
        edits = ScreenshotEdits(image)
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.14, alpha: 1).setFill()
        bounds.fill()
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        c.saveGState()
        defer { c.restoreGState() }
        c.concatenate(transform)
        c.clip(to: crop)
        let shot = edits.shot
        c.draw(shot.image, in: CGRect(origin: .zero, size: shot.size))
        for mark in shot.marks { mark.draw(in: c) }
        guard let pending else { return }
        if tool != nil {
            pending.draw(in: c)
        } else {
            c.setFillColor(CGColor(gray: 0, alpha: 0.55))
            c.addRects([crop, pending.rect])
            c.fillPath(using: .evenOdd)
            c.setStrokeColor(CGColor(gray: 1, alpha: 1))
            c.stroke(pending.rect, width: 1 / scale)
        }
    }

    private func pixel(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil).applying(transform.inverted())
    }

    private func clamped(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(crop.maxX, max(crop.minX, p.x)), y: min(crop.maxY, max(crop.minY, p.y)))
    }

    override func mouseDown(with event: NSEvent) {
        let point = pixel(event)
        guard tool == nil || crop.contains(point) else { return }
        let p = clamped(point)
        let width = max(2, (min(crop.width, crop.height) / 200).rounded())
        pending = DesktopMark(tool: tool ?? .box, start: p, end: p, color: ink.cgColor, lineWidth: width)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let mark = pending else { return }
        let end = clamped(pixel(event))
        pending = DesktopMark(tool: mark.tool, start: mark.start, end: end, color: mark.color, lineWidth: mark.lineWidth)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        guard let mark = pending else { return }
        pending = nil
        guard hypot(mark.end.x - mark.start.x, mark.end.y - mark.start.y) * scale >= 3 else { return }
        edits.commit(mark, crop: tool == nil)
    }

    func cancelDrag() { pending = nil }

    func fit() {
        zoom = 1
        offset = .zero
        needsDisplay = true
    }

    private func constrainOffset() {
        let x = max(0, (crop.width * scale - bounds.width) / 2 + 12)
        let y = max(0, (crop.height * scale - bounds.height) / 2 + 12)
        offset.x = min(x, max(-x, offset.x))
        offset.y = min(y, max(-y, offset.y))
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        constrainOffset()
    }

    func magnify(by factor: CGFloat, at anchor: CGPoint? = nil) {
        guard !drawing else { return }
        let p = anchor ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let pixel = p.applying(transform.inverted())
        zoom = min(16, max(1, zoom * factor))
        let moved = pixel.applying(transform)
        offset.x += p.x - moved.x
        offset.y += p.y - moved.y
        constrainOffset()
    }

    override func magnify(with event: NSEvent) {
        magnify(by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil))
    }

    override func scrollWheel(with event: NSEvent) {
        guard !drawing else { return }
        let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
        offset.x += event.scrollingDeltaX * step
        offset.y -= event.scrollingDeltaY * step
        constrainOffset()
    }
}
