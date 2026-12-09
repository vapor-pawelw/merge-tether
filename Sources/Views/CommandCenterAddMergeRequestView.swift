import SwiftUI

struct CommandCenterAddMergeRequestView: View {
    let monitor: TodoMonitorService
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var selectedProjectID: Int?
    @State private var lookup: Task<Void, Never>?
    @State private var confirmation: TodoMonitorService.ReviewerAssignmentConfirmation?
    @State private var isAssigning = false
    @State private var addError: LocalizedStringResource?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(.CommandCenter.commandCenterAdd).font(.title2.weight(.semibold))
            if let confirmation {
                Text(verbatim: confirmation.request.title).font(.headline)
                Text(.CommandCenter.commandCenterAddReviewerConfirmation).foregroundStyle(.secondary)
            } else {
                addressFields
            }
            if let addError { Text(addError).font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button(role: .cancel) {
                    lookup?.cancel()
                    dismiss()
                } label: { Text(.Menu.menuScopeCancel) }
                    .keyboardShortcut(.cancelAction).disabled(isAssigning)
                if let confirmation {
                    Button { confirmAssignment(confirmation) } label: {
                        if isAssigning {
                            progress(.CommandCenter.commandCenterAddReviewerAssigning)
                        } else {
                            Text(.CommandCenter.commandCenterAddReviewerConfirm)
                        }
                    }
                    .disabled(isAssigning)
                } else {
                    Button(action: checkAndAdd) {
                        if lookup != nil {
                            progress(.CommandCenter.commandCenterAddChecking)
                        } else {
                            Text(.Menu.menuScopeAddConfirm)
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(lookup != nil || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || (usesNumericAddress && selectedProjectID == nil))
                }
            }
        }
        .padding(24).frame(width: 480)
        .interactiveDismissDisabled(isAssigning)
        .onAppear { if repositories.count == 1 { selectedProjectID = repositories.first?.id } }
        .onDisappear { lookup?.cancel() }
        .onChange(of: address) { _, _ in addError = nil }
        .onChange(of: selectedProjectID) { _, _ in addError = nil }
    }

    private var addressFields: some View {
        Group {
            Text(.CommandCenter.commandCenterAddDescription).foregroundStyle(.secondary)
            TextField(text: $address) { Text(.Menu.menuMrAddress) }
                .textFieldStyle(.roundedBorder)
            if usesNumericAddress {
                Picker(selection: $selectedProjectID) {
                    Text(.Menu.menuMrNoRepository).tag(Int?.none)
                    ForEach(repositories) { repository in
                        Text(verbatim: repository.name).tag(Optional(repository.id))
                    }
                } label: { Text(.Menu.menuMrRepository) }
            }
        }
        .disabled(lookup != nil)
    }

    private func progress(_ title: LocalizedStringResource) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(title)
        }
    }

    private func checkAndAdd() {
        let input = address
        let projectID = usesNumericAddress ? selectedProjectID : nil
        addError = nil
        lookup = Task {
            defer { lookup = nil }
            do {
                _ = try await monitor.addManagedMergeRequest(from: input, projectID: projectID)
                dismiss()
            } catch let needed as TodoMonitorService.ReviewerAssignmentConfirmation {
                if !Task.isCancelled { confirmation = needed }
            } catch {
                if !Task.isCancelled { showError(error, fallback: .Menu.menuMrAddFailed) }
            }
        }
    }

    private func confirmAssignment(_ confirmation: TodoMonitorService.ReviewerAssignmentConfirmation) {
        addError = nil
        isAssigning = true
        Task {
            defer { isAssigning = false }
            do {
                _ = try await monitor.assignSelfAndAddMergeRequest(confirmation)
                dismiss()
            } catch {
                if error is MergeRequestFinishedState || error is CancellationError {
                    self.confirmation = nil
                }
                showError(error, fallback: .CommandCenter.commandCenterAddReviewerFailed)
            }
        }
    }

    private func showError(_ error: Error, fallback: LocalizedStringResource) {
        if let finished = error as? MergeRequestFinishedState {
            addError = finished == .merged ? .Menu.menuMrAddMerged : .Menu.menuMrAddClosed
        } else if let gitLabError = error as? GlabError, gitLabError == .timedOut {
            addError = .GitLabConnection.timeoutTitle
        } else {
            addError = fallback
        }
    }

    private var usesNumericAddress: Bool {
        let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = input.hasPrefix("!") ? String(input.dropFirst()) : input
        return !digits.isEmpty && digits.allSatisfy(\.isNumber)
    }
    private struct RepositoryChoice: Identifiable {
        let id: Int
        let name: String
    }
    private var repositories: [RepositoryChoice] {
        var names: [Int: String] = [:]
        for item in monitor.attention.currentOpenItems { names[item.id.projectID] = item.url.gitLabProjectPath }
        if let host = monitor.glab.resolvedHost, let username = monitor.glab.currentUsername {
            let scope = monitor.settings.automation.scope
            for target in scope.repositoryOverrides(host: host, username: username) where names[target.projectID] == nil {
                names[target.projectID] = scope.repositoryLabel(for: target)
                    ?? String(localized: .Menu.menuAuthoredProject(target.projectID))
            }
        }
        return names.map { RepositoryChoice(id: $0.key, name: $0.value) }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }
}
