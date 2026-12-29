import Foundation
import XCTest
@testable import Cotabby

/// Pins what the Memory pane says about a source's stored messages, above all when it was last read:
/// "checked" from the time of the last completed sync, "synced" from the last new message for a
/// store that has no such time yet, and "just now" for anything under a minute.
@MainActor
final class MemorySourcesSectionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func label(checked: TimeInterval? = nil, synced: TimeInterval? = nil, pending: Int = 0) -> String {
        MemorySourcesSection.statsLabel(MemorySource.Stats(
            messages: 12, pending: pending, conversations: 3, newestTimestamp: nil,
            lastSync: synced.map { now.timeIntervalSince1970 - $0 }, lastChecked: checked.map { now.timeIntervalSince1970 - $0 }
        ), now: now)
    }

    /// The formatter's own words, which follow the Mac's language.
    private func ago(_ seconds: TimeInterval) -> String {
        RelativeDateTimeFormatter().localizedString(for: now.addingTimeInterval(-seconds), relativeTo: now)
    }

    func test_aRecentOrFutureTimeIsJustNow() {
        for age in [-5.0, 0, 0.4, 59] {
            XCTAssertEqual(label(checked: age), "12 messages in 3 conversations · checked just now", "\(age)")
            XCTAssertEqual(label(synced: age), "12 messages in 3 conversations · synced just now", "\(age)")
        }
    }

    func test_anOlderTimeIsRelativeAndACheckWinsOverASync() {
        XCTAssertEqual(label(checked: 60), "12 messages in 3 conversations · checked " + ago(60))
        XCTAssertEqual(label(synced: 7200), "12 messages in 3 conversations · synced " + ago(7200))
        XCTAssertEqual(label(checked: 120, synced: 7200, pending: 4),
                       "12 messages in 3 conversations · 4 waiting to be indexed · checked " + ago(120))
        XCTAssertEqual(label(), "12 messages in 3 conversations")
    }
}
