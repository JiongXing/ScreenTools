import AppKit
import SwiftUI

/// Dock 应用：没有菜单栏图标。关闭窗口不会退出进程，点 Dock 图标可重新打开窗口。
/// 屏幕压暗的 ⌃⌥⌘B / ⌃⌥⌘R 是全局快捷键。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let manager = DeviceManager()
    private lazy var shots = ShotController(manager: manager)
    private lazy var photos = PhotoTransfer(manager: manager)
    private lazy var clipboard = ClipboardController(manager: manager)
    private let gzip = GzipController()
    private let dimmer = ScreenDimmer()
    private lazy var desktop = DesktopCapture(dimmer: dimmer)

    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var appliedFactor = UIScale.shared.factor
    private var keyMonitor: Any?
    private var isTerminationPending = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // screentools://capture?format=png、screentools://dim 等 —— 供快捷指令、Raycast 等外部工具触发
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        dimmer.start()
        if CommandLine.arguments.contains("--self-check") {
            let passed = dimmer.selfCheck()
            dimmer.stop()
            exit(passed ? 0 : 1)
        }
        Settings.migrateFolders()
        desktop.hotKey.start()
        PhotoPreviewSession.cleanupStaleSessions()
        NSApp.mainMenu = makeMainMenu()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handleKey(event) == nil } ? nil : event
        }
        NotificationCenter.default.addObserver(forName: .showSettings, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showSettings() }
        }
        manager.ios.start()
        showMainWindow()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminationPending else { return .terminateLater }
        isTerminationPending = true
        let pending = gzip.prepareForTermination()
        Task {
            await pending.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        desktop.cancel()
        desktop.hotKey.stop()
        gzip.cancel()
        photos.cancel()
        photos.previewController.close()
        dimmer.stop()
        manager.ios.stop()
        manager.android.stopClipboard()
    }

    /// 关掉窗口后进程继续运行
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// 点 Dock 图标：窗口被关了就重新打开
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard mainWindow?.isVisible == true else { return }
        Task { await manager.refresh(full: true) }
    }

    // MARK: - 键盘

    /// 返回 nil 表示事件已处理
    private func handleKey(_ event: NSEvent) -> NSEvent? {
        if desktop.handle(event) { return nil }
        guard !HotKeySpec.isRecording else { return event }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command {
            switch event.charactersIgnoringModifiers {
            case "w": NSApp.keyWindow?.close(); return nil
            case "q": NSApp.terminate(nil); return nil
            case ",": showSettings(); return nil
            default: break
            }
        }
        return event
    }

    // MARK: - 菜单

    /// 手动启动的 App 没有默认主菜单；文本框的 ⌘A/⌘C/⌘V/⌘X/⌘Z 靠「编辑」菜单的快捷键分发到第一响应者。
    /// ⌘W/⌘Q/⌘, 由 handleKey 先处理，这里的同名项只用于显示。
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 屏幕工具箱", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 屏幕工具箱", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu

        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = edit

        let window = NSMenu(title: "窗口")
        window.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(withTitle: "窗口", action: nil, keyEquivalent: "").submenu = window
        NSApp.windowsMenu = window
        return main
    }

    @objc private func openSettings() { showSettings() }

    // MARK: - 窗口

    private func showSettings() {
        let settings = SettingsView(desktopKey: desktop.hotKey, contentSizeChanged: { [weak self] size in
            guard let self, let window = self.settingsWindow else { return }
            self.resize(window, to: size)
        }, scaleChanged: { [weak self] in
            guard let self, let window = self.mainWindow else { return }
            self.resizeMainWindow(window)
        })
        let host = NSHostingController(rootView: settings)
        host.sizingOptions = []
        let window = settingsWindow ?? NSWindow(contentViewController: host)
        window.title = "屏幕工具箱 设置"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        if settingsWindow != nil { window.contentViewController = host }
        let firstOpen = settingsWindow == nil
        settingsWindow = window
        resize(window, to: settings.fittingSize)
        if firstOpen { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func resizeMainWindow(_ window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        appliedFactor = UIScale.shared.factor
        resize(window, to: UIScale.shared.preferredMainSize)
    }

    private func resize(_ window: NSWindow, to size: NSSize) {
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? frame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = max(visible.minX, min(window.frame.minX, visible.maxX - frame.width))
        frame.origin.y = max(visible.minY, min(window.frame.maxY, visible.maxY) - frame.height)
        window.setFrame(frame, display: true)
    }

    @objc private func mainWindowExitedFullScreen(_ notification: Notification) {
        if let window = mainWindow, appliedFactor != UIScale.shared.factor { resizeMainWindow(window) }
    }

    private func showMainWindow() {
        if mainWindow == nil {
            let host = NSHostingController(rootView: MainView(manager: manager, shots: shots, transfer: photos, dimmer: dimmer, clipboard: clipboard, gzip: gzip, desktop: desktop))
            host.sizingOptions = []
            let window = PhotoPreviewHostingWindow(contentViewController: host)
            window.photoPreview = photos.previewController
            window.onClose = { [weak self] in self?.photos.cancel() }
            window.title = "屏幕工具箱"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.contentMinSize = NSSize(width: 640, height: 440)
            resizeMainWindow(window)
            NotificationCenter.default.addObserver(self, selector: #selector(mainWindowExitedFullScreen),
                                                   name: NSWindow.didExitFullScreenNotification, object: window)
            window.isReleasedWhenClosed = false
            window.center()
            mainWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
        Task { await manager.refresh(full: true) }
    }

    // MARK: - 外部触发

    @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard Settings.allowURLScheme,
              let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URLComponents(string: text) else { return }
        switch url.host {
        case "show": showMainWindow(); return
        case "dim": dimmer.toggle(); return
        case "restore": dimmer.restore(); return
        default: break
        }
        guard url.host == "capture" else { return }
        let format = url.queryItems?.first { $0.name == "format" }?.value
        shots.take(format == "png" ? .png : .jpeg)
    }
}
