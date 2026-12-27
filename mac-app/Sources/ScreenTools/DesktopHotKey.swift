import AppKit
import Carbon

private let desktopSignature: OSType = 0x44534B54

extension HotKeySpec {
    static let desktopDefault = HotKeySpec(keyCode: kVK_ANSI_X, modifiers: cmdKey | shiftKey, label: "X")

    func sameKeys(_ other: HotKeySpec?) -> Bool {
        keyCode == other?.keyCode && modifiers == other?.modifiers
    }

    var reserved: Bool {
        if modifiers == (cmdKey | optionKey | controlKey) {
            return [kVK_ANSI_B, kVK_ANSI_R].contains(keyCode)
        }
        return modifiers == cmdKey && [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_Comma, kVK_ANSI_M,
            kVK_ANSI_H, kVK_ANSI_A, kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z].contains(keyCode)
    }
}

@MainActor
final class DesktopHotKey: ObservableObject {
    enum Status { case disabled, active, conflict, failed }
    @Published private(set) var status = Status.disabled
    @Published private(set) var spec: HotKeySpec
    @Published var warning: String?
    var enabled: Bool { status != .disabled }
    var action: (() -> Void)?
    private var handler: EventHandlerRef?
    private var ref: EventHotKeyRef?
    private var serial: UInt32 = 0
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        spec = defaults.data(forKey: "hotkey.desktop").flatMap {
            try? JSONDecoder().decode(HotKeySpec.self, from: $0)
        } ?? .desktopDefault
    }

    func start() {
        setEnabled(defaults.object(forKey: "desktopEnabled") as? Bool ?? true)
    }

    func setEnabled(_ value: Bool) {
        defaults.set(value, forKey: "desktopEnabled")
        warning = nil
        if value {
            change(spec)
        } else {
            stop()
        }
    }

    func stop() {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
        ref = nil
        handler = nil
        status = .disabled
    }

    private func installHandler() -> Bool {
        if handler != nil { return true }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        return InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var id = EventHotKeyID()
            guard let context, let event,
                  GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == desktopSignature else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<DesktopHotKey>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                if owner.status == .active, owner.serial == id.id, !HotKeySpec.isRecording { owner.action?() }
            }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler) == noErr
    }

    private func register(_ key: HotKeySpec, into next: inout EventHotKeyRef?) -> Status {
        if key.reserved || key.sameKeys(Settings.jpegHotKey) || key.sameKeys(Settings.pngHotKey) { return .conflict }
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr,
              let keys = list?.takeRetainedValue() as? [[String: Any]] else { return .failed }
        if keys.contains(where: {
            $0[kHISymbolicHotKeyEnabled] as? Bool == true &&
            $0[kHISymbolicHotKeyCode] as? Int == key.keyCode &&
            $0[kHISymbolicHotKeyModifiers] as? Int == key.modifiers
        }) { return .conflict }
        guard installHandler() else { return .failed }
        let result = RegisterEventHotKey(UInt32(key.keyCode), UInt32(key.modifiers),
            EventHotKeyID(signature: desktopSignature, id: serial &+ 1),
            GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &next)
        if result == eventHotKeyExistsErr { return .conflict }
        return result == noErr && next != nil ? .active : .failed
    }

    func change(_ candidate: HotKeySpec) {
        warning = nil
        if candidate.sameKeys(spec), ref != nil { return }
        var next: EventHotKeyRef?
        let result = register(candidate, into: &next)
        let requested = defaults.bool(forKey: "desktopEnabled")
        guard result == .active else {
            if candidate.sameKeys(spec), requested { status = result }
            warning = result == .conflict ? "快捷键已被占用，请换一个组合键" : "快捷键注册失败，请重试"
            return
        }
        // 新组合键可用后再释放旧键。关闭时仅试注册，不改变偏好。
        if let ref { UnregisterEventHotKey(ref) }
        serial &+= 1
        ref = next
        spec = candidate
        defaults.set(try? JSONEncoder().encode(spec), forKey: "hotkey.desktop")
        if requested { status = .active } else { stop() }
    }
}
