import AppKit
import Carbon.HIToolbox
import Foundation

/// Global keyboard shortcut actions supported by WaifuX.
enum GlobalShortcutAction: String, CaseIterable, Codable, Identifiable, Sendable {
    case nextWallpaper
    case previousWallpaper
    case togglePause
    case toggleMute
    case toggleImmersionMode

    var id: String { rawValue }

    var carbonHotKeyID: UInt32 {
        switch self {
        case .nextWallpaper: return 1
        case .previousWallpaper: return 2
        case .togglePause: return 3
        case .toggleMute: return 4
        case .toggleImmersionMode: return 5
        }
    }

    init?(carbonHotKeyID: UInt32) {
        switch carbonHotKeyID {
        case 1: self = .nextWallpaper
        case 2: self = .previousWallpaper
        case 3: self = .togglePause
        case 4: self = .toggleMute
        case 5: self = .toggleImmersionMode
        default: return nil
        }
    }

    var icon: String {
        switch self {
        case .nextWallpaper: return "forward.end.fill"
        case .previousWallpaper: return "backward.end.fill"
        case .togglePause: return "playpause.fill"
        case .toggleMute: return "speaker.slash.fill"
        case .toggleImmersionMode: return "viewfinder"
        }
    }

    var titleKey: String {
        switch self {
        case .nextWallpaper: return "shortcuts.action.nextWallpaper"
        case .previousWallpaper: return "shortcuts.action.previousWallpaper"
        case .togglePause: return "shortcuts.action.togglePause"
        case .toggleMute: return "shortcuts.action.toggleMute"
        case .toggleImmersionMode: return "shortcuts.action.toggleImmersionMode"
        }
    }

    var subtitleKey: String {
        switch self {
        case .nextWallpaper: return "shortcuts.action.nextWallpaper.desc"
        case .previousWallpaper: return "shortcuts.action.previousWallpaper.desc"
        case .togglePause: return "shortcuts.action.togglePause.desc"
        case .toggleMute: return "shortcuts.action.toggleMute.desc"
        case .toggleImmersionMode: return "shortcuts.action.toggleImmersionMode.desc"
        }
    }
}

/// Key code + Carbon modifier mask representing a single global shortcut binding.
struct ShortcutKeyCombo: Codable, Equatable, Hashable, Sendable {
    static let supportedCarbonModifiersMask: UInt32 = UInt32(cmdKey | optionKey | controlKey | shiftKey)

    private static let modifierOnlyKeyCodes: Set<UInt32> = [
        54, // Right Command
        55, // Left Command
        56, // Left Shift
        57, // Caps Lock
        58, // Left Option
        59, // Left Control
        60, // Right Shift
        61, // Right Option
        62, // Right Control
        63, // Function (Fn)
    ]

    private static let functionKeyCodes: Set<UInt32> = [
        UInt32(kVK_F1), UInt32(kVK_F2), UInt32(kVK_F3), UInt32(kVK_F4),
        UInt32(kVK_F5), UInt32(kVK_F6), UInt32(kVK_F7), UInt32(kVK_F8),
        UInt32(kVK_F9), UInt32(kVK_F10), UInt32(kVK_F11), UInt32(kVK_F12),
        UInt32(kVK_F13), UInt32(kVK_F14), UInt32(kVK_F15), UInt32(kVK_F16),
        UInt32(kVK_F17), UInt32(kVK_F18), UInt32(kVK_F19), UInt32(kVK_F20),
    ]

    let keyCode: UInt32
    let carbonModifiers: UInt32

    init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers & Self.supportedCarbonModifiersMask
    }

    init(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) {
        self.init(keyCode: UInt32(keyCode), carbonModifiers: Self.carbonModifiers(from: modifierFlags))
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedKeyCode = try container.decode(UInt32.self, forKey: .keyCode)
        let decodedModifiers = try container.decode(UInt32.self, forKey: .carbonModifiers)
        self.init(keyCode: decodedKeyCode, carbonModifiers: decodedModifiers)
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.control) { mask |= UInt32(controlKey) }
        if flags.contains(.option) { mask |= UInt32(optionKey) }
        if flags.contains(.shift) { mask |= UInt32(shiftKey) }
        if flags.contains(.command) { mask |= UInt32(cmdKey) }
        return mask
    }

    static func modifierTokens(for carbonModifiers: UInt32) -> [String] {
        var tokens: [String] = []
        if (carbonModifiers & UInt32(controlKey)) != 0 { tokens.append("⌃") }
        if (carbonModifiers & UInt32(optionKey)) != 0 { tokens.append("⌥") }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { tokens.append("⇧") }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { tokens.append("⌘") }
        return tokens
    }

    static func isModifierOnlyKeyCode(_ keyCode: UInt32) -> Bool {
        modifierOnlyKeyCodes.contains(keyCode)
    }

    static func isFunctionKeyCode(_ keyCode: UInt32) -> Bool {
        functionKeyCodes.contains(keyCode)
    }

    var isValidForGlobalRegistration: Bool {
        guard !Self.isModifierOnlyKeyCode(keyCode) else { return false }

        if carbonModifiers == 0 {
            if keyCode == UInt32(kVK_Escape)
                || keyCode == UInt32(kVK_Delete)
                || keyCode == UInt32(kVK_ForwardDelete) {
                return false
            }
            return Self.isFunctionKeyCode(keyCode)
        }

        if Self.isFunctionKeyCode(keyCode) {
            return true
        }

        // Non-function keys must include at least one primary modifier (⌘ / ⌥ / ⌃)
        // so normal typing (e.g. bare letters or Shift+A) is never intercepted globally.
        let primaryModifiers = UInt32(cmdKey | optionKey | controlKey)
        return (carbonModifiers & primaryModifiers) != 0
    }

    var modifierTokens: [String] {
        Self.modifierTokens(for: carbonModifiers)
    }

    var keyToken: String {
        ShortcutKeyFormatter.displayName(for: keyCode)
    }

    var displayTokens: [String] {
        modifierTokens + [keyToken]
    }

    var displayString: String {
        displayTokens.joined()
    }
}

/// Converts virtual key codes to readable Apple-style keycap tokens.
enum ShortcutKeyFormatter {
    private static let specialKeyNames: [UInt32: String] = [
        UInt32(kVK_Return): "↩",
        UInt32(kVK_Tab): "⇥",
        UInt32(kVK_Space): "Space",
        UInt32(kVK_Delete): "⌫",
        UInt32(kVK_ForwardDelete): "⌦",
        UInt32(kVK_Escape): "⎋",
        UInt32(kVK_LeftArrow): "←",
        UInt32(kVK_RightArrow): "→",
        UInt32(kVK_UpArrow): "↑",
        UInt32(kVK_DownArrow): "↓",
        UInt32(kVK_Home): "↖",
        UInt32(kVK_End): "↘",
        UInt32(kVK_PageUp): "⇞",
        UInt32(kVK_PageDown): "⇟",
        UInt32(kVK_Help): "?⃝",
        UInt32(kVK_F1): "F1",
        UInt32(kVK_F2): "F2",
        UInt32(kVK_F3): "F3",
        UInt32(kVK_F4): "F4",
        UInt32(kVK_F5): "F5",
        UInt32(kVK_F6): "F6",
        UInt32(kVK_F7): "F7",
        UInt32(kVK_F8): "F8",
        UInt32(kVK_F9): "F9",
        UInt32(kVK_F10): "F10",
        UInt32(kVK_F11): "F11",
        UInt32(kVK_F12): "F12",
        UInt32(kVK_F13): "F13",
        UInt32(kVK_F14): "F14",
        UInt32(kVK_F15): "F15",
        UInt32(kVK_F16): "F16",
        UInt32(kVK_F17): "F17",
        UInt32(kVK_F18): "F18",
        UInt32(kVK_F19): "F19",
        UInt32(kVK_F20): "F20",
        UInt32(kVK_ANSI_Keypad0): "Num 0",
        UInt32(kVK_ANSI_Keypad1): "Num 1",
        UInt32(kVK_ANSI_Keypad2): "Num 2",
        UInt32(kVK_ANSI_Keypad3): "Num 3",
        UInt32(kVK_ANSI_Keypad4): "Num 4",
        UInt32(kVK_ANSI_Keypad5): "Num 5",
        UInt32(kVK_ANSI_Keypad6): "Num 6",
        UInt32(kVK_ANSI_Keypad7): "Num 7",
        UInt32(kVK_ANSI_Keypad8): "Num 8",
        UInt32(kVK_ANSI_Keypad9): "Num 9",
        UInt32(kVK_ANSI_KeypadDecimal): "Num .",
        UInt32(kVK_ANSI_KeypadMultiply): "Num *",
        UInt32(kVK_ANSI_KeypadPlus): "Num +",
        UInt32(kVK_ANSI_KeypadClear): "Num Clear",
        UInt32(kVK_ANSI_KeypadDivide): "Num /",
        UInt32(kVK_ANSI_KeypadEnter): "Num ↩",
        UInt32(kVK_ANSI_KeypadMinus): "Num -",
        UInt32(kVK_ANSI_KeypadEquals): "Num =",
    ]

    private static let ansiFallbackKeyNames: [UInt32: String] = [
        UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C",
        UInt32(kVK_ANSI_D): "D", UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F",
        UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H", UInt32(kVK_ANSI_I): "I",
        UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
        UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O",
        UInt32(kVK_ANSI_P): "P", UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R",
        UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T", UInt32(kVK_ANSI_U): "U",
        UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
        UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2",
        UInt32(kVK_ANSI_3): "3", UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5",
        UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7", UInt32(kVK_ANSI_8): "8",
        UInt32(kVK_ANSI_9): "9",
        UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=",
        UInt32(kVK_ANSI_LeftBracket): "[", UInt32(kVK_ANSI_RightBracket): "]",
        UInt32(kVK_ANSI_Backslash): "\\", UInt32(kVK_ANSI_Semicolon): ";",
        UInt32(kVK_ANSI_Quote): "'", UInt32(kVK_ANSI_Comma): ",",
        UInt32(kVK_ANSI_Period): ".", UInt32(kVK_ANSI_Slash): "/",
        UInt32(kVK_ANSI_Grave): "`",
    ]

    static func displayName(for keyCode: UInt32) -> String {
        if let special = specialKeyNames[keyCode] {
            return special
        }
        if Thread.isMainThread, let translated = translatePrintableKey(keyCode: keyCode) {
            return translated
        }
        if let fallback = ansiFallbackKeyNames[keyCode] {
            return fallback
        }
        return "Key \(keyCode)"
    }

    private static func translatePrintableKey(keyCode: UInt32) -> String? {
        guard keyCode <= UInt32(UInt16.max),
              let inputSource = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let rawLayout = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData)
        else {
            return nil
        }

        let layoutData = Unmanaged<CFData>.fromOpaque(rawLayout).takeUnretainedValue() as Data
        guard !layoutData.isEmpty else { return nil }

        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0

        let status: OSStatus = layoutData.withUnsafeBytes { buffer in
            guard let ptr = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return OSStatus(paramErr)
            }
            return UCKeyTranslate(
                ptr,
                UInt16(keyCode),
                UInt16(kUCKeyActionDisplay),
                0,
                UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysBit),
                &deadKeyState,
                chars.count,
                &length,
                &chars
            )
        }

        guard status == noErr, length > 0 else { return nil }
        let value = String(utf16CodeUnits: chars, count: length).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        let scalars = value.unicodeScalars
        if scalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return nil
        }
        return value.uppercased()
    }
}

/// Persisted global shortcut settings stored in `WaifuXPreferences`.
struct GlobalShortcutsConfiguration: Codable, Equatable, Sendable {
    var isEnabled: Bool = true
    var showHUD: Bool = true
    var bindings: [String: ShortcutKeyCombo] = [:]

    func combo(for action: GlobalShortcutAction) -> ShortcutKeyCombo? {
        bindings[action.rawValue]
    }

    mutating func setCombo(_ combo: ShortcutKeyCombo?, for action: GlobalShortcutAction) {
        if let combo {
            bindings[action.rawValue] = combo
        } else {
            bindings.removeValue(forKey: action.rawValue)
        }
    }

    func conflictingAction(
        for combo: ShortcutKeyCombo,
        excluding excludedAction: GlobalShortcutAction
    ) -> GlobalShortcutAction? {
        for action in GlobalShortcutAction.allCases where action != excludedAction {
            if bindings[action.rawValue] == combo {
                return action
            }
        }
        return nil
    }

    var hasAnyBinding: Bool {
        GlobalShortcutAction.allCases.contains { bindings[$0.rawValue] != nil }
    }
}

enum ShortcutHUDTone: String, Sendable {
    case accent
    case positive
    case warning
    case muted
    case neutral
}

struct ShortcutHUDPayload: Equatable, Sendable {
    let id: UUID
    let symbolName: String
    let title: String
    let subtitle: String?
    let shortcutBadge: String?
    let tone: ShortcutHUDTone

    init(
        id: UUID = UUID(),
        symbolName: String,
        title: String,
        subtitle: String? = nil,
        shortcutBadge: String? = nil,
        tone: ShortcutHUDTone = .accent
    ) {
        self.id = id
        self.symbolName = symbolName
        self.title = title
        self.subtitle = subtitle
        self.shortcutBadge = shortcutBadge
        self.tone = tone
    }
}
