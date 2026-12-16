import SwiftUI

struct BoardCompactJobCard: View {
    let handoff: AssistantAutomationRunner.Handoff
    let monitor: TodoMonitorService
    @State private var showingDetails = false

    private var repositoryPath: String {
        handoff.mergeRequestURL?.gitLabProjectPath ?? handoff.repository ?? ""
    }

    private var scopeTarget: MRAutomationScope.Target {
        .init(host: handoff.key.work.host, username: handoff.key.username,
            projectID: handoff.key.work.projectID, iid: handoff.key.work.iid)
    }
    private var currentRequest: GitLabMergeRequest? {
        let metadata = monitor.boardDisplayRequests.first { $0.projectID == scopeTarget.projectID && $0.iid == scopeTarget.iid }
        guard let url = handoff.mergeRequestURL ?? metadata?.webURL ?? monitor.currentRequest(for: handoff)?.webURL else { return nil }
        return monitor.boardDisplayRequest(for: scopeTarget, url: url) ?? monitor.currentRequest(for: handoff)
    }
    private var isDraft: Bool { currentRequest?.isDraft == true }
    private var finishedState: MergeRequestFinishedState? { .init(currentRequest) }
    private var isMuted: Bool {
        guard let url = currentRequest?.webURL ?? handoff.mergeRequestURL else { return isDraft }
        return monitor.boardActivity(projectID: handoff.key.work.projectID, iid: handoff.key.work.iid,
            url: url, isDraft: isDraft, isFinished: finishedState != nil).isMuted
    }
    private var finishedItem: MergeRequestAttentionMonitor.Item? {
        guard monitor.glab.resolvedHost == scopeTarget.host,
              monitor.glab.currentUsername == scopeTarget.username,
              let request = currentRequest, finishedState != nil,
              request.projectID == scopeTarget.projectID, request.iid == scopeTarget.iid,
              request.webURL.isGitLabMergeRequest(host: scopeTarget.host, iid: request.iid) else { return nil }
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: request.projectID, iid: request.iid),
            title: request.title, url: request.webURL)
        item.mergeRequest = request
        item.isAuthored = monitor.settings.owns(request, username: handoff.key.username)
        item.lifecycleCompletionID = monitor.settings.mrLifecycleLedger.completionID(for: scopeTarget)
        return item
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            metadataHeader
            VStack(alignment: .leading, spacing: 4) {
                BoardMRReferenceLine(iid: handoff.key.work.iid, projectID: handoff.key.work.projectID, service: monitor.provider,
                    repositoryPath: repositoryPath, draftTint: isDraft && finishedState == nil ? .secondary : nil)
                BoardCardTitle(title: handoff.title, repositoryPath: repositoryPath,
                    titleColor: isMuted ? .secondary : .primary)
            }
            if let finishedItem {
                FinishedMergeRequestStatus(item: finishedItem, monitor: monitor)
            } else {
                AssistantJobPreflightNotice(jobID: handoff.id, monitor: monitor)
                BoardJobStatusActions(handoff: handoff, monitor: monitor, muted: isMuted)
            }
            Button { showingDetails = true } label: {
                Text(.MRHumanAction.mrHumanActionActionReviewRun)
            }
            .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
        }
        .padding(12).controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .boardCardInteraction(title: handoff.title, repositoryPath: repositoryPath,
            iid: handoff.key.work.iid, gitLabURL: handoff.mergeRequestURL) { showingDetails = true }
        .contextMenu { menuItems }
        .sheet(isPresented: $showingDetails) {
            BoardItemDetailSheet {
                metadataHeader
                Text(verbatim: handoff.title).font(.title3).textSelection(.enabled)
                BoardMRReferenceLine(iid: handoff.key.work.iid, projectID: handoff.key.work.projectID, service: monitor.provider,
                    draftTint: isDraft && finishedState == nil ? .secondary : nil)
                Text(verbatim: repositoryPath).foregroundStyle(.secondary)
                if let finishedItem { FinishedMergeRequestStatus(item: finishedItem, monitor: monitor) }
                AssistantJobRow(handoff: handoff, monitor: monitor, readOnly: finishedState != nil)
            }
        }
    }

    @ViewBuilder private var menuItems: some View {
        Button { showingDetails = true } label: {
            Label { Text(.Board.boardDetails) } icon: { Image(systemName: "rectangle.expand.vertical") }
        }
        GitLabRefreshButton(monitor: monitor,
            itemID: .init(projectID: handoff.key.work.projectID, iid: handoff.key.work.iid))
        MRRunFileMenuItems(monitor: monitor, work: handoff.key.work)
        if let url = handoff.mergeRequestURL {
            OpenInGitLabMenuLink(url: url)
            CopyMergeRequestLinkButton(url: url)
            AssistantContextMenu(mergeRequestURL: url, settings: monitor.settings)
        }
    }

    private var metadataHeader: some View {
        HStack(spacing: 6) {
            Text(handoff.key.assistant.displayName)
            Text(verbatim: "·")
            Text(handoff.createdAt, style: .relative)
            Spacer(minLength: 4)
            if let finishedState { FinishedMergeRequestBadge(state: finishedState) }
            HStack(spacing: 0) {
                if finishedState == nil {
                    BoardAutomationToggle(monitor: monitor, target: scopeTarget, projectPath: repositoryPath, isDraft: isDraft)
                }
                BoardPinButton(pin: .mergeRequest(host: handoff.key.work.host,
                    username: handoff.key.username, projectID: handoff.key.work.projectID, iid: handoff.key.work.iid),
                    settings: monitor.settings)
                if let url = handoff.mergeRequestURL {
                    CopyMergeRequestLinkButton(url: url, placement: .header)
                }
                BoardActionsMenu { menuItems }
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .zIndex(1)
    }
}

/// Shared visible controls keep a proposal's attached run as actionable as a standalone run.
struct BoardJobStatusActions: View {
    let handoff: AssistantAutomationRunner.Handoff
    let monitor: TodoMonitorService
    var muted = false
    @State private var retrying = false

    private var active: Bool { handoff.operationalExecution?.state.isActive == true }
    private var isFinished: Bool {
        let target = handoff.key.automationTarget
        return MergeRequestFinishedState(monitor.settings.mrLifecycleLedger.request(for: target)
            ?? monitor.currentRequest(for: handoff)) != nil
    }

    var body: some View {
        if !isFinished && (active || (MergeRequestBoardSnapshot.Row.jobNeedsAttention(handoff.operationalExecution?.state)
            && !PipelineJobReconciliation.isObsolete(handoff, request: monitor.currentRequest(for: handoff)))) {
            if monitor.automaticRetryCoordinator?.exhaustedJobIDs.contains(handoff.id) == true {
                MRAutomaticRetryNotices(messages: [AssistantAutomaticRetryCoordinator.exhaustionNotice])
            }
            HStack {
                if active, handoff.execution?.state == .queued,
                   let hold = monitor.cliHealth.hold(for: handoff.key.assistant) {
                    Text(hold.issue.kind == .loginRequired
                        ? .AutomationProgress.progressPausedLogin : .AutomationProgress.progressPausedLimit)
                        .font(.caption).foregroundStyle(.secondary)
                } else if active {
                    MRActivityStatus(status: handoff.progressStatus(intents: monitor.settings.mrActionIntents,
                        conflictReceipts: monitor.settings.conflictReceipts),
                        startedAt: handoff.progressStartedAt(processStarts: monitor.settings.assistantProcessStarts), effect: .agent,
                        assistant: handoff.key.assistant,
                        detail: handoff.reviewReason(workflows: monitor.settings.workflowActivity, intents: monitor.settings.mrActionIntents))
                        .font(.caption).foregroundStyle(muted ? Color.secondary : Color.blue)
                } else {
                    BoardStatusChip(title: .Board.boardCompactBlocked, symbol: "exclamationmark.circle",
                        tint: muted ? .secondary : .orange)
                }
                Spacer(minLength: 6)
                if active {
                    Button(role: .destructive) { monitor.cancelAssistantJob(handoff.id) } label: {
                        Text(.AssistantJobs.assistantJobsStop)
                    }
                    .buttonStyle(.plain)
                } else {
                    let recovery = monitor.recoverySuggestion(for: handoff)
                    let cta: MRActionCTA = recovery == nil ? .retryRun : .viewRunRecovery
                    Button {
                        guard !retrying, !AssistantAutomationRunner.isWorking(on: handoff.key.work) else { return }
                        guard let choice = confirmAssistantRetry(handoff, monitor: monitor,
                            title: .MRHumanAction.mrHumanActionActionRetryRun) else { return }
                        retrying = true
                        Task {
                            defer { retrying = false }
                            await monitor.retryAssistantJob(handoff.id, recovery: choice.recovery)
                        }
                    } label: {
                        MRActionLabel(title: recovery?.actionTitle ?? .MRHumanAction.mrHumanActionActionRetryRun, cta: cta)
                    }
                    .environment(\.codingProviderGlyph, handoff.key.assistant.glyph)
                    .buttonStyle(.bordered)
                    .mrActionHelp(cta)
                    .disabled(retrying || AssistantAutomationRunner.isWorking(on: handoff.key.work))
                }
            }
            .font(.caption)
        }
    }
}
