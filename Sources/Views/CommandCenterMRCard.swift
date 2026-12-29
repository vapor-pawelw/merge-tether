import AppKit
import SwiftUI
import MergeTetherRemote

struct CommandCenterMRCard: View {
    let row: MergeRequestBoardSnapshot.Row
    let monitor: TodoMonitorService
    var allowsRemoval = false
    var moveButtons: BoardCardMoveButtons? = nil
    var onAttention: ((CommandCenterMRDetailSection) -> Void)? = nil
    let onDetails: () -> Void

    private var isNewReview: Bool { monitor.isNewReviewAssignment(row) }

    var body: some View {
        let presentation = MRCardPresentation(row: row, monitor: monitor, allowsRemoval: allowsRemoval)
        let decisions = BusinessDecisionPresentation(row: row, monitor: monitor)
        CommandCenterMRCardContent(row: row, monitor: monitor, allowsRemoval: allowsRemoval, moveButtons: moveButtons,
            onAttention: onAttention, onDetails: onDetails, onActivate: activate, isNewReview: isNewReview,
            decisions: decisions, focus: presentation.boardFocus(held: decisions.primary?.holdsWork == true
                || decisions.replaces(presentation.humanAction)),
            presentation: presentation, policy: MREffectivePolicySummary.presentation(for: presentation, monitor: monitor))
    }

    func activate() {
        if isNewReview {
            monitor.markReviewAssignmentSeen(row.displayItem)
        } else {
            onDetails()
        }
    }
}

private struct CommandCenterMRCardContent: View {
    let row: MergeRequestBoardSnapshot.Row
    let monitor: TodoMonitorService
    var allowsRemoval = false
    let moveButtons: BoardCardMoveButtons?
    var onAttention: ((CommandCenterMRDetailSection) -> Void)? = nil
    let onDetails: () -> Void
    let onActivate: () -> Void
    let isNewReview: Bool
    @State private var isStarting = false
    @State private var pendingPrimary: (title: LocalizedStringResource, cta: MRActionCTA?)?
    @State private var pendingApproval: BoardApprovalProgressBadge.Action?
    @State private var finishingCommentReview = false
    @State private var retryError: String?
    @State private var publicationResult: DraftPublicationResult?
    @State private var agentContext: MRAgentContextPresentation?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openSettings) private var openSettings
    private let contentTopInset: CGFloat = 12

    private var item: MergeRequestAttentionMonitor.Item { row.item }
    private var isDraft: Bool { row.isDraft }
    private var finishedState: MergeRequestFinishedState? { .init(row.displayRequest) }
    private var isMuted: Bool {
        if let entry = row.manualOrderEntry { return entry.group.activity.isMuted }
        return monitor.boardActivity(projectID: item.id.projectID, iid: item.id.iid, url: item.url,
            isDraft: isDraft, isFinished: finishedState != nil).isMuted
    }
    private var scopeTarget: MRAutomationScope.Target? {
        monitor.scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url)
    }
    let decisions: BusinessDecisionPresentation
    let focus: MRCardPresentation.BoardFocus
    private var chain: MRCardPresentation.StepChain? { focus.chain }
    private var reviewSummary: RemoteReviewSummary? { focus.summary }
    let presentation: MRCardPresentation
    let policy: MREffectivePolicySummary.Presentation
    private var busy: Bool { presentation.busy }
    private var humanAction: MRHumanAction? { presentation.humanAction }
    private var covered: [RemoteCardStepStyle.Element] { chain?.replaces ?? [] }
    private var coveredBlockers: [ManualMergeBlocker] {
        presentation.explainedBlockers(chain?.style) + (shownRequirements?.coveredBlockers.map(ManualMergeBlocker.prerequisite) ?? [])
    }

    private var contentOpacity: Double { isDraft ? 0.5 : 1 }
    private var showsInlineHide: Bool { isNewReview && row.waitsForReviewStart && reviewingContext.nextStep == .runReview }
    private var newReviewTint: Color {
        colorScheme == .dark ? Color(red: 0.38, green: 0.88, blue: 0.77) : Color(red: 0.04, green: 0.39, blue: 0.33)
    }

    var body: some View {
        Group {
            if finishedState == nil {
                MergeActionsView(item: item, monitor: monitor, evidenceMatchesCatalogContext: row.evidenceMatchesCatalogContext,
                    actionsBlocked: presentation.actionsBlocked || isStarting || finishingCommentReview,
                    projectedControls: presentation.mergeControls,
                    onReviewFeedback: { openAttention(.feedback) },
                    showsExplanations: false, showsReplySources: !coveredBlockers.contains(.feedback(.reply)),
                    showsRecoveryActions: false,
                    showsMergeAction: presentation.boardPrimary == .merge, textFont: .callout,
                    coveredBlockers: coveredBlockers,
                    hidesBlockedActions: presentation.working, highlightedSubmission: presentation.mergeStage?.submission,
                    statusTopPadding: humanAction == nil || covered.contains(.attention) ? 0 : 8, statusOpacity: contentOpacity,
                    statusLayout: MRCardStatusLayout(heading: cardHeading, status: cardStatus.opacity(contentOpacity)),
                    assignmentClaim: presentation.boardPrimary == .claim ? presentation.assignmentClaimRequest : nil,
                    statusTrailer: { mergeActionStatus }) { _ in
                    if inlineChips {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { statusChips.opacity(contentOpacity); footerActions }
                            VStack(alignment: .leading, spacing: 8) {
                                statusChips.opacity(contentOpacity)
                                HStack(spacing: 8) { footerActions }
                            }
                        }
                    } else {
                        footerActions
                    }
                }
            } else {
                MRCardMetadataLayout(peopleFirst: true) {
                    cardHeading
                    cardStatus.opacity(contentOpacity)
                }
            }
        }
        .onChange(of: row.latestJob?.id) { _, _ in retryError = nil }
        .onChange(of: monitor.glab.accountRevision) { _, _ in publicationResult = nil }
        .onChange(of: item.url) { _, _ in publicationResult = nil }
        .onChange(of: monitor.attention.confirmationStates[item.id]) { _, state in
            if state?.isBusy == true { publicationResult = nil }
        }
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding([.leading, .bottom, .trailing], 16)
        .padding(.top, contentTopInset)
        .overlay {
            Group {
                if isNewReview {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(newReviewTint.opacity(0.65), lineWidth: 1)
                        .shadow(color: newReviewTint.opacity(0.30), radius: 3)
                } else {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(
                        presentation.showsReviewApprovalOutline ? ApprovalBadgeColor.reviewOutline(in: colorScheme) : .primary.opacity(0.14),
                        lineWidth: 1)
                        .opacity(contentOpacity)
                }
            }
            .allowsHitTesting(false)
        }
        .boardCardInteraction(title: row.displayTitle, repositoryPath: row.displayURL.gitLabProjectPath,
            iid: item.id.iid, gitLabURL: row.displayURL,
            background: colorScheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(white: 0.95),
            backgroundOpacity: contentOpacity, actionLabel: newReviewActionLabel, onActivate: onActivate)
        .contextMenu { menuItems }
        .sheet(item: $agentContext) { $0.editor(monitor: monitor) }
        .modifier(PersonalMRApprovalConfirmation(pendingAction: $pendingApproval))
        .environment(\.gitLabPersonSourceURL, row.displayURL)
        .environment(\.gitLabViewerUsername, monitor.glab.currentUsername)
    }

    @ViewBuilder private var cardHeading: some View {
        let actionTitle: LocalizedStringResource = isNewReview ? .Board.boardReviewAssignmentSeen : .Board.boardDetails
        HStack(spacing: 0) { author }
        cardActions.zIndex(1)
        BoardMRReferenceLine(iid: item.id.iid, projectID: item.id.projectID, service: monitor.provider,
            repositoryPath: row.displayURL.gitLabProjectPath, contentOpacity: contentOpacity,
            draftTint: isDraft && finishedState == nil ? draftBadgeTint : nil)
        BoardCardButton(gitLabURL: row.displayURL, onActivate: onActivate) {
            BoardCardTitle(title: row.displayTitle,
                titleColor: !isDraft && isMuted ? .secondary : .primary)
                .opacity(contentOpacity)
                .contentShape(Rectangle())
        }
        .help(Text(verbatim: "\(row.displayTitle)\n") + Text(actionTitle))
        .accessibilityHint(moveButtons == nil ? Text(actionTitle) :
            Text(actionTitle) + Text(verbatim: ". ") + Text(.BoardActivity.reorderCard))
        .accessibilityActions { moveButtons }
        statusBadges.zIndex(1)
    }

    private var cardStatus: some View {
        let showsWorkingStatus = presentation.working && !presentation.showsMergeProgress
        let activityDetail = presentation.reviewLaunchMessage(workflows: monitor.settings.workflowActivity,
                                                               intents: monitor.settings.mrActionIntents)
        return Group {
            if finishedState != nil {
                FinishedMergeRequestStatus(item: row.displayItem, monitor: monitor)
            } else {
                if let stage = presentation.mergeStage, !covered.contains(.mergeStage) {
                    MRMergeStageBanner(stage: stage)
                }
                if isNewReview, let scopeTarget,
                   let notice = monitor.settings.reviewAssignments.incomingReviewFilter.notice(for: scopeTarget) {
                    IncomingReviewFilterNoticeView(notice: notice)
                }
                if row.waitsForAssignmentClaim {
                    Label { Text(.Board.boardAssignmentAwaitingClaim) } icon: {
                        Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(.orange)
                    }
                    .labelStyle(BoardCardStatusLabelStyle())
                    .font(.subheadline)
                }
                BusinessDecisionPanel(presentation: decisions, monitor: monitor)
                if let notice = focus.approvalNotice { MRApprovalNoticeView(notice: notice) }
                if let reviewSummary {
                    MRReviewSummaryView(summary: reviewSummary, requestURL: row.displayURL,
                        isApprovalNotice: presentation.suggestsApprovalRemoval,
                        onOpenQuote: { openAttention(.reviewComment(noteID: $0)) }) {
                        if reviewSummary.kind == .blocker && !presentation.suggestsApprovalRemoval {
                            Button { openAttention(.feedback) } label: { Text(.AutomationTimeline.viewDiscussions) }
                                .buttonStyle(.bordered)
                        } else if let pendingPrimary {
                            primary(pendingPrimary.title, cta: pendingPrimary.cta, enabled: false) {}
                        } else if presentation.showsDisabledReviewStart {
                            primary(.CommandCenter.commandCenterReviewRun, cta: .runReview, enabled: false) {}
                                .help(Text(.ReviewingContext.reviewingCheckingReviewAndApproval))
                        } else if let label = presentation.reviewDecisionLabel {
                            primary(label) { openAttention(.drafts) }
                        } else {
                            primaryAction
                        }
                    }
                }
                attentionAndDrafts
                if let retryError {
                    Label { Text(verbatim: retryError) } icon: {
                        Image(systemName: "xmark.octagon").foregroundStyle(isMuted ? Color.secondary : Color.red)
                    }
                    .labelStyle(BoardCardStatusLabelStyle())
                    .font(.subheadline).foregroundStyle(isMuted ? Color.secondary : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let publicationResult {
                    DraftPublicationNotice(result: publicationResult) { self.publicationResult = nil }
                } else if let message = monitor.attention.confirmationStates[item.id]?.failureMessage {
                    Label { Text(message) } icon: {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(isMuted ? Color.secondary : Color.orange)
                    }
                    .labelStyle(BoardCardStatusLabelStyle())
                    .font(.subheadline).foregroundStyle(isMuted ? Color.secondary : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let job = row.latestJob { AssistantJobPreflightNotice(jobID: job.id, monitor: monitor) }
                MRAutomaticRetryNotices(messages: presentation.retryNotices)
                if reviewSummary == nil, !covered.contains(.status),
                   let status = presentation.boardStatus(activityDetail: activityDetail) {
                    MRCardStatusLine(status: status, muted: isMuted, approved: presentation.showsReviewApprovalOutline,
                        neutralHelp: Text(reviewingContext.presenceMessage) + Text(verbatim: "\n") + Text(reviewingContext.statusMessage))
                }
                if let chain {
                    MRCardTimeline(steps: chain.labels, current: chain.current, style: chain.style,
                                   startedAt: presentation.activityStartedAt,
                                   onOpenDiscussion: { noteID in
                                       openAttention(noteID.map { .reviewComment(noteID: $0) } ?? .discussions)
                                   })
                    if showsWorkingStatus, !covered.contains(.launchReason),
                       let reason = activityDetail {
                        Text(verbatim: reason.rendered).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if chain.style.showsNextStep == true, let reason = presentation.cardNextStep {
                        Text(verbatim: reason).font(.subheadline).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if reviewSummary == nil, decisions.primary?.holdsWork != true, let nextStep = presentation.cardNextStep {
                    let explainsStatus = neutralStatus != nil && presentation.nextStepExplainsReviewStatus
                    Text(verbatim: nextStep)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutValue(key: MRCardContentSpacing.self,
                                     value: explainsStatus ? 4 : MRCardContentSpacing.defaultValue)
                }
            }
        }
    }

    @ViewBuilder private var attentionAndDrafts: some View {
        if !item.drafts.isEmpty && !monitor.attention.draftWorkerIDs(for: item.id).isEmpty {
            DraftPreparationWarning()
        }
        if reviewSummary == nil && humanAction != nil && !decisions.replaces(humanAction) && !covered.contains(.attention) {
            MergeRequestAttentionCallout(message: presentation.message)
                .font(.callout.weight(.medium))
                .lineLimit(3)
                .help(Text(verbatim: presentation.message))
        }
        if let drafts = focus.pendingDrafts {
            Label {
                Group {
                    if let message = drafts.peopleMessage { PeopleMessageLabel(message: message) }
                    else { Text(drafts.message) }
                }.foregroundStyle(isMuted ? Color.secondary : Color.primary)
            } icon: {
                Image(systemName: "text.bubble").foregroundStyle(.secondary)
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .labelStyle(BoardCardStatusLabelStyle())
            .layoutValue(key: MRCardContentSpacing.self, value: 8)
        }
    }

    @ViewBuilder private var footerActions: some View {
        if isNewReview && !showsInlineHide {
            Button(action: markReviewSeen) {
                Label { Text(.Board.boardReviewAssignmentSeen) } icon: { Image(systemName: "checkmark") }
            }
            .buttonStyle(.bordered)
        }
        if presentation.showsRunAlongsideRetry {
            Button { openAttention(.assistantRuns) } label: { Text(.MRHumanAction.mrHumanActionActionReviewRun) }
                .buttonStyle(.plain)
        }
        Spacer(minLength: 6)
        if reviewSummary == nil {
            if let pendingPrimary {
                primary(pendingPrimary.title, cta: pendingPrimary.cta, enabled: false) {}
            } else if !decisions.replaces(humanAction) && !(presentation.boardPrimary == .feedback && !decisions.pending.isEmpty) {
                primaryAction
            }
            if pendingPrimary == nil, presentation.showsManualApprovalShortcut,
               let approval = BoardApprovalProgressBadge.Action(row: row, monitor: monitor),
               approval.change == .approve {
                Button { markReviewSeen(); pendingApproval = approval } label: { Text(approval.change.title) }
                    .buttonStyle(.bordered).disabled(isStarting || finishingCommentReview || approval.isBusy)
            }
        }
        if showsInlineHide {
            Button {
                hideBoardMergeRequest(row.displayItem, monitor: monitor)
            } label: { Text(.Board.boardReviewAssignmentHide) }
            .buttonStyle(.plain)
            if let request = row.displayRequest {
                LeaveReviewButton(request: request, monitor: monitor, inline: true)
            }
        }
        if presentation.showsAdditionalCommentReview || finishingCommentReview {
            Button {
                markReviewSeen()
                guard confirmCommentReview(item) else { return }
                finishingCommentReview = true
                Task {
                    defer { finishingCommentReview = false }
                    await monitor.attention.finishCommentReview(item)
                }
            } label: {
                MRActionProgressLabel(working: finishingCommentReview) { Text(item.commentReviewTitle) }
            }
            .buttonStyle(.bordered)
            .disabled(isStarting || finishingCommentReview || presentation.actionsBlocked || !presentation.confirmationOffers.finishCommentReview)
        }
    }

    private var inlineChips: Bool { chain != nil && !chips.isEmpty && presentation.boardPrimary != .merge }

    private var statusChips: some View {
        StatusFlowLayout(spacing: 5) {
            ForEach(Array(chips.enumerated()), id: \.offset) { _, chip in
                BoardStatusChip(title: chip.title, symbol: chip.symbol)
            }
        }
    }

    @ViewBuilder private var mergeActionStatus: some View {
        if chips.isEmpty || inlineChips {
            automationHolds
        } else {
            VStack(alignment: .leading, spacing: 5) {
                statusChips
                automationHolds
            }
        }
    }

    private var automationHolds: some View {
        MREffectivePolicySummary(rowID: row.id, monitor: monitor, prepared: policy,
            excluding: [presentation.message, presentation.nextStep ?? "",
                presentation.mergeStage.map { String(localized: $0.title) } ?? ""], holdsOnly: true)
    }

    private var draftBadgeTint: Color {
        colorScheme == .dark
            ? Color(red: 0.79, green: 0.70, blue: 0.92)
            : Color(red: 0.38, green: 0.27, blue: 0.52)
    }

    @ViewBuilder
    private var author: some View {
        if let author = ReviewingContext(row: row).author {
            BoardCardAuthor(author: author, assignees: row.displayRequest?.displayAssignees ?? [],
                contentOpacity: contentOpacity)
        } else if allowsRemoval {
            PersonAvatar(url: nil, size: 16)
                .opacity(contentOpacity)
                .help(Text(.ReviewingContext.reviewingAuthorUnknown))
                .accessibilityLabel(Text(.ReviewingContext.reviewingAuthorUnknown))
        }
    }

    private var statusBadges: some View {
        let issues = monitor.issueTags(for: row.displayRequest)
        return StatusFlowLayout(spacing: 8, centerRows: true) {
            if finishedState == nil {
                BoardMRApprovalBadge(row: row, monitor: monitor)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if !issues.isEmpty {
                MRIssueTag(issues: issues, mergeRequestURL: row.displayURL)
            }
            if let finishedState { FinishedMergeRequestBadge(state: finishedState) }
            if let dependencies = RemoteMRDependencies(summary: row.displayItem.dependencies, projectID: item.id.projectID) {
                MRDependencyBadge(dependencies: dependencies, requestURL: row.displayURL)
            }
            MRAgentContextBadge(item: item, monitor: monitor, editor: $agentContext)
            if isNewReview {
                Button(action: markReviewSeen) {
                    Label { Text(.Board.boardReviewAssignmentNew) } icon: {
                        Circle().fill(newReviewTint).frame(width: 5, height: 5)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(newReviewTint)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(newReviewTint.opacity(0.15), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text(.Board.boardReviewAssignmentSeen))
                .help(newReviewHelp)
            }
        }
    }

    private var cardPin: BoardCardPin? {
        .mergeRequest(host: monitor.glab.resolvedHost, username: monitor.glab.currentUsername,
            projectID: item.id.projectID, iid: item.id.iid)
    }

    private var cardActions: some View {
        HStack(spacing: 0) {
            if let cardPin, monitor.settings.boardPins.contains(cardPin) {
                BoardPinButton(pin: cardPin, settings: monitor.settings)
            }
            if finishedState == nil, let scopeTarget {
                BoardAutomationToggle(monitor: monitor, target: scopeTarget,
                    projectPath: item.url.gitLabProjectPath, isDraft: isDraft,
                    policy: policy.rules)
            }
            CopyMergeRequestLinkButton(url: item.url, placement: .header)
            BoardActionsMenu { menuItems }
        }
    }

    private var reviewingContext: ReviewingContext { presentation.reviewingContext }
    private var shownRequirements: MRWaitingStatus? { presentation.cardWaitingRequirements }
    private var neutralStatus: LocalizedStringResource? { presentation.cardNeutralStatus }

    @ViewBuilder
    private var primaryAction: some View {
        switch presentation.boardPrimary {
        case .stop:
            if let job = row.latestJob {
                Button(role: .destructive) {
                    markReviewSeen()
                    monitor.cancelAssistantJob(job.id)
                } label: { Text(.AssistantJobs.assistantJobsStop) }
                    .buttonStyle(.plain)
            }
        case .workflow:
            if let action = humanAction {
                humanActionButton(action).disabled(actionWaitsForRefresh(action) && (busy || presentation.isRefreshingAttention))
            } else {
                reviewingAction
            }
        case .markReady:
            MarkMergeRequestReadyButton(item: item, monitor: monitor).buttonStyle(.borderedProminent)
        case .feedback:
            primary(.MRHumanAction.mrHumanActionActionReviewFeedback) { openAttention(.feedback) }
        case .claim, .merge, .none:
            EmptyView()
        }
    }

    private func actionWaitsForRefresh(_ action: MRHumanAction) -> Bool {
        switch action.action {
        case .reviewDrafts where action.draftPublicationShortcut(for: item.drafts) == .publishAll: true
        case .retryRun, .verifyFeedback, .retryDraftVerification, .retryReReview, .handleFeedback, .retryIntent: true
        default: false // Opening existing discussions/results never authorizes a GitLab action.
        }
    }

    @ViewBuilder
    private var reviewingAction: some View {
        if let label = reviewingContext.actionLabel {
            switch reviewingContext.nextStep {
            case .runReview:
                primary(label, cta: .runReview, enabled: monitor.canRunReview(for: row.displayItem)) {
                    if let pending = row.reviewIntentForManualStart {
                        guard let consent = confirmManualReview(for: monitor.reviewRequest(for: pending), monitor: monitor) else { return }
                        start { await monitor.runMRTodoIntent(id: pending.id, confirmedReview: consent) }
                    } else {
                        let current = row.displayItem
                        guard let consent = confirmManualReview(for: current, monitor: monitor) else { return }
                        let reasons = reviewingContext.reviewReasons
                        start { await monitor.runReview(for: current, confirmed: consent, reviewReasons: reasons) }
                    }
                }
            case .setupAgent: primary(label) { SettingsNavigation.shared.showCodingAgent(openSettings: { openSettings() }) }
            case .monitoring, .viewDiscussions: primary(label) { openAttention(.feedback) }
            case .reviewComments: primary(label) { openAttention(.drafts) }
            case .viewRun: primary(label) { openAttention(.assistantRuns) }
            case .automaticReview, .verifying: EmptyView()
            }
        }
    }

    @ViewBuilder
    private func humanActionButton(_ action: MRHumanAction) -> some View {
        switch action.action {
        case .reviewRun:
            primary(action.actionLabel) { openAttention(.assistantRuns) }
        case .retryRun:
            if let job = action.retryJob {
                let recovery = monitor.recoverySuggestion(for: job)
                primary(recovery?.actionTitle ?? action.actionLabel, cta: recovery == nil ? .retryRun : .viewRunRecovery,
                        enabled: job.execution?.state.isActive == false
                            && !AssistantAutomationRunner.isWorking(on: job.key.work)) {
                    guard !isStarting else { return }
                    guard let choice = confirmAssistantRetry(job, for: item, monitor: monitor, title: action.actionLabel) else { return }
                    retryError = nil
                    start {
                        guard monitor.assistantHandoffs.contains(where: { $0.id == job.id }) else { return }
                        await monitor.retryAssistantJob(job.id, recovery: choice.recovery)
                        retryError = monitor.assistantJobActionError
                    }
                }
                .environment(\.codingProviderGlyph, job.key.assistant.glyph)
            }
        case .reviewDrafts:
            if action.kind == .commentReview {
                if let url = item.manualReplyURL {
                    Link(destination: url) { Text(.CommentReview.commentReviewOpenFeedback) }
                }
                primary(item.commentReviewTitle, cta: .finishCommentReview, enabled: item.canFinishCommentReview) {
                    guard confirmCommentReview(item) else { return }
                    start { await monitor.attention.finishCommentReview(item) }
                }
            } else {
                switch presentation.draftPublicationShortcut {
                case .review:
                    primary(.CommentReview.commentReviewReviewBeforePublishing) { openAttention(.drafts) }
                case .publishAll:
                    let workers = monitor.attention.draftWorkerIDs(for: item.id)
                    let title: LocalizedStringResource = workers.isEmpty ? .CommentReview.commentReviewPublishAll
                        : .DraftPublication.draftPublicationPublishSelected(item.publishAllDrafts.count)
                    primary(title, cta: .publishComments, enabled: scopeTarget != nil) {
                        let displayed = item
                        guard confirmDraftPublication(title: .CommentReview.commentReviewPublishAll, publishesAll: true,
                                                      workers: workers, board: true) else { return }
                        let revision = monitor.glab.accountRevision
                        publicationResult = nil
                        start {
                            let result = await monitor.attention.publishDrafts(of: displayed.id, boardSnapshot: displayed,
                                                                                confirmedWorkers: workers)
                            if monitor.glab.accountRevision == revision { publicationResult = result }
                        }
                    }
                case nil:
                    primary(action.actionLabel) { openAttention(.drafts) }
                }
            }
        case .reviewApproval:
            primary(action.actionLabel) { openAttention(.drafts) }
        case .reviewApprovalRemoval:
            if let approval = BoardApprovalProgressBadge.Action(row: row, monitor: monitor), approval.change == .remove {
                Button { pendingApproval = approval } label: { Text(approval.change.title) }
                    .buttonStyle(.bordered).disabled(isStarting || finishingCommentReview || approval.isBusy)
            }
        case .verifyFeedback:
            primary(action.actionLabel, cta: .verifyFeedback) {
                guard confirmMRAction(.verifyFeedback, title: action.actionLabel, monitor: monitor) else { return }
                monitor.attention.retryAuthorFeedback(item.id)
            }
        case .retryDraftVerification:
            primary(action.actionLabel, cta: .retryDraftVerification) {
                guard confirmMRAction(.retryDraftVerification, title: action.actionLabel, monitor: monitor) else { return }
                monitor.attention.retryDraftProofRecovery(item.id)
            }
        case .retryReReview:
            primary(action.actionLabel, cta: .verifyReReview) {
                guard confirmMRAction(.verifyReReview, title: action.actionLabel, monitor: monitor) else { return }
                start { await monitor.attention.retryReReview(item.id) }
            }
        case .setupAssistant:
            primary(action.actionLabel) { SettingsNavigation.shared.showCodingAgent(openSettings: { openSettings() }) }
        case .reviewDecision, .reviewFeedback:
            primary(action.actionLabel) { openAttention(.feedback) }
        case .reviewHandoff, .reviewMerge, .reviewIssue:
            primary(action.actionLabel) { openAttention(.overview) }
        case .handleFeedback:
            primary(action.actionLabel, cta: .handleFeedback) {
                guard confirmMRAction(.handleFeedback, title: action.actionLabel, monitor: monitor) else { return }
                start { await monitor.handleFeedbackManually(for: item) }
            }
        case .retryIntent:
            if let intent = action.retryIntent {
                primary(action.actionLabel, cta: MRActionCTA(intent: intent.kind)) {
                    start { await runConfirmedIntent(intent, monitor: monitor, title: action.actionLabel) }
                }
            } else {
                primary(action.actionLabel) { openAttention(.overview) }
            }
        }
    }

    private var newReviewActionLabel: LocalizedStringResource? {
        guard isNewReview else { return nil }
        return .Board.boardReviewAssignmentSeenFor(row.displayTitle, "\(row.displayURL.gitLabProjectPath) \(row.displayURL.requestReference(item.id.iid))")
    }

    private var newReviewHelp: Text {
        let action = Text(.Board.boardReviewAssignmentSeen)
        guard let date = row.newReviewAssignedAt else { return action }
        return action + Text(verbatim: "\n") + Text(date, format: .dateTime.month().day().hour().minute())
    }

    private func markReviewSeen() {
        monitor.markReviewAssignmentSeen(row.displayItem)
    }

    private func openAttention(_ section: CommandCenterMRDetailSection) {
        markReviewSeen()
        if let onAttention { onAttention(section) }
        else { onDetails() }
    }

    @ViewBuilder
    private func primary(_ title: LocalizedStringResource, cta: MRActionCTA? = nil, enabled: Bool = true,
                         action: @escaping () -> Void) -> some View {
        Button {
            markReviewSeen()
            action()
            if isStarting { pendingPrimary = (title, cta) }
        } label: {
            if let cta {
                MRActionLabel(title: title, cta: cta, working: isStarting)
            } else {
                MRActionProgressLabel(working: isStarting) { Text(title).lineLimit(1) }
            }
        }
        .buttonStyle(.borderedProminent).disabled(isStarting || finishingCommentReview || !enabled).mrActionHelp(cta)
    }

    private func start(_ operation: @escaping @MainActor () async -> Void) {
        isStarting = true
        Task {
            defer { isStarting = false; pendingPrimary = nil }
            await operation()
        }
    }

    @ViewBuilder private var menuItems: some View {
        if isNewReview {
            Button(action: onDetails) {
                Label { Text(.Board.boardDetails) } icon: { Image(systemName: "rectangle.expand.vertical") }
            }
        }
        if let moveButtons {
            moveButtons
            Divider()
        }
        MRCommonMenuItems(item: item, monitor: monitor, agentContext: $agentContext,
            boardPin: cardPin, boardGitLabURL: row.displayURL,
            hideItem: monitor.hideBoardTarget(for: row.displayItem) != nil ? row.displayItem : nil,
            reviewAssignment: allowsRemoval ? row.displayRequest : nil)
    }

    private var chips: [MRCardPresentation.Chip] { presentation.chips(for: chain?.style) }

}

/// Keeps wrapped status text aligned after a fixed-width leading symbol.
struct BoardCardStatusLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.frame(width: 14)
            configuration.title
        }
    }
}

struct BoardStatusChip: View {
    let title: LocalizedStringResource
    var symbol: String = ""
    var tint: Color = .secondary

    var body: some View {
        Label { Text(title) } icon: { if !symbol.isEmpty { Image(systemName: symbol) } }
            .font(.caption2.weight(.medium)).lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(tint.opacity(0.08), in: Capsule())
            .help(Text(title))
    }
}

/// Only events the router cannot interpret are presented for manual reading.
struct BoardTodoRow: View {
    let todo: Todo
    let monitor: TodoMonitorService
    @State private var showingDetails = false

    private var canonicalMRURL: URL? {
        guard todo.targetType == .mergeRequest, let iid = todo.target.iid,
              let host = monitor.glab.resolvedHost else { return nil }
        return todo.targetURL.gitLabTodoMergeRequestURL(host: host, iid: iid)
    }

    private var displayRequest: GitLabMergeRequest? {
        guard let scopeTarget, let iid = scopeTarget.iid,
              let url = todo.targetURL.gitLabTodoMergeRequestURL(host: scopeTarget.host, iid: iid) else { return nil }
        return monitor.boardDisplayRequest(for: scopeTarget, url: url)
    }
    private var isDraft: Bool { displayRequest?.isDraft(fallback: todo.isDraft) ?? todo.isDraft }

    private var isMuted: Bool {
        guard todo.targetType == .mergeRequest, let iid = todo.target.iid, let url = canonicalMRURL else { return todo.isDraft }
        return monitor.boardActivity(projectID: todo.project.id, iid: iid, url: url,
            isDraft: isDraft, isFinished: MergeRequestFinishedState(displayRequest) != nil).isMuted
    }

    private var scopeTarget: MRAutomationScope.Target? {
        guard todo.targetType == .mergeRequest, let iid = todo.target.iid, let url = canonicalMRURL else { return nil }
        return monitor.scopeTarget(projectID: todo.project.id, iid: iid, url: url)
    }

    var body: some View {
        let iid = todo.targetType == .mergeRequest ? todo.target.iid : nil
        let title = iid.flatMap { _ in displayRequest?.title ?? todo.target.title }.flatMap { $0.isEmpty ? nil : $0 }
        let repositoryPath = todo.project.pathWithNamespace
        VStack(alignment: .leading, spacing: iid == nil ? 9 : 8) {
            metadataHeader
            VStack(alignment: .leading, spacing: iid == nil ? 3 : 4) {
                if let iid {
                    BoardMRReferenceLine(iid: iid, projectID: todo.project.id, service: monitor.provider,
                        repositoryPath: repositoryPath, draftTint: isDraft ? .secondary : nil)
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    BoardCardButton(gitLabURL: todo.targetURL, onActivate: { showingDetails = true }) {
                        if let title {
                            BoardCardTitle(title: title, titleColor: isMuted ? .secondary : .primary)
                        } else {
                            ActionDescriptionText(todo: todo, currentUsername: monitor.glab.currentUsername)
                                .font(.callout).foregroundStyle(isMuted ? Color.secondary : Color.primary)
                                .multilineTextAlignment(.leading).lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .help(Text(verbatim: todo.displayTitle))
                    if iid == nil, !repositoryPath.isEmpty {
                        BoardRepositoryButton(path: repositoryPath, service: monitor.provider)
                            .lineLimit(2).truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if title != nil {
                ActionDescriptionText(todo: todo, currentUsername: monitor.glab.currentUsername)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            } else if let fallback = todo.target.title ?? (todo.body.isEmpty ? nil : todo.body), !fallback.isEmpty {
                Text(verbatim: fallback).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .help(Text(verbatim: fallback))
            }
            HStack {
                if monitor.isAssessingNotice(todo) {
                    MRActivityStatus(status: MRActivity.agentStatus(.AutomationProgress.progressNotice,
                        assistant: monitor.settings.automation.assistant), startedAt: nil, effect: .aiCheck)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                GitLabRefreshButton(monitor: monitor,
                    itemID: scopeTarget?.iid.map { .init(projectID: todo.project.id, iid: $0) })
                Button { monitor.markDoneWithUndo(todo) } label: { Text(.Board.boardEventMarkRead) }
                    .buttonStyle(.bordered)
                    .disabled(monitor.isAssessingNotice(todo))
            }
            .font(.caption)
        }
        .controlSize(.small)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .boardCardInteraction(title: todo.displayTitle, repositoryPath: todo.project.pathWithNamespace,
            iid: todo.targetType == .mergeRequest ? todo.target.iid : nil, gitLabURL: todo.targetURL) { showingDetails = true }
        .contextMenu { menuItems }
        .sheet(isPresented: $showingDetails) {
            BoardItemDetailSheet {
                metadataHeader
                ActionDescriptionText(todo: todo, currentUsername: monitor.glab.currentUsername)
                    .font(.title3).foregroundStyle(.primary)
                Text(verbatim: todo.displayTitle).font(.headline).textSelection(.enabled)
                if todo.targetType == .mergeRequest, let iid = todo.target.iid {
                    BoardMRReferenceLine(iid: iid, projectID: todo.project.id, service: monitor.provider,
                        draftTint: isDraft ? .secondary : nil)
                }
                Text(verbatim: todo.project.pathWithNamespace).foregroundStyle(.secondary)
                Text(todo.createdAt, format: .dateTime)
                if !todo.body.isEmpty, todo.body != todo.displayTitle {
                    Text(verbatim: todo.body).textSelection(.enabled)
                }
                Link(destination: todo.targetURL) {
                    Label { Text(.Board.boardEventOpen) } icon: { Image(systemName: "arrow.up.right.square") }
                }
            }
        }
    }

    private var metadataHeader: some View {
        let request = displayRequest
        return HStack(spacing: 6) {
            BoardCardAuthor(author: request?.author ?? todo.target.author ?? todo.author,
                assignees: request?.displayAssignees ?? [],
                roleLabel: todo.targetType == .mergeRequest && (request != nil || todo.target.author != nil)
                    ? .ReviewingContext.reviewingAuthorLabel : nil)
            Spacer(minLength: 4)
            if todo.targetType != .mergeRequest, !todo.relativeIdentifier.isEmpty {
                Text(verbatim: todo.relativeIdentifier).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 0) {
                if let scopeTarget {
                    BoardAutomationToggle(monitor: monitor, target: scopeTarget,
                        projectPath: todo.project.pathWithNamespace, isDraft: isDraft)
                }
                BoardPinButton(pin: .todo(host: monitor.glab.resolvedHost,
                    username: monitor.glab.currentUsername, id: todo.id), settings: monitor.settings)
                if todo.targetType == .mergeRequest {
                    CopyMergeRequestLinkButton(url: todo.targetURL, placement: .header)
                }
                moreMenu
            }
        }
        .zIndex(1)
    }

    private var moreMenu: some View {
        BoardActionsMenu { menuItems }
    }

    @ViewBuilder private var menuItems: some View {
        Button { showingDetails = true } label: {
            Label { Text(.Board.boardDetails) } icon: { Image(systemName: "rectangle.expand.vertical") }
        }
        OpenInGitLabMenuLink(url: todo.targetURL)
        Button { monitor.markDoneWithUndo(todo) } label: {
            Label { Text(.Board.boardEventMarkRead) } icon: { Image(systemName: "checkmark") }
        }
        .disabled(monitor.isAssessingNotice(todo))
        if todo.targetType == .mergeRequest {
            CopyMergeRequestLinkButton(url: todo.targetURL)
            AssistantContextMenu(mergeRequestURL: todo.targetURL, settings: monitor.settings)
        }
    }
}

/// A merge requirement that someone else must satisfy; the lock marks it as a blocker, not app work.
struct BoardRequirementLine: View {
    let text: LocalizedStringResource
    var isMuted = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "lock").foregroundStyle(.secondary).frame(width: 14)
            Text(text).foregroundStyle(isMuted ? Color.secondary : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

struct MRCardStatusLine: View {
    let status: MRCardPresentation.BoardStatus
    let muted: Bool
    let approved: Bool
    var neutralHelp: Text?

    var body: some View {
        Group {
            switch status {
            case let .working(message, started, effect, detail):
                MRActivityStatus(status: message.rendered, startedAt: started, effect: effect, detail: detail?.rendered)
            case .refreshFailure(let failures):
                Label {
                    Text(verbatim: RefreshFailure.label(failures) ?? String(localized: .AutomationProgress.progressRefreshFailed))
                } icon: { Image(systemName: "arrow.clockwise") }
                    .help(RefreshFailure.help(failures) ?? "")
            case let .waiting(requirements, people):
                VStack(alignment: .leading, spacing: 5) {
                    if let people {
                        WaitingPeopleLabel(message: people.remote).foregroundStyle(muted ? Color.secondary : Color.primary)
                    }
                    ForEach(Array(requirements.enumerated()), id: \.offset) { _, requirement in
                        BoardRequirementLine(text: requirement, isMuted: muted)
                    }
                }
                .font(.callout)
            case .people(let message):
                PeopleMessageLabel(message: message.remote)
                    .font(.callout).foregroundStyle(muted || approved ? Color.secondary : Color.primary)
            case .neutral(let message):
                let label = Text(message).font(.callout).foregroundStyle(muted ? Color.secondary : Color.primary).lineLimit(2)
                if let neutralHelp { label.help(neutralHelp) }
                else { label }
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }
}

struct BoardWaitingRequirements: View {
    let waiting: MRWaitingStatus
    var isMuted = false

    var body: some View {
        ForEach(Array(waiting.requirements.enumerated()), id: \.offset) { index, line in
            if index == 0, let message = waiting.reviewerPeopleMessage {
                WaitingPeopleLabel(message: message)
                    .foregroundStyle(isMuted ? Color.secondary : Color.primary)
            } else {
                BoardRequirementLine(text: line, isMuted: isMuted)
            }
        }
    }
}

struct AssignedMergeRequestClaimButton: View {
    let request: GitLabMergeRequest
    let monitor: TodoMonitorService
    @State private var confirming = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                confirming = true
                failed = false
                Task {
                    failed = !(await monitor.confirmAssignedOwnership(of: request))
                    confirming = false
                }
            } label: {
                MRActionProgressLabel(working: confirming, workingTitle: .Board.boardAssignmentClaimChecking) {
                    Text(.Board.boardAssignmentClaim)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(confirming)
            if failed {
                Text(.Board.boardAssignmentClaimFailed).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
