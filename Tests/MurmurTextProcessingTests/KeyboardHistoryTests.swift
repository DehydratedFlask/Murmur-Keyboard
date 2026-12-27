import XCTest
@testable import MurmurKeyboardTyping

final class KeyboardHistoryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let document = UUID()

    private func item(_ text: String, age: TimeInterval = 0, days: Int = 0, id: UUID = UUID()) -> KeyboardHistoryItem {
        KeyboardHistoryItem(id: id, text: text, timestamp: now.addingTimeInterval(-age), retentionDays: days)
    }

    private func location(_ before: String = "Reply ", after: String = "", selection: String? = nil) -> KeyboardSuggestionContext {
        KeyboardSuggestionContext(before: before, after: after, documentID: document, selectedText: selection)
    }

    func testOnlyNewestFiveNonemptySavedMessagesAreShared() {
        let messages = (1...6).map { item("Message " + String($0), age: Double($0) * 3600) }
        let items = [item("   \n")] + messages
        XCTAssertEqual(KeyboardHistory.recent(items, at: now), Array(messages.prefix(5)))
        XCTAssertEqual(KeyboardHistory.recent(items.filter { $0.id != messages[1].id }, at: now),
                       messages.filter { $0.id != messages[1].id })
    }

    func testFileRoundTripEditsDeletionAndCorruptData() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = KeyboardHistory(url: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try file.read())
        let first = item("Voice note")
        let original = item("Original", age: 1200)
        let edited = item("  Edited text\n🪴  ", age: 1200, id: original.id)
        try file.write([first, original])
        XCTAssertEqual(try file.read(at: now), [first, original])
        try file.write([first, edited])
        let rows = try file.read(at: now)
        XCTAssertEqual(rows, [first, edited])
        XCTAssertFalse(rows.contains(original))
        try file.write([])
        XCTAssertTrue(try file.read(at: now).isEmpty)
        try Data("invalid".utf8).write(to: url)
        XCTAssertThrowsError(try file.read())
    }

    func testSelectingPendingMessageConsumesOnlyTheMatchingVersion() {
        let saved = item("First")
        let other = item("Second")
        let result = PendingTextPayload(text: saved.text, sessionID: "s", entryID: saved.id.uuidString, timestamp: now)
        let rows = [saved, other]
        XCTAssertEqual(saved.selection(in: rows, pending: result, at: now), .finishPending(result))
        XCTAssertEqual(other.selection(in: rows, pending: result, at: now), .insert)
        XCTAssertEqual(saved.selection(in: rows, pending: result.edited("Changed"), at: now), .refresh)
        XCTAssertEqual(saved.selection(in: rows, pending: nil, at: now), .insert)
    }

    func testStalePreviewCannotInsertAfterEditingDeletionOrExpiry() throws {
        let row = item("Before", days: 1)
        let updated = item("After", days: 1, id: row.id)
        XCTAssertEqual(row.selection(in: [updated], pending: nil, at: now), .refresh)
        XCTAssertEqual(row.selection(in: [], pending: nil, at: now), .refresh)
        let expiry = try XCTUnwrap(row.expiresAt)
        XCTAssertEqual(row.selection(in: [row], pending: nil, at: expiry), .refresh)
    }

    func testHistoryExpiresEvenWhenAppIsClosed() throws {
        let saved = item("Yesterday", days: 1)
        let expiry = try XCTUnwrap(saved.expiresAt)
        XCTAssertTrue(saved.isAvailable(at: expiry.addingTimeInterval(-1)))
        XCTAssertFalse(saved.isAvailable(at: expiry))
        XCTAssertTrue(item("Forever").isAvailable(at: .distantFuture))
    }

    func testPendingEditDoesNotRenewDeadlineOrChangeOwnership() {
        let pending = PendingTextPayload(text: "Draft", sessionID: "s", entryID: "e", timestamp: now)
        let edited = pending.edited("Revision")
        XCTAssertEqual(edited.entryID, "e")
        XCTAssertFalse(edited.isValid(at: now, for: "another"))
        XCTAssertTrue(edited.isValid(at: now.addingTimeInterval(899.99), for: "s"))
        XCTAssertFalse(edited.isValid(at: now.addingTimeInterval(900), for: "s"))
        XCTAssertTrue(item("Revision").isAvailable(at: now.addingTimeInterval(901)))
    }

    func testOnlyMatchingDestinationAndSessionCanAutoInsert() {
        var route = DictationDestination(sessionID: "s", origin: location())
        XCTAssertFalse(route.allowsAutomaticInsertion(session: "old", current: location(), review: false))
        XCTAssertTrue(route.allowsAutomaticInsertion(session: "s", current: location(), review: false))
        XCTAssertFalse(route.allowsAutomaticInsertion(session: "s", current: location(), review: true))
        XCTAssertFalse(route.allowsAutomaticInsertion(session: "s", current: location(), review: false))
    }

    func testKeyboardReloadRestoresOnlyTheSameSessionFieldAndCaret() throws {
        let target = DictationDestination(sessionID: "s", origin: location("Private words", after: "!"))
        let data = try JSONEncoder().encode(target)
        let encoded = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(encoded.contains("Private words"))
        XCTAssertFalse(encoded.contains(document.uuidString))

        var restored = try JSONDecoder().decode(DictationDestination.self, from: data)
        let same = location("Private words", after: "!")
        XCTAssertFalse(restored.allowsAutomaticInsertion(session: "other", current: same, review: false))
        XCTAssertTrue(restored.allowsAutomaticInsertion(session: "s", current: same, review: false))

        let moved = location("Private words!", after: "")
        XCTAssertFalse(restored.allowsAutomaticInsertion(session: "s", current: moved, review: false))
        let invalidated = try JSONEncoder().encode(restored)
        var reopened = try JSONDecoder().decode(DictationDestination.self, from: invalidated)
        XCTAssertFalse(reopened.allowsAutomaticInsertion(session: "s", current: same, review: false))
    }

    func testEmptyFieldSurvivesNilAndEmptyProxyValuesOnReturn() throws {
        let empty = KeyboardSuggestionContext(before: nil, after: nil, documentID: document)
        let target = DictationDestination(sessionID: "s", origin: empty)
        var restored = try JSONDecoder().decode(DictationDestination.self, from: JSONEncoder().encode(target))
        XCTAssertTrue(restored.allowsAutomaticInsertion(session: "s", current: location("", selection: ""), review: false))
        let differentField = KeyboardSuggestionContext(before: nil, after: nil, documentID: UUID())
        XCTAssertFalse(restored.allowsAutomaticInsertion(session: "s", current: differentField, review: false))
    }

    func testMissingDocumentIDCannotAuthorizeInsertionIntoIdenticalFields() {
        let empty = location("")
        XCTAssertNil(empty.dictationLocation(missingDocumentID: document, hasText: false))
        XCTAssertNil(location().dictationLocation(missingDocumentID: document, hasText: true))
        XCTAssertNil(empty.dictationLocation(missingDocumentID: UUID(), hasText: true))
        XCTAssertEqual(empty.dictationLocation(missingDocumentID: UUID(), hasText: false), empty)
    }

    func testChangedOrLostContextRequiresManualInsertionEvenAfterReturning() {
        let otherField = KeyboardSuggestionContext(before: "Reply ", after: "", documentID: UUID())
        let changed: [KeyboardSuggestionContext?] = [
            otherField, location("Another Reply "), location(after: "x"), location(selection: "x"), nil
        ]
        for context in changed {
            var route = DictationDestination(sessionID: "s", origin: location())
            XCTAssertFalse(location().matchesCaret(context))
            XCTAssertFalse(route.allowsAutomaticInsertion(session: "s", current: context, review: false))
            XCTAssertFalse(route.allowsAutomaticInsertion(session: "s", current: location(), review: false))
        }
        var restored = DictationDestination(sessionID: "s", origin: nil)
        XCTAssertFalse(restored.allowsAutomaticInsertion(session: "s", current: location(), review: false))
        let selected = location(selection: "draft")
        XCTAssertFalse(selected.matchesCaret(selected))
    }
}
