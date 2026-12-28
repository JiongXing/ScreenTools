import AppKit
import Combine

@MainActor
final class DesktopCapture: ObservableObject {
    let hotKey = DesktopHotKey()
    @Published private(set) var history: [URL] = []
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var needsAccess = false
    private let defaults: UserDefaults
    private let pasteboard: NSPasteboard
    private let directory: () -> URL
    private let dimmer: ScreenDimmer
    private var observers = Set<AnyCancellable>()
    private var loading: Task<Void, Never>?
    private var panels: [DesktopPanel] = []
    private weak var selected: DesktopCanvas?
    private var hiddenWindows: [NSWindow] = []
    private var editing: Bool { loading != nil || !panels.isEmpty }

    init(dimmer: ScreenDimmer, defaults: UserDefaults = .standard, pasteboard: NSPasteboard = .general,
         directory: @escaping () -> URL = { ImageOutput.desktopDirectory }) {
        self.defaults = defaults
        self.pasteboard = pasteboard
        self.directory = directory
        self.dimmer = dimmer
        reload()
        hotKey.action = { [weak self] in self?.start() }
        dimmer.$isDimmed.filter { $0 }.sink { [weak self] _ in self?.cancel() }.store(in: &observers)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.cancel() }.store(in: &observers)
    }

    func recordScreenshot(_ url: URL) {
        reload()
        history = Array(([url] + history.filter { $0 != url }).prefix(8))
        defaults.set(history.map(\.path), forKey: "desktopHistory")
    }

    func deleteScreenshot(_ url: URL) throws {
        history = try ScreenshotDeletion.removing(url, from: history)
        defaults.set(history.map(\.path), forKey: "desktopHistory")
    }

    func reload() {
        history = (defaults.stringArray(forKey: "desktopHistory") ?? [])
            .filter { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
        if needsAccess && CGPreflightScreenCaptureAccess() { needsAccess = false; message = nil }
    }

    func start() {
        guard !busy else { return }
        guard !dimmer.isDimmed else { warn("请先按 ⌃⌥⌘R 恢复屏幕"); return }
        busy = true
        message = nil
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            busy = false
            needsAccess = true
            warn("请在系统设置中允许屏幕录制，必要时重新打开屏幕工具箱")
            return
        }
        needsAccess = false
        if NSApp.isActive {
            hiddenWindows = NSApp.orderedWindows.filter { $0.isVisible && !$0.isMiniaturized && $0.level == .normal }
            hiddenWindows.forEach { $0.orderOut(nil) }
        }
        loading = Task {
            do {
                if !hiddenWindows.isEmpty { try await Task.sleep(nanoseconds: 150_000_000) }
                let frames = try await DesktopFrames.capture()
                try Task.checkCancellation()
                loading = nil
                for (screen, image) in frames { show(screen, image) }
                panels.first?.makeKey()
            } catch {
                guard !Task.isCancelled else { return }
                cancel()
                warn(error.localizedDescription)
            }
        }
    }

    private func show(_ screen: NSScreen, _ image: CGImage) {
        let canvas = DesktopCanvas(size: screen.frame.size, image: image)
        let panel = DesktopPanel(screen: screen, canvas: canvas)
        canvas.begin = { [weak self, weak canvas] in
            guard let self, let canvas, selected?.shot.marks.isEmpty != false else { return false }
            selected?.clear()
            selected = canvas
            return true
        }
        canvas.finish = { [weak self] shot in
            guard let shot else { self?.cancel(); return }
            self?.export(shot)
        }
        panels.append(panel)
        panel.orderFrontRegardless()
    }

    func handle(_ event: NSEvent) -> Bool {
        guard editing else { return false }
        switch event.keyCode {
        case 53: cancel()
        case 36, 76: selected?.complete()
        case 6 where event.modifierFlags.contains(.command): selected?.undoMark()
        case 12 where event.modifierFlags.contains(.command): return false
        default: break
        }
        return true
    }

    func cancel() {
        guard editing else { return }
        dismiss()
        busy = false
    }

    private func dismiss() {
        loading?.cancel()
        loading = nil
        selected = nil
        panels.forEach { $0.close() }
        panels.removeAll()
        hiddenWindows.reversed().forEach { $0.orderFront(nil) }
        hiddenWindows.first?.makeKey()
        hiddenWindows.removeAll()
    }

    private func export(_ shot: DesktopImage) {
        dismiss()
        let directory = directory()
        Task {
            defer { busy = false }
            do {
                let data = try await Task.detached(priority: .userInitiated) { try shot.png() }.value
                let copied = ImageOutput.copyToPasteboard(data, format: .png, pasteboard: pasteboard)
                do {
                    let url = try await Task.detached(priority: .userInitiated) {
                        try ImageOutput.saveDesktop(data, under: directory)
                    }.value
                    recordScreenshot(url)
                    if !copied { warn("已保存截图，复制失败") }
                } catch {
                    warn((copied ? "已复制，保存失败。" : "复制和保存失败。") + error.localizedDescription)
                }
            } catch { warn(error.localizedDescription) }
        }
    }

    private func warn(_ text: String) {
        message = text
        Notifier.warning(title: "电脑截图", body: text)
    }
}
