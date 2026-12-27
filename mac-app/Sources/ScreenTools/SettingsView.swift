import Carbon
import AppKit
import ServiceManagement
import SwiftUI

/// 点击后按下新的组合键即可录入，Esc 取消。用本地事件监听捕获按键，不依赖 AppKit 视图的点击测试，放大后也正常。
struct HotKeyRecorder: View {
    @ObservedObject private var scale = UIScale.shared
    @ObservedObject var key: DesktopHotKey
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: S(6)) {
            Button(recording ? "按下新的组合键…" : key.spec.display) { toggle() }
                .buttonStyle(UIButtonStyle())
                .frame(minWidth: S(120))
            Button("恢复默认") {
                stop()
                key.change(.desktopDefault)
            }
            .buttonStyle(UIButtonStyle())
        }
        .onDisappear { stop() }
    }

    private func toggle() {
        recording ? stop() : start()
    }

    private func start() {
        guard !HotKeySpec.isRecording else { NSSound.beep(); return }
        recording = true
        HotKeySpec.isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Esc
                stop()
                return nil
            }
            let candidate = HotKeySpec(event: event)
            let mods = candidate.modifiers
            // 至少要有 ⌘ / ⌃ / ⌥ 之一，否则会吞掉普通输入
            guard mods & (cmdKey | controlKey | optionKey) != 0 else { NSSound.beep(); return nil }
            stop()
            key.change(candidate)
            return nil
        }
    }

    private func stop() {
        guard recording else { return }
        recording = false
        HotKeySpec.isRecording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

struct SettingsView: View {
    @ObservedObject private var scale = UIScale.shared
    @ObservedObject var desktopKey: DesktopHotKey
    let contentSizeChanged: (CGSize) -> Void
    let scaleChanged: () -> Void

    // 首次显示前按固定排版宽度测量完整表单，避免滚动容器的可见高度影响结果。
    var fittingSize: CGSize {
        NSHostingView(rootView: settingsContent).fittingSize
    }

    @State private var pendingScale = Double(UIScale.shared.percent)
    @State private var quality = Settings.jpegQuality
    @AppStorage(Settings.phoneFolderKey) private var phoneFolder: String?
    @AppStorage(Settings.desktopFolderKey) private var desktopFolder: String?
    @State private var allowURL = Settings.allowURLScheme
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                settingsContent
                    .background(GeometryReader { geometry in
                        Color.clear.onChange(of: geometry.size) { contentSizeChanged($0) }
                    })
            }
            .onChange(of: scale.percent) { _ in
                scaleChanged()
                proxy.scrollTo("uiScale", anchor: .bottomTrailing)
            }
        }
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: S(14)) {
            section("电脑截图") {
                HStack {
                    Toggle("全局快捷键", isOn: Binding(get: { desktopKey.enabled }, set: desktopKey.setEnabled))
                        .toggleStyle(UICheckToggleStyle())
                    Spacer()
                    HotKeyRecorder(key: desktopKey)
                }
                if let warning = desktopKey.warning {
                    HStack {
                        Text(warning).foregroundStyle(.orange)
                        if desktopKey.enabled && desktopKey.status != .active {
                            Button("重新检测") { desktopKey.setEnabled(true) }
                        }
                    }.font(.ui(11))
                }
            }
            section("保存位置") {
                folderRow("电脑截图", path: $desktopFolder, fallback: Settings.desktopDefault)
                folderRow("手机截图", path: $phoneFolder, fallback: Settings.downloads)
                row("JPEG 质量 \(Int(quality * 100))%") {
                    UISlider(value: $quality, range: 0.3...1, step: 0.05)
                        .frame(width: S(200))
                        .accessibilityLabel("JPEG 质量")
                }
            }
            section("通用") {
                Toggle("开机自动启动", isOn: $launchAtLogin).toggleStyle(UICheckToggleStyle())
                Toggle("允许外部工具通过 screentools:// 触发截图 / 压暗", isOn: $allowURL).toggleStyle(UICheckToggleStyle())
                row("界面缩放 \(Int(pendingScale))%") {
                    // 拖动时保持滑轨位置稳定，松开后再调整两个窗口。
                    UISlider(value: $pendingScale,
                             range: Double(UIScale.range.lowerBound)...Double(UIScale.range.upperBound),
                             step: Double(UIScale.step)) { value in
                        scale.setPercent(Int(value))
                    }
                    .frame(width: S(200))
                    .accessibilityLabel("界面缩放")
                    .accessibilityValue("\(Int(pendingScale))%")
                }
                .id("uiScale")
            }
        }
        .font(.ui(13))
        .padding(S(20))
        .frame(width: S(520).rounded(), alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: quality) { Settings.jpegQuality = $0 }
        .onChange(of: allowURL) { Settings.allowURLScheme = $0 }
        .onChange(of: launchAtLogin) { enabled in
            do {
                if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                launchAtLogin = SMAppService.mainApp.status == .enabled
                Notifier.warning(title: "设置开机启动失败", body: error.localizedDescription)
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: S(10)) {
            Text(title).font(.ui(15, .semibold))
            content()
        }
    }

    private func row<Control: View>(_ label: String, @ViewBuilder _ control: () -> Control) -> some View {
        HStack {
            Text(label)
            Spacer(minLength: S(12))
            control()
        }
    }

    private func folderRow(_ title: String, path: Binding<String?>, fallback: URL) -> some View {
        let directory = Settings.folder(path.wrappedValue, fallback: fallback)
        return row(title) {
            HStack(spacing: S(8)) {
                Text(directory.path).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).help(directory.path)
                Button("选择…") {
                    let panel = NSOpenPanel()
                    panel.title = "选择\(title)保存位置"
                    panel.directoryURL = directory
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    panel.prompt = "选择"
                    if panel.runModal() == .OK, let url = panel.url {
                        path.wrappedValue = url.path
                    }
                }
                if path.wrappedValue != nil {
                    Button("恢复默认") { path.wrappedValue = nil }
                }
            }
            .buttonStyle(UIButtonStyle())
        }
    }
}
