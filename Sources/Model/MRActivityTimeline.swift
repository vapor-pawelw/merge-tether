import Foundation

enum MRActivity {
    static func agentStatus(_ title: LocalizedStringResource, assistant: AutomationAssistant) -> String {
        String(localized: title) + " · " + String(localized: assistant.displayName)
    }

    static func elapsed(since start: Date, now: Date) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(start)))
        if seconds < 60 { return String(localized: .AutomationProgress.progressElapsedSeconds(seconds)) }
        if seconds < 3_600 {
            return String(localized: .AutomationProgress.progressElapsedMinutes(seconds / 60, seconds % 60))
        }
        return String(localized: .AutomationProgress.progressElapsedHours(seconds / 3_600, seconds % 3_600 / 60))
    }
}
