import SwiftUI

enum AutomationPublicationChoice: Hashable { case disabled, drafts, all, matching }

extension AutomationSettings {
    /// AI-only replies and other filters share one editor. Keep the saved conditions
    /// when choosing drafts or all, including the implicit AI condition of older profiles.
    var publicationChoice: AutomationPublicationChoice {
        get {
            switch publicationMode {
            case .disabled: .disabled
            case .manual: .drafts
            case .aiReplies, .filtered: .matching
            case .all: .all
            }
        }
        set {
            guard newValue != publicationChoice else { return }
            if publicationMode == .aiReplies { publicationRestrictions.requireAI = true }
            if newValue == .matching || newValue == .all { configurePublicationRulesIndependently() }
            switch newValue {
            case .disabled: publicationMode = .disabled
            case .drafts: publicationMode = .manual
            case .matching: publicationMode = publicationRestrictions.requireAI ? .aiReplies : .filtered
            case .all: publicationMode = .all
            }
        }
    }
}

struct PublicationAccountEdits {
    typealias ID = ReviewParticipationPreferences.AIReplyTrust.ID
    var removed: Set<ID> = []
    var unmarkedBots: Set<ID> = []
    var isEmpty: Bool { removed.isEmpty && unmarkedBots.isEmpty }

    mutating func setBot(_ enabled: Bool, for rule: inout PublicationAccountRule, imported: Bool) {
        let id = ID(host: rule.identity.host, accountID: rule.accountID, authorID: rule.identity.entityID)
        if imported && !enabled { unmarkedBots.insert(id) }
        else { unmarkedBots.remove(id) }
        rule.isBot = enabled && !imported
    }
}

private extension PublicationAccountDefaults.Action {
    var title: LocalizedStringResource {
        switch self {
        case .disabled: .PublicationPolicy.publicationDisabled
        case .draft: .PublicationPolicy.publicationAccountDraft
        case .aiLooking: .PublicationPolicy.publicationAccountAIOnly
        case .publish: .AutomationProfiles.allEligible
        }
    }

    var inheritedTitle: LocalizedStringResource {
        .PublicationPolicy.publicationAccountDefault(String(localized: title))
    }
}

/// Draft settings only. Applying the enclosing Settings form persists the change.
struct PublicationRestrictionsSettingsView: View {
    @Binding var automation: AutomationSettings
    let globallyPaused: Bool
    @Binding var accountEdits: PublicationAccountEdits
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
        if updated.publicationRestrictions.publishWithinFilters == nil {
            updated.publicationRestrictions.publishWithinFilters = restrictions.publishesWithinFilters
                && !requiresAI && !restrictions.allowBotReplies
        }
        if updated.publicationMode == .manual { updated.publicationMode = .filtered }
        automation = updated
    }

    var replyDefaults: some View {
        Group {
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
        }
    }

    var body: some View {
        Group {
            Section {
                PublicationAccountsSettings(automation: automation, rules: filters.accountRules, edits: $accountEdits,
                    glab: glab, settings: settings)
            } header: {
                Text(.PublicationPolicy.publicationAccounts)
            } footer: {
                Text(.PublicationPolicy.publicationAccountsHelp)
            }
            Section {
                identityFilters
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
            } footer: {
                if !automation.automaticPublicationPolicy.hasAutomaticPublication {
                    Text(.AutomationProfiles.chooseACondition)
                }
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
                if restrictions.hasIdentityConditions, !requiresAI, !restrictions.allowBotReplies {
                    Toggle(isOn: Binding(get: { restrictions.publishesWithinFilters }, set: { enabled in
                        filters.wrappedValue.publishWithinFilters = enabled
                    })) {
                        Text(.PublicationPolicy.publicationAllWithinFilters)
                    }
                    .toggleStyle(.checkbox)
                }
                Button {
                    editConditions {
                        let rules = $0.publicationRestrictions.accountRules
                        $0.resetPublicationRestrictions()
                        $0.publicationRestrictions.accountRules = rules
                        $0.publicationFiltersChanged()
                    }
                } label: { Text(.PublicationPolicy.publicationResetFilters) }
                    .disabled(!restrictions.hasIdentityConditions && requiresAI == defaults.requireAI
                        && restrictions.allowBotReplies == defaults.allowBotReplies)
                Text(.PublicationPolicy.publicationAdvancedHelp).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Text(.PublicationPolicy.publicationAdvanced)
                Spacer()
                Text(restrictions.hasIdentityConditions ? .AutomationProfiles.eventFiltersSet
                    : .PublicationPolicy.publicationUnrestrictedShort)
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

private struct PublicationAccountsSettings: View {
    let automation: AutomationSettings
    @Binding var rules: [PublicationAccountRule]
    @Binding var edits: PublicationAccountEdits
    let glab: GlabService
    let settings: SettingsManager
    @State private var user: GitLabAuthenticatedUser?
    @State private var loadedRevision: UInt64?

    private var account: GitLabAuthenticatedUser? {
        loadedRevision == glab.accountRevision ? user : nil
    }

    private var accounts: [PublicationIdentity] {
        guard loadedRevision == glab.accountRevision, let user, let host = glab.resolvedHost else { return [] }
        let preferences = settings.reviewParticipationPreferences
        var identities: [Int: PublicationIdentity] = [:]
        for record in preferences.aiReplyTrustRecords
            where record.id.host == host && record.id.accountID == user.id && record.choice != nil && !edits.removed.contains(record.id) {
            identities[record.id.authorID] = .init(host: host, entityID: record.id.authorID, label: record.label)
        }
        for entry in preferences.localAutomationAuthors where entry.host == host && entry.username == user.username && entry.accountUserID == nil {
            let id = ReviewParticipationPreferences.AIReplyTrust.ID(host: host, accountID: user.id, authorID: entry.reviewerID)
            guard !edits.removed.contains(id) else { continue }
            identities[entry.reviewerID] = .init(host: host, entityID: entry.reviewerID, label: entry.label)
        }
        for rule in rules where rule.belongs(to: user.id, host: host) {
            identities[rule.identity.entityID] = rule.identity
        }
        return identities.values.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    var body: some View {
        Group {
            if let account {
                ForEach(accounts) { identity in
                    accountRow(identity, account: account)
                }
            }
            PublicationIdentityInput(title: .PublicationPolicy.publicationAccounts, kind: .user, glab: glab) { identity, user in
                guard identity.entityID != user.id else { return false }
                if !rules.contains(where: { $0.identity.id == identity.id && $0.accountID == user.id }) {
                    rules.append(.init(accountID: user.id, identity: identity))
                }
                return true
            }
        }
        .task(id: glab.accountRevision) {
            user = nil
            loadedRevision = nil
            let revision = glab.accountRevision
            guard let host = glab.resolvedHost, let username = glab.currentUsername,
                  let current = try? await glab.fetchAuthenticatedUser(host: host, expectedUsername: username),
                  !Task.isCancelled, glab.accountRevision == revision else { return }
            user = current
            loadedRevision = revision
        }
    }

    private func accountRow(_ identity: PublicationIdentity, account: GitLabAuthenticatedUser) -> some View {
        let rule = ruleBinding(for: identity, accountID: account.id)
        let ruleID = rule.wrappedValue.id
        let legacyID = ReviewParticipationPreferences.AIReplyTrust.ID(host: identity.host, accountID: account.id, authorID: identity.entityID)
        let hasRemovedImports = edits.removed.contains(legacyID)
        let importedBot = !hasRemovedImports && settings.reviewParticipationPreferences.isDeclaredAutomation(
            host: identity.host, username: account.username, userID: identity.entityID)
        let isBot = (importedBot && !edits.unmarkedBots.contains(legacyID)) || rule.wrappedValue.isBot
        let legacyChoice = hasRemovedImports ? nil : settings.reviewParticipationPreferences.authorChoice(
            host: identity.host, accountID: account.id, authorID: identity.entityID)
        let defaults = automation.publicationDefaults(for: identity, isBot: isBot, alwaysAsk: legacyChoice == .alwaysAsk)
        let handle = identity.label.hasPrefix("@") || identity.label.hasPrefix("#") ? identity.label : "@\(identity.label)"
        return DisclosureGroup {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: Binding(get: { isBot }, set: { enabled in
                    guard self.account?.id == account.id, glab.resolvedHost == identity.host else { return }
                    var updated = rule.wrappedValue
                    edits.setBot(enabled, for: &updated, imported: importedBot)
                    rule.wrappedValue = updated
                })) {
                    Text(.PublicationPolicy.publicationAccountBot)
                }
                .toggleStyle(.checkbox)
                .help(Text(.PublicationPolicy.publicationAccountBotHelp))
                if !isBot {
                    Picker(selection: rule.reviewFindings) {
                        Text(defaults.findings.inheritedTitle).tag(MRAutomationPreference.default)
                        Text(.PublicationPolicy.publicationAccountDraft).tag(MRAutomationPreference.off)
                        Text(.AutomationProfiles.allEligible).tag(MRAutomationPreference.on)
                    } label: { Text(.PublicationPolicy.publicationAccountReviewFindings) }
                }
                Picker(selection: rule.replies) {
                    Text(defaults.replies.inheritedTitle).tag(PublicationAccountRule.ReplyMode.default)
                    Text(.PublicationPolicy.publicationAccountDraft).tag(PublicationAccountRule.ReplyMode.privateDrafts)
                    Text(.PublicationPolicy.publicationAccountAIOnly).tag(PublicationAccountRule.ReplyMode.aiLooking)
                    Text(.AutomationProfiles.allEligible).tag(PublicationAccountRule.ReplyMode.always)
                } label: { Text(.PublicationPolicy.publicationAccountReplies) }
            }
            .padding(.top, 8)
        } label: {
            HStack {
                Text(verbatim: handle)
                Spacer()
                if isBot { Text(.PublicationPolicy.publicationAccountBot).foregroundStyle(.secondary).padding(.trailing, 8) }
            }
        }
        .disclosureGroupStyle(SettingsDisclosureStyle {
            Button {
                guard self.account?.id == account.id, glab.resolvedHost == identity.host else { return }
                if importedBot || legacyChoice != nil { edits.removed.insert(legacyID) }
                edits.unmarkedBots.remove(legacyID)
                if rules.contains(where: { $0.id == ruleID }) { rules.removeAll { $0.id == ruleID } }
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(.PublicationPolicy.publicationRemove(handle)))
            .help(Text(.PublicationPolicy.publicationRemove(handle)))
        })
    }

    private func ruleBinding(for identity: PublicationIdentity, accountID: Int) -> Binding<PublicationAccountRule> {
        let fallback = PublicationAccountRule(accountID: accountID, identity: identity)
        return Binding {
            rules.first { $0.id == fallback.id } ?? fallback
        } set: { updated in
            guard account?.id == accountID, glab.resolvedHost == identity.host else { return }
            if let index = rules.firstIndex(where: { $0.id == fallback.id }) {
                rules[index] = updated
            } else {
                rules.append(updated)
            }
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
    @Binding var identities: [PublicationIdentity]
    let title: LocalizedStringResource
    let kind: PublicationIdentityInput.Kind
    let glab: GlabService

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
            PublicationIdentityInput(title: title, kind: kind, glab: glab) { identity, _ in
                if !identities.contains(where: { $0.id == identity.id }) { identities.append(identity) }
                return true
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PublicationIdentityInput: View {
    enum Kind { case repository, user }
    let title: LocalizedStringResource
    let kind: Kind
    let glab: GlabService
    let add: (PublicationIdentity, GitLabAuthenticatedUser) -> Bool
    @State private var input = ""
    @State private var isResolving = false
    @State private var hasError = false
    @State private var resolutionID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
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
        .onChange(of: glab.accountRevision) { _, _ in clearLookup() }
        .onDisappear { clearLookup() }
    }

    private func clearLookup() { resolutionID = nil; isResolving = false; hasError = false }

    private func resolve() {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !isResolving, let host = glab.resolvedHost,
              let username = glab.currentUsername else { return }
        let current = UUID()
        let revision = glab.accountRevision
        resolutionID = current; isResolving = true; hasError = false
        Task {
            defer { if resolutionID == current { isResolving = false } }
            do {
                let user = try await glab.fetchAuthenticatedUser(host: host, expectedUsername: username)
                let identity: PublicationIdentity
                if kind == .repository {
                    let id = try await glab.resolveAutomationProject(path: value, host: host)
                    identity = .init(host: host, entityID: id, label: value)
                } else {
                    identity = try await glab.resolvePublicationUser(username: value, host: host)
                }
                guard !Task.isCancelled, resolutionID == current,
                      glab.accountRevision == revision, glab.resolvedHost == host, glab.currentUsername == username else { return }
                guard add(identity, user) else { hasError = true; return }
                if input.trimmingCharacters(in: .whitespacesAndNewlines) == value { input = "" }
            } catch {
                guard resolutionID == current, glab.resolvedHost == host, glab.currentUsername == username else { return }
                hasError = true
            }
        }
    }
}
