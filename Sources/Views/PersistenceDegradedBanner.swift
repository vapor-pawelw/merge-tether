import SwiftUI

/// A storage outage blocks both editors. A journal hold only pauses automatic work.
struct SettingsPersistenceNotice: View {
    let settings: SettingsManager
    var revert: (() -> Void)? = nil
    @State private var isExpanded = false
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
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                DisclosureGroup(isExpanded: $isExpanded) {
                    Text(details)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 36)
                        .padding(.top, 4)
                } label: {
                    Label {
                        Text(title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    if let revert {
                        Button(action: revert) { Text(.AutomationProfiles.revert) }
                    }
                    if settings.configurationSaveBlock == .synchronization {
                        Button {
                            let saved = settings.persistenceStore.recheckSynchronization()
                            recheckSucceeded = saved
                            isExpanded = !saved
                        } label: { Text(.Settings.settingsPersistenceCheck) }
                        .help(Text(.Settings.settingsPersistenceCheckHelp))
                    }
                }
                .fixedSize()
            }
            .padding(.horizontal, 22).padding(.vertical, 10)
            .background(Color.orange.opacity(0.1))
            .onChange(of: settings.configurationSaveBlock) { _, block in
                if block != nil { recheckSucceeded = nil }
            }
        }
    }

    private var details: LocalizedStringResource {
        switch settings.configurationSaveBlock {
        case .synchronization:
            recheckSucceeded == false ? .Settings.settingsPersistenceCheckFailed : .Settings.settingsPersistenceCheckHelp
        case .unreadableSettings:
            .Settings.settingsPersistenceUnreadableHelp
        case nil:
            .Settings.settingsPersistencePausedHelp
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
