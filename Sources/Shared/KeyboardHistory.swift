import Foundation

/// Only the current, user-visible text crosses the app/keyboard boundary.
struct KeyboardHistoryItem: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String
    let timestamp: Date
    let expiresAt: Date?

    init(id: UUID, text: String, timestamp: Date, retentionDays: Int) {
        self.id = id
        self.text = text
        self.timestamp = timestamp
        expiresAt = retentionDays > 0
            ? Calendar.current.date(byAdding: .day, value: retentionDays, to: timestamp)
            : nil
    }

    enum Selection: Equatable {
        case refresh
        case insert
        case finishPending(PendingTextPayload)
    }

    /// Validate the entire preview version, not just its position or identifier.
    func selection(in current: [Self], pending: PendingTextPayload?, at now: Date) -> Selection {
        guard isAvailable(at: now), current.contains(self) else { return .refresh }
        guard let pending, pending.entryID == id.uuidString else { return .insert }
        return pending.text == text ? .finishPending(pending) : .refresh
    }

    func isAvailable(at now: Date) -> Bool {
        expiresAt.map { now < $0 } ?? true
    }
}

/// The app is the sole writer. Readers see either the previous complete list
/// or the new one, never a partially written message.
struct KeyboardHistory: Sendable {
    let url: URL
    static let limit = 5

    // TranscriptionStore supplies newest first. Skip empty or expired entries
    // before applying the limit, so removing a row brings the next one back.
    static func recent(_ items: some Sequence<KeyboardHistoryItem>, at now: Date) -> [KeyboardHistoryItem] {
        Array(items.lazy.filter {
            $0.isAvailable(at: now) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.prefix(limit))
    }

    func read(at now: Date = Date()) throws -> [KeyboardHistoryItem] {
        let data = try Data(contentsOf: url)
        let items = try JSONDecoder().decode([KeyboardHistoryItem].self, from: data)
        return Self.recent(items, at: now)
    }

    func write(_ items: [KeyboardHistoryItem]) throws {
        let data = try JSONEncoder().encode(Array(items.prefix(Self.limit)))
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
    }
}

/// A pending handoff is independent of the user's saved history.
struct PendingTextPayload: Codable, Equatable, Sendable {
    let text: String
    let sessionID: String
    let entryID: String
    let timestamp: Date

    func isValid(at now: Date, for session: String?) -> Bool {
        let age = now.timeIntervalSince(timestamp)
        return sessionID == session && !text.isEmpty && age >= 0 && age < 15 * 60
    }

    func edited(_ text: String) -> Self {
        Self(text: text, sessionID: sessionID, entryID: entryID, timestamp: timestamp)
    }
}
