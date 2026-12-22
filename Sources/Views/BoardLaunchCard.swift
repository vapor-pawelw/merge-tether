import MergeTetherRemote
import SwiftUI

extension BoardLaunchSnapshot.Card {
    @MainActor init(row: MergeRequestBoardSnapshot.Row, monitor: TodoMonitorService, reviewing: Bool) {
        let model = MRCardPresentation(row: row, monitor: monitor, allowsRemoval: reviewing)
        let decisions = BusinessDecisionPresentation(row: row, monitor: monitor)
        let decisionHoldsWork = decisions.primary?.holdsWork == true || decisions.replaces(model.humanAction)
        let focus = model.boardFocus(held: decisionHoldsWork)
        self.init(requestID: row.id, url: row.displayURL, title: row.displayTitle,
            author: ReviewingContext(row: row).author, assignees: row.displayRequest?.displayAssignees ?? [])
        finished = .init(row.displayRequest)
        isDraft = row.isDraft && finished == nil
        review = focus.review
        approvalNotice = focus.approvalChange
        timeline = focus.chain?.withoutCommentExcerpts
        pendingDrafts = focus.pendingDrafts
        chips = model.chips(for: focus.chain?.style)
        mergeStage = model.mergeStage
        retryMessages = model.retryMessages
        confirmationFailure = model.confirmationState?.failureMessage
        waitsForClaim = row.waitsForAssignmentClaim
        draftsInPreparation = !row.item.drafts.isEmpty && !monitor.attention.draftWorkerIDs(for: row.id).isEmpty
        reviewApprovedByViewer = model.showsReviewApprovalOutline
        suggestsApprovalRemoval = model.suggestsApprovalRemoval
        nextStepExplainsStatus = model.cardNeutralStatus != nil && model.nextStepExplainsReviewStatus
        let launchReason = model.reviewLaunchMessage(workflows: monitor.settings.workflowActivity, intents: monitor.settings.mrActionIntents)
        if let chain = focus.chain {
            if model.working, !model.showsMergeProgress, !chain.replaces.contains(.launchReason), let launchReason {
                nextStep = launchReason
            } else if chain.showsNextStep {
                nextStep = model.cardNextMessage
            }
        } else if focus.review == nil, decisions.primary?.holdsWork != true {
            nextStep = model.cardNextMessage
        }
        status = model.boardStatus(activityDetail: launchReason)
        let policy = MREffectivePolicySummary.presentation(for: model, monitor: monitor)
        let hiddenRules = [model.message, model.nextStep ?? "", model.mergeStage.map { String(localized: $0.title) } ?? "",
            policy.submissionTitle.map { String(localized: $0) } ?? ""]
        holds = policy.rules.cardClauses.filter { !hiddenRules.contains(String(localized: $0.message)) }
        let username = monitor.glab.currentUsername
        viewer = username
        isOwn = row.isOwnMergeRequest(viewer: username)
        reviewers = row.displayRequest?.reviewers
        approval = row.displayItem.approvalProgress.map(Approval.init)
        issues = monitor.issueTags(for: row.displayRequest)
        dependencies = .init(summary: row.displayItem.dependencies, projectID: row.id.projectID)
        attention = decisions.replaces(model.humanAction) ? nil : model.humanAction?.explanationMessage
        if let action = Self.previewAction(model: model, hidesHumanAction: decisions.replaces(model.humanAction)) {
            primaryAction = action
        }
        decision = decisions.primary.map { .init(message: $0.cardMessage, pending: $0.isPending, action: $0.actionLabel) }
        hasAgentContext = monitor.agentContextText(for: row.item)?.isEmpty == false
        pinned = BoardCardPin.mergeRequest(host: monitor.glab.resolvedHost, username: username,
            projectID: row.id.projectID, iid: row.id.iid).map(monitor.settings.boardPins.contains) == true
        isNew = reviewing && monitor.isNewReviewAssignment(row)
        needsAttention = row.needsAttention
        group = monitor.boardActivityGroup(for: row)
        showsAutomationSection = row.manualOrderEntry?.group.activity.grouping == .withoutAutomation
        boardAutomationEnabled = row.manualOrderEntry?.group.automationEnabled == true
        promotedReview = row.manualOrderEntry?.promotedReview == true
        if finished == nil,
           let target = monitor.scopeTarget(projectID: row.id.projectID, iid: row.id.iid, url: row.displayURL) {
            let editor = MRAutomationScopeEditor(monitor: monitor, target: target,
                projectPath: row.displayURL.gitLabProjectPath, isDraft: row.isDraft)
            automationEnabled = editor.isAvailable ? editor.summary.active : nil
            overridesAutomation = editor.choice != .default || monitor.settings.independentApprovalPreferences[target] != nil
            automaticApprovalOff = monitor.settings.independentApprovalPreferences[target] == .off
            if let head = row.displayRequest?.sha {
                approvedWithOpenFindings = monitor.settings.hasAutomaticApprovalWithOpenFindings(for: target, head: head)
            }
            if isNew { intakeNotice = monitor.settings.reviewAssignments.incomingReviewFilter.notice(for: target) }
        }
    }

    @MainActor init(hidden review: HiddenReview, monitor: TodoMonitorService) {
        let display = monitor.hiddenReviewDisplay(review)
        let request = display.request
        let url = review.url
        self.init(requestID: .init(projectID: review.target.projectID, iid: review.target.iid ?? 0),
            url: url, title: request?.title ?? review.title, author: request?.author, assignees: request?.displayAssignees ?? [])
        isDraft = request?.isDraft == true
        reviewers = request?.reviewers
        approval = display.approvals.map(Approval.init)
        viewer = review.target.username
        isOwn = review.isOwnMergeRequest == true
        hidden = true
    }

    @MainActor private static func previewAction(model: MRCardPresentation, hidesHumanAction: Bool) -> Action? {
        guard !hidesHumanAction else { return nil }
        switch model.boardPrimary {
        case .claim: return .init(title: .Board.boardAssignmentClaim, destination: .overview)
        case .stop: return .init(title: .AssistantJobs.assistantJobsStop, destination: .assistantRuns)
        case .merge: return model.mergeControls.action.map { .init(title: $0.title, destination: .overview) }
        case .markReady: return .init(title: .Remote.remoteMarkReady, destination: .overview)
        case .feedback: return .init(title: .MRHumanAction.mrHumanActionActionReviewFeedback, destination: .feedback)
        case .none: return nil
        case .workflow:
            guard let title = model.reviewDecisionLabel ?? model.actionLabel else { return nil }
            let destination: RemoteCardCTA.Destination
            if let human = model.humanAction { destination = human.remoteDestination }
            else {
                destination = switch model.reviewingContext.nextStep {
                case .reviewComments: .drafts
                case .viewRun: .assistantRuns
                case .viewDiscussions, .monitoring: .discussions
                default: .overview
                }
            }
            return .init(title: title, destination: destination)
        }
    }

}

/// The saved presentation uses the same native labels and badges as the live board.
struct BoardLaunchCard: View {
    let card: BoardLaunchSnapshot.Card
    var onOpen: ((CommandCenterMRDetailSection) -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    private var contentOpacity: Double { card.isDraft || card.hidden ? 0.5 : 1 }
    private var newReviewTint: Color {
        colorScheme == .dark ? Color(red: 0.38, green: 0.88, blue: 0.77) : Color(red: 0.04, green: 0.39, blue: 0.33)
    }
    private var covered: [RemoteCardStepStyle.Element] { card.timeline?.replaces ?? [] }

    @ViewBuilder var body: some View {
        if let onOpen {
            contents.boardCardInteraction(title: card.title, repositoryPath: card.url.gitLabProjectPath,
                iid: card.requestID.iid, gitLabURL: card.url, background: background,
                backgroundOpacity: contentOpacity, onActivate: { onOpen(.overview) })
        } else {
            contents.background(background.opacity(contentOpacity), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var background: Color {
        colorScheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(white: 0.95)
    }

    private var contents: some View {
        MRCardMetadataLayout(peopleFirst: true) {
            author
            controls
            BoardMRReferenceLine(iid: card.requestID.iid, projectID: card.requestID.projectID, service: card.url.requestProvider,
                repositoryPath: card.url.gitLabProjectPath, contentOpacity: contentOpacity,
                draftTint: card.isDraft ? draftTint : nil)
            if let onOpen {
                BoardCardButton(gitLabURL: card.url, onActivate: { onOpen(.overview) }) { title }
            } else {
                title
            }
            badges
            if !card.hidden { status.opacity(contentOpacity) }
        }
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .padding(.bottom, card.hidden ? 0 : 4)
        .overlay {
            RoundedRectangle(cornerRadius: 8).strokeBorder(outline, lineWidth: 1)
                .opacity(contentOpacity)
                .allowsHitTesting(false)
        }
        .contextMenu {
            OpenInGitLabMenuLink(url: card.url, showsOptionClick: false)
            CopyMergeRequestLinkButton(url: card.url)
        }
        .environment(\.gitLabPersonSourceURL, card.url)
        .environment(\.gitLabViewerUsername, card.viewer)
    }

    private var outline: Color {
        if card.isNew { return newReviewTint.opacity(0.65) }
        if card.reviewApprovedByViewer { return ApprovalBadgeColor.reviewOutline(in: colorScheme) }
        return .primary.opacity(0.14)
    }

    private var draftTint: Color {
        colorScheme == .dark ? Color(red: 0.79, green: 0.70, blue: 0.92) : Color(red: 0.38, green: 0.27, blue: 0.52)
    }

    private var title: some View {
        BoardCardTitle(title: card.title, titleColor: card.group.isInLowerSection || card.hidden ? .secondary : .primary)
            .opacity(contentOpacity)
    }

    private var author: some View {
        HStack(spacing: 0) {
            if let author = card.author {
                BoardCardAuthor(author: author, assignees: card.assignees, contentOpacity: contentOpacity)
            } else if !card.isOwn {
                PersonAvatar(url: nil, size: 16).opacity(contentOpacity)
                    .accessibilityLabel(Text(.ReviewingContext.reviewingAuthorUnknown))
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            if card.pinned {
                BoardCardActionIcon(systemName: "pin.fill").foregroundStyle(Color.accentColor)
            }
            if let active = card.automationEnabled {
                BoardCardActionIcon(systemName: active ? "play.fill" : "pause.fill")
                    .foregroundStyle(card.overridesAutomation ? .orange : active ? Color.accentColor : Color.secondary)
                    .accessibilityLabel(Text(active ? .Menu.menuScopeActive : .Menu.menuScopePaused))
            }
            CopyMergeRequestLinkButton(url: card.url, placement: .header)
            BoardActionsMenu {
                if let onOpen { Button(.Board.boardDetails) { onOpen(.overview) } }
                OpenInGitLabMenuLink(url: card.url, showsOptionClick: false)
                CopyMergeRequestLinkButton(url: card.url)
            }
        }
        .zIndex(1)
    }

    private var badges: some View {
        StatusFlowLayout(spacing: 8, centerRows: true) {
            if let state = card.finished {
                FinishedMergeRequestBadge(state: state)
            } else {
                BoardApprovalProgressBadge(progress: card.approval?.progress, reviewers: card.reviewers,
                    viewerUsername: card.viewer, isOwnMergeRequest: card.isOwn,
                    showsOpenFindingsApproval: { card.approvedWithOpenFindings }, automaticApprovalOff: card.automaticApprovalOff)
            }
            if !card.issues.isEmpty { MRIssueTag(issues: card.issues, mergeRequestURL: card.url) }
            if let dependencies = card.dependencies { MRDependencyBadge(dependencies: dependencies, requestURL: card.url) }
            if card.hasAgentContext, let onOpen {
                Button { onOpen(.overview) } label: { MRAgentContextBadgeLabel() }.buttonStyle(.plain)
            }
            if card.isNew {
                Label { Text(.Board.boardReviewAssignmentNew) } icon: {
                    Circle().fill(newReviewTint).frame(width: 5, height: 5)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(newReviewTint)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(newReviewTint.opacity(0.15), in: Capsule())
            }
        }
        .zIndex(1)
    }

    @ViewBuilder private var status: some View {
        if let finished = card.finished {
            Text(finished.status).font(.caption).foregroundStyle(.secondary)
        } else {
            openStatus
        }
    }

    @ViewBuilder private var openStatus: some View {
        if let stage = card.mergeStage, !covered.contains(.mergeStage) { MRMergeStageBanner(stage: stage) }
        if let notice = card.intakeNotice { IncomingReviewFilterNoticeView(notice: notice) }
        if card.waitsForClaim {
            Label(.Board.boardAssignmentAwaitingClaim, systemImage: "person.crop.circle.badge.exclamationmark")
                .labelStyle(BoardCardStatusLabelStyle()).font(.subheadline)
        }
        if let decision = card.decision { decisionCard(decision) }
        if let notice = card.approvalNotice?.remote { MRApprovalNoticeView(notice: notice) }
        if let summary = card.review?.remote {
            MRReviewSummaryView(summary: summary, requestURL: card.url, isApprovalNotice: card.suggestsApprovalRemoval,
                onOpenQuote: onOpen.map { open in { open(.reviewComment(noteID: $0)) } }) {
                if let onOpen, summary.kind == .blocker, !card.suggestsApprovalRemoval {
                    Button(.AutomationTimeline.viewDiscussions) { onOpen(.feedback) }.buttonStyle(.bordered)
                } else {
                    primaryAction
                }
            }
        } else if let attention = card.attention, !covered.contains(.attention) {
            MergeRequestAttentionCallout(message: attention.rendered).font(.callout.weight(.medium)).lineLimit(3)
        }
        if card.draftsInPreparation { DraftPreparationWarning() }
        if let drafts = card.pendingDrafts {
            Label {
                if let people = drafts.peopleMessage { PeopleMessageLabel(message: people) }
                else { Text(drafts.message) }
            } icon: { Image(systemName: "text.bubble").foregroundStyle(.secondary) }
                .font(.callout).labelStyle(BoardCardStatusLabelStyle())
                .layoutValue(key: MRCardContentSpacing.self, value: 8)
        }
        if let failure = card.confirmationFailure {
            Label(failure, systemImage: "exclamationmark.triangle")
                .labelStyle(BoardCardStatusLabelStyle()).font(.subheadline)
        }
        MRAutomaticRetryNotices(messages: card.retryMessages.map(\.rendered))
        if card.review == nil, !covered.contains(.status), let status = card.status {
            MRCardStatusLine(status: status, muted: card.group.isInLowerSection, approved: card.reviewApprovedByViewer)
        }
        if let timeline = card.timeline {
            MRCardTimeline(steps: timeline.labels, current: timeline.current, style: timeline.style,
                startedAt: activityStarted, onOpenDiscussion: onOpen.map { open in
                    { noteID in open(noteID.map { .reviewComment(noteID: $0) } ?? .discussions) }
                })
        }
        if let next = card.nextStep {
            Text(verbatim: next.rendered).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .layoutValue(key: MRCardContentSpacing.self, value: card.nextStepExplainsStatus ? 4 : MRCardContentSpacing.defaultValue)
        }
        if !card.holds.isEmpty {
            StatusFlowLayout(spacing: 5) {
                ForEach(Array(card.holds.enumerated()), id: \.offset) { _, hold in
                    MREffectivePolicyPill(message: hold.message, symbol: hold.symbol, isHold: hold.isHold)
                }
            }
        }
        if !card.chips.isEmpty || (card.primaryAction != nil && card.review == nil) {
            HStack(spacing: 8) {
                StatusFlowLayout(spacing: 5) {
                    ForEach(Array(card.chips.enumerated()), id: \.offset) { _, chip in
                        BoardStatusChip(title: chip.title, symbol: chip.symbol)
                    }
                }
                Spacer(minLength: 0)
                if card.review == nil { primaryAction }
            }
        }
    }

    private var activityStarted: Date? {
        if case .working(_, let started, _, _)? = card.status { return started }
        return nil
    }

    private func decisionCard(_ decision: BoardLaunchSnapshot.Card.Decision) -> some View {
        let tint = decision.pending ? Color.orange : Color.secondary
        return VStack(alignment: .leading, spacing: 8) {
            BusinessDecisionHeading(pending: decision.pending)
            Text(verbatim: decision.message).font(.callout).fixedSize(horizontal: false, vertical: true)
            if let onOpen {
                Button { onOpen(.feedback) } label: { Text(decision.action) }.buttonStyle(.bordered)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(tint.opacity(0.3)).allowsHitTesting(false)
        }
    }

    @ViewBuilder private var primaryAction: some View {
        if let action = card.primaryAction, let onOpen {
            Button { onOpen(section(for: action.destination)) } label: { Text(action.title).lineLimit(1) }
                .buttonStyle(.borderedProminent)
                .help(Text(.Board.boardDetails))
        }
    }

    private func section(for destination: RemoteCardCTA.Destination) -> CommandCenterMRDetailSection {
        switch destination {
        case .drafts: .drafts
        case .discussions, .feedback: .feedback
        case .assistantRuns: .assistantRuns
        default: .overview
        }
    }
}
