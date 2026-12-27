import AppKit
import Carbon
import Foundation

extension Notification.Name {
    static let showSettings = Notification.Name("ScreenToolsShowSettings")
}

/// 一个全局快捷键：Carbon 键码 + Carbon 修饰键 + 用于显示的按键名。
struct HotKeySpec: Equatable, Codable {
    var keyCode: Int
    var modifiers: Int
    var label: String

    /// 正在录入快捷键时，暂停响应已有快捷键
    nonisolated(unsafe) static var isRecording = false

    init(keyCode: Int, modifiers: Int, label: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.label = label
    }

    init(event: NSEvent) {
        var mods = 0
        let flags = event.modifierFlags
        if flags.contains(.command) { mods |= cmdKey }
        if flags.contains(.shift) { mods |= shiftKey }
        if flags.contains(.option) { mods |= optionKey }
        if flags.contains(.control) { mods |= controlKey }
        let label = (event.charactersIgnoringModifiers ?? "").uppercased()
        self.init(keyCode: Int(event.keyCode), modifiers: mods, label: label.isEmpty ? "?" : label)
    }

    var display: String {
        var s = ""
        if modifiers & controlKey != 0 { s += "⌃" }
        if modifiers & optionKey != 0 { s += "⌥" }
        if modifiers & shiftKey != 0 { s += "⇧" }
        if modifiers & cmdKey != 0 { s += "⌘" }
        return s + label
    }
}

/// 用户偏好，统一存放在 UserDefaults。
enum Settings {
    private static let defaults = UserDefaults.standard

    static let defaultJPEGQuality = 0.8

    static var jpegQuality: Double {
        get { defaults.object(forKey: "jpegQuality") as? Double ?? defaultJPEGQuality }
        set { defaults.set(min(1, max(0.1, newValue)), forKey: "jpegQuality") }
    }

    static let phoneFolderKey = "saveDirectory"
    static let desktopFolderKey = "desktopSaveDirectory"
    static let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    static let desktopDefault = downloads

    // 旧版本在手机截图目录下创建电脑截图子目录，仅在首次升级时继承它。
    static func migrateFolders(in store: UserDefaults = .standard) {
        guard !store.bool(forKey: "splitScreenshotFolders") else { return }
        if store.object(forKey: desktopFolderKey) == nil, let old = store.string(forKey: phoneFolderKey) {
            let inherited = URL(fileURLWithPath: old, isDirectory: true).appendingPathComponent("电脑截图")
            store.set(inherited.path, forKey: desktopFolderKey)
        }
        store.set(true, forKey: "splitScreenshotFolders")
    }

    static func folder(_ path: String?, fallback: URL) -> URL {
        guard let path, !path.isEmpty else { return fallback }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static var allowURLScheme: Bool {
        get { defaults.object(forKey: "allowURLScheme") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "allowURLScheme") }
    }

    /// 截图历史（文件路径，新的在前）
    static var historyPaths: [String] {
        get { defaults.stringArray(forKey: "history") ?? [] }
        set { defaults.set(newValue, forKey: "history") }
    }
}
