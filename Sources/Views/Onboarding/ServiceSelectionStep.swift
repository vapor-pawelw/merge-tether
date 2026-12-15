import SwiftUI

struct ServiceSelectionStep: View {
    let monitor: TodoMonitorService
    @Binding var hostname: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(.Settings.settingsServicesChoice).font(.title3.weight(.semibold))
                Text(.Settings.settingsServicesCli).foregroundStyle(.secondary)
                Text(.Settings.settingsServicesSkipChoice).font(.callout).foregroundStyle(.secondary)
                ForEach(monitor.connections?.all ?? [monitor], id: \.provider) { service in
                    Divider()
                    CodeHostConfiguration(monitor: service, hostname: $hostname, installOnly: true)
                        .toggleStyle(.switch)
                    if service.provider == .gitHub {
                        Text(.Settings.settingsServicesHostHint).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(.Settings.settingsServicesAutomation).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 10)
        }
    }
}
