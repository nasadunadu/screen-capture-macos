import AppKit
import Carbon.HIToolbox
import Foundation

struct ShortcutKeyOption: Codable, Hashable, Identifiable {
    let label: String
    let keyCode: UInt32
    var id: UInt32 { keyCode }

    static let supported: [ShortcutKeyOption] = [
        ("0", kVK_ANSI_0), ("1", kVK_ANSI_1), ("2", kVK_ANSI_2), ("3", kVK_ANSI_3), ("4", kVK_ANSI_4),
        ("5", kVK_ANSI_5), ("6", kVK_ANSI_6), ("7", kVK_ANSI_7), ("8", kVK_ANSI_8), ("9", kVK_ANSI_9),
        ("A", kVK_ANSI_A), ("C", kVK_ANSI_C), ("L", kVK_ANSI_L), ("S", kVK_ANSI_S), ("W", kVK_ANSI_W)
    ].map { ShortcutKeyOption(label: $0.0, keyCode: UInt32($0.1)) }

    static func from(event: NSEvent) -> ShortcutKeyOption? {
        let specials: [UInt16: String] = [
            UInt16(kVK_Space): "Space", UInt16(kVK_LeftArrow): "←", UInt16(kVK_RightArrow): "→",
            UInt16(kVK_UpArrow): "↑", UInt16(kVK_DownArrow): "↓"
        ]
        if let label = specials[event.keyCode] { return ShortcutKeyOption(label: label, keyCode: UInt32(event.keyCode)) }
        guard let ch = event.charactersIgnoringModifiers?.uppercased().first, ch.isLetter || ch.isNumber else { return nil }
        return ShortcutKeyOption(label: String(ch), keyCode: UInt32(event.keyCode))
    }
}

struct KeyboardShortcutDefinition: Codable, Hashable {
    var key: ShortcutKeyOption
    var modifiers: UInt32

    var displayName: String {
        var prefix = ""
        if modifiers & UInt32(controlKey) != 0 { prefix += "⌃" }
        if modifiers & UInt32(optionKey) != 0  { prefix += "⌥" }
        if modifiers & UInt32(shiftKey) != 0   { prefix += "⇧" }
        if modifiers & UInt32(cmdKey) != 0     { prefix += "⌘" }
        return prefix + key.label
    }

    init(key: ShortcutKeyOption, modifiers: UInt32) { self.key = key; self.modifiers = modifiers }

    init?(event: NSEvent) {
        guard let key = ShortcutKeyOption.from(event: event) else { return nil }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var carbon: UInt32 = 0
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        if flags.contains(.option)  { carbon |= UInt32(optionKey) }
        if flags.contains(.shift)   { carbon |= UInt32(shiftKey) }
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        guard carbon != 0 else { return nil }
        self.init(key: key, modifiers: carbon)
    }

    static let normalDefault = KeyboardShortcutDefinition(key: ShortcutKeyOption(label: "4", keyCode: UInt32(kVK_ANSI_4)), modifiers: UInt32(cmdKey))
    static let longCaptureDefault = KeyboardShortcutDefinition(key: ShortcutKeyOption(label: "5", keyCode: UInt32(kVK_ANSI_5)), modifiers: UInt32(cmdKey))
}
