import SwiftUI

struct ServiceSelectionStep: View {
    let monitor: TodoMonitorService
    @Binding var gitHub: GitHubHostSelection

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(.Settings.settingsServicesChoice).font(.title3.weight(.semibold))
                Text(.Settings.settingsServicesSkipChoice).font(.callout).foregroundStyle(.secondary)
                ForEach(monitor.connections?.all ?? [monitor], id: \.provider) { service in
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        CodeHostConfiguration(monitor: service, gitHub: $gitHub, compact: true)
                            .toggleStyle(.switch)
                        if service.provider == .gitHub {
                            Text(gitHub.hint).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Divider()
                Text(.Settings.settingsServicesAutomation).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 10)
        }
    }
}
