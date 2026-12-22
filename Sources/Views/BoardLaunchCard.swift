import MergeTetherRemote
import SwiftUI

extension BoardLaunchSnapshot.Card {
    @MainActor init(row: MergeRequestBoardSnapshot.Row, monitor: TodoMonitorService, reviewing: Bool) {
        let model = MRCardPresentation(row: row, monitor: monitor, allowsRemoval: reviewing)
        let decisions = BusinessDecisionPresentation(row: row, monitor: monitor)
        let original = RemoteCard(id: row.displayURL.absoluteString, title: row.displayTitle,
                                  project: row.displayURL.gitLabProjectPath, url: row.displayURL)
        let projected = RemoteBoardAdapter.presentation(original, model: model,
            decisionHoldsWork: decisions.primary?.holdsWork == true || decisions.replaces(model.humanAction))
        var text = projected.presentation ?? .init(repository: original.project)
        if !model.working && !model.refreshFailed && text.statusContext?.finished == nil {
            text.status = model.cardNeutralStatus.map { String(localized: $0) }
        }
        text.nextStep = model.cardNextStep
        text.secondaryCTA = nil
        text.additionalCTAs = nil
        text.chips = model.chips(for: text.stepStyle).map {
            .init(title: String(localized: $0.title), symbol: $0.symbol)
        }
        if let reason = model.reviewLaunchReason(workflows: monitor.settings.workflowActivity, intents: monitor.settings.mrActionIntents) {
            var context = text.statusContext ?? .init()
            context.activityDetail = reason
            text.statusContext = context
        }
        self.init(requestID: row.id, url: row.displayURL, title: row.displayTitle, text: text)
        let username = monitor.glab.currentUsername
        viewer = username
        isOwn = row.isOwnMergeRequest(viewer: username)
        reviewers = row.displayRequest?.reviewers
        approval = row.displayItem.approvalProgress.map(Approval.init)
        issues = monitor.issueTags(for: row.displayRequest)
        dependencies = projected.dependencies
        attention = model.message.isEmpty || decisions.replaces(model.humanAction) ? nil : model.message
        if model.boardPrimary != .none, !decisions.replaces(model.humanAction), let action = projected.primaryCTA {
            primaryAction = .init(title: action.title, destination: action.destination)
        }
        decision = decisions.primary.map { .init(message: $0.cardMessage, pending: $0.isPending,
                                                  action: String(localized: $0.actionLabel)) }
        pinned = BoardCardPin.mergeRequest(host: monitor.glab.resolvedHost, username: username,
            projectID: row.id.projectID, iid: row.id.iid).map(monitor.settings.boardPins.contains) == true
        isNew = reviewing && monitor.isNewReviewAssignment(row)
        needsAttention = row.needsAttention
        group = monitor.boardActivityGroup(for: row)
        showsAutomationSection = row.manualOrderEntry?.group.activity.grouping == .withoutAutomation
        boardAutomationEnabled = row.manualOrderEntry?.group.automationEnabled == true
        promotedReview = row.manualOrderEntry?.promotedReview == true
        if text.statusContext?.finished == nil,
           let target = monitor.scopeTarget(projectID: row.id.projectID, iid: row.id.iid, url: row.displayURL) {
            let editor = MRAutomationScopeEditor(monitor: monitor, target: target,
                projectPath: row.displayURL.gitLabProjectPath, isDraft: row.isDraft)
            automationEnabled = editor.isAvailable ? editor.summary.active : nil
        }
    }

    @MainActor init(hidden review: HiddenReview, monitor: TodoMonitorService) {
        let display = monitor.hiddenReviewDisplay(review)
        let request = display.request
        let url = review.url
        let text = RemoteCardText(author: request?.author.name, repository: url.gitLabProjectPath,
            isDraft: request?.isDraft, authorUsername: request?.author.username, authorAvatarURL: request?.author.avatarURL,
            assignees: request?.displayAssignees.map(\.remotePerson))
        self.init(requestID: .init(projectID: review.target.projectID, iid: review.target.iid ?? 0),
            url: url, title: request?.title ?? review.title, text: text)
        reviewers = request?.reviewers
        approval = display.approvals.map(Approval.init)
        viewer = review.target.username
        isOwn = review.isOwnMergeRequest == true
        hidden = true
    }
}

/// The saved presentation uses the same native labels and badges as the live board.
struct BoardLaunchCard: View {
    let card: BoardLaunchSnapshot.Card
    var onOpen: ((CommandCenterMRDetailSection) -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    private var contentOpacity: Double { card.text.isDraft == true || card.hidden ? 0.5 : 1 }
    private var newReviewTint: Color {
        colorScheme == .dark ? Color(red: 0.38, green: 0.88, blue: 0.77) : Color(red: 0.04, green: 0.39, blue: 0.33)
    }
    private var covered: [RemoteCardStepStyle.Element] { card.text.stepStyle?.replaces ?? [] }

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
                draftTint: card.text.isDraft == true ? draftTint : nil)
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
        if card.text.reviewApprovedByViewer == true { return ApprovalBadgeColor.reviewOutline(in: colorScheme) }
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
            if card.text.author != nil || card.text.authorUsername != nil {
                PersonLabel(person: .init(name: card.text.author, username: card.text.authorUsername, avatarURL: card.text.authorAvatarURL),
                    contentOpacity: contentOpacity).font(.caption)
            } else if !card.isOwn {
                PersonAvatar(url: nil, size: 16).opacity(contentOpacity)
                    .accessibilityLabel(Text(.ReviewingContext.reviewingAuthorUnknown))
            }
            BoardAssigneesBadge(assignees: (card.text.assignees ?? []).map(PersonIdentity.init), contentOpacity: contentOpacity)
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            if card.pinned {
                BoardCardActionIcon(systemName: "pin.fill").foregroundStyle(Color.accentColor)
            }
            if let active = card.automationEnabled {
                BoardCardActionIcon(systemName: active ? "play.fill" : "pause.fill")
                    .foregroundStyle(active ? Color.accentColor : Color.secondary)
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
            if let finished = card.text.statusContext?.finished,
               let state = MergeRequestFinishedState(rawValue: finished.rawValue) {
                FinishedMergeRequestBadge(state: state)
            } else {
                BoardApprovalProgressBadge(progress: card.approval?.progress, reviewers: card.reviewers,
                    viewerUsername: card.viewer, isOwnMergeRequest: card.isOwn)
            }
            if !card.issues.isEmpty { MRIssueTag(issues: card.issues, mergeRequestURL: card.url) }
            if let dependencies = card.dependencies { MRDependencyBadge(dependencies: dependencies, requestURL: card.url) }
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
        let text = card.text
        if let stage = text.statusContext?.mergeStage, !covered.contains(.mergeStage) {
            switch stage.kind {
            case .merging: MRMergeStageBanner(stage: .merging)
            case .inTrain: MRMergeStageBanner(stage: .inTrain)
            case .queued: MRMergeStageBanner(stage: .queued)
            }
        }
        if let decision = card.decision { decisionCard(decision) }
        if let summary = text.reviewSummary {
            MRReviewSummaryView(summary: summary, requestURL: card.url, onOpenQuote: onOpen.map { open in
                { open(.reviewComment(noteID: $0)) }
            }) {
                if let onOpen, summary.kind == .blocker {
                    Button(.AutomationTimeline.viewDiscussions) { onOpen(.feedback) }.buttonStyle(.bordered)
                } else {
                    primaryAction
                }
            }
        } else if let attention = card.attention, !covered.contains(.attention) {
            MergeRequestAttentionCallout(message: attention).font(.callout.weight(.medium)).lineLimit(3)
        }
        if let pending = text.pendingDrafts {
            Label {
                if let message = text.pendingDraftsPeopleMessage { PeopleMessageLabel(message: message) }
                else { Text(verbatim: pending) }
            } icon: { Image(systemName: "text.bubble").foregroundStyle(.secondary) }
                .font(.callout).labelStyle(BoardCardStatusLabelStyle())
        }
        MRAutomaticRetryNotices(messages: (text.statusContext?.notices ?? []).map(\.title))
        if text.reviewSummary == nil, !covered.contains(.status), text.statusContext?.mergeStage?.kind != .merging {
            statusLine
        }
        if let steps = text.steps, let current = text.currentStep, let style = text.stepStyle {
            MRCardTimeline(steps: steps, current: current, style: style, startedAt: text.statusContext?.activityStartedAt,
                onOpenDiscussion: onOpen.map { open in { _ in open(.discussions) } })
        }
        if text.reviewSummary == nil, text.stepStyle == nil || text.stepStyle?.showsNextStep == true, let next = text.nextStep {
            Text(verbatim: next).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if !text.chips.isEmpty || (card.primaryAction != nil && text.reviewSummary == nil) {
            HStack(spacing: 8) {
                StatusFlowLayout(spacing: 5) {
                    ForEach(Array(text.chips.enumerated()), id: \.offset) { _, chip in
                        BoardStatusChip(title: .init(stringLiteral: chip.title), symbol: chip.symbol)
                    }
                }
                Spacer(minLength: 0)
                if text.reviewSummary == nil { primaryAction }
            }
        }
    }

    private func decisionCard(_ decision: BoardLaunchSnapshot.Card.Decision) -> some View {
        let tint = decision.pending ? Color.orange : Color.secondary
        return VStack(alignment: .leading, spacing: 8) {
            BusinessDecisionHeading(pending: decision.pending)
            Text(verbatim: decision.message).font(.callout).fixedSize(horizontal: false, vertical: true)
            if let onOpen {
                Button { onOpen(.feedback) } label: { Text(verbatim: decision.action) }.buttonStyle(.bordered)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(tint.opacity(0.3)).allowsHitTesting(false)
        }
    }

    @ViewBuilder private var statusLine: some View {
        let text = card.text
        if text.working, let status = text.status {
            MRActivityStatus(status: status, startedAt: text.statusContext?.activityStartedAt,
                detail: covered.contains(.launchReason) ? nil : text.statusContext?.activityDetail)
                .font(.caption).foregroundStyle(.secondary)
        } else if let requirements = text.requirements, !requirements.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(requirements.enumerated()), id: \.offset) { index, requirement in
                    if index == 0, let people = text.requirementPeopleMessage {
                        WaitingPeopleLabel(message: people).foregroundStyle(card.group.isInLowerSection ? .secondary : .primary)
                    } else {
                        BoardRequirementLine(text: .init(stringLiteral: requirement), isMuted: card.group.isInLowerSection)
                    }
                }
            }
            .font(.callout)
        } else if let message = text.statusPeopleMessage {
            PeopleMessageLabel(message: message).font(.callout).foregroundStyle(text.reviewApprovedByViewer == true ? .secondary : .primary)
        } else if let status = text.status {
            Text(verbatim: status).font(.callout).foregroundStyle(card.group.isInLowerSection ? .secondary : .primary).lineLimit(2)
        }
    }

    @ViewBuilder private var primaryAction: some View {
        if let action = card.primaryAction, let onOpen {
            Button { onOpen(section(for: action.destination)) } label: { Text(verbatim: action.title).lineLimit(1) }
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
