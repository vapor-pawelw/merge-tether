import SwiftUI

/// A storage outage blocks both editors. A journal hold only pauses automatic work.
struct SettingsPersistenceNotice: View {
    let settings: SettingsManager
    var revert: (() -> Void)? = nil
    @State private var recheckSucceeded: Bool?

    private var title: LocalizedStringResource {
        switch settings.configurationSaveBlock {
        case .synchronization: .Settings.settingsPersistenceSyncBlocked
        case .unreadableSettings: .Settings.settingsPersistenceUnreadable
        case nil: recheckSucceeded == true ? .Settings.settingsPersistenceSyncRestored : .AutomationProfiles.dataPause
        }
    }

    var body: some View {
        if !settings.automaticActionsAllowed {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                DisclosureGroup {
                    details
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 36)
                        .padding(.top, 6)
                } label: {
                    Label {
                        Text(title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let revert {
                    Button(action: revert) { Text(.AutomationProfiles.revert) }
                        .fixedSize()
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 10)
            .background(Color.orange.opacity(0.1))
            .onChange(of: settings.configurationSaveBlock) { _, block in
                if block != nil { recheckSucceeded = nil }
            }
        }
    }

    @ViewBuilder
    private var details: some View {
        switch settings.configurationSaveBlock {
        case .synchronization:
            HStack(spacing: 12) {
                Text(recheckSucceeded == false ? .Settings.settingsPersistenceCheckFailed : .Settings.settingsPersistenceCheckHelp)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    recheckSucceeded = settings.persistenceStore.recheckSynchronization()
                } label: { Text(.Settings.settingsAssistantSetupRecheck) }
                .fixedSize()
            }
        case .unreadableSettings:
            Text(.Settings.settingsPersistenceUnreadableHelp)
        case nil:
            Text(.Settings.settingsPersistencePausedHelp)
        }
    }
}

struct PersistenceDegradedBanner: View {
    let settings: SettingsManager

    var body: some View {
        if !settings.automaticActionsAllowed {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(.Settings.settingsPersistencePausedTitle).fontWeight(.semibold)
                    Text(.Settings.settingsPersistencePausedHelp)
                }
            }
            .font(.caption)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }
}
