import SwiftUI

enum AutomationPublicationChoice: Hashable { case drafts, matching, all }

extension AutomationSettings {
    /// AI-only replies and other filters share one editor. Keep the saved conditions
    /// when choosing drafts or all, including the implicit AI condition of older profiles.
    var publicationChoice: AutomationPublicationChoice {
        get {
            switch publicationMode {
            case .manual: .drafts
            case .aiReplies, .filtered: .matching
            case .all: .all
            }
        }
        set {
            guard newValue != publicationChoice else { return }
            if publicationMode == .aiReplies { publicationRestrictions.requireAI = true }
            if newValue != .drafts { configurePublicationRulesIndependently() }
            switch newValue {
            case .drafts: publicationMode = .manual
            case .matching: publicationMode = publicationRestrictions.requireAI ? .aiReplies : .filtered
            case .all: publicationMode = .all
            }
        }
    }
}

/// Draft settings only. Applying the enclosing Settings form persists the change.
struct PublicationRestrictionsSettingsView: View {
    @Binding var automation: AutomationSettings
    let globallyPaused: Bool
    let glab: GlabService
    let settings: SettingsManager

    private var requiresAI: Bool { automation.automaticAIReplies }
    private var restrictions: AutomaticPublicationRestrictions { automation.publicationRestrictions }
    private var defaults: AutomaticPublicationRestrictions { .defaults(for: automation.baselinePreset) }

    private var filters: Binding<AutomaticPublicationRestrictions> {
        Binding(get: { restrictions }, set: { updated in
            editConditions {
                $0.publicationRestrictions = updated
                $0.publicationFiltersChanged()
            }
        })
    }

    /// Keep the editor open after removing the last condition. An empty filter publishes nothing.
    private func editConditions(_ edit: (inout AutomationSettings) -> Void) {
        guard !globallyPaused, automation.publicationChoice == .matching else { return }
        var updated = automation
        edit(&updated)
        if updated.publicationMode == .manual { updated.publicationMode = .filtered }
        automation = updated
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { requiresAI }, set: { enabled in
                editConditions { $0.setAutomaticAIReplies(enabled) }
            })) {
                Text(.AutomationProfiles.replyToAIComments)
            }
            .toggleStyle(.checkbox)
            Toggle(isOn: filters.allowBotReplies) {
                Text(.AutomationProfiles.replyToBots)
            }
            .toggleStyle(.checkbox)
            identityFilters
            if requiresAI {
                AIReplyTrustSettings(glab: glab, settings: settings)
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    Text(.PublicationPolicy.publicationAiRepliesHelp)
                    Text(.PublicationPolicy.publicationBotRepliesHelp)
                    if requiresAI { Text(.PublicationPolicy.publicationAiReplyTrustHelp) }
                    Text(.PublicationPolicy.publicationAutomationOnlyHelp)
                }
                .font(.caption).foregroundStyle(.secondary)
                .padding(.top, 8)
            } label: { Text(.AutomationProfiles.publicationConditionsHelp) }
        } header: { Text(.AutomationProfiles.publicationConditions) }
        footer: {
            if !automation.automaticPublicationPolicy.hasAutomaticPublication {
                Text(.AutomationProfiles.chooseACondition)
            }
        }
        .disabled(globallyPaused || automation.publicationChoice != .matching)
    }

    private var identityFilters: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 16) {
                PublicationIdentityFilterEditor(identities: filters.repositories,
                    title: .PublicationPolicy.publicationRepositories, kind: .repository, glab: glab)
                PublicationIdentityFilterEditor(identities: filters.mergeRequestAuthors,
                    title: .PublicationPolicy.publicationMrAuthors, kind: .user, glab: glab)
                PublicationIdentityFilterEditor(identities: filters.sourceCommentAuthors,
                    title: .PublicationPolicy.publicationCommentAuthors, kind: .user, glab: glab)
                Text(.PublicationPolicy.publicationSourceHelp).font(.caption).foregroundStyle(.secondary)
                Button {
                    editConditions { $0.resetPublicationRestrictions() }
                } label: { Text(.PublicationPolicy.publicationResetFilters) }
                    .disabled(restrictions == defaults && requiresAI == defaults.requireAI)
                Text(.PublicationPolicy.publicationAdvancedHelp).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Text(.AutomationProfiles.repositoriesAndAuthors)
                Spacer()
                Text(restrictions.hasIdentityConditions ? .AutomationProfiles.eventFiltersSet
                    : .PublicationPolicy.publicationUnrestrictedShort)
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

private struct AIReplyTrustSettings: View {
    typealias Choice = ReviewParticipationPreferences.AIReplyTrust.Choice
    let glab: GlabService
    let settings: SettingsManager
    @State private var expanded = false
    @State private var user: GitLabAuthenticatedUser?
    @State private var loadedRevision: UInt64?
    @State private var saveFailed = false

    private var records: [ReviewParticipationPreferences.AIReplyTrust] {
        guard loadedRevision == glab.accountRevision, let user, let host = glab.resolvedHost else { return [] }
        return settings.reviewParticipationPreferences.aiReplyTrustRecords.filter {
            $0.id.host == host && $0.id.accountID == user.id
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if loadedRevision == glab.accountRevision, records.isEmpty {
                Text(.PublicationPolicy.publicationAiReplyTrustEmpty).font(.caption).foregroundStyle(.secondary)
            }
            if !records.isEmpty {
                Text(settings.persistenceStore.synchronizationFailed ? .Settings.settingsPersistenceReadOnly : .AutomationProfiles.savesImmediately)
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(records) { record in
                Picker(selection: choice(for: record)) {
                    Text(.PublicationPolicy.publicationAiReplyAuthorChoiceUndecided).tag(Choice?.none)
                    Text(.PublicationPolicy.publicationAiReplyAuthorChoiceReply).tag(Choice?.some(.replyAutomatically))
                    Text(.PublicationPolicy.publicationAiReplyAuthorChoiceAsk).tag(Choice?.some(.alwaysAsk))
                } label: {
                    Text(verbatim: record.label)
                }
                .accessibilityIdentifier("ai-reply-author-choice.\(record.id.authorID)")
                .disabled(settings.persistenceStore.synchronizationFailed)
            }
            if saveFailed { Text(.PublicationPolicy.publicationAiReplyTrustResetFailed).font(.caption).foregroundStyle(.red) }
        } label: {
            Text(.PublicationPolicy.publicationAiReplyTrustAuthors)
        }
        .task(id: expanded ? glab.accountRevision : nil) {
            guard expanded else { return }
            user = nil
            loadedRevision = nil
            saveFailed = false
            let revision = glab.accountRevision
            guard let host = glab.resolvedHost, let username = glab.currentUsername,
                  let current = try? await glab.fetchAuthenticatedUser(host: host, expectedUsername: username),
                  !Task.isCancelled, glab.accountRevision == revision else { return }
            user = current
            loadedRevision = revision
        }
    }

    private func choice(for record: ReviewParticipationPreferences.AIReplyTrust) -> Binding<Choice?> {
        Binding {
            record.choice
        } set: { choice in
            guard loadedRevision == glab.accountRevision, let user, record.id.accountID == user.id else { return }
            saveFailed = !settings.setAIReplyAuthorChoice(choice, authorID: record.id.authorID, label: record.label,
                                                          host: record.id.host, user: user)
        }
    }
}

struct AutomationDefaultsResetButton: View {
    let preset: AutomationPreset?
    let reset: (AutomationPreset) -> Void

    var body: some View {
        if let preset {
            Button { reset(preset) } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(.PublicationPolicy.publicationResetTo(String(localized: preset.title))))
            .help(Text(.PublicationPolicy.publicationResetTo(String(localized: preset.title))))
        } else {
            Menu {
                ForEach(AutomationPreset.allCases, id: \.self) { option in
                    Button { reset(option) } label: { Text(option.title) }
                }
            } label: { Image(systemName: "arrow.counterclockwise") }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(Text(.PublicationPolicy.publicationChooseResetDefaults))
            .help(Text(.PublicationPolicy.publicationChooseResetDefaultsHelp))
        }
    }
}

private struct PublicationIdentityFilterEditor: View {
    enum Kind { case repository, user }
    @Binding var identities: [PublicationIdentity]
    let title: LocalizedStringResource
    let kind: Kind
    let glab: GlabService
    @State private var input = ""
    @State private var isResolving = false
    @State private var hasError = false
    @State private var resolutionID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.callout.weight(.medium))
                Spacer()
                Button { identities = [] } label: { Text(.PublicationPolicy.publicationReset) }
                    .buttonStyle(.borderless).controlSize(.small)
                    .disabled(identities.isEmpty)
                    .help(Text(.PublicationPolicy.publicationResetFilterHelp))
            }
            if identities.isEmpty {
                Text(.PublicationPolicy.publicationUnrestricted).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(identities) { identity in
                HStack(spacing: 6) {
                    Text(verbatim: identity.label).lineLimit(1)
                    Text(verbatim: identity.host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button { identities.removeAll { $0.id == identity.id } } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text(.PublicationPolicy.publicationRemove(identity.label)))
                }
            }
            HStack {
                TextField(text: $input, prompt: Text(kind == .repository
                    ? .PublicationPolicy.publicationRepositoryPlaceholder : .PublicationPolicy.publicationUserPlaceholder)) {
                    EmptyView()
                }
                .labelsHidden().accessibilityLabel(Text(title))
                .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                .onSubmit { resolve() }
                Button(action: resolve) { Text(.PublicationPolicy.publicationAdd) }
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isResolving
                              || glab.resolvedHost == nil || glab.currentUsername == nil)
                if isResolving { ProgressView().controlSize(.small) }
            }
            if hasError { Text(.PublicationPolicy.publicationLookupFailed).font(.caption).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: glab.resolvedHost) { _, _ in clearLookup() }
        .onChange(of: glab.currentUsername) { _, _ in clearLookup() }
        .onDisappear { clearLookup() }
    }

    private func clearLookup() { resolutionID = nil; isResolving = false; hasError = false }

    private func resolve() {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !isResolving, let host = glab.resolvedHost,
              let username = glab.currentUsername else { return }
        let current = UUID()
        resolutionID = current; isResolving = true; hasError = false
        Task {
            defer { if resolutionID == current { isResolving = false } }
            do {
                _ = try await glab.fetchAuthenticatedUser(host: host, expectedUsername: username)
                let identity: PublicationIdentity
                if kind == .repository {
                    let id = try await glab.resolveAutomationProject(path: value, host: host)
                    identity = .init(host: host, entityID: id, label: value)
                } else {
                    identity = try await glab.resolvePublicationUser(username: value, host: host)
                }
                guard !Task.isCancelled, resolutionID == current,
                      glab.resolvedHost == host, glab.currentUsername == username else { return }
                if !identities.contains(where: { $0.id == identity.id }) { identities.append(identity) }
                if input.trimmingCharacters(in: .whitespacesAndNewlines) == value { input = "" }
            } catch {
                guard resolutionID == current, glab.resolvedHost == host, glab.currentUsername == username else { return }
                hasError = true
            }
        }
    }
}
