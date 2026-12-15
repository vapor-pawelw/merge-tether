import SwiftUI

/// A change stays local to the wizard or Settings until the user accepts it.
/// A re-login must never transfer an unfinished selection to another account.
@MainActor
struct BoardSourcesDraft {
    private var edits: [BoardSourceAccount: BoardSources] = [:]
    private(set) var failed = false

    func value(for account: BoardSourceAccount, settings: SettingsManager) -> BoardSources {
        edits[account] ?? settings.boardSources(for: account)
    }

    mutating func set(_ sources: BoardSources, for account: BoardSourceAccount) {
        edits[account] = sources
        failed = false
    }

    func hasSelection(in monitor: TodoMonitorService) -> Bool {
        monitor.enabledServices.compactMap(\.glab.boardAccount).contains { account in
            !value(for: account, settings: monitor.settings).filter(for: account.username).isEmpty
        }
    }

    func hasChanges(in monitor: TodoMonitorService) -> Bool {
        !changes(in: monitor).isEmpty
    }

    private func changes(in monitor: TodoMonitorService) -> [BoardSourceAccount: BoardSources] {
        let accounts = Set(monitor.enabledServices.compactMap(\.glab.boardAccount))
        return edits.filter { accounts.contains($0.key) && monitor.settings.boardSources(for: $0.key) != $0.value }
    }

    @discardableResult
    mutating func apply(to monitor: TodoMonitorService) -> Bool {
        let pending = changes(in: monitor)
        guard pending.isEmpty || monitor.connections?.applyBoardSources(pending) == true else {
            failed = true
            return false
        }
        self = BoardSourcesDraft()
        return true
    }
}

/// The two providers share one confirmation, including when one is intentionally left empty.
struct BoardSourcesPicker: View {
    let monitor: TodoMonitorService
    @Binding var draft: BoardSourcesDraft
    var onboarding = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(monitor.enabledServices, id: \.provider) { owner in
                if owner.signedIn, let account = owner.glab.boardAccount {
                    BoardAccountSources(monitor: owner, account: account, draft: $draft)
                        .id(account)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, onboarding ? 12 : 4)
                        .padding(.vertical, onboarding ? 12 : 6)
                        .background(.quaternary.opacity(onboarding ? 0.5 : 0), in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }
}

private struct BoardAccountSources: View {
    let monitor: TodoMonitorService
    let account: BoardSourceAccount
    @Binding var draft: BoardSourcesDraft

    @State private var groups: [String] = []
    @State private var loading = true
    @State private var loadFailed = false
    @State private var refresh = 0

    private var selection: BoardSources { draft.value(for: account, settings: monitor.settings) }

    /// Keep saved entries removable even if access has changed or a page failed.
    private var rows: [String] {
        let known = Set(groups.map { $0.lowercased() })
        return groups + selection.groups.subtracting(known).sorted()
    }

    private func binding(_ read: @escaping (BoardSources) -> Bool,
                         _ update: @escaping (inout BoardSources, Bool) -> Void) -> Binding<Bool> {
        Binding(get: { read(selection) }, set: { enabled in
            var value = selection
            update(&value, enabled)
            draft.set(value, for: account)
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(verbatim: account.provider.name).fontWeight(.semibold)
                Text(verbatim: account.host).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(account.host)
                Spacer()
                if loading {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(Text(.Settings.settingsSourcesLoading))
                } else {
                    Button { refresh += 1 } label: {
                        Label(.Settings.settingsSourcesReload, systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help(Text(.Settings.settingsSourcesReload))
                }
            }
            Toggle(isOn: binding({ $0 == .all }, { $0 = $1 ? .all : .none })) {
                Text(.Settings.settingsSourcesAll)
            }
            .help(Text(.Settings.settingsSourcesAllHelp))
            .accessibilityIdentifier("sources.\(account.provider.rawValue).all")
            Toggle(isOn: binding(\.personal, { $0.setPersonal($1) })) {
                Text(.Settings.settingsSourcesPersonal(account.username))
            }
            .accessibilityIdentifier("sources.\(account.provider.rawValue).personal")
            if !rows.isEmpty {
                Text(account.provider == .gitHub ? .Settings.settingsSourcesOrganizations : .Settings.settingsSourcesGroups)
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                ForEach(rows, id: \.self) { group in
                    Toggle(isOn: binding({ $0.groups.contains(group.lowercased()) }, { $0.setGroup(group, isOn: $1) })) {
                        Text(verbatim: group)
                    }
                    .accessibilityIdentifier("sources.\(account.provider.rawValue).group.\(group)")
                }
            }
            if loadFailed {
                VStack(alignment: .leading, spacing: 4) {
                    Label(.Settings.settingsSourcesLoadFailed, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary)
                    Button(.Settings.settingsIntegrationRecheck) { refresh += 1 }.buttonStyle(.link)
                }
            } else if !loading && rows.isEmpty {
                Text(account.provider == .gitHub ? .Settings.settingsSourcesNoOrganizations : .Settings.settingsSourcesNoGroups)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: refresh) {
            loading = true
            loadFailed = false
            do {
                let fetched = try await monitor.glab.boardGroups(for: account)
                guard !Task.isCancelled else { return }
                groups = fetched
            } catch {
                guard !Task.isCancelled else { return }
                loadFailed = true
            }
            loading = false
        }
    }
}

struct BoardSourcesStep: View {
    let monitor: TodoMonitorService
    @Binding var draft: BoardSourcesDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(.Settings.settingsSourcesChoose).font(.title3.weight(.semibold))
            Text(.Settings.settingsSourcesSetup).font(.callout).foregroundStyle(.secondary)
            ScrollView {
                BoardSourcesPicker(monitor: monitor, draft: $draft, onboarding: true)
                    .padding(.trailing, 10)
            }
            if draft.failed {
                Text(.Settings.settingsSourcesSaveFailed).foregroundStyle(.red)
            }
        }
    }
}
