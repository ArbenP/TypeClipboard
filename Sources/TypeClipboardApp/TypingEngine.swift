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

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            throw TypingEngineError.eventCreationFailed
        }

        keyDown.keyboardSetUnicodeString(stringLength: utf16Units.count, unicodeString: &utf16Units)
        keyUp.keyboardSetUnicodeString(stringLength: utf16Units.count, unicodeString: &utf16Units)

        keyDown.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: keyPressDuration)
        keyUp.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: nanoseconds(for: delay))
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
