import Foundation
import Testing
@testable import MergeTether

@Suite("RefreshInterval")
struct RefreshIntervalTests {
    @Test func savedIntervalsRestoreTheExpectedPollingDelaysInPickerOrder() throws {
        let options: [(Int, RefreshInterval)] = [
            (60, .oneMinute), (300, .fiveMinutes), (900, .fifteenMinutes), (1800, .thirtyMinutes), (3600, .oneHour)
        ]
        #expect(RefreshInterval.allCases == options.map { $0.1 })
        for (seconds, option) in options {
            let restored = try #require(RefreshInterval(rawValue: seconds))
            #expect(restored == option)
            #expect(restored.seconds == TimeInterval(seconds))
        }
    }
}
