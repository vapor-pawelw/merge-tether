import SwiftUI

struct ReviewParticipationSettingsSection: View {
    let monitor: TodoMonitorService
    @State private var username = ""
    @State private var isAdding = false
    @State private var failed = false
    @State private var persistenceFailed = false
    @State private var automationUsername = ""
    @State private var isAddingAutomation = false
    @State private var automationLookupFailed = false
    @State private var automationPersistenceFailed = false
    @State private var ownAccount = false

    var body: some View {
        let preferences = monitor.settings.reviewParticipationPreferences
        let excluded = preferences.entries.filter {
            $0.host == monitor.glab.resolvedHost && $0.username == monitor.glab.currentUsername
        }
        let bots = preferences.localAutomationAuthors.filter {
            $0.host == monitor.glab.resolvedHost && $0.username == monitor.glab.currentUsername
        }
        DisclosureGroup {
            Text(.AutomationProfiles.excludedPeopleHelp).font(.caption).foregroundStyle(.secondary)
                .help(Text(.ReviewParticipation.reviewParticipationHelp))
            HStack {
                TextField(text: $username) { Text(.ReviewParticipation.reviewParticipationUsername) }
                    .autocorrectionDisabled()
                Button {
                    isAdding = true
                    failed = false
                    persistenceFailed = false
                    Task {
                        defer { isAdding = false }
                        do {
                            try await monitor.excludeReviewParticipant(username: username)
                            username = ""
                        } catch ReviewParticipationError.persistence { persistenceFailed = true }
                        catch { failed = true }
                    }
                } label: { Text(.ReviewParticipation.reviewParticipationExclude) }
                    .disabled(isAdding || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || monitor.glab.currentUsername == nil || monitor.glab.resolvedHost == nil)
            }
            ForEach(excluded) { entry in
                HStack {
                    Text(verbatim: entry.label)
                    Spacer()
                    Button {
                        persistenceFailed = false
                        do { try monitor.allowReviewParticipant(entry.id) }
                        catch { persistenceFailed = true }
                    } label: {
                        Text(.ReviewParticipation.reviewParticipationAllow)
                    }
                }
            }
            if failed { Text(.ReviewParticipation.reviewParticipationFailed).foregroundStyle(.red) }
            if persistenceFailed { Text(.ReviewParticipation.reviewParticipationSaveFailed).foregroundStyle(.red) }
        } label: {
            participationLabel(.ReviewParticipation.reviewParticipationTitle, count: excluded.count)
        }

        DisclosureGroup {
            Text(.AutomationProfiles.botsHelp).font(.caption).foregroundStyle(.secondary)
                .help(Text(.ReviewParticipation.reviewParticipationAutomationHelp))
            HStack {
                TextField(text: $automationUsername) { Text(.ReviewParticipation.reviewParticipationUsername) }
                    .autocorrectionDisabled()
                Button {
                    isAddingAutomation = true
                    automationLookupFailed = false
                    automationPersistenceFailed = false
                    ownAccount = false
                    Task {
                        defer { isAddingAutomation = false }
                        do {
                            try await monitor.markAutomationAuthor(username: automationUsername)
                            automationUsername = ""
                        } catch ReviewParticipationError.ownAccount { ownAccount = true }
                        catch ReviewParticipationError.persistence { automationPersistenceFailed = true }
                        catch { automationLookupFailed = true }
                    }
                } label: { Text(.ReviewParticipation.reviewParticipationAutomationMark) }
                    .disabled(isAddingAutomation || automationUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || monitor.glab.currentUsername == nil || monitor.glab.resolvedHost == nil)
            }
            ForEach(bots) { entry in
                HStack {
                    Text(verbatim: entry.label)
                    Spacer()
                    Button {
                        automationPersistenceFailed = false
                        do { try monitor.unmarkAutomationAuthor(entry.id) }
                        catch { automationPersistenceFailed = true }
                    } label: { Text(.ReviewParticipation.reviewParticipationAutomationRestore) }
                }
            }
            if ownAccount { Text(.ReviewParticipation.reviewParticipationAutomationOwnAccount).foregroundStyle(.red) }
            if automationLookupFailed { Text(.ReviewParticipation.reviewParticipationFailed).foregroundStyle(.red) }
            if automationPersistenceFailed { Text(.ReviewParticipation.reviewParticipationAutomationSaveFailed).foregroundStyle(.red) }
        } label: {
            participationLabel(.ReviewParticipation.reviewParticipationAutomationTitle, count: bots.count)
        }
    }

    private func participationLabel(_ title: LocalizedStringResource, count: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            if count > 0 { Text(count, format: .number).foregroundStyle(.secondary) }
        }
    }
}
