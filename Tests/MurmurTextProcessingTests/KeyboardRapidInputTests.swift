import XCTest
@testable import MurmurKeyboardTyping

/// Typing-path guards used by the keyboard extension. These do not launch the
/// keyboard UI; the simulator checklist covers on-device key presses.
final class KeyboardRapidInputTests: XCTestCase {
    func testRapidLetterSpaceAndReturnCommitsStayInOrder() {
        let document = UUID()
        let keys = ["H", "e", "l", "l", "o", " ", "w", "o", "r", "l", "d", "\n"]
        var context = ""
        var commits: [KeyboardPressCommit] = []

        for key in keys {
            context += key
            commits.append(KeyboardPressCommit(token: UUID(), text: key, documentID: document))
        }

        XCTAssertEqual(context, "Hello world\n")
        XCTAssertEqual(commits.map(\.text).joined(), context)
        XCTAssertEqual(Set(commits.map(\.token)).count, keys.count)
    }

    func testIdenticalLettersRetractOnlyForTheirOwnPressToken() {
        let document = UUID()
        let first = KeyboardPressCommit(token: UUID(), text: "l", documentID: document)
        let second = KeyboardPressCommit(token: UUID(), text: "l", documentID: document)

        // Context ending in "l" is not enough. A stale overlapping press must
        // not retract the letter typed by a later press of the same key.
        XCTAssertTrue(first.canRetract(token: first.token, documentID: document, context: "Hell"))
        XCTAssertFalse(first.canRetract(token: second.token, documentID: document, context: "Hell"))
        XCTAssertTrue(second.canRetract(token: second.token, documentID: document, context: "Hell"))
        XCTAssertFalse(second.canRetract(token: first.token, documentID: document, context: "Hell"))
    }

    func testDeleteSpaceAndShiftCommitsDoNotRetractADifferentKey() {
        let document = UUID()
        let space = KeyboardPressCommit(token: UUID(), text: " ", documentID: document)
        let shifted = KeyboardPressCommit(token: UUID(), text: "A", documentID: document)
        let deleted = KeyboardPressCommit(token: UUID(), text: "A", documentID: document)

        XCTAssertTrue(space.canRetract(token: space.token, documentID: document, context: "Hi "))
        XCTAssertFalse(space.canRetract(token: space.token, documentID: document, context: "Hi A"))
        XCTAssertFalse(shifted.canRetract(token: shifted.token, documentID: document, context: "Hi a"))
        XCTAssertTrue(deleted.canRetract(token: deleted.token, documentID: document, context: "Hi A"))
        XCTAssertFalse(deleted.canRetract(token: shifted.token, documentID: document, context: "Hi A"))
    }

    func testModeSwitchCharactersCommitAsTheirOwnText() {
        let document = UUID()
        for key in ["1", "#", ".", "@", "/"] {
            let commit = KeyboardPressCommit(token: UUID(), text: key, documentID: document)
            XCTAssertTrue(commit.canRetract(token: commit.token, documentID: document, context: "note" + key), key)
            XCTAssertFalse(commit.canRetract(token: commit.token, documentID: document, context: "note"), key)
        }
    }

    func testSuggestionContextRejectsAStaleDocumentAfterFastTyping() {
        let original = UUID()
        let switched = UUID()
        let context = KeyboardSuggestionContext(before: "Hello worl", after: "", documentID: original)
        XCTAssertNotEqual(
            context,
            KeyboardSuggestionContext(before: "Hello world", after: "", documentID: original)
        )
        XCTAssertNotEqual(
            context,
            KeyboardSuggestionContext(before: "Hello worl", after: "", documentID: switched)
        )
    }
}
