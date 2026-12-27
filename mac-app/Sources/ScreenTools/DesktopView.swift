import SwiftUI
import ImageIO

struct DesktopView: View {
    @ObservedObject private var scale = UIScale.shared
    @ObservedObject var capture: DesktopCapture
    @ObservedObject var key: DesktopHotKey
    @State private var selection: URL?
    @AppStorage(Settings.desktopFolderKey) private var folder: String?
    private var current: URL? { selection ?? capture.history.first }

    var body: some View {
        VStack(spacing: S(10)) {
            HStack {
                if let message = capture.message {
                    Text(message).foregroundStyle(.orange)
                    if capture.needsAccess {
                        Button("打开系统设置") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                        }
                    }
                } else if key.enabled && key.status != .active {
                    Button(key.status == .conflict ? "快捷键已被占用，前往设置" : "快捷键启用失败，前往设置", action: settings)
                        .foregroundStyle(.orange)
                } else {
                    Text("拖选区域 · Enter 完成 · Esc 取消").foregroundStyle(.secondary)
                }
                Spacer()
                Button { capture.start() } label: {
                    Label(key.status == .active ? "开始截图  " + key.spec.display : "开始截图", systemImage: "viewfinder")
                }
                .buttonStyle(UIButtonStyle(prominent: true)).disabled(capture.busy)
            }
            ZStack {
                RoundedRectangle(cornerRadius: S(10)).fill(.secondary.opacity(0.09))
                if let current {
                    DesktopThumbnail(url: current, limit: 2400)
                        .screenshotDrag(current)
                        .padding(S(6))
                } else {
                    Label("截取电脑画面，添加矩形、箭头或遮挡", systemImage: "macwindow")
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                if let current, let source = CGImageSourceCreateWithURL(current as CFURL, nil),
                   let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                   let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int {
                    Text("\(w) × \(h) · PNG").foregroundStyle(.secondary)
                }
                Spacer()
                Button("复制") {
                    guard let current, let data = try? Data(contentsOf: current),
                          ImageOutput.copyToPasteboard(data, format: .png) else { NSSound.beep(); return }
                }
                Button("显示") { if let current { NSWorkspace.shared.activateFileViewerSelecting([current]) } }
                Button("打开") { if let current { NSWorkspace.shared.open(current) } }
                DeleteScreenshotButton(url: current, remove: capture.deleteScreenshot).labelStyle(.titleOnly)
            }
            .buttonStyle(UIButtonStyle()).disabled(current == nil)
            if !capture.history.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(capture.history, id: \.self) { url in
                            Button { selection = url } label: {
                                DesktopThumbnail(url: url, limit: 280)
                                    .frame(width: S(90), height: S(54))
                                    .overlay(RoundedRectangle(cornerRadius: 5)
                                        .strokeBorder(current == url ? Color.accentColor : .secondary.opacity(0.3), lineWidth: 2))
                            }.buttonStyle(.plain)
                            .screenshotDrag(url) { selection = url }
                        }
                    }
                }.frame(height: S(56))
            }
            Divider()
            HStack {
                Text("保存位置  " + Settings.folder(folder, fallback: Settings.desktopDefault).path)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(action: settings) { Image(systemName: "gearshape") }.buttonStyle(.plain)
            }.foregroundStyle(.secondary)
        }
        .font(.ui(12)).padding(S(14))
        .onAppear { capture.reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in capture.reload() }
        .onChange(of: capture.history) { _ in selection = nil }
    }

    private func settings() { NotificationCenter.default.post(name: .showSettings, object: nil) }
}

private struct DesktopThumbnail: View {
    let url: URL
    let limit: Int
    @State private var image: CGImage?
    var body: some View {
        Color.clear.overlay {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
        }
        .task(id: url) {
            image = nil
            let result = await Task.detached { [url, limit] () -> CGImage? in
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: limit
                ] as CFDictionary)
            }.value
            if !Task.isCancelled { image = result }
        }
    }
}
