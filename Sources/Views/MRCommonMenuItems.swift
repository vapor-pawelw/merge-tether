import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct GitLabRefreshButton: View {
    enum Placement { case labeled, header }

    let monitor: TodoMonitorService
    var itemID: MergeRequestAttentionMonitor.Item.ID? = nil
    var placement: Placement = .labeled
    var afterRefresh: @MainActor () async -> Void = {}
    @State private var refreshing = false

    var body: some View {
        Button {
            if itemID != nil, !confirmMRAction(.refreshFromGitLab, title: .MRFreshness.mrFreshnessRefresh) { return }
            refreshing = true
            Task {
                defer { refreshing = false }
                if let itemID { await monitor.refreshFromGitLab(for: itemID) }
                else {
                    monitor.markBoardIssueRefresh()
                    await monitor.forceRefreshFromGitLab()
                }
                await afterRefresh()
            }
        } label: {
            if placement == .header {
                BoardCardActionIcon(systemName: "arrow.clockwise")
                    .opacity(refreshing ? 0 : 1)
                    .overlay { if refreshing { ProgressView().controlSize(.mini) } }
            } else {
                Label { Text(.MRFreshness.mrFreshnessRefresh) } icon: {
                    if refreshing { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "arrow.clockwise") }
                }
            }
        }
        .disabled(refreshing)
        .mrActionHelp(.refreshFromGitLab)
    }
}

/// One set of MR actions for the board card and its Details header.
struct MRCommonMenuItems: View {
    let item: MergeRequestAttentionMonitor.Item
    let monitor: TodoMonitorService
    @Binding var agentContext: MRAgentContextPresentation?
    var boardPin: BoardCardPin? = nil
    var boardGitLabURL: URL? = nil
    var onRemove: (() -> Void)? = nil
    var reviewAssignment: GitLabMergeRequest? = nil
    @State private var startingReview = false
    private var isFinished: Bool { MergeRequestFinishedState(item.mergeRequest) != nil }

    var body: some View {
        let hide = isFinished ? nil : onRemove
        OpenInGitLabMenuLink(url: boardGitLabURL ?? item.url, showsOptionClick: boardGitLabURL != nil)
        CopyMergeRequestLinkButton(url: item.url)
        GitLabRefreshButton(monitor: monitor, itemID: item.id)
        if isFinished {
            Button { monitor.acknowledgeFinishedMergeRequest(item) } label: {
                Label { Text(.MRLifecycle.seen) } icon: { Image(systemName: "checkmark") }
            }
        } else {
            MarkMergeRequestReadyButton(item: item, monitor: monitor)
        }
        Divider()
        if !isFinished, monitor.canRunReview(for: item) {
            Button {
                guard let consent = confirmManualReview(for: item, monitor: monitor) else { return }
                startingReview = true
                Task {
                    defer { startingReview = false }
                    await monitor.runReview(for: item, confirmed: consent)
                }
            } label: {
                MRActionLabel(title: .CommandCenter.commandCenterReviewRun, cta: .runReview)
            }
            .disabled(startingReview || !monitor.canRunReview(for: item))
            .mrActionHelp(.runReview)
            Button {
                guard let consent = confirmManualReview(for: item, monitor: monitor) else { return }
                startingReview = true
                Task {
                    defer { startingReview = false }
                    await monitor.runReview(for: item, fromScratch: true, confirmed: consent, readOnly: true)
                }
            } label: {
                Label { Text(.AssistantJobs.assistantJobsReadOnlyReview) } icon: { Image(systemName: "magnifyingglass") }
            }
            .disabled(startingReview || !monitor.canRunReview(for: item))
        }
        if monitor.agentContextTarget(for: item) != nil {
            MRAgentContextMenuButton { agentContext = .init(item: item, monitor: monitor) }
        }
        AssistantContextMenu(mergeRequestURL: item.url, settings: monitor.settings)
        if let host = item.url.host {
            MRRunFileMenuItems(monitor: monitor, work: .init(host: host, projectID: item.id.projectID, iid: item.id.iid))
        }
        if boardPin != nil || hide != nil {
            Divider()
        }
        if let boardPin {
            BoardPinButton(pin: boardPin, settings: monitor.settings, placement: .menu)
        }
        if let hide {
            Button(role: .destructive) {
                guard confirmMRAction(id: "hideReviewAssignment", title: .Board.boardReviewAssignmentHide,
                    message: String(localized: .Board.boardReviewAssignmentHideExplanation)) else { return }
                hide()
            } label: {
                Label { Text(.Board.boardReviewAssignmentHide) } icon: { Image(systemName: "eye.slash") }
            }
            if let request = reviewAssignment {
                LeaveReviewButton(request: request, monitor: monitor)
            }
        }
    }
}

struct MRRunFileMenuItems: View {
    let monitor: TodoMonitorService
    let work: AssistantAutomationRunner.MergeRequestWork
    var runID: UUID? = nil

    var body: some View {
        if monitor.checkoutJobs(for: work, runID: runID).contains(where: AssistantRunReclamation.hasCheckout) {
            Menu {
                Button(.AssistantJobs.assistantJobsOpenFinder) { openCheckout(inTerminal: false) }
                Button(.AssistantJobs.assistantJobsOpenTerminal) { openCheckout(inTerminal: true) }
            } label: {
                Label(.AssistantJobs.assistantJobsOpenWith, systemImage: "folder")
            }
        }
        if runID == nil {
            ClearAssistantRunFilesMenuItem(monitor: monitor, work: work)
        }
    }

    private func openCheckout(inTerminal: Bool) {
        Task {
            do {
                guard let directory = try await monitor.localCheckout(for: work, runID: runID) else {
                    showRunFilesNotice(.AssistantJobs.assistantJobsCheckoutUnavailable,
                        message: .AssistantJobs.assistantJobsCheckoutUnavailableHelp)
                    return
                }
                let workspace = NSWorkspace.shared
                let application = inTerminal
                    ? workspace.urlForApplication(toOpen: UTType.unixExecutable)
                        ?? workspace.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
                    : workspace.urlForApplication(withBundleIdentifier: "com.apple.finder")
                if let application {
                    _ = try await workspace.open([directory], withApplicationAt: application, configuration: .init())
                } else if inTerminal || !workspace.open(directory) {
                    showRunFilesNotice(.AssistantJobs.assistantJobsCheckoutOpenFailed)
                }
            } catch {
                showRunFilesNotice(.AssistantJobs.assistantJobsCheckoutOpenFailed)
            }
        }
    }
}

struct ClearAssistantRunFilesMenuItem: View {
    let monitor: TodoMonitorService
    var work: AssistantAutomationRunner.MergeRequestWork? = nil
    @State private var clearing = false

    private var title: LocalizedStringResource {
        work == nil ? .AssistantJobs.assistantJobsClearIdleRuns : .AssistantJobs.assistantJobsClearMrRuns
    }

    var body: some View {
        Button(role: .destructive, action: confirmClear) {
            Label(title, systemImage: "trash")
        }
        .disabled(clearing || monitor.clearableRunFiles(for: work).isEmpty)
    }

    private func confirmClear() {
        let files = monitor.clearableRunFiles(for: work)
        guard !clearing, !files.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: title)
        alert.informativeText = String(localized: work == nil
            ? .AssistantJobs.assistantJobsClearIdleRunsHelp : .AssistantJobs.assistantJobsClearMrRunsHelp)
        alert.addButton(withTitle: String(localized: .AssistantJobs.assistantJobsClearRunFilesAccept)).keyEquivalent = ""
        alert.addButton(withTitle: String(localized: .Menu.menuScopeCancel)).keyEquivalent = "\r"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        clearing = true
        Task {
            let count = await monitor.clearRunFiles(files)
            clearing = false
            if count == 0 {
                showRunFilesNotice(.AssistantJobs.assistantJobsNoRunFilesCleared)
            } else if count < files.count {
                showRunFilesNotice(.AssistantJobs.assistantJobsSomeRunFilesCleared)
            }
        }
    }
}

@MainActor
private func showRunFilesNotice(_ title: LocalizedStringResource, message: LocalizedStringResource? = nil) {
    let alert = NSAlert()
    alert.messageText = String(localized: title)
    if let message { alert.informativeText = String(localized: message) }
    alert.addButton(withTitle: String(localized: .DraftMR.ok))
    alert.runModal()
}

struct LeaveReviewButton: View {
    let request: GitLabMergeRequest
    let monitor: TodoMonitorService
    var inline = false
    var confirmationExplanation: LocalizedStringResource = .Board.boardReviewAssignmentLeaveExplanation
    var afterLeaving: @MainActor () async -> Void = {}
    @State private var leaving = false

    var body: some View {
        if monitor.selfReviewerRemoval(for: request) != nil {
            if inline { button.buttonStyle(.plain) }
            else { button }
        }
    }

    private var button: some View {
        Button(role: .destructive, action: leaveReview) {
            if inline {
                MRActionProgressLabel(working: leaving) { Text(.Board.boardReviewAssignmentLeave).lineLimit(1) }
            } else {
                Label { Text(.Board.boardReviewAssignmentLeave) } icon: { Image(systemName: "person.badge.minus") }
            }
        }
        .disabled(leaving)
    }

    private func leaveReview() {
        let revision = monitor.glab.accountRevision
        let reference = "\(request.webURL.gitLabProjectPath) \(request.webURL.requestReference(request.iid))"
        guard confirmMRAction(id: "leaveReview", title: .Board.boardReviewAssignmentLeave,
            message: reference + "\n\n" + String(localized: confirmationExplanation)) else { return }
        leaving = true
        Task {
            defer { leaving = false }
            let status = await monitor.leaveReview(request, accountRevision: revision)
            let message: LocalizedStringResource
            switch status {
            case .completed:
                await afterLeaving()
                return
            case .changed: message = .Board.boardReviewersChanged
            case .uncertain: message = .Board.boardReviewersUncertain
            default: message = .Board.boardReviewersSaveFailed
            }
            let alert = NSAlert()
            alert.messageText = String(localized: .Board.boardReviewAssignmentLeave)
            alert.informativeText = String(localized: message)
            alert.addButton(withTitle: String(localized: .Remote.remoteClose))
            alert.runModal()
        }
    }
}

struct AssistantJobPreflightNotice: View {
    let jobID: UUID
    let monitor: TodoMonitorService

    var body: some View {
        if let notice = monitor.assistantJobActionNotices[jobID] {
            Text(verbatim: notice).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct MRAutomaticRetryNotices: View {
    let messages: [String]

    var body: some View {
        ForEach(messages, id: \.self) { message in
            Label { Text(verbatim: message) } icon: { Image(systemName: "arrow.clockwise.circle") }
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor
func confirmManualReview(for item: MergeRequestAttentionMonitor.Item,
                         monitor: TodoMonitorService) -> TodoMonitorService.ManualReviewConsent? {
    confirmManualReview(for: item.mergeRequest, monitor: monitor)
}

@MainActor
func confirmManualReview(for request: GitLabMergeRequest?, monitor: TodoMonitorService,
                         action: MRActionCTA = .runReview, title: LocalizedStringResource = .CommandCenter.commandCenterReviewRun,
                         variant: String? = nil) -> TodoMonitorService.ManualReviewConsent? {
    guard requireCodingAssistant(monitor) else { return nil }
    let consent = monitor.manualReviewConsent(for: request)
    let variant = [variant, consent.publicationMode.rawValue].compactMap { $0 }.joined(separator: ".")
    return confirmMRAction(action, title: title, variant: variant,
        detail: String(localized: consent.publicationMode.reviewConfirmation)) ? consent : nil
}

@MainActor
func confirmAssistantRetry(_ job: AssistantAutomationRunner.Handoff, for item: MergeRequestAttentionMonitor.Item? = nil,
                           monitor: TodoMonitorService, title: LocalizedStringResource) -> AssistantRetryChoice? {
    let request = item?.mergeRequest ?? monitor.currentRequest(for: job)
    let choice: AssistantRetryChoice
    if let recovery = monitor.recoverySuggestion(for: job) {
        guard let confirmed = confirmAssistantRecovery(recovery, job: job, request: request, settings: monitor.settings) else { return nil }
        choice = confirmed
    } else {
        choice = .standard
    }
    guard requireCodingAssistant(monitor, for: job.key.assistant) else { return nil }
    let variant = job.retryConfirmationVariant
    if case .suggested = choice {
        if job.workflow == .review, confirmManualReview(for: request, monitor: monitor, action: .retryRun,
                                                       title: title, variant: variant) == nil { return nil }
        return choice
    }
    guard let item else { return .standard }
    if job.workflow == .review {
        return confirmManualReview(for: item.mergeRequest, monitor: monitor, action: .retryRun,
            title: title, variant: variant) != nil ? .standard : nil
    }
    return confirmMRAction(.retryRun, title: title, variant: variant) ? .standard : nil
}

enum AssistantRetryChoice {
    case standard
    case suggested(AssistantJobRecovery)

    init?(response: NSApplication.ModalResponse, recovery: AssistantJobRecovery) {
        switch response {
        case .alertFirstButtonReturn: self = .suggested(recovery)
        case .alertThirdButtonReturn: self = .standard
        default: return nil
        }
    }

    var recovery: AssistantJobRecovery? {
        if case .suggested(let recovery) = self { return recovery }
        return nil
    }
}

@MainActor
private func confirmAssistantRecovery(_ recovery: AssistantJobRecovery, job: AssistantAutomationRunner.Handoff,
                                      request: GitLabMergeRequest?, settings: SettingsManager) -> AssistantRetryChoice? {
    let skipsCheckstyle = recovery.action == .skipCheckstyleOnce
    let alert = NSAlert()
    alert.alertStyle = skipsCheckstyle || recovery.risk != nil ? .warning : .informational
    alert.messageText = String(localized: recovery.actionTitle)
    let manual = recovery.action == .manualSteps ? AssistantRecoveryInstructions(recovery: recovery, job: job) : nil
    var paragraphs = [manual?.prerequisite ?? recovery.plan, String(localized: recovery.confirmationEffect)]
    if skipsCheckstyle {
        paragraphs.append(String(localized: .AssistantJobs.assistantJobsRecoveryCheckstyleRisk))
        if job.allowsPush, let branch = request?.sourceBranch {
            paragraphs.append(String(localized: .AssistantJobs.assistantJobsRecoveryPushToBranch(branch)))
        } else if job.allowsPush {
            paragraphs.append(String(localized: .AssistantJobs.assistantJobsRecoveryPush))
        } else {
            paragraphs.append(String(localized: .AssistantJobs.assistantJobsRecoveryLocal))
        }
    }
    if let manual {
        paragraphs.append(String(localized: .AssistantJobs.assistantJobsRecoveryNormalEffect(
            String(localized: .AssistantJobs.assistantJobsRecoveryRetryNormally))))
        let discussion = manual.discussionContext(for: job, recovery: recovery)
        if manual.requestURL != nil || manual.runFilesURL != nil {
            let links = NSHostingView(rootView: HStack(spacing: 8) {
                if let url = manual.runFilesURL {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                        Text(.AssistantJobs.assistantJobsFiles)
                    }
                }
                if let url = manual.requestURL {
                    Button { NSWorkspace.shared.open(url) } label: { Text(.Menu.menuActionOpenInBrowser) }
                }
                if let discussion {
                    Button {
                        let choosingDestination = NSEvent.modifierFlags.contains(.option)
                        NSApp.stopModal(withCode: .abort)
                        Task {
                            await AssistantConversationPresenter.start(discussion, settings: settings,
                                choosingDestination: choosingDestination)
                        }
                    } label: {
                        Text(.AssistantJobs.assistantJobsRecoveryDiscuss)
                    }
                }
            }.fixedSize())
            links.frame.size = links.fittingSize
            alert.accessoryView = links
        }
    }
    if let risk = recovery.risk {
        paragraphs.append(String(localized: .AssistantJobs.assistantJobsRecoveryRisk) + "\n" + risk)
    }
    alert.informativeText = paragraphs.joined(separator: "\n\n")
    alert.addButton(withTitle: String(localized: recovery.acceptTitle)).keyEquivalent = ""
    alert.addButton(withTitle: String(localized: .Menu.menuScopeCancel)).keyEquivalent = "\r"
    alert.addButton(withTitle: String(localized: .AssistantJobs.assistantJobsRecoveryRetryNormally))
    return AssistantRetryChoice(response: alert.runModal(), recovery: recovery)
}

@MainActor
func runConfirmedIntent(_ intent: MRTodoIntent, monitor: TodoMonitorService,
                        title: LocalizedStringResource? = nil) async {
    let title = title ?? BoardMRIntentActions.action(intent.kind)
    let variant = intent.state == .failed ? "retry" : nil
    if intent.kind == .review {
        guard let consent = confirmManualReview(for: monitor.reviewRequest(for: intent), monitor: monitor,
            title: title, variant: variant) else { return }
        await monitor.runMRTodoIntent(id: intent.id, confirmedReview: consent)
    } else {
        let action = MRActionCTA(intent: intent.kind) ?? .refreshFromGitLab
        guard confirmMRAction(action, title: title, variant: variant,
                              monitor: intent.kind == .followUp ? nil : monitor) else { return }
        await monitor.runMRTodoIntent(id: intent.id)
        if intent.kind == .followUp, !monitor.selectedAssistantReady,
           monitor.currentMRTodoIntents.contains(where: { $0.id == intent.id && [.pending, .failed].contains($0.state) }) {
            presentCodingAssistantSetup()
        }
    }
}
