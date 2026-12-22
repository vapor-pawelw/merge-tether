import AppKit
import MergeTetherRemote
import SwiftUI

enum CommandCenterMRDetailSection: Hashable {
    case overview, drafts, assistantRuns, feedback, discussions
    case reviewComment(noteID: Int)

    var title: LocalizedStringResource {
        switch self {
        case .overview: .CommandCenter.commandCenterOverview
        case .drafts: .CommandCenter.commandCenterConfirmations
        case .assistantRuns: .AutomationHistory.automationHistoryTitle
        case .feedback: .CommandCenter.commandCenterFeedback
        case .discussions, .reviewComment: .MRDiscussions.mrDiscussionsTitle
        }
    }

    @MainActor
    func showsNextStep(for presentation: MRCardPresentation, isRecheckingFeedback: Bool) -> Bool {
        let row = presentation.row
        guard MergeRequestFinishedState(row.displayRequest) == nil else { return false }
        let item = row.item
        if isRecheckingFeedback || !item.drafts.isEmpty || presentation.humanAction != nil { return true }
        if item.needsConfirmation && (item.requiresCommentReview || item.canApprove || !presentation.working) { return true }
        return self == .drafts && !presentation.working
    }
}

struct CommandCenterMRDetail: View {
    let item: MergeRequestAttentionMonitor.Item
    let monitor: TodoMonitorService
    var initialSection: CommandCenterMRDetailSection = .overview

    var body: some View {
        // Resolve the shared board projection once, outside layout-driven child updates.
        let selected = CommandCenterDisplayFrame.Detail(item: item, board: monitor.boardSnapshot,
            host: monitor.glab.resolvedHost, username: monitor.glab.currentUsername)
        let jobs = jobs(for: selected.item)
        let row = selected.row ?? .init(item: selected.item, latestJob: jobs.first,
            intents: monitor.mrTodoIntents(for: selected.item),
            pipelineEvidence: jobs.first.flatMap { monitor.currentRequest(for: $0) },
            pipelineEvidenceCheckedAt: monitor.currentPipelineEvidenceDate)
        let presentation = MRCardPresentation(row: row, monitor: monitor, allowsRemoval: selected.isReviewed)
        let required = selected.row?.presented.humanActionRequired ?? needsHumanAttention
        CommandCenterMRDetailContent(item: selected.item, jobs: jobs, presentation: presentation,
            policy: MREffectivePolicySummary.presentation(for: presentation, monitor: monitor),
            isReviewed: selected.isReviewed,
            monitor: monitor, initialSection: initialSection, needsHumanAttention: required)
            .overlay(alignment: .bottomTrailing) {
                if let notice = monitor.automationToggleNotices.current,
                   case .approvalChanged(let target, _) = notice.kind,
                   target == monitor.scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url) {
                    AutomationToggleNoticeView(notice: notice, provider: monitor.provider) { monitor.automationToggleNotices.dismiss(notice.id) }
                        .padding(18)
                }
            }
    }

    private func jobs(for item: MergeRequestAttentionMonitor.Item) -> [AssistantAutomationRunner.Handoff] {
        guard let target = monitor.scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url) else { return [] }
        let work = AssistantAutomationRunner.MergeRequestWork(host: target.host, projectID: item.id.projectID, iid: item.id.iid)
        return monitor.assistantHandoffs.filter { job in
            job.key.work == work && job.key.username == target.username && !job.isObsoleteReminder
        }.sorted { $0.createdAt > $1.createdAt }
    }

    private var needsHumanAttention: Bool {
        guard let target = monitor.scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url) else { return false }
        let key = "\(target.host)/\(target.username)/mr/\(item.id.projectID)/\(item.id.iid)"
        return monitor.userAttention.items.contains { $0.id == key }
    }
}

private struct CommandCenterMRDetailContent: View {
    let item: MergeRequestAttentionMonitor.Item
    let jobs: [AssistantAutomationRunner.Handoff]
    let presentation: MRCardPresentation
    let policy: MREffectivePolicySummary.Presentation
    let isReviewed: Bool
    let monitor: TodoMonitorService
    let initialSection: CommandCenterMRDetailSection
    let needsHumanAttention: Bool
    @Environment(\.openSettings) private var openSettings
    @State private var isStartingReview = false
    @State private var reviewStartError: String?
    @State private var isRetrying = false
    @State private var retryError: String?
    @State private var isResettingReview = false
    @State private var discussionStore = MRDiscussionStore()
    @State private var publicationSession = DraftPublicationSession()
    @State private var detailsExpanded = false
    @State private var usageExpanded = false
    @State private var feedbackExpanded = false
    @State private var commentsExpanded = true
    @State private var historyExpanded = false
    @State private var focusedJobID: UUID?
    @State private var historyNavigationID = UUID()
    @State private var pendingInitialAnchor: Anchor?
    @State private var initialDiscussionAttemptFinished = false
    @State private var isManuallyRefreshingDiscussions = false
    @State private var feedbackDecisionConfirmation: FeedbackDecisionConfirmation?
    @State private var isUpdatingFeedbackDecision = false
    @State private var feedbackDecisionError: String?
    @State private var feedbackRecheck: MRFeedbackRecheckProgress?
    @State private var originChangeFailed = false
    @State private var threadPublicationChangeFailed = false
    @State private var isDecidingAIReply = false
    @State private var aiReplyResult: LocalizedStringResource?
    @State private var regenerationPresentation: DraftRegenerationPresentation?
    @State private var commentEditor: CommentDraftEditorTarget?
    @State private var agentContext: MRAgentContextPresentation?
    @State private var discussionNavigation: MRDiscussionNavigation?
    @State private var expandedDiscussion: MRDiscussionNavigation?

    private enum Anchor: Hashable { case overview, drafts, comments, details, actions, feedbackStatus, assistantRuns }

    private var finishedState: MergeRequestFinishedState? { .init(presentationRow.displayRequest) }
    private var target: MRAutomationScope.Target? {
        monitor.scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url)
    }
    private var usageMergeRequest: AssistantUsageMergeRequest? {
        guard let target, let request = item.mergeRequest else { return nil }
        return .init(host: target.host, username: target.username, projectID: item.id.projectID, iid: item.id.iid,
            title: request.title, url: item.url.absoluteString)
    }
    private var presentationItem: MergeRequestAttentionMonitor.ItemPresentation { presentationRow.presented }
    private var presentationRow: MergeRequestBoardSnapshot.Row { presentation.row }
    private struct FeedbackDecisionConfirmation {
        let target: MRAutomationScope.Target
        var note: GitLabMergeRequestDiscussion.Note? = nil
        var summary = ""
        var reason = ""
        var isReset: Bool { note == nil }

        var message: String {
            guard let note else { return String(localized: .FeedbackSuggestions.feedbackSuggestionsResetExplanation) }
            let quote = note.body ?? ""
            let preview = quote.count > 600 ? String(quote.prefix(600)) + "…" : quote
            let author = note.author?.person.displayName ?? ""
            let concern = summary == reason ? summary : summary + "\n" + reason
            return String(localized: .FeedbackSuggestions.feedbackSuggestionsConcern) + "\n" + concern
                + "\n\n" + String(localized: .FeedbackSuggestions.feedbackSuggestionsComment)
                + " · " + author + " · #" + String(note.id ?? 0) + "\n" + preview
                + "\n\n" + String(localized: .FeedbackSuggestions.feedbackSuggestionsIgnoreExplanation)
        }
    }

    private var citationContext: MRCommentCitation.Context? {
        guard let target = discussionTarget else { return nil }
        return discussionStore.citationContext(target: target, request: item.mergeRequest,
            accountRevision: monitor.glab.accountRevision)
    }
    private var ignoredSuggestions: [IgnoredFeedbackSuggestion] {
        target.map { monitor.settings.feedbackSuggestionDecisions.entries(for: $0) } ?? []
    }

    private var showsPublication: Bool { finishedState == nil && !item.drafts.isEmpty }
    private var activeFeedbackRecheck: MRFeedbackRecheckProgress? {
        guard let feedbackRecheck, finishedState == nil,
              feedbackRecheck.isActive(for: target, revision: monitor.glab.accountRevision, refreshing: monitor.attention.isLoading,
                  phase: monitor.attention.authorFeedbackCoordinator?.status(projectID: item.id.projectID, iid: item.id.iid)?.phase)
        else { return nil }
        return feedbackRecheck
    }
    private var showsFeedbackDetails: Bool {
        finishedState == nil && presentationItem.authorFeedbackStatus?.hasVisibleDetails == true
    }
    private func initialDestinationIsReady(showsDecisions: Bool) -> Bool {
        guard let anchor = pendingInitialAnchor else { return false }
        // Decisions precede comments, so their position does not depend on the discussion load.
        return anchor == .drafts || (anchor == .feedbackStatus && showsDecisions)
            || (initialDiscussionAttemptFinished && !discussionStore.isLoading)
    }
    private var discussionTarget: MRDiscussionTarget? {
        guard let host = monitor.glab.resolvedHost, let username = monitor.glab.currentUsername,
              item.url.isGitLabMergeRequest(host: host, iid: item.id.iid) else { return nil }
        return .init(host: host, username: username, projectID: item.id.projectID, iid: item.id.iid, url: item.url)
    }
    private var isLoadingDiscussions: Bool {
        guard let discussionTarget else { return false }
        return !initialDiscussionAttemptFinished || isManuallyRefreshingDiscussions
            || (discussionStore.isLoading && discussionStore.hasCurrentTarget(discussionTarget, accountRevision: monitor.glab.accountRevision))
    }

    private var discussionCodeContext: MRDiscussionCodeContext? {
        guard let discussionTarget else { return nil }
        let request = presentationRow.displayRequest
        return .init(target: discussionTarget, accountRevision: monitor.glab.accountRevision,
            sourceProjectID: request?.sourceProjectID, targetProjectID: request?.targetProjectID, glab: monitor.glab)
    }

    var body: some View {
        let citationContext = self.citationContext
        let discussions = discussionSnapshot
        let row = presentationRow
        let humanAction = presentation.humanAction
        let decisions = BusinessDecisionPresentation(row: row, monitor: monitor)
        let feedbackRecheck = activeFeedbackRecheck
        let showsDecisions = initialSection.showsNextStep(for: presentation, isRecheckingFeedback: feedbackRecheck != nil)
        let failedFollowUp = showsDecisions ? humanAction?.failedFollowUp(in: row, jobs: jobs) : nil
        ScrollViewReader { proxy in
            let scrollView = ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header(presentation, showsDecisions: showsDecisions, showsFeedbackRecheck: failedFollowUp == nil && feedbackRecheck == nil,
                        isRecheckingFeedback: feedbackRecheck != nil).id(Anchor.overview)
                    BusinessDecisionPanel(presentation: decisions, monitor: monitor, detailed: true)
                    if row.waitsForAssignmentClaim, let request = row.displayRequest {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(.Board.boardAssignmentAwaitingClaim)
                            AssignedMergeRequestClaimButton(request: request, monitor: monitor)
                        }
                    } else if let confirmation = presentation.assignmentClaimConfirmation {
                        BoardStatusChip(title: confirmation.title, symbol: confirmation.symbol)
                    }
                    // The decision the user has to make leads; merge state and automation rules support it.
                    if showsDecisions && !decisions.replaces(humanAction) {
                        nextStep(proxy: proxy, citationContext: citationContext, discussions: discussions,
                            humanAction: humanAction, failedFollowUp: failedFollowUp, feedbackRecheck: feedbackRecheck).id(Anchor.drafts)
                    }
                    if let review = row.displayItem.approvalProgress?.emptyGitHubReview,
                       let request = row.displayRequest, review.matches(request),
                       monitor.glab.accountRevision == review.accountRevision, monitor.glab.resolvedHost == review.host,
                       monitor.glab.authenticatedUserID == review.userID, item.drafts.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(.DraftPublication.draftPublicationEmptyReview).font(.callout)
                            Link(destination: request.webURL) {
                                Text(.DraftPublication.draftPublicationOpenGitHub)
                            }
                        }
                    }
                    if finishedState == nil {
                        VStack(alignment: .leading, spacing: 8) {
                            MergeActionsView(item: item, monitor: monitor,
                                evidenceMatchesCatalogContext: presentationRow.evidenceMatchesCatalogContext,
                                actionsBlocked: isStartingReview || isRetrying, projectedControls: presentation.mergeControls, onReviewFeedback: {
                                    feedbackExpanded = showsFeedbackDetails
                                    commentsExpanded = true
                                    Task { await scroll(to: .feedbackStatus, proxy: proxy) }
                                }, showsExplanations: false,
                                showsReplySources: !(showsDecisions && showsFeedbackDetails),
                                showsFeedbackVerification: presentationItem.authorFeedbackStatus == nil && feedbackRecheck == nil,
                                showsStatusCard: true,
                                textFont: .callout,
                                coveredBlockers: shownRequirements(presentation)?.coveredBlockers.map(ManualMergeBlocker.prerequisite) ?? [],
                                hidesBlockedActions: presentation.working, highlightedSubmission: presentation.mergeStage?.submission, statusTrailer: {
                                    MREffectivePolicySummary(rowID: row.id, monitor: monitor, prepared: policy,
                                        excluding: [presentation.humanAction?.explanation ?? "",
                                            presentation.mergeStage.map { String(localized: $0.title) } ?? ""], holdsOnly: true)
                                }, additionalActions: { _ in EmptyView() })
                            supplementaryActions(citationContext: citationContext, reviewing: presentation.reviewingContext,
                                showsDecisions: showsDecisions)
                        }
                        .id(Anchor.actions)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        discussionThreads(discussions).id(Anchor.comments)
                        Divider()
                        MREventLogView(target: target, discussionTarget: discussionTarget, discussions: eventDiscussions,
                            monitor: monitor, initiallyExpanded: historyExpanded, initiallyExpandedJobID: focusedJobID,
                            readOnly: finishedState != nil,
                            openDiscussion: { openDiscussion(noteID: $0, discussionID: $1, in: discussions) })
                            .id(historyNavigationID).id(Anchor.assistantRuns)
                        Divider()
                        details.id(Anchor.details)
                        if let usageMergeRequest {
                            Divider()
                            DisclosureGroup(isExpanded: $usageExpanded) {
                                AssistantUsageMRDetailCost(mergeRequest: usageMergeRequest).padding(.top, 12)
                            } label: { Text(.AssistantUsage.assistantUsageDashboardTitle).font(.headline) }
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            let withInsets = scrollView.disclosureGroupStyle(MRDetailDisclosureStyle())
            .background(.background)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if finishedState == nil { selectedPublicationActions }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let target = originTarget, let change = monitor.commentOrigins.pending(for: target) {
                    CommentOriginResumeBanner(change: change, onUndo: {
                        do { try monitor.commentOrigins.undo(change.id) } catch { originChangeFailed = true }
                    }, onContinue: { Task { await monitor.commentOrigins.continueNow(change.id) } })
                }
            }
            let withTasks = withInsets.task(id: initialSection) {
                pendingInitialAnchor = nil
                if needsHumanAttention && presentationItem.authorFeedbackStatus?.needsAttention == true { feedbackExpanded = true }
                switch initialSection {
                case .overview: return
                case .discussions, .reviewComment:
                    commentsExpanded = true
                    pendingInitialAnchor = .comments
                case .drafts:
                    pendingInitialAnchor = showsDecisions ? .drafts : nil
                case .assistantRuns:
                    historyExpanded = true
                    focusedJobID = jobs.first?.id
                    historyNavigationID = UUID()
                    pendingInitialAnchor = .assistantRuns
                case .feedback:
                    if item.canConfirmReReview || item.reReviewReadiness?.hasConcreteConcerns == true {
                        pendingInitialAnchor = showsDecisions ? .drafts : .actions
                    } else if showsFeedbackDetails {
                        feedbackExpanded = true
                        pendingInitialAnchor = .feedbackStatus
                    } else {
                        commentsExpanded = true
                        pendingInitialAnchor = showsDecisions ? .drafts : .comments
                    }
                }
            }
            .task(id: initialDestinationIsReady(showsDecisions: showsDecisions)) {
                guard initialDestinationIsReady(showsDecisions: showsDecisions), let anchor = pendingInitialAnchor else { return }
                if case .reviewComment(let noteID) = initialSection {
                    if !openDiscussion(noteID: noteID, discussionID: nil, in: discussions) {
                        let onlyDrafts = showsPublication && discussions.remainingDiscussions.threads.isEmpty
                        await scroll(to: onlyDrafts ? .drafts : .comments, proxy: proxy)
                    }
                } else {
                    await scroll(to: anchor, proxy: proxy)
                }
                guard !Task.isCancelled else { return }
                pendingInitialAnchor = nil
            }
            .onPreferenceChange(MRDiscussionNavigation.Expanded.self) { expandedDiscussion = $0 }
            .task(id: expandedDiscussion) {
                guard let expandedDiscussion, expandedDiscussion == discussionNavigation else { return }
                proxy.scrollTo(expandedDiscussion.anchor, anchor: .top)
                discussionNavigation = nil
            }
            .task(id: discussionTarget) {
                initialDiscussionAttemptFinished = false
                monitor.requestIssueAssessment(for: presentationRow.displayRequest)
                guard let target = discussionTarget else {
                    discussionStore.clear()
                    initialDiscussionAttemptFinished = true
                    return
                }
                while !Task.isCancelled {
                    await loadDiscussions(target)
                    guard !Task.isCancelled else { return }
                    initialDiscussionAttemptFinished = true
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                }
            }
            let withObservers = withTasks.onChange(of: monitor.attention.confirmationStates[item.id]) { old, current in
                if current?.isBusy == true, current != .publishing { publicationSession.dismissResult() }
                if old?.isBusy == true && current?.isBusy != true { refreshDiscussions() }
            }
            .onChange(of: monitor.attention.displayAIOriginCoordinator?.revision) { _, _ in
                discussionStore.scheduleOriginReload(glab: monitor.glab)
            }
            .onChange(of: monitor.settings.automation.aiCommentCriteriaOverride) { _, _ in
                refreshDiscussions()
            }
            .onChange(of: monitor.commentOrigins.revision) { _, _ in
                discussionStore.scheduleOriginReload(glab: monitor.glab)
            }
            .onChange(of: jobs.first?.id) { _, _ in retryError = nil }
            .onChange(of: feedbackRecheck != nil) { _, checking in
                if !checking { self.feedbackRecheck = nil }
            }
            .onAppear {
                publicationSession.open(with: item.drafts, accountAvailable: discussionTarget != nil,
                    duplicateIDs: item.duplicateDraftIDs)
            }
            .onChange(of: item.drafts) { _, drafts in
                publicationSession.draftsChanged(drafts)
                discussionStore.scheduleOriginReload(glab: monitor.glab)
            }
            .onChange(of: monitor.glab.accountRevision) { _, _ in publicationSession.reset() }
            .onChange(of: discussionTarget) { _, _ in
                publicationSession.reset()
                discussionNavigation = nil
                regenerationPresentation = nil
                reviewStartError = nil
                feedbackDecisionConfirmation = nil
                feedbackDecisionError = nil
                self.feedbackRecheck = nil
            }
            .onChange(of: needsHumanAttention) { _, required in
                if required && presentationItem.authorFeedbackStatus?.needsAttention == true { feedbackExpanded = true }
            }
            .onDisappear {
                discussionStore.cancel()
                publicationSession.close()
            }
            decisionAlerts(withObservers)
            .sheet(item: $regenerationPresentation) { monitor.draftRegenerationSheet($0) }
            .sheet(item: $commentEditor) { target in
                CommentDraftEditor(target: target) { body in
                    try await monitor.attention.saveCommentDraft(target, body: body)
                }
            }
            .sheet(item: $agentContext) { $0.editor(monitor: monitor) }
            .environment(\.gitLabPersonSourceURL, item.url)
            .environment(\.gitLabViewerUsername, monitor.glab.currentUsername)
        }
    }

    private func decisionAlerts<Content: View>(_ content: Content) -> some View {
        let originAlertTitle = aiReplyResult ?? .MRDiscussions.mrDiscussionsOriginChangeFailed
        return content.alert(Text(feedbackDecisionConfirmation?.isReset == true
                ? .FeedbackSuggestions.feedbackSuggestionsResetTitle : .FeedbackSuggestions.feedbackSuggestionsIgnoreTitle),
                isPresented: Binding(get: { feedbackDecisionConfirmation != nil },
                    set: { if !$0 { feedbackDecisionConfirmation = nil } }), presenting: feedbackDecisionConfirmation) { choice in
                Button(role: .cancel) { feedbackDecisionConfirmation = nil } label: {
                    Text(.FeedbackSuggestions.feedbackSuggestionsCancel)
                }
                .keyboardShortcut(.defaultAction)
                Button(role: .destructive) { confirmFeedbackDecision(choice) } label: {
                    Text(choice.isReset ? .FeedbackSuggestions.feedbackSuggestionsResetConfirm
                         : .FeedbackSuggestions.feedbackSuggestionsIgnoreConfirm)
                }
            } message: { choice in Text(verbatim: choice.message) }
            .alert(Text(originAlertTitle), isPresented: $originChangeFailed) {
                Button(role: .cancel) { aiReplyResult = nil } label: { Text(.MRDiscussions.mrDiscussionsOriginCancel) }
            } message: {
                if aiReplyResult == nil { Text(.MRDiscussions.mrDiscussionsOriginChangeFailedMessage) }
            }
            .alert(Text(.CommentAuthorship.commentAuthorshipThreadChangeFailed), isPresented: $threadPublicationChangeFailed) {
                Button(role: .cancel) {} label: { Text(.MRDiscussions.mrDiscussionsOriginCancel) }
            }
    }

    private func scroll(to anchor: Anchor, proxy: ScrollViewProxy) async {
        // Disclosures must mount their content before its anchor can be located.
        await Task.yield()
        await Task.yield()
        guard !Task.isCancelled else { return }
        if anchor == .assistantRuns, let focusedJobID {
            proxy.scrollTo("job/\(focusedJobID)", anchor: .top)
        } else {
            let destination = anchor == .feedbackStatus && !showsFeedbackDetails ? Anchor.comments : anchor
            proxy.scrollTo(destination, anchor: .top)
        }
    }

    private var headerActions: some View {
        HStack(spacing: 0) {
            if finishedState == nil, let target = monitor.scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url) {
                BoardAutomationToggle(monitor: monitor, target: target, projectPath: item.url.gitLabProjectPath,
                    isDraft: presentationRow.isDraft, policy: policy.rules)
            }
            BoardPinButton(pin: .mergeRequest(host: monitor.glab.resolvedHost,
                username: monitor.glab.currentUsername, projectID: item.id.projectID, iid: item.id.iid),
                settings: monitor.settings)
            GitLabRefreshButton(monitor: monitor, itemID: item.id, placement: .header) {
                if let target = discussionTarget { await loadDiscussions(target) }
            }
            .buttonStyle(.plain)
            .boardHeaderControlHover()
            .accessibilityLabel(Text(.MRFreshness.mrFreshnessRefresh))
            CopyMergeRequestLinkButton(url: item.url, placement: .header)
            Link(destination: item.url) { BoardCardActionIcon(systemName: "arrow.up.right.square") }
                .buttonStyle(.plain)
                .boardHeaderControlHover()
                .help(Text(.CommandCenter.commandCenterOpenGitLab))
                .accessibilityLabel(Text(.CommandCenter.commandCenterOpenGitLab))
            headerMenu
        }
        .font(.callout).foregroundStyle(.secondary)
        .fixedSize()
        .zIndex(1)
    }

    private var headerIdentity: some View {
        let row = presentationRow
        let issues = monitor.issueTags(for: row.displayRequest)
        return MRCardMetadataLayout(peopleFirst: true) {
            HStack {
                if let author = ReviewingContext(row: row).author {
                    BoardCardAuthor(author: author, assignees: row.displayRequest?.displayAssignees ?? [])
                }
            }
            headerActions
            BoardMRReferenceLine(iid: item.id.iid, projectID: item.id.projectID, service: monitor.provider,
                repositoryPath: row.displayURL.gitLabProjectPath, draftTint: row.isDraft && finishedState == nil ? .secondary : nil)
            Text(verbatim: row.displayTitle).font(.title2.weight(.semibold))
                .multilineTextAlignment(.leading).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            StatusFlowLayout(spacing: 8, centerRows: true) {
                if finishedState == nil {
                    BoardMRApprovalBadge(row: row, monitor: monitor)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if !issues.isEmpty { MRIssueTag(issues: issues, mergeRequestURL: row.displayURL) }
                if let finishedState { FinishedMergeRequestBadge(state: finishedState) }
                MRAgentContextBadge(item: item, monitor: monitor, editor: $agentContext)
            }
            .zIndex(1)
        }
    }

    private var dependencyHoldReason: LocalizedStringResource? {
        guard let request = item.mergeRequest else { return nil }
        let context = MergeRequestDependencySummary.Context(request)
        guard let status = monitor.authoredMergeRequests.requests.first(where: {
            MergeRequestDependencySummary.Context($0.request) == context
        }) else { return nil }
        let hasDependencyBlocker = status.blockers.contains { blocker in
            switch blocker {
            case .dependencies, .stackTarget, .dependencyEvidence: true
            default: false
            }
        }
        return hasDependencyBlocker ? status.dependencyReadiness.holdReason : nil
    }

    private func header(_ progress: MRCardPresentation, showsDecisions: Bool,
                        showsFeedbackRecheck: Bool, isRecheckingFeedback: Bool) -> some View {
        let feedback = showsFeedbackRecheck ? presentationItem.authorFeedbackStatus : nil
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                headerIdentity
                if let request = presentationRow.displayRequest {
                    Label { Text(verbatim: request.sourceBranch + " → " + request.targetBranch) } icon: {
                        Image(systemName: "arrow.triangle.branch")
                    }
                    .font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(Text(.MRDiscussions.mrDiscussionsBranches(request.sourceBranch, request.targetBranch)))
                }
            }
            MergeRequestDescription(source: presentationRow.displayRequest?.description,
                title: .CommandCenter.commandCenterDescription, expandHint: .CommandCenter.commandCenterExpandDescription,
                collapseHint: .CommandCenter.commandCenterCollapseDescription)
            if let stage = progress.mergeStage {
                MRMergeStageBanner(stage: stage)
            }
            MRAutomaticRetryNotices(messages: progress.retryNotices)
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    if let finishedState {
                        Text(finishedState.status).font(.callout).foregroundStyle(.secondary)
                    } else {
                        // The Next step box below already states what needs attention.
                        let genericAttention = needsHumanAttention && progress.status == nil
                        if let waiting = shownRequirements(progress) {
                            VStack(alignment: .leading, spacing: 5) { BoardWaitingRequirements(waiting: waiting) }
                                .font(.callout)
                                .modifier(MRDetailStatusCard())
                        } else if !progress.working && (needsHumanAttention || progress.mergeStage == nil)
                                    && !(genericAttention && showsDecisions) {
                            Label {
                                if let message = progress.statusPeopleMessage {
                                    PeopleMessageLabel(message: message)
                                } else if let status = progress.status {
                                    Text(verbatim: status)
                                } else { Text(.CommandCenter.commandCenterStatusAttention) }
                            } icon: { Image(systemName: needsHumanAttention ? "exclamationmark.circle" : "arrow.triangle.pull") }
                            .font(.callout.weight(needsHumanAttention ? .medium : .regular))
                            .foregroundStyle(needsHumanAttention ? .orange : .secondary)
                            if progress.reviewCompletionInDetailsOnly, let nextStep = progress.nextStep {
                                Text(verbatim: nextStep).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        if progress.working, !progress.showsMergeProgress, let status = progress.status,
                           !(isRecheckingFeedback && progress.activityEffect == .aiCheck) {
                            MRActivityStatus(status: status,
                                startedAt: progress.activityStartedAt,
                                effect: progress.activityEffect,
                                detail: progress.reviewLaunchReason(workflows: monitor.settings.workflowActivity,
                                    intents: monitor.settings.mrActionIntents))
                            .font(.callout).foregroundStyle(.secondary)
                        } else if progress.refreshFailed {
                            Label { Text(verbatim: progress.refreshFailureLabel ?? String(localized: .AutomationProgress.progressRefreshFailed)) }
                                icon: { Image(systemName: "arrow.clockwise") }
                                .help(progress.refreshFailureHelp ?? "")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        if let reason = progress.reviewActionReason {
                            Text(verbatim: reason).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
            }
            if let dependencies = item.dependencies, dependencies.hasPresentation {
                MRDependencyRow(summary: dependencies, projectID: item.id.projectID, service: monitor.provider)
            }
            if let reason = dependencyHoldReason {
                Text(reason).font(.callout).foregroundStyle(.secondary)
            }
            if finishedState != nil {
                Button { monitor.acknowledgeFinishedMergeRequest(item) } label: { Text(.MRLifecycle.seen) }
                    .buttonStyle(.bordered).help(Text(.MRLifecycle.seenHelp))
            } else if monitor.canMarkMergeRequestReady(item) || feedback != nil {
                HStack(spacing: 10) {
                    MarkMergeRequestReadyButton(item: item, monitor: monitor).buttonStyle(.bordered)
                    if let feedback {
                        feedbackRecheckButton(feedback).buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    private func feedbackRecheckButton(_ feedback: AuthorFeedbackStatus, retryIntentID: UUID? = nil) -> some View {
        Button {
            guard activeFeedbackRecheck == nil,
                  confirmMRAction(.verifyFeedback, title: .AuthorFeedback.authorFeedbackRecheck, monitor: monitor),
                  let target else { return }
            monitor.attention.retryAuthorFeedback(item.id)
            if monitor.attention.isLoading {
                feedbackRecheck = .init(target: target, accountRevision: monitor.glab.accountRevision, retryIntentID: retryIntentID)
            }
        } label: {
            MRActionLabel(title: .AuthorFeedback.authorFeedbackRecheck, cta: .verifyFeedback)
        }
        .disabled(feedback.phase == .checking)
        .mrActionHelp(.verifyFeedback)
    }

    /// The card's requirement list, shown where the single waiting sentence used to be.
    private func shownRequirements(_ progress: MRCardPresentation) -> MRWaitingStatus? {
        guard !needsHumanAttention, !progress.working, let waiting = progress.waitingStatus,
              !waiting.requirements.isEmpty else { return nil }
        return waiting
    }

    private var headerMenu: some View {
        BoardActionsMenu {
            MRCommonMenuItems(item: item, monitor: monitor, agentContext: $agentContext,
                hideItem: (isReviewed || presentationRow.isOwnMergeRequest(viewer: monitor.glab.currentUsername))
                    && monitor.hideBoardTarget(for: presentationRow.displayItem) != nil ? presentationRow.displayItem : nil,
                reviewAssignment: isReviewed ? presentationRow.displayRequest : nil)
        }
    }

    private func nextStep(proxy: ScrollViewProxy, citationContext: MRCommentCitation.Context?,
                          discussions: MRDiscussionSnapshot, humanAction: MRHumanAction?,
                          failedFollowUp: MRHumanAction.FailedFollowUp?, feedbackRecheck: MRFeedbackRecheckProgress?) -> some View {
        let highlightsAttention = needsHumanAttention && (humanAction != nil || item.needsConfirmation)
        return VStack(alignment: .leading, spacing: 12) {
            Text(.CommandCenter.commandCenterNextStep).font(.headline)
            VStack(alignment: .leading, spacing: 12) {
                if let feedbackRecheck {
                    let assistant = monitor.settings.automation.assistant
                    if feedbackRecheck.retryIntentID != nil {
                        Text(.CommandCenter.commandCenterFollowUpStage).font(.caption).foregroundStyle(.secondary)
                    }
                    MRActivityStatus(status: MRActivity.agentStatus(.AuthorFeedback.authorFeedbackChecking, assistant: assistant),
                        startedAt: nil, effect: .aiCheck, assistant: assistant)
                } else if let failedFollowUp {
                    failedFollowUpStep(failedFollowUp, citationContext: citationContext, proxy: proxy)
                        .id(failedFollowUp.intent.id)
                } else if let action = humanAction {
                    if !item.needsConfirmation || (action.kind != .publication && action.kind != .approval) {
                        Text(verbatim: action.explanation).font(.body.weight(.medium)).foregroundStyle(.primary)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    if let detail = action.detail, detail != action.explanation,
                       AgentExplanation.summary(detail) != action.explanation, action.preparedReply == nil {
                        AgentDiagnosticDetails(reason: detail)
                    }
                    attentionSourceEvidence(for: action, citationContext: citationContext)
                    if action.action == .retryRun, let job = action.retryJob {
                        HStack {
                            retryStoppedRun(job, title: action.actionLabel).buttonStyle(.borderedProminent)
                            Button { openHistory(proxy: proxy) } label: {
                                Text(.MRHumanAction.mrHumanActionActionReviewRun)
                            }
                            .buttonStyle(.plain)
                        }
                    } else if action.action == .reviewRun {
                        Button { openHistory(proxy: proxy) } label: {
                            Text(action.actionLabel)
                        }
                    } else if action.action == .reviewDrafts, let reply = action.preparedReply {
                        Button {
                            withAnimation { proxy.scrollTo("prepared-reply-\(reply.draftID)", anchor: .top) }
                        } label: { Text(action.actionLabel) }
                            .buttonStyle(.borderedProminent)
                    } else if action.action == .retryDraftVerification {
                        Button {
                            guard confirmMRAction(.retryDraftVerification, title: action.actionLabel, monitor: monitor) else { return }
                            monitor.attention.retryDraftProofRecovery(item.id)
                        } label: {
                            MRActionLabel(title: action.actionLabel, cta: .retryDraftVerification)
                        }
                            .buttonStyle(.borderedProminent)
                            .mrActionHelp(.retryDraftVerification)
                    } else if action.action == .setupAssistant {
                        Button {
                            SettingsNavigation.shared.showCodingAgent(openSettings: { openSettings() })
                        } label: { Text(action.actionLabel) }
                    } else if action.action == .reviewIssue {
                        Button { detailsExpanded = true; Task { await scroll(to: .details, proxy: proxy) } } label: {
                            Text(action.actionLabel)
                        }
                    }
                } else if !item.needsConfirmation && !showsPublication {
                    Text(.CommandCenter.commandCenterNoPendingDecision).foregroundStyle(.secondary)
                }
                decisionNotices
                if item.needsConfirmation || showsPublication { confirmationControls }
                if showsPublication {
                    if discussionTarget == nil {
                        Text(.DraftPublication.draftPublicationUnavailable).font(.callout).foregroundStyle(.secondary)
                    }
                    draftRegenerationButton
                    publicationThreads(discussions)
                }
                decisionActions(excludingIntentID: feedbackRecheck?.retryIntentID ?? failedFollowUp?.intent.id)
                FollowUpAutomationHoldView(row: presentationRow, monitor: monitor,
                    showsRetryRequired: failedFollowUp == nil && feedbackRecheck == nil)
                if showsFeedbackDetails, feedbackRecheck == nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Divider()
                        feedbackCheck(citationContext: citationContext).id(Anchor.feedbackStatus)
                    }
                }
            }
            .font(.body).padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background((highlightsAttention ? Color.orange.opacity(0.06) : Color.secondary.opacity(0.06)),
                in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder((highlightsAttention ? Color.orange : Color.secondary).opacity(0.2), lineWidth: 0.5)
            }
            .overlay(alignment: .leading) {
                if highlightsAttention {
                    RoundedRectangle(cornerRadius: 2).fill(Color.orange.opacity(0.7))
                        .frame(width: 3).padding(.vertical, 12)
                }
            }
        }
    }

    @ViewBuilder
    private var decisionNotices: some View {
        if let job = jobs.first { AssistantJobPreflightNotice(jobID: job.id, monitor: monitor) }
        if let retryError {
            Text(verbatim: retryError).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
        if let feedbackDecisionError {
            Text(verbatim: feedbackDecisionError).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func retryStoppedRun(_ job: AssistantAutomationRunner.Handoff, title: LocalizedStringResource) -> some View {
        let recovery = monitor.recoverySuggestion(for: job)
        let cta: MRActionCTA = recovery == nil ? .retryRun : .viewRunRecovery
        return Button {
            guard !isRetrying,
                  let choice = confirmAssistantRetry(job, for: item, monitor: monitor, title: title) else { return }
            isRetrying = true
            retryError = nil
            Task {
                defer { isRetrying = false }
                guard monitor.assistantHandoffs.contains(where: { $0.id == job.id }) else { return }
                await monitor.retryAssistantJob(job.id, recovery: choice.recovery)
                retryError = monitor.assistantJobActionError
            }
        } label: {
            MRActionLabel(title: recovery?.actionTitle ?? title, cta: cta, working: isRetrying)
        }
        .environment(\.codingProviderGlyph, job.key.assistant.glyph)
        .mrActionHelp(cta)
        .disabled(isRetrying || job.execution?.state.isActive != false
                  || AssistantAutomationRunner.isWorking(on: job.key.work))
    }

    private func failedFollowUpStep(_ recovery: MRHumanAction.FailedFollowUp,
                                    citationContext: MRCommentCitation.Context?, proxy: ScrollViewProxy) -> some View {
        let retry = MRIntentActionButton(intent: recovery.intent, title: MRHumanAction.intentLabel(recovery.intent), monitor: monitor)
        let detailsTitle: LocalizedStringResource = if case .rawNotes(let ids) = recovery.evidence {
            .CommandCenter.commandCenterFollowUpDetailsWithCount(ids.count)
        } else { .CommandCenter.commandCenterFollowUpDetails }

        return VStack(alignment: .leading, spacing: 8) {
            Text(.CommandCenter.commandCenterFollowUpStage).font(.caption).foregroundStyle(.secondary)
            Label {
                Text(recovery.title)
                    .fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            }
            if let reason = recovery.reason {
                Text(verbatim: reason).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                if recovery.retriesWorker, let job = recovery.job {
                    retryStoppedRun(job, title: MRHumanAction.retryLabel(job)).buttonStyle(.borderedProminent)
                    if let feedback = recovery.feedback {
                        feedbackRecheckButton(feedback, retryIntentID: recovery.intent.id).buttonStyle(.bordered)
                    }
                } else if recovery.prefersVerification, let feedback = recovery.feedback {
                    feedbackRecheckButton(feedback, retryIntentID: recovery.intent.id).buttonStyle(.borderedProminent)
                    retry.buttonStyle(.bordered)
                } else {
                    retry.buttonStyle(.borderedProminent)
                    if let feedback = recovery.feedback {
                        feedbackRecheckButton(feedback, retryIntentID: recovery.intent.id).buttonStyle(.bordered)
                    }
                }
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    Text(.CommandCenter.commandCenterFollowUpComments)
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if case .rawNotes(let ids) = recovery.evidence {
                        ForEach(ids, id: \.self) { id in
                            if let source = citationContext?.comment(id, fingerprint: recovery.discussionFingerprint),
                               let author = source.note.author, let body = source.note.body,
                               recovery.matchesOriginalNote(id, authorID: author.id, body: body) {
                                MRCommentCitationView(citation: source, relation: .FeedbackSuggestions.feedbackSuggestionsSourceRequest)
                            } else { unavailableSource(id) }
                        }
                    } else if case .unavailable(let id) = recovery.evidence {
                        unavailableSource(id)
                    }
                    if let detail = recovery.diagnostics, !detail.isEmpty {
                        Divider()
                        Text(.AgentExplanation.agentExplanationDiagnostics)
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(verbatim: detail).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    if let job = recovery.job {
                        Button { openHistory(proxy: proxy, jobID: job.id) } label: {
                            Text(.MRHumanAction.mrHumanActionActionReviewRun)
                        }
                        .buttonStyle(.link)
                    }
                }
                .padding(.top, 8)
                .padding(.leading, 16)
            } label: {
                Text(detailsTitle).foregroundStyle(.secondary)
            }
            .font(.callout)
        }
    }

    @ViewBuilder
    private var draftRegenerationButton: some View {
        let coordinator = monitor.draftRegeneration
        let scope = DraftRegenerationScope.mergeRequest(projectID: item.id.projectID, iid: item.id.iid)
        if let phase = coordinator.batch?.phase {
            Button { regenerationPresentation = .init(scope: nil) } label: {
                Label { Text(phase.regenerationTitle) } icon: { CodingProviderIcon() }
            }
            .buttonStyle(.bordered)
        } else if coordinator.count(for: scope) > 0 {
            Button {
                guard requireCodingAssistant(monitor) else { return }
                regenerationPresentation = .init(scope: scope)
            } label: {
                Label { Text(.DraftRegeneration.draftRegenerationMrAction) } icon: { CodingProviderIcon() }
            }
            .buttonStyle(.bordered)
            .disabled(!coordinator.isAvailable)
            .accessibilityIdentifier("draft-regeneration.merge-request")
        }
    }

    private var regenerateDraft: ((GitLabDraftNote) -> Void)? {
        guard monitor.draftRegeneration.isAvailable, monitor.draftRegeneration.batch == nil,
              discussionTarget != nil else { return nil }
        return { draft in
            guard let id = draft.id else { return }
            let scope = DraftRegenerationScope.draft(projectID: item.id.projectID, iid: item.id.iid, draftID: id)
            guard monitor.draftRegeneration.count(for: scope) > 0, requireCodingAssistant(monitor) else { return }
            regenerationPresentation = .init(scope: scope)
        }
    }

    private var confirmationControls: some View {
        let publishSelected: (([GitLabDraftNote], Set<UUID>) async -> Void)? = discussionTarget.map { target in
            let preview = publicationPreview(for: target)
            return { selected, workers in await publish(selected, for: target, preview: preview, workers: workers) }
        }
        return ConfirmationQueueRow(item: item, state: monitor.attention.confirmationStates[item.id],
            onPublish: { await monitor.attention.publishDrafts(of: item.id) },
            onApprove: { await monitor.attention.approve(item.id) },
            onOpen: { NSWorkspace.shared.open(item.url) }, initiallyExpanded: initialSection == .drafts,
            showDraftPreview: false, showHeader: false, selection: $publicationSession.selection,
            draftWorkers: monitor.attention.draftWorkerIDs(for: item.id),
            onPublishSelected: publishSelected, requiresSelection: true, publicationResult: publicationSession.result,
            onFinishCommentReview: { _ = await monitor.attention.finishCommentReview(item) },
            additionalActions: EmptyView())
    }

    private func publicationPreview(for target: MRDiscussionTarget) -> DraftPublicationPreview? {
        discussionStore.publicationPreview(target: target, request: presentationRow.displayRequest,
                                           accountRevision: monitor.glab.accountRevision)
    }

    private func publish(_ selected: [GitLabDraftNote], for target: MRDiscussionTarget,
                         preview: DraftPublicationPreview?, workers: Set<UUID>) async {
        guard let id = publicationSession.beginPublication(selected) else { return }
        let result = await monitor.attention.publishDrafts(selected, for: target, preview: preview, confirmedWorkers: workers)
        publicationSession.finishPublication(id, with: result)
    }

    @ViewBuilder
    private var selectedPublicationActions: some View {
        let selected = publicationSession.publishing ?? publicationSession.selection.selectedDrafts(from: item.drafts)
        if publicationSession.result != nil || (!selected.isEmpty && discussionTarget != nil) {
            VStack(alignment: .leading, spacing: 8) {
                if let result = publicationSession.result {
                    DraftPublicationNotice(result: result) { publicationSession.dismissResult() }
                }
                if !selected.isEmpty, let target = discussionTarget {
                    if !monitor.attention.draftWorkerIDs(for: item.id).isEmpty { DraftPreparationWarning() }
                    DraftPublicationWarnings(drafts: selected)
                    publicationButtons(selected, for: target)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 24).padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }

    private func publicationButtons(_ selected: [GitLabDraftNote], for target: MRDiscussionTarget) -> some View {
        let working = publicationSession.publishing != nil
        let preview = publicationPreview(for: target)
        let workers = monitor.attention.draftWorkerIDs(for: item.id)
        let publishesAll = workers.isEmpty && selected.count == item.drafts.count
        let title: LocalizedStringResource = publishesAll ? .CommentReview.commentReviewPublishSelected(selected.count)
            : .DraftPublication.draftPublicationPublishSelected(selected.count)
        return HStack(spacing: 12) {
            Button { publicationSession.clearSelection() } label: {
                Text(.DraftPublication.draftPublicationClearSelection)
            }
            .buttonStyle(.borderless)
            Spacer()
            Button {
                guard confirmDraftPublication(title: title, publishesAll: publishesAll, workers: workers) else { return }
                Task { await publish(selected, for: target, preview: preview, workers: workers) }
            } label: {
                MRActionProgressLabel(working: working) {
                    if publishesAll {
                        MRActionLabel(title: title, cta: .publishComments)
                    } else {
                        Text(title)
                    }
                }
            }
            .mrActionHelp(.publishComments, detail: .CommentReview.commentReviewPublishSelectedHelp)
            .buttonStyle(.borderedProminent)
        }
        .disabled(working || monitor.attention.confirmationStates[item.id]?.isBusy == true)
    }

    /// Flattened into the caller's stack so absent controls leave no empty gap.
    @ViewBuilder
    private func decisionActions(excludingIntentID: UUID? = nil) -> some View {
            CommentReviewImpactView(item: item, reReviewEnabled: monitor.settings.automation.autoReReviewEnabled)
            BoardMRIntentActions(row: presentationRow, monitor: monitor, excludingIntentID: excludingIntentID)
            ReReviewControls(item: presentationItem, monitor: monitor.attention, requireAssistant: { requireCodingAssistant(monitor) }, assistant: monitor.settings.automation.assistant,
                hidesStaleResult: presentation.working)
            InboxAttentionActions(item: presentationItem, monitor: monitor, feedbackAction: monitor.attentionFeedbackAction(for: item),
                assistant: presentationRow.latestJob?.key.assistant ?? monitor.settings.automation.assistant,
                onFeedback: { Task { await monitor.runAttentionFeedback(for: item) } },
                onPipeline: { monitor.confirmPipelineHandoff(for: item.id) },
                onMerge: { NSWorkspace.shared.open(item.url) })
    }

    private func feedbackCheck(citationContext: MRCommentCitation.Context?) -> some View {
        DisclosureGroup(isExpanded: $feedbackExpanded) {
            AuthorFeedbackView(item: presentationItem, monitor: monitor, embedded: true,
                citationContext: citationContext, sourceLoading: isLoadingDiscussions,
                decisionUpdating: isUpdatingFeedbackDecision, onIgnoreSuggestion: presentIgnoreSuggestion).padding(.top, 6)
        } label: { Text(.CommandCenter.commandCenterFeedbackCheck).font(.callout.weight(.medium)) }
    }

    private var details: some View {
        DisclosureGroup(isExpanded: $detailsExpanded) {
            if detailsExpanded {
                let routinePolicy = policy.rules.routineClauses.map(\.message)
                VStack(alignment: .leading, spacing: 14) {
                    if let request = item.mergeRequest {
                        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 10) {
                            GridRow(alignment: .firstTextBaseline) {
                                Text(.CommandCenter.commandCenterAuthor).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                                PersonLabel(person: request.author.person).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.callout)
                            metadata(.CommandCenter.commandCenterSource, value: request.sourceBranch)
                            metadata(.CommandCenter.commandCenterTarget, value: request.targetBranch)
                            if let sha = request.sha { metadata(.CommandCenter.commandCenterCommit, value: sha, monospaced: true) }
                            metadata(.CommandCenter.commandCenterMergeState,
                                value: request.detailedMergeStatus.map { Self.readableStatus($0.rawValue) }
                                    ?? String(localized: .CommandCenter.commandCenterStatusUnavailable))
                            metadata(.CommandCenter.commandCenterPipeline,
                                value: request.headPipeline.map { Self.readableStatus($0.status.rawValue) }
                                    ?? String(localized: .CommandCenter.commandCenterNoPipeline))
                        }
                    }
                    if finishedState == nil { statusReasons }
                    if finishedState == nil, !routinePolicy.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(.EffectivePolicy.policyAutomationRules).font(.callout).foregroundStyle(.secondary)
                            ForEach(Array(routinePolicy.enumerated()), id: \.offset) { _, rule in
                                Text(rule).font(.callout)
                            }
                        }
                    }
                    IgnoredFeedbackSuggestionsView(entries: ignoredSuggestions, mergeRequestURL: item.url,
                        isUpdating: isUpdatingFeedbackDecision, onRestore: restoreSuggestion, onReset: {
                            guard let target else { return }
                            feedbackDecisionConfirmation = .init(target: target)
                        })
                    if let feedbackDecisionError {
                        Text(verbatim: feedbackDecisionError).font(.caption).foregroundStyle(.orange)
                    }
                    reviewResetButton
                }
                .padding(.top, 12)
            }
        } label: { Text(.CommandCenter.commandCenterDetails).font(.headline) }
    }

    /// Emergency action kept at the bottom of Details: discards incremental review state for a full fresh pass.
    @ViewBuilder private var reviewResetButton: some View {
        if item.mergeRequest?.state == .opened {
            Button { confirmReviewReset() } label: {
                Label { Text(isResettingReview ? .ReviewReset.reviewResetRunning : .ReviewReset.reviewResetButton) }
                    icon: { Image(systemName: "arrow.counterclockwise") }
            }
            .buttonStyle(.link)
            .font(.caption)
            .foregroundStyle(.secondary)
            .disabled(isResettingReview || isStartingReview || !monitor.canResetReviewState(for: item))
            .help(Text(item.isAuthored ? .ReviewReset.reviewResetHelpAuthored : .ReviewReset.reviewResetHelpReviewed))
        }
    }

    private func confirmReviewReset() {
        let mode = monitor.manualReviewConsent(for: item).publicationMode
        let kind = item.isAuthored ? "authored" : mode.rawValue
        let message = item.isAuthored
            ? String(localized: .ReviewReset.reviewResetHelpAuthored)
            : String(localized: .ReviewReset.reviewResetHelpReviewed) + "\n\n" + String(localized: mode.reviewConfirmation)
        guard confirmMRAction(id: "resetReview.\(kind)", title: .ReviewReset.reviewResetConfirmTitle,
            button: .ReviewReset.reviewResetConfirm, message: message) else { return }
        resetReviewState()
    }

    private func resetReviewState() {
        guard requireCodingAssistant(monitor) else { return }
        isResettingReview = true
        reviewStartError = nil
        let expectedTarget = discussionTarget
        Task {
            defer { isResettingReview = false }
            await monitor.resetReviewState(for: item)
            if discussionTarget == expectedTarget { reviewStartError = monitor.assistantJobActionError }
        }
    }

    @ViewBuilder
    private func supplementaryActions(citationContext: MRCommentCitation.Context?, reviewing: ReviewingContext,
                                      showsDecisions: Bool) -> some View {
        if !showsDecisions {
            if needsHumanAttention || initialSection == .drafts { decisionNotices }
            if item.needsConfirmation { confirmationControls }
            // Flattened: an empty wrapper would still take the parent's spacing.
            decisionActions()
            FollowUpAutomationHoldView(row: presentationRow, monitor: monitor)
            if showsFeedbackDetails { feedbackCheck(citationContext: citationContext).id(Anchor.feedbackStatus) }
        }
        if !item.isAuthored && !monitor.mrTodoIntents(for: item).contains(where: { $0.kind == .review }) {
            Button {
                guard let consent = confirmManualReview(for: item, monitor: monitor) else { return }
                isStartingReview = true
                reviewStartError = nil
                let expectedTarget = discussionTarget
                let reasons = reviewing.nextStep == .runReview ? reviewing.reviewReasons : []
                Task {
                    defer { isStartingReview = false }
                    await monitor.runReview(for: item, confirmed: consent, reviewReasons: reasons)
                    if discussionTarget == expectedTarget { reviewStartError = monitor.assistantJobActionError }
                }
            } label: {
                MRActionLabel(title: .CommandCenter.commandCenterReviewRun, cta: .runReview, working: isStartingReview)
            }
            .controlSize(.small)
            .disabled(isStartingReview || !monitor.canRunReview(for: item))
            .mrActionHelp(.runReview)
        }
        if let reviewStartError {
            Text(verbatim: reviewStartError).font(.caption).foregroundStyle(.orange)
        }
    }

    private func openHistory(proxy: ScrollViewProxy, jobID: UUID? = nil) {
        historyExpanded = true
        focusedJobID = jobID ?? jobs.first?.id
        historyNavigationID = UUID()
        Task { await scroll(to: .assistantRuns, proxy: proxy) }
    }

    /// GitLab reports raw identifiers such as `not_approved`; show them as plain words.
    private static func readableStatus(_ raw: String) -> String {
        let words = raw.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    private func metadata(_ label: LocalizedStringResource, value: String, monospaced: Bool = false) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(verbatim: value).font(monospaced ? .callout.monospaced() : .callout)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
    }

    @ViewBuilder
    private var statusReasons: some View {
        if presentationItem.hasConflict { reason(.Menu.menuAttentionConflict) }
        if presentationItem.failedPipeline { reason(.Menu.menuAttentionPipeline) }
        if presentationItem.needsChanges { reason(.Menu.menuAttentionChanges) }
        if presentationItem.needsDiscussion { reason(.Menu.menuAttentionDiscussions) }
        if presentationItem.reReviewRequested { reason(.Menu.menuScopeReReviewRequested) }
        if presentationItem.reReviewUnconfirmed { reason(.Menu.menuAttentionReReviewUnconfirmed) }
    }

    private func reason(_ text: LocalizedStringResource) -> some View {
        Label { Text(text).foregroundStyle(.primary) } icon: { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange) }
            .labelStyle(BoardCardStatusLabelStyle()).font(.callout)
    }

    @ViewBuilder
    private func attentionSourceEvidence(for action: MRHumanAction, citationContext: MRCommentCitation.Context?) -> some View {
        if let reply = action.preparedReply,
           let draft = item.drafts.first(where: { $0.id == reply.draftID }) {
            let root = item.rejectedDrafts.first { $0.draftID == reply.draftID }?.discussionRootNoteID
            if let source = citationContext?.reply(to: draft, rootNoteID: root) {
                MRCommentCitationView(citation: source, relation: .FeedbackSuggestions.feedbackSuggestionsSourceReply)
            } else { unavailableSource(root) }
        } else {
            switch action.feedbackEvidence(for: item) {
            case .finding(let finding):
                if let status = item.authorFeedbackStatus, let source = citationContext?.finding(finding, status: status) {
                    if !showsFeedbackDetails || !feedbackExpanded {
                        MRCommentCitationView(citation: source, relation: .FeedbackSuggestions.feedbackSuggestionsSourceAssessment)
                        if let reason = finding.reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            ignoreSuggestionButton(source, summary: AgentExplanation.summary(finding.summary) ?? reason, reason: reason)
                        }
                    }
                } else { unavailableSource(finding.sourceNoteID) }
            case .replyThreads(let roots):
                ForEach(roots, id: \.self) { root in
                    commentEvidence(root, fingerprint: item.authorFeedbackStatus?.fingerprint,
                        relation: .FeedbackSuggestions.feedbackSuggestionsSourceReplyThread, citationContext: citationContext)
                }
            case .reReview(let blockers):
                ForEach(blockers, id: \.noteID) { blocker in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(blocker.isUncertain || item.reReviewReadiness?.isUncertain == true ? .FeedbackSuggestions.feedbackSuggestionsUnverifiedConcern
                            : .FeedbackSuggestions.feedbackSuggestionsConfirmedConcern).font(.caption).foregroundStyle(.secondary)
                        if blocker.noteID != action.sourceNoteID {
                            let summary = AgentExplanation.summary(blocker.summary) ?? AgentExplanation.summary(blocker.reason)
                            if let summary { Text(verbatim: summary).textSelection(.enabled) }
                            if AgentExplanation.summary(blocker.reason) != summary { AgentDiagnosticDetails(reason: blocker.reason) }
                        }
                        commentEvidence(blocker.noteID, fingerprint: item.reReviewFingerprint,
                            relation: .FeedbackSuggestions.feedbackSuggestionsSourceAssessment, citationContext: citationContext)
                    }
                }
            case .rawNotes(let ids):
                ForEach(ids, id: \.self) { id in
                    commentEvidence(id, fingerprint: item.observedDiscussionFingerprint,
                        relation: action.kind == .intent ? .FeedbackSuggestions.feedbackSuggestionsSourceRequest
                            : .FeedbackSuggestions.feedbackSuggestionsSourceOpen, citationContext: citationContext)
                }
            case .gitLabStatus:
                Text(.FeedbackSuggestions.feedbackSuggestionsSourceStatus).font(.caption).foregroundStyle(.secondary)
            case .unavailable(let id): unavailableSource(id)
            case .none: EmptyView()
            }
        }
    }

    @ViewBuilder
    private func commentEvidence(_ id: Int, fingerprint: String?, relation: LocalizedStringResource,
                                 citationContext: MRCommentCitation.Context?) -> some View {
        if let source = citationContext?.comment(id, fingerprint: fingerprint) {
            MRCommentCitationView(citation: source, relation: relation)
        } else { unavailableSource(id) }
    }

    private func unavailableSource(_ noteID: Int?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sourceUnavailable
            if let noteID, let url = noteURL(noteID) {
                Link(destination: url) { Text(.Menu.menuReReviewNote(noteID)) }.font(.caption)
            }
        }
    }

    private func noteURL(_ id: Int) -> URL? {
        item.url.reviewNoteURL(id)
    }

    private var sourceUnavailable: some View {
        Text(isLoadingDiscussions ? .FeedbackSuggestions.feedbackSuggestionsSourceLoading : .FeedbackSuggestions.feedbackSuggestionsSourceUnavailable)
            .font(.caption).foregroundStyle(.secondary)
    }

    private func ignoreSuggestionButton(_ source: MRCommentCitation, summary: String, reason: String) -> some View {
        Button { presentIgnoreSuggestion(source, summary, reason) } label: {
            Text(.FeedbackSuggestions.feedbackSuggestionsIgnore)
        }
        .buttonStyle(.plain).foregroundStyle(.orange).disabled(isUpdatingFeedbackDecision)
        .mrActionHelp(.ignoreSuggestion)
    }

    private func presentIgnoreSuggestion(_ source: MRCommentCitation, _ summary: String, _ reason: String) {
        guard let target, !isUpdatingFeedbackDecision else { return }
        feedbackDecisionError = nil
        feedbackDecisionConfirmation = .init(target: target, note: source.note, summary: summary, reason: reason)
    }

    private func confirmFeedbackDecision(_ choice: FeedbackDecisionConfirmation) {
        feedbackDecisionConfirmation = nil
        updateFeedbackDecision {
            if let note = choice.note {
                try await monitor.ignoreFeedbackSuggestion(note, concernSummary: choice.summary,
                    concernReason: choice.reason, for: choice.target)
            } else {
                try await monitor.resetFeedbackSuggestionDecisions(for: choice.target)
            }
        }
    }

    private func restoreSuggestion(_ decision: IgnoredFeedbackSuggestion) {
        updateFeedbackDecision { try await monitor.restoreFeedbackSuggestion(decision.id, for: decision.target) }
    }

    private func updateFeedbackDecision(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !isUpdatingFeedbackDecision else { return }
        isUpdatingFeedbackDecision = true
        feedbackDecisionError = nil
        Task {
            defer { isUpdatingFeedbackDecision = false }
            do { try await operation() }
            catch {
                let message: LocalizedStringResource
                switch error as? FeedbackSuggestionDecisionError {
                case .sourceChanged?: message = .FeedbackSuggestions.feedbackSuggestionsSourceChanged
                case .accountChanged?, .invalidTarget?: message = .FeedbackSuggestions.feedbackSuggestionsAccountChanged
                case .invalidConcern?: message = .FeedbackSuggestions.feedbackSuggestionsInvalidConcern
                default: message = .FeedbackSuggestions.feedbackSuggestionsUpdateFailed
                }
                feedbackDecisionError = String(localized: message)
            }
            refreshDiscussions()
        }
    }

    private var discussionSnapshot: MRDiscussionSnapshot {
        let current = discussionStore.hasCurrentTarget(discussionTarget, accountRevision: monitor.glab.accountRevision)
        let request = presentationRow.displayRequest
        let assessment = current && discussionStore.hasLoaded && !discussionStore.hasError
            ? request.flatMap { request in
                discussionStore.discussionFingerprint.flatMap {
                    monitor.attention.discussionAssessment(for: request, fingerprint: $0,
                        activeFingerprint: discussionStore.activeDiscussionFingerprint)
                }
            } : nil
        return discussionStore.presentationSnapshot(target: discussionTarget, accountRevision: monitor.glab.accountRevision,
            drafts: item.drafts, assessment: assessment, authorID: request?.author.id)
    }

    private func publicationThreads(_ snapshot: MRDiscussionSnapshot) -> some View {
        let current = discussionStore.hasCurrentTarget(discussionTarget, accountRevision: monitor.glab.accountRevision)
        return MRDiscussionThreadsView(snapshot: snapshot.pendingPublication, mergeRequestURL: item.url,
            currentUsername: monitor.glab.currentUsername, isLoading: isLoadingDiscussions,
            hasError: current && discussionStore.hasError, hasLoaded: current && discussionStore.hasLoaded,
            isManuallyRefreshing: isManuallyRefreshingDiscussions,
            expandPendingDrafts: true, selection: $publicationSession.selection,
            selectionDisabled: discussionTarget == nil || isDecidingAIReply
                || monitor.attention.confirmationStates[item.id]?.isBusy == true,
            draftActions: .init(settings: monitor.settings,
                onIgnore: ignoreReviewFinding,
                onRegenerate: regenerateDraft,
                onEdit: commentAction.map { action in { action(.edit($0)) } }),
            onCompose: commentAction,
            aiReplyControls: aiReplyControls,
            title: .DraftPublication.draftPublicationThreads, codeContext: discussionCodeContext, onSetOrigin: originAction,
            threadPublicationPreferences: threadPublicationPreferences,
            threadPublicationPaused: !monitor.settings.automationGloballyEnabled, onSetThreadPublication: threadPublicationAction,
            extraContexts: current ? discussionStore.extraContexts : .empty,
            currentUserIdentity: current ? discussionStore.currentUser : nil, replyRecipients: item.replyRecipients,
            navigation: discussionNavigation,
            onRefresh: { refreshDiscussions(visible: true) })
    }

    private var ignoreReviewFinding: ((GitLabDraftNote) -> Void)? {
        guard monitor.attention.canIgnoreReviewFindings(in: item) else { return nil }
        return { draft in Task { await monitor.attention.ignoreReviewFinding(draft, from: item.id) } }
    }

    private var aiReplyControls: AIReplyControls {
        let displayed = item
        return .init(decisions: displayed.aiReplyDecisions, personal: displayed.personalReplySources) { choice, source, draft in
            guard !isDecidingAIReply else { return }
            isDecidingAIReply = true
            aiReplyResult = nil
            Task {
                defer { isDecidingAIReply = false }
                switch await monitor.attention.decideAIReply(choice, source: source, draft: draft,
                    displayed: displayed) {
                case .completed: break
                case .draftStillPrivate: aiReplyResult = .CommentReview.commentReviewAiDraftStillPrivate
                case .changed: aiReplyResult = .CommentReview.commentReviewAiReplyChanged
                case .failed: originChangeFailed = true
                case .uncertain: aiReplyResult = .CommentReview.commentReviewAiReplyUncertain
                }
                if aiReplyResult != nil { originChangeFailed = true }
                refreshDiscussions()
            }
        }
    }

    private var eventDiscussions: MREventLogView.Discussions {
        let current = discussionStore.hasCurrentTarget(discussionTarget, accountRevision: monitor.glab.accountRevision)
        return .init(entries: current ? discussionStore.activity : [],
            isLoading: isLoadingDiscussions, hasError: current && discussionStore.hasError)
    }

    private func openDiscussion(noteID: Int, discussionID: String?, in snapshot: MRDiscussionSnapshot) -> Bool {
        guard let request = MRDiscussionNavigation(noteID: noteID, discussionID: discussionID, in: snapshot) else { return false }
        commentsExpanded = true
        discussionNavigation = request
        return true
    }

    private var originTarget: MRAutomationScope.Target? {
        monitor.scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url)
    }

    /// Origins can be corrected only for the conversation currently loaded for this account.
    private var originAction: MRDiscussionOriginAction? {
        guard finishedState == nil, let target = originTarget, discussionTarget != nil,
              discussionStore.hasCurrentTarget(discussionTarget, accountRevision: monitor.glab.accountRevision),
              discussionStore.hasLoaded, !discussionStore.hasError else { return nil }
        let discussions = discussionStore.discussions
        let revision = monitor.glab.accountRevision
        return { classification, notes in
            guard monitor.glab.accountRevision == revision,
                  let token = discussionStore.beginOriginChange(classification, notes: notes) else { return }
            Task {
                defer { discussionStore.endOriginChange(token) }
                do {
                    try await monitor.setCommentOrigin(classification, notes: notes, in: discussions, for: target,
                        refresh: .afterResult { refresh in Task { await refresh() } })
                    await discussionStore.reloadOrigins(glab: monitor.glab)
                } catch {
                    if monitor.glab.accountRevision == revision { originChangeFailed = true }
                }
            }
        }
    }

    private var threadPublicationPreferences: [String: MRAutomationPreference] {
        originTarget.map { monitor.settings.threadPublicationPermissions(for: $0) } ?? [:]
    }

    private var threadPublicationAction: MRThreadPublicationAction? {
        guard monitor.settings.automation.publicationMode != .disabled, originAction != nil, let target = originTarget,
              let userID = monitor.settings.authenticatedAccountID(host: target.host, username: target.username) else { return nil }
        let authenticatedTarget = target.forAccount(.init(host: target.host, username: target.username, userID: userID))
        let revision = monitor.glab.accountRevision
        return { discussionID, expected, preference in
            Task {
                guard monitor.glab.accountRevision == revision else { return }
                do {
                    try await monitor.setThreadPublication(preference, replacing: expected, discussionID: discussionID, for: authenticatedTarget)
                } catch { threadPublicationChangeFailed = true }
            }
        }
    }

    private var commentAction: ((CommentDraftEditorTarget.Destination) -> Void)? {
        guard discussionTarget != nil, let request = presentationRow.displayRequest,
              request.isOpen, request.webURL == item.url else { return nil }
        let revision = monitor.glab.accountRevision
        return { destination in
            commentEditor = .init(request: request, accountRevision: revision, destination: destination)
        }
    }

    @ViewBuilder private func discussionThreads(_ discussions: MRDiscussionSnapshot) -> some View {
        let current = discussionStore.hasCurrentTarget(discussionTarget, accountRevision: monitor.glab.accountRevision)
        let snapshot = showsPublication ? discussions.remainingDiscussions : discussions
        let compose = commentAction
        // GitHub supports one summary per pending review.
        let allowsNewComment = compose != nil && (monitor.glab.provider == .gitLab || !item.drafts.contains {
            $0.position?.isAnchored != true
        })
        if !showsPublication || !snapshot.threads.isEmpty || allowsNewComment {
            MRDiscussionThreadsView(snapshot: snapshot, mergeRequestURL: item.url,
            currentUsername: monitor.glab.currentUsername, isLoading: isLoadingDiscussions,
            hasError: current && discussionStore.hasError, hasLoaded: current && discussionStore.hasLoaded,
            isManuallyRefreshing: isManuallyRefreshingDiscussions,
            onCompose: compose, allowsNewComment: allowsNewComment,
            codeContext: discussionCodeContext, onSetOrigin: originAction,
            threadPublicationPreferences: threadPublicationPreferences,
            threadPublicationPaused: !monitor.settings.automationGloballyEnabled, onSetThreadPublication: threadPublicationAction,
            extraContexts: current ? discussionStore.extraContexts : .empty,
                currentUserIdentity: current ? discussionStore.currentUser : nil, replyRecipients: item.replyRecipients,
                navigation: discussionNavigation, expansion: $commentsExpanded,
                onRefresh: { refreshDiscussions(visible: true) })
        }
    }

    private func refreshDiscussions(visible: Bool = false) {
        guard let target = discussionTarget else { discussionStore.clear(); return }
        if visible { isManuallyRefreshingDiscussions = true }
        Task {
            defer { if visible { isManuallyRefreshingDiscussions = false } }
            await loadDiscussions(target)
        }
    }

    private func loadDiscussions(_ target: MRDiscussionTarget) async {
        let criteriaOverride = monitor.settings.automation.aiCommentCriteriaOverride
        await discussionStore.refresh(target: target, glab: monitor.glab, criteriaOverride: criteriaOverride)
        guard !Task.isCancelled, discussionStore.target == target, discussionStore.hasLoaded, !discussionStore.hasError,
              monitor.settings.automation.aiCommentCriteriaOverride == criteriaOverride,
              let request = presentationRow.displayRequest, let coordinator = monitor.attention.displayAIOriginCoordinator else { return }
        let notes = discussionStore.discussions.flatMap(\.notes), known = Set(discussionStore.origins.keys)
        Task { await coordinator.schedule(request: request, notes: notes, knownNoteIDs: known) }
    }


}
