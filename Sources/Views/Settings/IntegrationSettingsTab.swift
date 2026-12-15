import SwiftUI

struct IntegrationSettingsTab: View {
    let monitor: TodoMonitorService
    @State private var gitHub: GitHubHostSelection
    @State private var sources = BoardSourcesDraft()

    init(monitor: TodoMonitorService) {
        self.monitor = monitor
        _gitHub = State(initialValue: GitHubHostSelection(savedHost: monitor.settings.gitHubHost))
    }

    var body: some View {
        Form {
            if monitor.enabledServices.contains(where: \.signedIn) {
                Section {
                    BoardSourcesPicker(monitor: monitor, draft: $sources)
                } header: {
                    Text(.Settings.settingsSourcesTitle)
                } footer: {
                    Text(.Settings.settingsServicesAutomation)
                }
            }
            ForEach(monitor.connections?.all ?? [monitor], id: \.provider) { owner in
                Section {
                    CodeHostConfiguration(monitor: owner, gitHub: $gitHub)
                } header: {
                    Text(verbatim: owner.provider.name)
                } footer: {
                    Text(owner.provider == .gitHub ? gitHub.hint : .Settings.settingsIntegrationFooter)
                }
            }

            Section {
                Picker(selection: Binding(
                    get: { monitor.settings.refreshInterval },
                    set: { interval in
                        monitor.settings.refreshInterval = interval
                        monitor.settings.save()
                        monitor.enabledServices.forEach { $0.restartTimer() }
                    }
                )) {
                    ForEach(RefreshInterval.allCases) { interval in
                        Text(interval.displayLabel).tag(interval)
                    }
                } label: { Text(.Settings.settingsGeneralRefreshPicker) }
            } header: { Text(.Settings.settingsGeneralRefreshSection) }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if monitor.enabledServices.contains(where: \.signedIn) {
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 12) {
                        if sources.failed {
                            Text(.Settings.settingsSourcesSaveFailed).foregroundStyle(.red)
                        } else {
                            Text(sources.hasSelection(in: monitor) ? .Settings.settingsSourcesHint : .Settings.settingsSourcesPaused)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Button(.Settings.settingsSourcesApply) { sources.apply(to: monitor) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!sources.hasChanges(in: monitor))
                            .accessibilityIdentifier("sources.apply")
                    }
                    .font(.callout)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
                .background(.bar)
            }
        }
        .onChange(of: monitor.settings.gitHubHost) { _, host in gitHub = GitHubHostSelection(savedHost: host) }
    }
}

/// Only the applied host is persisted. An unchecked box always uses github.com,
/// even if an unfinished Enterprise domain is still in the field.
struct GitHubHostSelection {
    var usesEnterprise: Bool
    var domain: String

    init(savedHost: String) {
        let host = CodeHost.gitHubHostname(savedHost) ?? CodeHost.defaultGitHubHost
        usesEnterprise = host != CodeHost.defaultGitHubHost
        domain = usesEnterprise ? host : ""
    }

    var hostname: String? {
        guard usesEnterprise else { return CodeHost.defaultGitHubHost }
        guard let host = CodeHost.gitHubHostname(domain), host != CodeHost.defaultGitHubHost else { return nil }
        return host
    }

    var hint: LocalizedStringResource {
        usesEnterprise ? .Settings.settingsServicesHostHint : .Settings.settingsServicesDefaultHostHint
    }
}

/// A host change is explicit. Never authenticate a hostname while the user is still editing it.
struct CodeHostConfiguration: View {
    let monitor: TodoMonitorService
    @Binding var gitHub: GitHubHostSelection
    var compact = false
    @State private var changing = false

    private var service: CodeHost { monitor.provider }
    private var enabled: Bool { monitor.settings.isEnabled(service) }
    private var selectedHost: String? { gitHub.hostname.flatMap(monitor.settings.validGitHubHost) }
    private var invalid: Bool { service == .gitHub && selectedHost == nil }
    private var pendingHost: Bool { service == .gitHub && enabled && selectedHost != monitor.settings.gitHubHost }

    var body: some View {
        if let connections = monitor.connections {
            if compact {
                HStack {
                    connectionSwitch(connections)
                    Spacer()
                    installation
                }
            } else {
                connectionSwitch(connections)
            }
            if service == .gitHub {
                hostPicker(connections)
            }
        }

        if !compact || monitor.connections == nil { installation }
        if enabled {
            if monitor.glab.executableURL == nil && !monitor.isCheckingConnection {
                CommandBox(command: "brew install \(service.executable)")
                if let url = URL(string: service == .gitHub ? "https://cli.github.com/" : "https://gitlab.com/gitlab-org/cli/-/releases") {
                    Link(destination: url) { Text(.Settings.settingsServicesDownload(service.executable)) }
                }
            }
            if !pendingHost && (monitor.glab.executableURL != nil || !monitor.isCheckingConnection) {
                ServiceAuthentication(monitor: monitor, layout: compact ? .selection : .settings)
            }
        }
    }

    private func connectionSwitch(_ connections: CodeHostConnections) -> some View {
        Toggle(isOn: Binding(get: { enabled }, set: { connect in
            change(connections, enabled: connect)
        })) {
            Text(.Settings.settingsServicesConnect(service.name))
        }
        .disabled(changing || (!enabled && invalid))
        .accessibilityIdentifier("service.connect.\(service.rawValue)")
    }

    @ViewBuilder private var installation: some View {
        if enabled {
            CLIStatus(service: service, path: monitor.glab.executableURL, compact: compact,
                      searching: monitor.isCheckingConnection && monitor.glab.executableURL == nil)
        } else {
            AvailableCLI(monitor: monitor, compact: compact)
        }
    }

    private func hostPicker(_ connections: CodeHostConnections) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $gitHub.usesEnterprise) { Text(.Settings.settingsServicesEnterprise) }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("service.gitHub.enterprise")
            if gitHub.usesEnterprise || pendingHost {
                HStack {
                    if gitHub.usesEnterprise {
                        TextField(text: $gitHub.domain) { Text(.Settings.settingsServicesHost) }
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("service.gitHub.domain")
                    }
                    if pendingHost {
                        Button {
                            change(connections, enabled: true)
                        } label: {
                            Text(gitHub.usesEnterprise ? .Settings.settingsServicesSwitch : .Settings.settingsServicesSwitchDefault)
                        }
                        .disabled(invalid)
                    }
                }
            }
            if invalid && (!gitHub.usesEnterprise || !gitHub.domain.isEmpty) {
                Text(.Settings.settingsServicesInvalid).font(.caption).foregroundStyle(.orange)
            }
        }
        .disabled(changing)
    }

    private func change(_ connections: CodeHostConnections, enabled: Bool) {
        guard !changing, !enabled || !invalid else { return }
        let host = service == .gitHub && enabled ? selectedHost : nil
        let revision = connections.setupRevision
        changing = true
        Task {
            defer { changing = false }
            guard connections.setupRevision == revision else { return }
            await connections.setEnabled(enabled, for: service, hostname: host)
        }
    }
}

/// File discovery is independent of the account session. Looking at a disabled
/// connection must never run its CLI, change settings or start background work.
private struct AvailableCLI: View {
    let monitor: TodoMonitorService
    let compact: Bool
    @State private var path: URL?
    @State private var searching = true
    @State private var request = 0

    var body: some View {
        HStack {
            CLIStatus(service: monitor.provider, path: path, compact: compact, searching: searching)
            if !compact { Spacer() }
            Button {
                request += 1
            } label: {
                Label(.Settings.settingsIntegrationRecheck, systemImage: "arrow.clockwise")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help(Text(.Settings.settingsIntegrationRecheck))
            .disabled(searching)
        }
        .task(id: request) {
            searching = true
            let file = await OnboardingDetector.findExecutable(for: monitor.provider,
                preferred: monitor.settings.executable(for: monitor.provider))
            guard !Task.isCancelled else { return }
            path = file
            searching = false
        }
    }
}

private struct CLIStatus: View {
    let service: CodeHost
    let path: URL?
    let compact: Bool
    let searching: Bool

    var body: some View {
        HStack(spacing: 8) {
            if searching {
                ProgressView().controlSize(.small)
                Text(.Settings.settingsServicesSearching(service.executable)).foregroundStyle(.secondary)
            } else if let path {
                Label {
                    Text(.Settings.settingsServicesDetected(service.executable))
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                .help(path.path)
                if !compact {
                    Text(verbatim: path.path)
                        .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle).help(path.path)
                }
            } else {
                Label {
                    Text(.Settings.settingsServicesMissing(service.executable))
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
        }
        .accessibilityIdentifier("service.installation.\(service.rawValue)")
    }
}
