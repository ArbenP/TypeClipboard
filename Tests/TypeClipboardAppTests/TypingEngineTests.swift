import XCTest
import Carbon.HIToolbox
import CoreGraphics
@testable import TypeClipboardApp

final class TypingEngineTests: XCTestCase {
    func testTypingEmptyBufferThrows() async {
        let engine = TypingEngine()

        do {
            try await engine.type(text: "", characterDelay: 0, appendReturn: false)
            XCTFail("Expected TypingEngineError.emptyBuffer")
        } catch TypingEngineError.emptyBuffer {
            // Expected path
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLineBreaksMapToReturnKey() {
        for character: Character in ["\n", "\r", "\r\n"] {
            XCTAssertEqual(TypingEngine.specialKeyCode(for: character), CGKeyCode(kVK_Return))
        }
    }

    func testTabMapsToTabKey() {
        XCTAssertEqual(TypingEngine.specialKeyCode(for: "\t"), CGKeyCode(kVK_Tab))
    }

    func testRegularCharactersAreNotSpecialKeys() {
        XCTAssertNil(TypingEngine.specialKeyCode(for: "a"))
        XCTAssertNil(TypingEngine.specialKeyCode(for: " "))
    }
}
