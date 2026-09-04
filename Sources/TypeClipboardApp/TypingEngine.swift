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

enum TypingOperation: Equatable {
    case character(Character)
    case returnKey(shift: Bool)

    static func operations(for text: String, appendReturn: Bool, shiftReturnForNewlines: Bool) -> [TypingOperation] {
        var operations: [TypingOperation] = []
        for character in text {
            if shiftReturnForNewlines && character.isNewline {
                operations.append(.returnKey(shift: true))
            } else {
                operations.append(.character(character))
            }
        }
        if appendReturn {
            operations.append(.returnKey(shift: false))
        }
        return operations
    }
}

@MainActor
final class TypingEngine {
    private let keyPressDuration: UInt64 = 15_000_000 // 15 ms between key down and key up

    func type(text: String, characterDelay: Double, appendReturn: Bool, shiftReturnForNewlines: Bool = false) async throws {
        guard !text.isEmpty else { throw TypingEngineError.emptyBuffer }
        guard EventPostingPermission.isGranted() else { throw TypingEngineError.accessibilityDenied }

        let sanitizedDelay = max(characterDelay, 0)
        let eventSource = CGEventSource(stateID: .hidSystemState)
        // Resolved once per run so a layout switch mid-session is picked up on the next Type Now.
        let layout = KeyboardLayout.current()

        for operation in TypingOperation.operations(for: text, appendReturn: appendReturn, shiftReturnForNewlines: shiftReturnForNewlines) {
            switch operation {
            case .character(let character):
                try await send(character: character, using: eventSource, layout: layout, interCharacterDelay: sanitizedDelay)
            case .returnKey(let shift):
                try await sendReturn(using: eventSource, interCharacterDelay: sanitizedDelay, shift: shift)
            }
        }
    }

    private func send(character: Character, using source: CGEventSource?, layout: KeyboardLayout, interCharacterDelay delay: Double) async throws {
        var utf16Units = Array(String(character).utf16)

        // Remote desktop clients read the virtual key code and discard the Unicode payload, so the
        // character has to be posted on the key that actually produces it. Characters the layout
        // cannot reach (emoji, other scripts) fall back to the payload-only event, which still
        // works in native apps.
        let stroke = layout.keyStroke(for: character)
        let virtualKey = stroke?.keyCode ?? 0

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else {
            throw TypingEngineError.eventCreationFailed
        }

        if let stroke {
            // Set even when empty, so a modifier the user happens to be holding cannot leak in.
            keyDown.flags = stroke.modifiers
            keyUp.flags = stroke.modifiers
        }

        keyDown.keyboardSetUnicodeString(stringLength: utf16Units.count, unicodeString: &utf16Units)
        keyUp.keyboardSetUnicodeString(stringLength: utf16Units.count, unicodeString: &utf16Units)

        keyDown.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: keyPressDuration)
        keyUp.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: nanoseconds(for: delay))
    }

    private func sendReturn(using source: CGEventSource?, interCharacterDelay delay: Double, shift: Bool = false) async throws {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: false) else {
            throw TypingEngineError.eventCreationFailed
        }

        if shift {
            down.flags.insert(.maskShift)
            up.flags.insert(.maskShift)
        }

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
