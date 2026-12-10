import Foundation
import Testing
@testable import MergeTether

@MainActor
struct MRActivityTimelineTests {
    private let start = Date(timeIntervalSince1970: 1_000)

    @Test(arguments: [(0.0, "0s"), (50, "50s"), (60, "1m 0s"), (260, "4m 20s"),
                      (3_599, "59m 59s"), (3_600, "1h 0m"), (4_500, "1h 15m"), (-1, "0s")])
    func elapsedTimeUsesCompactSecondsMinutesAndHours(seconds: TimeInterval, expected: String) {
        #expect(MRActivity.elapsed(since: start, now: start.addingTimeInterval(seconds)) == expected)
    }
}
