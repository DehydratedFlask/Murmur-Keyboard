import Foundation

/// Decides when Murmur may ask StoreKit for an App Store review.
///
/// A new download starts the 24-hour clock only after the first qualifying use.
/// An update starts the clock at the first launch of this version, then still
/// requires a use after that launch. The prompt itself waits for a quiet moment.
struct ReviewPromptPolicy: Equatable, Sendable {
    static let delay: TimeInterval = 24 * 60 * 60
    static let yearlyWindow: TimeInterval = 365 * 24 * 60 * 60
    static let maxRequestsPerYear = 3

    var seenVersion: String?
    var timerStartedAt: Date?
    var requiresUseAfterTimerStart: Bool
    var firstQualifyingUseAt: Date?
    var lastQualifyingUseAt: Date?
    var requestedVersion: String?
    var requestDates: [Date]

    init(
        seenVersion: String? = nil,
        timerStartedAt: Date? = nil,
        requiresUseAfterTimerStart: Bool = false,
        firstQualifyingUseAt: Date? = nil,
        lastQualifyingUseAt: Date? = nil,
        requestedVersion: String? = nil,
        requestDates: [Date] = []
    ) {
        self.seenVersion = seenVersion
        self.timerStartedAt = timerStartedAt
        self.requiresUseAfterTimerStart = requiresUseAfterTimerStart
        self.firstQualifyingUseAt = firstQualifyingUseAt
        self.lastQualifyingUseAt = lastQualifyingUseAt
        self.requestedVersion = requestedVersion
        self.requestDates = requestDates
    }

    /// Records the first launch of `currentVersion`. Later launches of the same
    /// version leave the stored timer alone.
    mutating func prepareLaunch(now: Date, currentVersion: String, priorInstall: Bool) {
        guard seenVersion != currentVersion else { return }
        let updating = seenVersion != nil || priorInstall
        if updating {
            timerStartedAt = now
            requiresUseAfterTimerStart = true
        } else {
            timerStartedAt = nil
            requiresUseAfterTimerStart = false
        }
        seenVersion = currentVersion
    }

    /// Remembers the first use and the latest use. A fresh install starts the
    /// 24-hour clock on that first use.
    mutating func recordQualifyingUse(now: Date) {
        if firstQualifyingUseAt == nil {
            firstQualifyingUseAt = now
        }
        if let lastQualifyingUseAt, now <= lastQualifyingUseAt {
            // Keep the later timestamp if two processes record out of order.
        } else {
            lastQualifyingUseAt = now
        }
        if timerStartedAt == nil {
            timerStartedAt = now
        }
    }

    func shouldRequest(
        now: Date,
        currentVersion: String,
        naturalMoment: Bool,
        busy: Bool,
        onboardingComplete: Bool
    ) -> Bool {
        guard naturalMoment, !busy, onboardingComplete else { return false }
        guard seenVersion == currentVersion else { return false }
        guard requestedVersion != currentVersion else { return false }
        guard let timerStartedAt else { return false }
        guard now.timeIntervalSince(timerStartedAt) >= Self.delay else { return false }
        guard let lastQualifyingUseAt else { return false }
        if requiresUseAfterTimerStart, lastQualifyingUseAt < timerStartedAt {
            return false
        }
        let recentRequests = requestDates.filter { now.timeIntervalSince($0) < Self.yearlyWindow }
        return recentRequests.count < Self.maxRequestsPerYear
    }

    mutating func markRequested(now: Date, currentVersion: String) {
        requestedVersion = currentVersion
        requestDates.append(now)
        requestDates = requestDates.filter { now.timeIntervalSince($0) < Self.yearlyWindow }
    }
}
