import AppKit
import Carbon

struct HotKeyBinding: Codable, Equatable {
    let keyCode: UInt32
    let modifiers: UInt32
    let keyLabel: String

    init?(event: NSEvent) {
        let flags = event.modifierFlags
        guard !flags.intersection([.control, .option, .command]).isEmpty else { return nil }
        keyCode = UInt32(event.keyCode)
        let supported: [(NSEvent.ModifierFlags, Int)] = [
            (.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey)
        ]
        modifiers = supported.reduce(0) { mask, modifier in
            flags.contains(modifier.0) ? mask | UInt32(modifier.1) : mask
        }
        if let special = Self.specialKeys[keyCode] {
            keyLabel = special
        } else if let characters = event.characters(byApplyingModifiers: []),
                  let character = characters.first, !character.isWhitespace,
                  !character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            keyLabel = character.uppercased()
        } else {
            keyLabel = "键 \(keyCode)"
        }
    }

    var label: String {
        let symbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        return symbols.filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + keyLabel
    }

    private static let specialKeys: [UInt32: String] = [
        UInt32(kVK_Space): "空格", UInt32(kVK_Return): "↩", UInt32(kVK_Tab): "⇥",
        UInt32(kVK_Escape): "⎋", UInt32(kVK_Delete): "⌫", UInt32(kVK_ForwardDelete): "⌦",
        UInt32(kVK_LeftArrow): "←", UInt32(kVK_RightArrow): "→",
        UInt32(kVK_UpArrow): "↑", UInt32(kVK_DownArrow): "↓",
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3", UInt32(kVK_F4): "F4",
        UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6", UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8",
        UInt32(kVK_F9): "F9", UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12"
    ]
}

final class GlobalHotKey {
    private static let eventSignature: OSType = 0x55534252
    private static var eventHandler: EventHandlerRef?
    private static var nextID: UInt32 = 0
    private static let registrations = NSMapTable<NSNumber, GlobalHotKey>.strongToWeakObjects()
    private static var recordRegisteredKey: ((HotKeyBinding) -> Void)?
    private let defaults: UserDefaults
    private let defaultsKey: String
    private var hotKey: EventHotKeyRef?
    private var eventID: UInt32 = 0
    private var isConfiguring = false
    private(set) var binding: HotKeyBinding?
    var onPress: (() -> Void)?

    init(defaultsKey: String = "globalMenuHotKey", defaults: UserDefaults = .standard) {
        self.defaultsKey = defaultsKey
        self.defaults = defaults
        if let data = defaults.data(forKey: defaultsKey) {
            binding = try? JSONDecoder().decode(HotKeyBinding.self, from: data)
        }
    }

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        Self.registrations.removeObject(forKey: NSNumber(value: eventID))
    }

    var menuTitle: String {
        binding == nil ? "全局快捷键…" : "全局快捷键…  \(shortcutLabel)"
    }

    var shortcutLabel: String {
        guard let binding else { return "录制快捷键…" }
        return binding.label + (hotKey == nil ? "（未生效）" : "")
    }

    func restore() {
        if let binding { _ = register(binding) }
    }

    @discardableResult
    func save(_ candidate: HotKeyBinding) -> OSStatus {
        let status = register(candidate)
        if status == noErr {
            binding = candidate
            defaults.set(try? JSONEncoder().encode(candidate), forKey: defaultsKey)
        }
        return status
    }

    func clear() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        binding = nil
        defaults.removeObject(forKey: defaultsKey)
    }

    func configure(title: String = "全局快捷键", action: String = "打开菜单") {
        guard !isConfiguring else { return }
        isConfiguring = true
        defer { isConfiguring = false }
        NSApplication.shared.activate(ignoringOtherApps: true)
        var feedback: String?
        while true {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = feedback ?? "按下要用来\(action)的组合键。请包含 ⌃、⌥ 或 ⌘，例如 ⌃⇧U。"
            let saveButton = alert.addButton(withTitle: "保存")
            saveButton.isEnabled = false
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "清除").isEnabled = binding != nil

            let label = NSTextField(labelWithString: binding.map { "当前  \($0.label)" } ?? "尚未设置")
            label.frame = NSRect(x: 0, y: 0, width: 290, height: 24)
            alert.accessoryView = label
            let window = alert.window
            var candidate: HotKeyBinding?
            let record: (HotKeyBinding) -> Void = { key in
                candidate = key
                label.stringValue = "新快捷键  \(key.label)"
                saveButton.isEnabled = true
            }
            Self.recordRegisteredKey = record
            let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.window === window, let key = HotKeyBinding(event: event) else { return event }
                if !event.isARepeat {
                    record(key)
                }
                return nil
            }
            let response = alert.runModal()
            Self.recordRegisteredKey = nil
            if let monitor { NSEvent.removeMonitor(monitor) }

            switch response {
            case .alertFirstButtonReturn:
                guard let candidate else { return }
                let status = save(candidate)
                if status == noErr { return }
                feedback = status == eventHotKeyExistsErr
                    ? "这组快捷键已被占用，请换一组。"
                    : "无法注册 \(candidate.label)（\(status)），请换一组。"
            case .alertThirdButtonReturn:
                clear()
                return
            default:
                return
            }
        }
    }

    private func register(_ candidate: HotKeyBinding) -> OSStatus {
        if hotKey != nil, binding?.keyCode == candidate.keyCode, binding?.modifiers == candidate.modifiers {
            return noErr
        }
        if Self.eventHandler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(
                GetApplicationEventTarget(), Self.receive, 1, &type,
                nil, &Self.eventHandler
            )
            guard status == noErr else { return status }
        }
        Self.nextID &+= 1
        let nextID = Self.nextID
        let identifier = EventHotKeyID(signature: Self.eventSignature, id: nextID)
        var replacement: EventHotKeyRef?
        let status = RegisterEventHotKey(
            candidate.keyCode, candidate.modifiers, identifier,
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &replacement
        )
        guard status == noErr else { return status }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = replacement
        Self.registrations.removeObject(forKey: NSNumber(value: eventID))
        Self.registrations.setObject(self, forKey: NSNumber(value: nextID))
        eventID = nextID
        return noErr
    }

    private static let receive: EventHandlerUPP = { _, event, _ in
        guard let event else { return OSStatus(eventNotHandledErr) }
        var identifier = EventHotKeyID()
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier
        )
        guard status == noErr, identifier.signature == GlobalHotKey.eventSignature,
              let owner = GlobalHotKey.registrations.object(forKey: NSNumber(value: identifier.id)),
              owner.hotKey != nil, let binding = owner.binding
        else { return OSStatus(eventNotHandledErr) }
        if let record = GlobalHotKey.recordRegisteredKey {
            record(binding)
            return noErr
        }
        let pressedID = identifier.id
        DispatchQueue.main.async { [weak owner] in
            guard let owner, !owner.isConfiguring, owner.hotKey != nil, owner.eventID == pressedID else { return }
            owner.onPress?()
        }
        return noErr
    }
}
