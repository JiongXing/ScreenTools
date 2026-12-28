import AppKit
import ScreenCaptureKit
import CoreImage

enum DesktopError: LocalizedError {
    case unavailable, encoding
    var errorDescription: String? {
        switch self {
        case .unavailable: return "无法获取屏幕画面，请检查屏幕录制权限及显示器连接。"
        case .encoding: return "无法生成截图，请重新框选。"
        }
    }
}

// macOS 13 没有 SCScreenshotManager，只接收首个完整帧。
private final class FirstFrame: NSObject, SCStreamOutput {
    private let frames = AsyncStream<CGImage>.makeStream(bufferingPolicy: .bufferingOldest(1))

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], info.first?[.status] as? Int == SCFrameStatus.complete.rawValue,
              let buffer = sample.imageBuffer else { return }
        let frame = CIImage(cvPixelBuffer: buffer)
        if let image = CIContext().createCGImage(frame, from: frame.extent) {
            frames.continuation.yield(image)
            frames.continuation.finish()
        }
    }

    func read(_ filter: SCContentFilter, _ config: SCStreamConfiguration) async throws -> CGImage {
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "desktop.frame"))
        try await stream.startCapture()
        let timeout = Task { [frames] in
            try await Task.sleep(nanoseconds: 4_000_000_000)
            frames.continuation.finish()
        }
        var iterator = frames.stream.makeAsyncIterator()
        let frame = await iterator.next()
        timeout.cancel()
        try? await stream.stopCapture()
        guard let frame else { throw DesktopError.unavailable }
        return frame
    }
}

enum DesktopFrames {
    @MainActor
    static func capture() async throws -> [(NSScreen, CGImage)] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var result: [(NSScreen, CGImage)] = []
        for screen in NSScreen.screens {
            try Task.checkCancellation()
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == id })
            else { throw DesktopError.unavailable }
            let config = SCStreamConfiguration()
            let size = screen.convertRectToBacking(NSRect(origin: .zero, size: screen.frame.size)).size
            config.width = Int(size.width)
            config.height = Int(size.height)
            config.showsCursor = false
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let image: CGImage
            if #available(macOS 14, *) {
                image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            } else {
                image = try await FirstFrame().read(filter, config)
            }
            result.append((screen, image))
        }
        guard !result.isEmpty else { throw DesktopError.unavailable }
        return result
    }
}

struct DesktopMark {
    enum Tool: Int { case box, arrow, cover, ellipse }
    let tool: Tool
    let start: CGPoint
    let end: CGPoint
    var color: CGColor?
    var lineWidth: CGFloat = 3
    var rect: CGRect {
        CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y).standardized
    }

    func draw(in c: CGContext) {
        c.saveGState()
        defer { c.restoreGState() }
        c.setLineWidth(lineWidth)
        c.setStrokeColor(color ?? CGColor(srgbRed: 1, green: 0.12, blue: 0.14, alpha: 1))
        switch tool {
        case .box: c.stroke(rect)
        case .ellipse: c.strokeEllipse(in: rect)
        case .cover:
            c.setShouldAntialias(false)
            c.setFillColor(color ?? CGColor(gray: 0, alpha: 1))
            c.fill(rect.integral)
        case .arrow:
            let dx = end.x - start.x, dy = end.y - start.y
            let length = hypot(dx, dy)
            let head = min(14 * lineWidth / 3, length * 0.5)
            c.translateBy(x: end.x, y: end.y)
            c.rotate(by: atan2(dy, dx))
            c.setLineCap(.round)
            c.setLineJoin(.round)
            c.strokeLineSegments(between: [CGPoint(x: -length, y: 0), .zero])
            c.move(to: CGPoint(x: -head, y: head / 2))
            c.addLine(to: .zero)
            c.addLine(to: CGPoint(x: -head, y: -head / 2))
            c.strokePath()
        }
    }
}

struct DesktopImage {
    let image: CGImage
    let size: CGSize
    var selection: CGRect
    var marks: [DesktopMark] = []

    // AppKit 左下角原点，CGImage 裁剪使用左上角原点。
    var pixels: CGRect {
        let sx = CGFloat(image.width) / size.width, sy = CGFloat(image.height) / size.height
        return CGRect(x: selection.minX * sx, y: (size.height - selection.maxY) * sy,
                      width: selection.width * sx, height: selection.height * sy).integral
    }

    func png() throws -> Data {
        let crop = pixels
        guard let part = image.cropping(to: crop),
              let c = CGContext(data: nil, width: part.width, height: part.height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw DesktopError.encoding }
        c.draw(part, in: CGRect(origin: .zero, size: crop.size))
        c.translateBy(x: -crop.minX, y: crop.maxY - CGFloat(image.height))
        c.scaleBy(x: CGFloat(image.width) / size.width, y: CGFloat(image.height) / size.height)
        marks.forEach { $0.draw(in: c) }
        guard let output = c.makeImage(),
              let data = NSBitmapImageRep(cgImage: output).representation(using: .png, properties: [:])
        else { throw DesktopError.encoding }
        return data
    }
}
