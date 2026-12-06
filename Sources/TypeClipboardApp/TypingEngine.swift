import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

enum TypingEngineError: LocalizedError {
    case emptyBuffer
    case accessibilityDenied
    case eventCreationFailed

    var errorDescription: String? {
        switch self {
        case .emptyBuffer:
            return "There is nothing to type. Capture the clipboard or paste text into the buffer."
        case .accessibilityDenied:
            return "TypeClipboard needs accessibility access to simulate keystrokes. Enable it in System Settings ▸ Privacy & Security ▸ Accessibility."
        case .eventCreationFailed:
            return "macOS refused to create keyboard events. Try again or restart the app."
        }
    }
}

@MainActor
final class TypingEngine {
    private let keyPressDuration: UInt64 = 15_000_000 // 15 ms between key down and key up

    /// A character resolved against the active keyboard layout.
    private struct KeyMapping {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
    }

    func type(text: String, characterDelay: Double, appendReturn: Bool) async throws {
        guard !text.isEmpty else { throw TypingEngineError.emptyBuffer }
        guard EventPostingPermission.isGranted() else { throw TypingEngineError.accessibilityDenied }

        let sanitizedDelay = max(characterDelay, 0)
        let eventSource = CGEventSource(stateID: .hidSystemState)

        for character in text {
            if let keyCode = TypingEngine.specialKeyCode(for: character) {
                try await sendKey(keyCode, using: eventSource, interCharacterDelay: sanitizedDelay)
            } else {
                try await send(character: character, using: eventSource, interCharacterDelay: sanitizedDelay)
            }
        }

        if appendReturn {
            try await sendKey(CGKeyCode(kVK_Return), using: eventSource, interCharacterDelay: sanitizedDelay)
        }
    }

    /// Characters that must be sent as real key presses instead of Unicode strings.
    /// Virtual machines and remote consoles forward the hardware key code to the guest
    /// and ignore the attached Unicode string, so a newline sent as a Unicode string on
    /// key code 0 never reaches the guest as Return (e.g. in nano it does nothing).
    nonisolated static func specialKeyCode(for character: Character) -> CGKeyCode? {
        switch character {
        case "\n", "\r", "\r\n", "\u{2028}", "\u{2029}":
            return CGKeyCode(kVK_Return)
        case "\t":
            return CGKeyCode(kVK_Tab)
        default:
            return nil
        }
    }

    private func send(character: Character, using source: CGEventSource?, interCharacterDelay delay: Double) async throws {
        var utf16Units = Array(String(character).utf16)

        // Resolve the character to a real key code plus modifier flags on the
        // active keyboard layout. Some input paths ignore the attached Unicode
        // string and interpret the raw key code and flags instead, so without
        // this, shifted characters (uppercase, :, ?, etc.) were typed unshifted.
        let mapping = keyMapping(for: character)
        let virtualKey = mapping?.keyCode ?? 0

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else {
            throw TypingEngineError.eventCreationFailed
        }

        if let flags = mapping?.flags, !flags.isEmpty {
            keyDown.flags = flags
            keyUp.flags = flags
        }

        keyDown.keyboardSetUnicodeString(stringLength: utf16Units.count, unicodeString: &utf16Units)
        keyUp.keyboardSetUnicodeString(stringLength: utf16Units.count, unicodeString: &utf16Units)

        // VMs, remote consoles and some games ignore synthetic modifier flags
        // and only react to real modifier key events, so physically press and
        // release Shift/Option around the keystroke as well.
        try await pressModifiers(mapping?.flags, using: source)

        keyDown.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: keyPressDuration)
        keyUp.post(tap: .cghidEventTap)

        try await releaseModifiers(mapping?.flags, using: source)
        try await Task.sleep(nanoseconds: nanoseconds(for: delay))
    }

    private func pressModifiers(_ flags: CGEventFlags?, using source: CGEventSource?) async throws {
        guard let flags, !flags.isEmpty else { return }
        if flags.contains(.maskShift) {
            try await tap(keyCode: CGKeyCode(kVK_Shift), down: true, using: source)
        }
        if flags.contains(.maskAlternate) {
            try await tap(keyCode: CGKeyCode(kVK_Option), down: true, using: source)
        }
    }

    private func releaseModifiers(_ flags: CGEventFlags?, using source: CGEventSource?) async throws {
        guard let flags, !flags.isEmpty else { return }
        if flags.contains(.maskAlternate) {
            try await tap(keyCode: CGKeyCode(kVK_Option), down: false, using: source)
        }
        if flags.contains(.maskShift) {
            try await tap(keyCode: CGKeyCode(kVK_Shift), down: false, using: source)
        }
    }

    private func tap(keyCode: CGKeyCode, down: Bool, using source: CGEventSource?) async throws {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else {
            throw TypingEngineError.eventCreationFailed
        }
        event.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: keyPressDuration)
    }

    /// Finds the key code and modifier flags that produce `character` on the
    /// active keyboard layout, or `nil` when the character is not on the layout
    /// (e.g. emoji), in which case the Unicode string fallback is used.
    private func keyMapping(for character: Character) -> KeyMapping? {
        guard let layout = currentKeyboardLayout() else { return nil }
        let target = Array(String(character).utf16)
        // UCKeyTranslate produces at most 4 UTF-16 units per keystroke.
        guard !target.isEmpty, target.count <= 4 else { return nil }

        // Try the plain key first, then shifted, optioned, and both combined,
        // so the simplest mapping wins. UCKeyTranslate expects the classic
        // low-byte modifier state (shift = 2, option = 8); Carbon's shiftKey/
        // optionKey constants are high-byte event-flag forms (512/2048) and
        // are silently ignored here.
        let shift = UInt32(2), option = UInt32(8)
        let combinations: [(modifiers: UInt32, flags: CGEventFlags)] = [
            (0, []),
            (shift, .maskShift),
            (option, .maskAlternate),
            (shift | option, [.maskShift, .maskAlternate]),
        ]

        for keyCode: UInt16 in 0..<128 {
            for combination in combinations {
                var deadKeyState: UInt32 = 0
                var produced = [UniChar](repeating: 0, count: 4)
                var length = 0
                let status = UCKeyTranslate(
                    layout,
                    keyCode,
                    UInt16(kUCKeyActionDown),
                    combination.modifiers,
                    UInt32(LMGetKbdType()),
                    UInt32(kUCKeyTranslateNoDeadKeysMask),
                    &deadKeyState,
                    4,
                    &length,
                    &produced
                )
                guard status == noErr, length > 0 else { continue }
                if Array(produced.prefix(length)) == target {
                    return KeyMapping(keyCode: CGKeyCode(keyCode), flags: combination.flags)
                }
            }
        }
        return nil
    }

    private func currentKeyboardLayout() -> UnsafePointer<UCKeyboardLayout>? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let dataPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let layoutData = unsafeBitCast(dataPointer, to: CFData.self)
        guard let bytes = CFDataGetBytePtr(layoutData) else { return nil }
        return UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
    }

    private func sendKey(_ keyCode: CGKeyCode, using source: CGEventSource?, interCharacterDelay delay: Double) async throws {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw TypingEngineError.eventCreationFailed
        }

        // Make sure no modifier (e.g. a still-held Shift) turns Return into Shift+Return.
        down.flags = []
        up.flags = []

        down.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: keyPressDuration)
        up.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: nanoseconds(for: delay))
    }

    private func nanoseconds(for delay: Double) -> UInt64 {
        guard delay > 0 else { return 0 }
        return UInt64(delay * 1_000_000_000)
    }
}
