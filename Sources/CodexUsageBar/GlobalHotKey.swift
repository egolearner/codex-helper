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
    static let eventSignature: OSType = 0x55534252
    private let defaults: UserDefaults
    private let defaultsKey = "globalMenuHotKey"
    private var eventHandler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var eventID: UInt32 = 0
    private var isConfiguring = false
    private(set) var binding: HotKeyBinding?
    var onPress: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: defaultsKey) {
            binding = try? JSONDecoder().decode(HotKeyBinding.self, from: data)
        }
    }

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }

    var menuTitle: String {
        guard let binding else { return "全局快捷键…" }
        let state = hotKey == nil ? "（未生效）" : ""
        return "全局快捷键…  \(binding.label)\(state)"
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

    func configure() {
        guard !isConfiguring else { return }
        isConfiguring = true
        defer { isConfiguring = false }
        NSApplication.shared.activate(ignoringOtherApps: true)
        var feedback: String?
        while true {
            let alert = NSAlert()
            alert.messageText = "全局快捷键"
            alert.informativeText = feedback ?? "按下要用来打开菜单的组合键。请包含 ⌃、⌥ 或 ⌘，例如 ⌃⇧U。"
            let saveButton = alert.addButton(withTitle: "保存")
            saveButton.isEnabled = false
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "清除").isEnabled = binding != nil

            let label = NSTextField(labelWithString: binding.map { "当前  \($0.label)" } ?? "尚未设置")
            label.frame = NSRect(x: 0, y: 0, width: 290, height: 24)
            alert.accessoryView = label
            let window = alert.window
            var candidate: HotKeyBinding?
            let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.window === window, let key = HotKeyBinding(event: event) else { return event }
                if !event.isARepeat {
                    candidate = key
                    label.stringValue = "新快捷键  \(key.label)"
                    saveButton.isEnabled = true
                }
                return nil
            }
            let response = alert.runModal()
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
        if eventHandler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(
                GetApplicationEventTarget(), Self.receive, 1, &type,
                Unmanaged.passUnretained(self).toOpaque(), &eventHandler
            )
            guard status == noErr else { return status }
        }
        let nextID = eventID &+ 1
        let identifier = EventHotKeyID(signature: Self.eventSignature, id: nextID)
        var replacement: EventHotKeyRef?
        let status = RegisterEventHotKey(
            candidate.keyCode, candidate.modifiers, identifier,
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &replacement
        )
        guard status == noErr else { return status }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = replacement
        eventID = nextID
        return noErr
    }

    private static let receive: EventHandlerUPP = { _, event, context in
        guard let event, let context else { return OSStatus(eventNotHandledErr) }
        var identifier = EventHotKeyID()
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier
        )
        let owner = Unmanaged<GlobalHotKey>.fromOpaque(context).takeUnretainedValue()
        guard status == noErr, identifier.signature == GlobalHotKey.eventSignature,
              identifier.id == owner.eventID, owner.hotKey != nil
        else { return OSStatus(eventNotHandledErr) }
        let pressedID = identifier.id
        DispatchQueue.main.async { [weak owner] in
            guard let owner, !owner.isConfiguring, owner.hotKey != nil, owner.eventID == pressedID else { return }
            owner.onPress?()
        }
        return noErr
    }
}
