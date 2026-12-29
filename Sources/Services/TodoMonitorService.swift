import AppKit
import Foundation
import MergeTetherRemote
import Observation

@MainActor
@Observable
final class TodoMonitorService {
    @ObservationIgnored weak var connections: CodeHostConnections?
    private(set) var draftRecoveryFailed = false
    private(set) var isRecheckingGitHubOrganizationAccess = false
    private var connectionGeneration = 0
    private(set) var isCheckingConnection = false
    let settings: SettingsManager
    let cliHealth = AssistantCLIHealthStore.shared
    let glab: GlabService
    @ObservationIgnored var reviewerEdits: Set<MergeRequestAttentionMonitor.Item.ID> = []
    let notifications: NotificationService
    let attention: MergeRequestAttentionMonitor
    var draftRegeneration: DraftRegenerationCoordinator { attention.draftRegeneration }
    let authoredMergeRequests: AuthoredMergeRequestMonitor
    @ObservationIgnored var mergeRequestIssues: MRIssueCoordinator?
    @ObservationIgnored var forcedIssueBoardRevision: UInt64?
    @ObservationIgnored var issueDetailsRefreshes = 0
    private var boardDisplayMetadata = MRDisplayMetadataCache()
    @ObservationIgnored private let boardProjectorCache: ObservedPresentationCache<MRBoardProjector?>
    @ObservationIgnored private let hiddenReviewAssignmentsCache: ObservedPresentationCache<[HiddenReview]>
    @ObservationIgnored private let assistantHandoffsCache: ObservedPresentationCache<[AssistantAutomationRunner.Handoff]>
    @ObservationIgnored let boardSnapshotCache: ObservedPresentationCache<MergeRequestBoardSnapshot>
    @ObservationIgnored let commandCenterDisplayFrameCache: ObservedPresentationCache<CommandCenterDisplayFrame>
    @ObservationIgnored private var liveBoardPresentationRead: Bool?
    let autoHandledEventBanners = AutoHandledEventBannerCenter()

    var autoHandledEventBanner: AutoHandledEventBannerCenter.Event? {
        autoHandledEventBanners.current(host: glab.resolvedHost, username: glab.currentUsername,
                                       enabled: settings.autoHandledEventBannersEnabled, boardFilter: glab.boardFilter)
    }

    func dismissAutoHandledEventBanner(_ id: UUID) { autoHandledEventBanners.dismiss(id) }

    let automationToggleNotices = AutomationToggleNoticeCenter()

    enum GlobalAutomationConfirmation: Equatable {
        case cancel
        case confirm
        case confirmAndSkipFuturePrompts
    }

    func requestGlobalAutomationToggle(confirm: (_ enabling: Bool) -> GlobalAutomationConfirmation) {
        guard settings.configuredAutomationAvailable else { return }
        let enabling = !settings.automationGloballyEnabled
        let response = settings.confirmGlobalAutomationChanges ? confirm(enabling) : .confirm
        guard response != .cancel else { return }
        setAutomationGloballyEnabled(enabling, skipFutureConfirmations: response == .confirmAndSkipFuturePrompts)
    }

    /// The global killswitch overrides presets and per-MR choices without changing them.
    func setAutomationGloballyEnabled(_ enabled: Bool, skipFutureConfirmations: Bool = false) {
        guard settings.configuredAutomationAvailable, enabled != settings.automationGloballyEnabled else { return }
        if skipFutureConfirmations { settings.confirmGlobalAutomationChanges = false }
        settings.setAutomationGloballyEnabled(enabled)
        automationToggleNotices.post(.global(active: enabled))
    }

    private let boardAttentionPresenter = BoardAttentionPresenter()
    private var attentionPresentationAccount: GitLabAccountSession? {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return nil }
        return .init(host: host, username: username, revision: glab.accountRevision)
    }
    var userAttention: UserAttentionSnapshot {
        boardAttentionPresenter.userAttention(account: attentionPresentationAccount)
    }

    var menuBarGitLabStatus: GitLabMenuBarStatus {
        .init(setupComplete: settings.onboardingCompleted, username: glab.currentUsername,
              authStatus: glab.authStatus, refresh: boardRefreshState, error: lastError,
              catalogFailed: attention.hasError || authoredMergeRequests.hasError)
    }

    private func attentionKey(_ item: MergeRequestAttentionMonitor.Item) -> String? {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return nil }
        return "\(host)/\(username)/mr/\(item.id.projectID)/\(item.id.iid)"
    }

    func confirmedHumanAction(for row: MergeRequestBoardSnapshot.Row) -> MRHumanAction? {
        boardAttentionPresenter.confirmedHumanAction(key: attentionKey(row.item), account: attentionPresentationAccount)
    }

    func attentionRefreshFailed(for row: MergeRequestBoardSnapshot.Row) -> Bool {
        MRBoardProjector.attentionRefreshFailed(for: row, input: boardRowInput(for: row))
    }

    func feedbackRetryMessage(for item: MergeRequestAttentionMonitor.Item) -> MRCardMessage? {
        feedbackLaunches.retryMessage(for: item)
    }

    func isRecheckingAttention(for row: MergeRequestBoardSnapshot.Row) -> Bool {
        MRBoardProjector.isRecheckingAttention(for: row, input: boardRowInput(for: row))
    }

    /// Point queries capture only this row's existing read facts, never the account-wide board input.
    func boardRowInput(for row: MergeRequestBoardSnapshot.Row) -> MRBoardProjector.RowInput {
        let account: MRBoardProjector.Account? = glab.resolvedHost.flatMap { host in
            glab.currentUsername.map { .init(host: host, username: $0, revision: glab.accountRevision) }
        }
        let request = row.item.mergeRequest
        let workflowEntries = authoredMergeRequests.workflow.entriesByRequest[row.id] ?? []
        let publication = scopeTarget(projectID: row.id.projectID, iid: row.id.iid, url: row.item.url)
            .map { settings.publicationPolicy(for: $0) }
        let aiFailure = account.map {
            attention.aiOriginCoordinator.failure(work: .init(host: $0.host, projectID: row.id.projectID, iid: row.id.iid)) != nil
        } == true
        return .init(account: account, automation: settings.configuredAutomation, workflowEntries: workflowEntries,
            assistantReady: settings.automation.selectedAssistant.map(assistantDependencies.available.contains) == true,
            assistantChecking: checkingSelectedAssistant,
            confirmationBusy: attention.confirmationStates[row.id]?.isBusy == true,
            conflictProcessing: request.map { automaticConflictIsProcessing(for: $0) } == true,
            pipelineProcessing: request.map { authoredMergeRequests.workflow.isAutomaticallyProcessingPipeline($0, entries: workflowEntries) } == true,
            catalogLoading: isLoading || attention.isLoading || authoredMergeRequests.isLoading,
            catalogReadFailed: lastError != nil || attention.hasError || authoredMergeRequests.hasError,
            workflowReadFailed: request.map { authoredMergeRequests.workflow.hasReadOnlyFailure(for: $0) } == true,
            aiOriginReadFailed: aiFailure, publicationRequiresAI: publication?.requiresAI)
    }

    private let todoStore: InboxTodoStore
    let incomingReviewFilter: IncomingReviewFilterCoordinator
    var allTodos: [Todo] { todoStore.allTodos }
    private(set) var lastError: GlabError? {
        get { todoStore.lastError }
        set { todoStore.lastError = newValue }
    }
    var lastInboxActionError: GlabError? { todoStore.lastActionError }

    func dismissInboxActionFailure() { todoStore.dismissActionFailure() }

    private(set) var failedAutomationTodoID: Int?
    var lastRefresh: Date? { todoStore.lastRefresh }
    @ObservationIgnored private var authenticatedInboxRefresh: Date?
    var isLoading: Bool { todoStore.isLoading }
    private let refreshProgress = RefreshProgressState()
    var showsGlobalRefreshProgress: Bool {
        boardRefreshState == .syncing || refreshProgress.showsGlobal(accountRevision: glab.accountRevision)
    }
    func showsRefreshProgress(for id: MergeRequestAttentionMonitor.Item.ID) -> Bool {
        refreshProgress.showsRefresh(for: id, accountRevision: glab.accountRevision)
    }
    var assistantJobActionError: String?
    var markMergeRequestReadyError: String?
    @ObservationIgnored var boardPolicyOrder = BoardPolicyOrder()
    private(set) var assistantJobActionNotices: [UUID: String] = [:]
    let assistantDependencies: AssistantDependencyMonitor
    let reviewJobCoordinator: AssistantJobCoordinator?
    var availableAssistants: Set<AutomationAssistant> {
        assistantDependencies.available.filter { cliHealth.hold(for: $0) == nil }
    }
    var selectedAssistantReady: Bool {
        settings.automation.selectedAssistant.map(availableAssistants.contains) == true
    }
    var checkingSelectedAssistant: Bool {
        settings.automation.selectedAssistant != nil && assistantDependencies.isChecking
    }

    var undoableTodo: Todo? { todoStore.undoableTodo }
    static let undoWindow = InboxTodoStore.undoWindow
    private var inboxHost: String? { todoStore.host }
    @ObservationIgnored private let attentionNotificationScheduler: AttentionNotificationScheduler
    @ObservationIgnored private var manualAdoptions: [MRAutomationScope.Target: Int] = [:]
    private(set) var assessingMentionNoteIDs: Set<Int> = []

    func isAssessingNotice(_ todo: Todo) -> Bool {
        todo.linkedNoteID.map { assessingMentionNoteIDs.contains($0) } == true
    }
    private let automation: TodoAutomationService
    var automaticRetryCoordinator: AssistantAutomaticRetryCoordinator?
    @ObservationIgnored var automaticRetryStartupTask: Task<Void, Never>?
    @ObservationIgnored var automaticRetryStartupID: UUID?
    @ObservationIgnored var automaticRetryRuntimeStarted = false
    @ObservationIgnored private lazy var environmentRecovery = makeEnvironmentRecovery()
    /// The user's comment-origin verdicts and their undo windows.
    @ObservationIgnored private(set) lazy var commentOrigins = makeCommentOriginCenter()

    private func makeEnvironmentRecovery() -> AutomaticEnvironmentRecovery {
        let recovery = AutomaticEnvironmentRecovery(settings: settings, fetch: { [weak self] original in
            guard let self, self.settings.automaticWritesAllowed, !Task.isCancelled,
                  self.glab.boardFilter.includes(original.mergeRequestURL),
                  self.glab.resolvedHost == original.key.work.host,
                  self.glab.currentUsername == original.key.username else { throw CancellationError() }
            let revision = self.glab.accountRevision
            let configuration = self.settings.automation
            async let user = self.glab.fetchAuthenticatedUser(host: original.key.work.host, expectedUsername: original.key.username)
            async let request = self.glab.fetchMergeRequest(projectID: original.key.work.projectID,
                iid: original.key.work.iid, host: original.key.work.host)
            async let discussions = self.glab.fetchMergeRequestDiscussions(projectID: original.key.work.projectID,
                iid: original.key.work.iid, host: original.key.work.host)
            let snapshot = try await AutomaticEnvironmentRecovery.Snapshot(request: request, user: user, discussions: discussions)
            guard self.settings.automaticWritesAllowed, self.settings.automation == configuration,
                  !Task.isCancelled, self.glab.resolvedHost == original.key.work.host,
                  self.glab.currentUsername == original.key.username, self.glab.accountRevision == revision else {
                throw CancellationError()
            }
            return snapshot
        }, launch: { [weak self] original, snapshot, prompt in
            guard let self, self.settings.automaticWritesAllowed, !Task.isCancelled,
                  self.glab.resolvedHost == original.key.work.host,
                  self.glab.currentUsername == original.key.username else { throw CancellationError() }
            return try await AssistantAutomationRunner.launch(original.key.assistant, title: original.title,
                mergeRequestURL: snapshot.request.webURL, prompt: prompt,
                workspace: self.settings.automation.assistantWorkspace, access: original.key.access,
                work: original.key.work, username: original.key.username, settings: self.settings,
                feedbackNoteIDs: original.feedbackNoteIDs ?? [], verifiedFeedbackNotes: original.verifiedFeedbackNotes,
                feedbackTodos: original.feedbackTodos ?? [],
                mrWorkflow: .followUp, manual: false, expectedHeadSHA: snapshot.request.sha, glab: self.glab, retryOf: original.id,
                taskIntent: original.taskIntent,
                workflowEventKind: original.workflowEventKind
                    ?? AssistantAutomationRunner.originatingWorkflowEvent(for: original, settings: self.settings))
        })
        recovery.onScheduled = { [weak self] oldID, replacement in
            self?.mrTodoRouter.rebindJob(oldID: oldID, replacement: replacement)
        }
        return recovery
    }
    @ObservationIgnored lazy var mrTodoRouter: MergeRequestTodoRouter = {
        let router = MergeRequestTodoRouter(settings: settings, glab: glab, canAutomate: { [weak self] in
            guard let self else { return false }
            let configuration = self.settings.automation
            guard let assistant = configuration.selectedAssistant else { return false }
            let revision = self.glab.accountRevision
            let ready = await AssistantCLI.detect(assistant).isReady
            // This probe also serves manual work; persistence is checked at each action boundary.
            return ready && !Task.isCancelled && self.settings.automation == configuration
                && self.glab.accountRevision == revision
        })
        router.onAcceptedIntent = { [weak self] intent in
            guard let self, self.manualAdoptions[intent.target, default: 0] == 0 else { return }
            autoHandledEventBanners.receive(intent, enabled: settings.autoHandledEventBannersEnabled)
        }
        router.followUpAssessment = { [weak self] request, discussions in
            guard let fingerprint = ReviewVerdict.fingerprint(discussions) else { return nil }
            return self?.attention.authorFeedbackCoordinator?.assessment(for: request, fingerprint: fingerprint)
        }
        router.blockedFollowUpCompletionProof = { [weak self] job, request, discussions in
            guard let self, self.glab.resolvedHost == job.key.work.host,
                  self.glab.currentUsername == job.key.username,
                  let fingerprint = ReviewVerdict.fingerprint(discussions),
                  let status = self.attention.authorFeedbackCoordinator?.status(projectID: request.projectID, iid: request.iid)
            else { return false }
            return status.reconciles(job, request: request, discussionFingerprint: fingerprint)
        }
        router.followUpVerificationPending = { [weak self] request, discussions in
            guard let fingerprint = ReviewVerdict.fingerprint(discussions) else { return false }
            return self?.attention.authorFeedbackCoordinator?.isChecking(for: request, fingerprint: fingerprint) == true
        }
        router.mentionDisposition = { [weak self] request, discussions, user, noteID in
            guard let self, let host = self.glab.resolvedHost,
                  self.glab.currentUsername == user.username else { return .uncertain }
            let configuration = self.settings.automation
            let revision = self.glab.accountRevision
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: user.username,
                projectID: request.projectID, iid: request.iid)
            guard configuration.canClassifyIncomingNotices, configuration.scope.permits(request, host: host, username: user.username),
                  !self.settings.ignoredMergeRequests.contains(target) else { return .uncertain }
            let model = configuration.verificationModel(for: configuration.assistant)
            self.assessingMentionNoteIDs.insert(noteID)
            defer { self.assessingMentionNoteIDs.remove(noteID) }
            let disposition = await MRNoticeClassifier.classify(request: request, discussions: discussions,
                user: user, noteID: noteID, assistant: configuration.assistant, model: model, expectedHost: host)
            guard self.glab.resolvedHost == host, self.glab.currentUsername == user.username,
                  self.glab.accountRevision == revision, self.settings.automation == configuration,
                  !self.settings.ignoredMergeRequests.contains(target) else { return .uncertain }
            return disposition
        }
        return router
    }()
    private let cancelPolicyJob: @MainActor (UUID, SettingsManager) -> Void
    private let businessDecisionVerifier: ReReviewCoordinator.Verify
    @ObservationIgnored private var decisionChecks: [MRAgentContextStore.Key: Task<Void, Never>] = [:]
    @ObservationIgnored private var checkDecisionsAgain: Set<MRAgentContextStore.Key> = []
    @ObservationIgnored private var waitingForChecks: Set<MRAutomationScope.Target> = []
    private var restartingDecisionChecks: [UUID: MRAutomationScope.Target] = [:]
    @ObservationIgnored private lazy var feedbackLaunches: MRFeedbackLaunchCoordinator = {
        let residualLookup: @MainActor (GitLabMergeRequest, String) -> AuthorFeedbackResidual? = { [weak attention = attention] request, fingerprint in
            attention?.authorFeedbackCoordinator?.reviewContext(for: request, fingerprint: fingerprint)
        }
        return MRFeedbackLaunchCoordinator(settings: settings, glab: glab, automation: automation,
            inbox: todoStore, providers: assistantDependencies, health: cliHealth, residualLookup: residualLookup)
    }()
    private var timer: Timer?
    @ObservationIgnored private(set) lazy var assistantLimitRecovery = makeAssistantLimitRecovery()

    private func makeAssistantLimitRecovery() -> AssistantCLILimitRecovery {
        AssistantCLILimitRecovery(health: cliHealth, check: { [weak self] assistant, executable in
            if assistant == .opencode, let model = self?.settings.automation.openCodeModel {
                let result = await OpenCodeCLI.checkModel(executable: executable, model: model)
                return self?.settings.automation.openCodeModel == model ? result : .unavailable
            }
            return await AssistantCLI.checkUsageLimit(assistant, executable: executable)
        }, onRecovered: { [weak self] assistant in
            self?.assistantCLIHealthDidRecover(assistant)
        })
    }
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var refreshAfterLoad = false

    init(
        settings: SettingsManager = SettingsManager(),
        glab: GlabService = GlabService(),
        notifications: NotificationService = NotificationService(),
        automation: TodoAutomationService = TodoAutomationService(),
        cancelPolicyJob: @escaping @MainActor (UUID, SettingsManager) -> Void = {
            AssistantAutomationRunner.cancel($0, settings: $1, origin: .policy)
        },
        schedulePresentationNotification: @escaping PresentationNotificationScheduler = PresentationNotificationDelivery.schedule,
        assistantDependencies: AssistantDependencyMonitor = AssistantDependencyMonitor(),
        reviewJobCoordinator: AssistantJobCoordinator? = nil,
        businessDecisionVerifier: @escaping ReReviewCoordinator.Verify = ManualFeedbackVerification.verifier,
        runStorage: InstallationStorage = .current,
        managed: Bool = false
    ) {
        boardProjectorCache = .init(scheduleNotification: schedulePresentationNotification)
        boardSnapshotCache = .init(scheduleNotification: schedulePresentationNotification)
        hiddenReviewAssignmentsCache = .init(scheduleNotification: schedulePresentationNotification)
        assistantHandoffsCache = .init(scheduleNotification: schedulePresentationNotification)
        commandCenterDisplayFrameCache = .init(scheduleNotification: schedulePresentationNotification)
        self.settings = settings
        self.glab = glab
        let provider = glab.provider
        glab.ownershipSettings = settings
        glab.usesBoardSources = managed
        glab.acceptAuthenticatedAccount = { [weak settings] account in
            settings?.bindAuthenticatedAccount(account, provider: provider) ?? false
        }
        glab.clearAuthenticatedAccount = { [weak settings] in settings?.clearAuthenticatedAccount(provider: provider) }
        glab.knownAccountUsernames = { [weak settings] account in settings?.knownUsernames(for: account) ?? [account.username] }
        glab.unambiguousAccountUsernames = { [weak settings] account in
            settings?.unambiguousLegacyUsernames(for: account) ?? [account.username]
        }
        self.todoStore = InboxTodoStore(settings: settings, glab: glab)
        self.notifications = notifications
        self.assistantDependencies = assistantDependencies
        self.incomingReviewFilter = IncomingReviewFilterCoordinator(settings: settings, glab: glab,
            dependencies: assistantDependencies, health: .shared)
        self.reviewJobCoordinator = reviewJobCoordinator
        self.businessDecisionVerifier = businessDecisionVerifier
        self.attentionNotificationScheduler = AttentionNotificationScheduler(notifications: notifications)
        self.automation = automation
        self.cancelPolicyJob = cancelPolicyJob
        // Test hosts keep verifier results in memory so suites never share persisted assessments.
        let isApplication = ApplicationLaunchMode.resolve(environment: ProcessInfo.processInfo.environment) == .application
        settings.requiresAuthenticatedAccount = managed || isApplication
        let feedbackAssessments = isApplication ? AuthorFeedbackAssessmentStore.directory : nil
        self.attention = MergeRequestAttentionMonitor(glab: glab, settings: settings,
                                                       authorFeedbackAssessmentDirectory: feedbackAssessments, runStorage: runStorage)
        self.authoredMergeRequests = AuthoredMergeRequestMonitor(settings: settings, glab: glab)
        AssistantPowerActivity.configure(enabled: settings.keepMacAwakeDuringAgentTasks)
        if isApplication { self.mergeRequestIssues = makeIssueCoordinator() }
        todoStore.onAcknowledged = { [weak self] id in
            if self?.failedAutomationTodoID == id { self?.failedAutomationTodoID = nil }
        }
        incomingReviewFilter.onReleased = { [weak self] in self?.resumeIncomingReviews() }
        incomingReviewFilter.onHidden = { [weak self] reviews in
            self?.stopAutomationForHiddenRequests(reviews.map(\.target))
            self?.announceHiddenReviews(reviews, automatic: true)
        }
        attention.onReviewAssignmentsObserved = { [weak self] ledger, host, username in
            guard let self else { return }
            let previous = settings.reviewAssignments
            incomingReviewFilter.observeAssignments(ledger, host: host, username: username,
                excluding: existingReviewTargets(host: host, username: username))
            // Assignment and Inbox reads race. If the assignment arrives last, rejoin the
            // authenticated Inbox path once, with a chance to receive the actual GitLab to-do.
            guard settings.addNewReviewsToReviewed, startsNewReviewsAutomatically, settings.automaticWritesAllowed,
                  todoStore.isBoundToCurrentAccount, lastError == nil,
                  ledger.entries(host: host, username: username)?.contains(where: { entry in
                      let request = entry.request
                      let target = MRAutomationScope.Target.mergeRequest(host: host, username: username,
                          projectID: request.projectID, iid: request.iid)
                      guard glab.boardFilter.includes(request.webURL), let signal = entry.initialReview,
                            signal != previous.initialReview(for: target),
                            !settings.ignoredMergeRequests.contains(target), !settings.intakeFilterHolds(target),
                            !settings.heldNewReviewTargets.contains(target) else { return false }
                      return automationHandlesNewReview(projectPath: request.webURL.gitLabProjectPath)
                          && settings.effectiveAutomationScope.permits(request, host: host, username: username)
                  }) == true else { return }
            let revision = glab.accountRevision
            Task { [weak self] in
                guard let self, self.glab.accountRevision == revision, self.glab.resolvedHost == host,
                      self.glab.currentUsername == username else { return }
                await self.refreshAfterChange()
            }
        }
        attention.boardForRunCleanup = { [weak self] in
            guard let self, sessionEnabled, freshUserAttention, todoStore.isBoundToCurrentAccount,
                  let authenticatedInboxRefresh, authenticatedInboxRefresh == lastRefresh,
                  Date().timeIntervalSince(authenticatedInboxRefresh) <= 300, boardProjector != nil else { return nil }
            return boardSnapshot.visibleRequestIDs
        }
        attention.onRefreshed = { [weak self] in
            guard let self else { return }
            self.deliverLifecycleTransitions()
            self.cancelIneligibleDraftAutomation()
            // Publish the confirmed projection before consumers observe a completed fetch.
            // Observation's asynchronous invalidation remains responsible for other changes.
            self.boardAttentionPresenter.updateAttention(self.pendingUserAttention)
            self.attention.reclaimRunsWhenBoardIsReady()
        }
        attention.onCommentReviewFinished = { [weak self] id in
            Task { await self?.refreshFromGitLab(for: id) }
        }
        attention.onDisplayMetadataObserved = { [weak self] request, target, revision, readStartedAt in
            self?.recordBoardDisplayRequest(request, for: target, url: request.webURL,
                accountRevision: revision, readStartedAt: readStartedAt)
        }
        attention.onIssueCatalogRefreshed = { [weak self] requests in
            self?.assessCatalogIssues(requests)
        }
        authoredMergeRequests.onObservedMergeRequests = { [weak self] requests, observedAt in
            await self?.recordOwnedLifecycleObservations(requests, observedAt: observedAt)
        }
        authoredMergeRequests.onExactTerminalObservation = { [weak self] request, user, revision, observedAt in
            guard let self, let host = glab.resolvedHost else { return }
            _ = await attention.retireConfirmedLifecycle(request, host: host, user: user, revision: revision, readStartedAt: observedAt)
        }
        attention.onAutomationEligibilityObserved = { [weak self] in
            self?.cancelIneligibleDraftAutomation()
        }
        authoredMergeRequests.workflow.onRemoteChange = { [weak self] in
            Task { await self?.refreshAfterChange() }
        }
        authoredMergeRequests.workflow.canStartAssistant = { [weak self] in
            self?.selectedAssistantReady == true
        }
        authoredMergeRequests.authorFeedbackAllowsMerge = { [weak self] request, discussions, authorID in
            guard let self, let host = self.glab.resolvedHost, let username = self.glab.currentUsername,
                  let fingerprint = ReviewVerdict.fingerprint(discussions),
                  let assessment = self.attention.authorFeedbackCoordinator?.assessment(for: request, fingerprint: fingerprint) else { return false }
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: request.projectID, iid: request.iid)
            return assessment.hasNoRemainingAuthorWork(in: discussions, authorID: authorID,
                ignoredSuggestions: self.settings.feedbackSuggestionDecisions.applicable(in: discussions, for: target),
                excludedReplyAuthorIDs: self.settings.reviewParticipationPreferences.excludedIDs(host: host, username: username),
                confirmedReplyNoteIDs: self.settings.confirmedManualReplies(for: target, request: request,
                    discussions: discussions, userID: authorID))
        }
        authoredMergeRequests.authorFeedbackStatus = { [weak self] request in
            self?.attention.authorFeedbackCoordinator?.status(projectID: request.projectID, iid: request.iid)
        }
        attention.onAuthorFeedbackNeedsWork = { [weak self] request, notes, fingerprint, residual in
            await self?.runVerifiedAuthorFeedback(request: request, noteIDs: notes, fingerprint: fingerprint,
                residual: residual, manual: false)
        }
        attention.onAuthorFeedbackChecked = { [weak self] in
            guard let self, let host = self.glab.resolvedHost, let username = self.glab.currentUsername else { return }
            Task { await self.mrTodoRouter.refreshCompletionEvidence(host: host, username: username) }
        }
        attention.onScopedAuthorFeedbackChecked = { [weak self] target, revision in
            Task { await self?.mrTodoRouter.refreshCompletionEvidence(for: target, accountRevision: revision) }
        }
        assistantDependencies.onReady = { [weak self] assistant in
            guard let self, self.settings.automation.selectedAssistant == assistant else { return }
            self.authoredMergeRequests.workflow.startNext()
            self.wakeAutomaticRetries()
        }
        assistantDependencies.onRecovered = { [weak self] assistant in
            self?.retryReadOnlyAssistantFailures(assistant)
        }

        self.glab.executableURL = settings.executable(for: provider)
        self.glab.resolvedHost = settings.host(for: provider)
        observeUserAttentionChanges()
        if !managed {
            AssistantAutomationRunner.synchronizeInterruptedRuns(settings: settings)
            AssistantAutomationRunner.onJobFinished = { [weak self] handoff in self?.jobFinished(handoff) }
            settings.onAutomationChanged = { [weak self] previous in self?.automationConfigurationChanged(previous: previous) }
            Task { [weak self] in await self?.bootstrap() }
        }
    }

    func jobFinished(_ handoff: AssistantAutomationRunner.Handoff, refresh: Bool = true) {
        if let reservation = handoff.pipelineReservation, reservation.reservationID != nil {
            try? ExistingPipelineWorkDetector().finishHandoff(for: reservation)
        }
        FollowUpVerificationStore.synchronizeRuns(settings: settings)
        guard refresh, sessionEnabled else { return }
        authoredMergeRequests.workflow.synchronizeAssistantJobs()
        wakeDeferredDecisions()
        wakeAutomaticRetries()
        Task {
            await self.refreshAfterChange()
            if handoff.operationalExecution?.state == .succeeded {
                let work = handoff.key.work
                self.enqueueIssueMetadataRefresh(projectID: work.projectID, iid: work.iid,
                    host: work.host, username: handoff.key.username)
            }
        }
    }

    private func observeUserAttentionChanges() {
        let (input, fresh) = withObservationTracking {
            let input = pendingUserAttention
            _ = settings.notificationsEnabled
            _ = glab.resolvedHost
            _ = glab.currentUsername
            _ = glab.accountRevision
            _ = settings.reviewParticipationPreferences
            _ = settings.boardOrderingMethod
            _ = settings.promoteBoardAttention
            return (input, freshUserAttention)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeUserAttentionChanges()
                self?.scheduleUserAttentionNotifications()
            }
        }
        synchronizeLocalAutomationAuthors()
        boardAttentionPresenter.updateAttention(input)
        if fresh { attention.reclaimRunsWhenBoardIsReady() }
        if settings.boardOrderingMethod == .automatic {
            // The snapshot already applied these positions. Only a policy change can
            // adjust them independently of the snapshot's observed inputs.
            boardPolicyOrder.observe(boardOrderingEntries(boardSnapshot))
        } else if fresh {
            var order = settings.boardManualOrder
            order.observe(boardSnapshot.manualOrderEntries, promotesAttention: settings.promoteBoardAttention)
            settings.saveBoardManualOrder(order)
        }
    }

    private var userAttentionAccount: String? {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return nil }
        return host + "/" + username
    }

    private var freshUserAttention: Bool {
        lastRefresh != nil
            && lastError == nil && !isLoading && !assistantDependencies.isChecking && !attention.isLoading && !attention.hasError
            && attention.hasCurrentOwnListing && !authoredMergeRequests.isLoading && !authoredMergeRequests.hasError
    }

    private func scheduleUserAttentionNotifications() {
        attentionNotificationScheduler.schedule { [weak self] in
            guard let self else { return nil }
            return .init(account: userAttentionAccount, snapshot: userAttention,
                fresh: freshUserAttention, enabled: settings.notificationsEnabled)
        }
    }

    /// Refreshes CLI availability and sign-in without depending on desktop chats.
    func refreshAvailableAssistants() {
        assistantDependencies.refresh(force: true)
    }

    func assistantCLIHealthDidRecover(_ assistant: AutomationAssistant) {
        AssistantAutomationRunner.resumePendingJobs()
        guard settings.automation.selectedAssistant == assistant else { return }
        retryReadOnlyAssistantFailures(assistant)
        wakeAutomaticRetries()
        Task { await refreshAfterChange() }
    }

    private func retryReadOnlyAssistantFailures(_ assistant: AutomationAssistant) {
        guard settings.automation.selectedAssistant == assistant else { return }
        attention.authorFeedbackCoordinator?.retryReadOnlyFailures()
        attention.aiOriginCoordinator.retryReadOnlyFailures()
        authoredMergeRequests.workflow.retryReadOnlyFailures()
        if let host = glab.resolvedHost, let username = glab.currentUsername {
            attention.draftProofRecoveryCoordinator?.retryReadOnlyFailures(host: host, username: username)
        }
        if settings.automation.autoVerifyReReview {
            Task { await attention.retryFailedReReviews() }
        }
    }

    func refreshRuntimeAssistantAvailability(force: Bool = false) {
        // Explicit retries still use the historical job's provider after the selection changes.
        var assistants = Set(settings.assistantHandoffs.lazy
            .filter { $0.operationalExecution.map { $0.state != .succeeded } == true }
            .map(\.key.assistant))
        if let assistant = settings.automation.selectedAssistant { assistants.insert(assistant) }
        assistantDependencies.refresh(assistants, force: force)
    }

    var boardRefreshState: BoardRefreshState {
        settings.onboardingCompleted ? initialRefreshState : .current
    }

    var inboxRefreshState: BoardRefreshState {
        if inboxReadFailed { return .unavailable }
        let state = initialRefreshState
        if state == .current, settings.onboardingCompleted, attention.hasOnlyDraftReadErrors { return .partial }
        return state
    }

    var isRefreshingInbox: Bool {
        isLoading || (settings.onboardingCompleted && (attention.isLoading || authoredMergeRequests.isLoading))
    }

    func gitHubRefreshReport(now: Date = .now) -> String {
        let version = AppBuildInformation.version ?? "unknown"
        let build = AppBuildInformation.buildNumber ?? "unknown"
        let host = glab.resolvedHost ?? settings.gitHubHost
        let inboxError = lastError.map(GitHubRefreshDiagnostics.reason) ?? "none"
        let lastSuccess = lastRefresh?.ISO8601Format() ?? "none"
        let diagnostics = glab.githubRefreshDiagnostics
        let lines = [
            "MergeTether \(version) (\(build)) — GitHub refresh diagnostics",
            "Captured: \(now.ISO8601Format())",
            "Host: \(host)",
            "GitHub CLI available: \(glab.executableURL != nil), signed in: \(signedIn)",
            diagnostics.organizationLine(for: glab),
            "Board: \(boardRefreshState), inbox: \(inboxRefreshState)",
            "Notifications or connection: running=\(isLoading || isCheckingConnection), last success=\(lastSuccess), error=\(inboxError)",
            "PR catalog and details: running=\(attention.isLoading), synced=\(attention.hasSyncedCurrentCatalog), failed=\(attention.hasError)",
            "Owned PRs: running=\(authoredMergeRequests.isLoading), synced=\(authoredMergeRequests.hasSyncedCurrentCatalog), failed=\(authoredMergeRequests.hasError)"
        ]
        let catalogs = diagnostics.catalogLines(revision: glab.accountRevision)
        let reads = diagnostics.lines(revision: glab.accountRevision, now: now)
        return (lines + ["", "Latest PR refresh results"] + (catalogs.isEmpty ? ["No PR refresh results recorded for this session."] : catalogs)
            + ["", "GitHub reads"] + (reads.isEmpty ? ["No active or failed reads recorded for this session."] : reads))
            .joined(separator: "\n")
    }

    private var inboxReadFailed: Bool {
        lastError != nil || (glab.currentUsername == nil && glab.authStatus != .unknown)
            || (settings.onboardingCompleted &&
                ((attention.hasError && !attention.hasOnlyDraftReadErrors) || authoredMergeRequests.hasError))
    }

    private var initialRefreshState: BoardRefreshState {
        let catalogsEnabled = settings.onboardingCompleted
        return .init(todosReady: lastRefresh != nil, catalogReady: !catalogsEnabled || attention.hasSyncedCurrentCatalog,
                     authoredReady: !catalogsEnabled || authoredMergeRequests.hasSyncedCurrentCatalog,
                     isRefreshing: isRefreshingInbox, hasError: inboxReadFailed)
    }

    func bootstrap() async {
        guard sessionEnabled, !isCheckingConnection else { return }
        let generation = connectionGeneration
        isCheckingConnection = true
        defer { if generation == connectionGeneration { isCheckingConnection = false } }
        refreshRuntimeAssistantAvailability()
        guard await updateExecutable() else { return }
        let failure = await recheckIntegration(starting: true)
        guard sessionEnabled, generation == connectionGeneration, !Task.isCancelled else { return }
        if failure == nil { await restorePrivateComments() }
        guard sessionEnabled, generation == connectionGeneration, !Task.isCancelled else { return }
        if settings.onboardingCompleted, timer == nil {
            if failure == nil { start() }
            else { restartTimer() }
        }
    }

    private func restorePrivateComments() async {
        guard glab.authenticatedUserID != nil else { return }
        let revision = glab.accountRevision
        do {
            try await glab.api.recoverPendingDrafts()
            if revision == glab.accountRevision { draftRecoveryFailed = false }
        } catch {
            if revision == glab.accountRevision { draftRecoveryFailed = true }
        }
    }

    func disconnect() {
        connectionGeneration &+= 1
        isCheckingConnection = false
        stopTimer()
        incomingReviewFilter.stop()
        todoStore.undoMarkDone()
        automation.cancelRunningScripts()
        attention.automationConfigurationChanged()
        mergeRequestIssues?.cancelAssessments()
        if let host = glab.resolvedHost {
            for handoff in settings.assistantHandoffs where handoff.key.work.host == host && handoff.execution?.state.isActive == true {
                cancelPolicyJob(handoff.id, settings)
            }
        }
        glab.disconnect()
        draftRecoveryFailed = false
        lastError = nil
    }

    func boardSourcesDidChange() {
        stopTimer()
        incomingReviewFilter.stop()
        todoStore.undoMarkDone()
        let previous = glab.accountRevision
        glab.boardSourcesDidChange()
        todoStore.boardSourcesDidChange(from: previous)
        attention.boardSourcesDidChange()
        authoredMergeRequests.boardSourcesDidChange()
        mergeRequestIssues?.cancelAssessments()
        lastError = nil
        boardAttentionPresenter.updateAttention(pendingUserAttention)
        guard settings.onboardingCompleted, !glab.boardFilter.isEmpty else { return }
        restartTimer()
        Task { await refreshAfterChange() }
    }

    // MARK: - Derived state

    var visibleTodos: [Todo] {
        if todoStore.host == nil || todoStore.username == nil,
           todoStore.hasCompletedFirstFetch, todoStore.accountRevision == glab.accountRevision {
            return todoStore.visibleTodos
        }
        return currentAccountTodos
    }

    /// The last live inbox remains authoritative. On a cold launch, recover only
    /// the undecided review requests durably held before the interruption.
    var currentAccountTodos: [Todo] {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return [] }
        let filter = glab.boardFilter
        guard !filter.isEmpty else { return [] }
        let todos = if todoStore.host == host, todoStore.username == username, todoStore.accountRevision == glab.accountRevision {
            todoStore.currentAccountTodos
        } else {
            settings.reviewAssignments.incomingReviewFilter.recoveredTodos(host: host, username: username)
        }
        return todos.filter {
            filter.includes(path: $0.project.pathWithNamespace) && !isSuppressedByIncomingReviewFilter($0, host: host, username: username)
        }
    }

    var pipelineHandoffs: [MergeWorkflowActivityEntry] {
        authoredMergeRequests.workflow.pendingPipelineHandoffs
    }

    /// Capture existing owners and policy decisions as values; the projector cannot call back into them.
    var boardProjector: MRBoardProjector? {
        withBoardPresentationRead { live in
            live ? makeBoardProjector() : boardProjectorCache.value { makeBoardProjector() }
        }
    }

    func withBoardPresentationRead<Result>(_ read: (Bool) -> Result) -> Result {
        if let liveBoardPresentationRead { return read(liveBoardPresentationRead) }
        let live = authoredMergeRequests.workflow.needsLivePipelinePresentation
        liveBoardPresentationRead = live
        defer { liveBoardPresentationRead = nil }
        return read(live)
    }

    private func makeBoardProjector() -> MRBoardProjector? {
        let filter = glab.boardFilter
        guard !filter.isEmpty, let host = glab.resolvedHost, let username = glab.currentUsername else { return nil }
        let snapshot = attention.presentationSnapshot
        var input = MRBoardProjector.Input(account: .init(host: host, username: username, revision: glab.accountRevision))
        input.attention = snapshot
        input.reviewAssignments = settings.reviewAssignments.entries(host: host, username: username)?.filter { entry in
            filter.includes(entry.request.webURL) && (settings.addNewReviewsToReviewed
                || trackedReviewTarget(.mergeRequest(host: host, username: username, projectID: entry.request.projectID, iid: entry.request.iid)))
        }
        input.authored = authoredMergeRequests.requests.filter { filter.includes($0.request.webURL) }
        input.retainedRequests = settings.mrLifecycleLedger.retainedRequests(host: host, username: username)
            .filter { filter.includes($0.webURL) }
        input.ownCatalogIsAuthoritative = attention.hasCurrentOwnListing
        input.treatAssignedMergeRequestsAsOwn = settings.treatAssignedMergeRequestsAsOwn
        let targets = settings.mrLifecycleLedger.targets(host: host, username: username)
        for target in targets {
            if let iid = target.iid, let id = settings.mrLifecycleLedger.completionID(for: target) {
                input.completionIDs[.init(projectID: target.projectID, iid: iid)] = id
            }
        }
        let items = (snapshot?.evidence ?? []) + (snapshot?.catalog ?? [])
        let requests = items.compactMap(\.mergeRequest) + input.authored.map(\.request) + input.retainedRequests
        let entriesByRequest = authoredMergeRequests.workflow.entriesByRequest
        var requestFacts = MRBoardProjector.RequestFacts.Index()
        for request in requests {
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: request.projectID, iid: request.iid)
            if trackedReviewTarget(target) { input.trackedReviewedTargets.insert(target) }
            let publication = settings.publicationPolicy(for: target)
            if publication.hasAutomaticPublication { input.publicationPolicies[target] = publication }
            requestFacts.insert(request) {
                let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: request.projectID, iid: request.iid)
                input.feedbackDecisionRevisions[.init(projectID: request.projectID, iid: request.iid)] =
                    AssistantAutomationRunner.feedbackDecisionRevision(work: work, username: username, settings: settings)
                return .init(request: request,
                    mergeAutomatic: settings.permitsAutomaticAction(.merge, for: request, target: target, ignoringGlobalSuspension: true),
                    conflictFailed: authoredMergeRequests.conflictTaskFailed(for: request)
                        || (request.hasMergeConflict && authoredMergeRequests.conflictAutomationState(for: request) == nil),
                    conflictProcessing: automaticConflictIsProcessing(for: request),
                    pipelineProcessing: authoredMergeRequests.workflow.isAutomaticallyProcessingPipeline(request,
                        entries: entriesByRequest[request.mergeRequestID] ?? []),
                    workflowReadFailed: authoredMergeRequests.workflow.hasReadOnlyFailure(for: request),
                    aiOriginReadFailed: attention.aiOriginCoordinator.failure(work: work) != nil)
            }
        }
        input.requestFacts = requestFacts.values
        for item in snapshot?.attention ?? [] {
            let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: item.id.projectID, iid: item.id.iid)
            input.remainingFeedbackIDs[item.id] = Set(AssistantAutomationRunner.unhandledFeedback(
                item.feedback.compactMap(\.id), work: work, username: username, settings: settings))
        }
        input.feedbackLaunchFailures = feedbackLaunches.failures
        input.workflowEntriesByRequest = entriesByRequest
        input.pipelineHandoffs = pipelineHandoffs
        input.handoffs = assistantHandoffs
        input.confirmationStates = attention.confirmationStates
        input.automation = settings.configuredAutomation
        input.assistantReady = selectedAssistantReady
        input.reviewAssistantReady = settings.automation.selectedAssistant.map(assistantDependencies.available.contains) == true
        input.assistantChecking = checkingSelectedAssistant
        input.ignoredTargets = settings.ignoredMergeRequests
        input.hiddenTargets = hiddenBoardTargets
        input.mrCatalogReadFailed = attention.hasError || authoredMergeRequests.hasError
        input.catalogReadFailed = lastError != nil || input.mrCatalogReadFailed
        input.catalogLoading = isLoading || attention.isLoading || authoredMergeRequests.isLoading
        input.inboxLoading = isLoading
        input.assessingMentionNoteIDs = assessingMentionNoteIDs
        input.todos = currentAccountTodos
        input.intents = currentMRTodoIntents
        input.routedTodoIDs = routedMRTodoIDs
        input.pipelineEvidence = currentPipelineEvidence
        input.pipelineEvidenceCheckedAt = currentPipelineEvidenceDate
        input.displayRequests = boardDisplayRequests
        input.pins = settings.boardPins
        input.grouping = settings.boardGrouping
        input.draftsLast = settings.effectiveBoardGrouping == .drafts
        input.completions = lifecycleCompletions
        input.hiddenReviewNotifications = hiddenReviewNotifications
        return .init(input: input)
    }

    var currentMRTodoIntents: [MRTodoIntent] {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return [] }
        let filter = glab.boardFilter
        return settings.mrActionIntents.filter {
            $0.target.account == .init(host: host, username: username) && filter.includes($0.request.webURL)
        }
    }

    var routedMRTodoIDs: Set<Int> {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return [] }
        return Set(allTodos.filter { todo in
            guard let iid = todo.target.iid, todo.targetType == .mergeRequest,
                  let url = todo.targetURL.gitLabTodoMergeRequestURL(host: host, iid: iid) else { return false }
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: todo.project.id, iid: iid)
            // A paused review is already represented by its card. Never create a receipt
            // that would mark the remote to-do done, or suppress it before the card exists.
            if settings.isReviewPausedByRule(target), settings.automation.scope.isManaged(target),
               settings.reviewAssignments.request(for: target)?.webURL == url,
               MRTodoIntent.kind(for: todo, username: username) == .review { return true }
            return settings.routedMRTodoReceipts.contains { $0.target == target && $0.event == todo.feedbackIdentity }
                || currentMRTodoIntents.contains { $0.target == target && $0.sourceEvents.contains(todo.feedbackIdentity) }
        }.map(\.id))
    }

    var otherTodos: [Todo] { visibleTodos.filter { !routedMRTodoIDs.contains($0.id) } }

    func mrTodoIntents(for item: MergeRequestAttentionMonitor.Item) -> [MRTodoIntent] {
        currentMRTodoIntents.filter { $0.target.projectID == item.id.projectID && $0.target.iid == item.id.iid && $0.state != .completed }
    }

    func runMRTodoIntent(id: UUID, confirmedReview: ManualReviewConsent? = nil) async {
        guard let intent = currentMRTodoIntents.first(where: { $0.id == id }),
              intent.kind != .review || confirmedReview == manualReviewConsent(for: reviewRequest(for: intent)) else { return }
        await mrTodoRouter.run(id, manual: true) { request in
            confirmedReview == self.manualReviewConsent(for: request)
        }
    }

    func adoptMRTodoProposal(_ todo: Todo, confirmReview: (MRTodoIntent) -> ManualReviewConsent? = { _ in nil }) async {
        guard let iid = todo.target.iid, let host = glab.resolvedHost,
              let canonical = todo.targetURL.gitLabTodoMergeRequestURL(host: host, iid: iid),
              let target = scopeTarget(projectID: todo.project.id, iid: iid, url: canonical) else { return }
        // Register before exposing the active scope to an already-running background pass.
        manualAdoptions[target, default: 0] += 1
        defer {
            let remaining = manualAdoptions[target, default: 1] - 1
            if remaining == 0 { manualAdoptions.removeValue(forKey: target) }
            else { manualAdoptions[target] = remaining }
        }
        incomingReviewFilter.releaseForManualAdd(target)
        settings.ignoredMergeRequests.remove(target)
        settings.mrLifecycleLedger.restore(target)
        settings.automation.scope[target] = .active
        settings.automation.scope.rememberRepository(todo.project.pathWithNamespace, for: target)
        settings.save()
        await routeMRTodos(host: target.host, username: target.username, manuallyAdopting: target)
        guard !Task.isCancelled else { return }
        for intent in currentMRTodoIntents where intent.target == target && intent.state != .completed {
            if intent.kind == .review {
                guard let consent = confirmReview(intent) else { continue }
                await runMRTodoIntent(id: intent.id, confirmedReview: consent)
            } else {
                await runMRTodoIntent(id: intent.id)
            }
        }
        await refreshNow()
    }

    // MARK: New review candidates

    /// Whether a review candidate that has just arrived in Reviewing starts its own review.
    var startsNewReviewsAutomatically: Bool {
        settings.automation.packageDecision == .enabled && settings.automation.startNewReviewsAutomatically
    }

    /// Tracks a review candidate in Reviewing without starting any work. Unless the profile starts
    /// new reviews itself, the MR's automation stays paused until the user starts it.
    /// `receipts` are the candidate's review to-dos; they stop appearing in the inbox once held.
    func trackReviewCandidate(_ target: MRAutomationScope.Target, projectPath: String, markNew: Bool,
                              receipts: [Todo] = []) {
        settings.automation.scope.adoptAutomatically(target)
        settings.automation.scope.rememberRepository(projectPath, for: target)
        if markNew { settings.newReviewTargets.insert(target) }
        if !startsNewReviewsAutomatically, settings.automation.scope[target] == .inherit {
            settings.automation.scope[target] = .paused
            settings.heldNewReviewTargets.insert(target)
            for todo in receipts {
                settings.routedMRTodoReceipts.insert(.init(target: target, event: todo.feedbackIdentity, intentID: nil))
            }
        }
        settings.save()
    }

    /// Whether the review request for `projectPath` would be taken over by automation as soon as it is added.
    func automationHandlesNewReview(projectPath: String) -> Bool {
        let rule = settings.automation.reviewRequested
        return startsNewReviewsAutomatically && rule.isEnabled && rule.runner == .assistant
            && rule.isConfigured && rule.includes(project: projectPath)
    }

    /// The user acted on the card: the NEW mark ends and a held review may run automation again.
    func acknowledgeNewReview(_ target: MRAutomationScope.Target) {
        guard settings.newReviewTargets.contains(target) || settings.heldNewReviewTargets.contains(target) else { return }
        settings.newReviewTargets.remove(target)
        settings.save()
    }

    /// Starting the review is the user's explicit go-ahead for a held MR.
    func releaseNewReview(_ target: MRAutomationScope.Target) {
        acknowledgeNewReview(target)
        guard settings.heldNewReviewTargets.remove(target) != nil else { return }
        if settings.automation.scope[target] == .paused { settings.automation.scope[target] = .inherit }
        settings.save()
    }

    /// Moves an inbox review candidate to Reviewing ("Add"). It never starts work by itself.
    func addReviewCandidate(_ proposal: MergeRequestBoardSnapshot.Proposal) async {
        let target = proposal.target
        guard target.iid != nil else { return }
        incomingReviewFilter.releaseForManualAdd(target)
        settings.ignoredMergeRequests.remove(target)
        settings.mrLifecycleLedger.restore(target)
        trackReviewCandidate(target, projectPath: proposal.url.gitLabProjectPath, markNew: false,
                             receipts: proposal.todos)
        await refreshNow()
    }

    /// Review requests go straight to Reviewing when the user chose so. This is independent of
    /// automation consent; whether work starts is decided by `startsNewReviewsAutomatically`.
    private func addNewReviewCandidates(host: String, username: String) async {
        guard settings.addNewReviewsToReviewed, settings.automaticActionsAllowed,
              settings.automation.reviewRequested.runner == .assistant else { return }
        let revision = glab.accountRevision
        var requests: [MRAutomationScope.Target: GitLabMergeRequest] = [:]
        var added = false
        for todo in currentAccountTodos where MRTodoIntent.kind(for: todo, username: username) == .review {
            guard let iid = todo.target.iid, todo.targetType == .mergeRequest,
                  todo.targetURL.gitLabTodoMergeRequestURL(host: host, iid: iid) != nil else { continue }
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: todo.project.id, iid: iid)
            let paused = settings.automation.scope[target] == .paused
                || (settings.automation.scope[target] == .inherit && settings.automation.scope[target.repository] == .paused)
            guard !settings.ignoredMergeRequests.contains(target), !paused, !trackedReviewTarget(target),
                  !settings.routedMRTodoReceipts.contains(where: { $0.target == target && $0.event == todo.feedbackIdentity })
            else { continue }
            let request: GitLabMergeRequest
            if let cached = requests[target] { request = cached }
            else {
                guard let fetched = try? await glab.fetchMergeRequest(projectID: target.projectID, iid: iid, host: host) else { continue }
                requests[target] = fetched
                request = fetched
            }
            guard !Task.isCancelled, glab.resolvedHost == host, glab.currentUsername == username,
                  glab.accountRevision == revision, settings.addNewReviewsToReviewed,
                  settings.automation.reviewRequested.runner == .assistant,
                  request.projectID == target.projectID, request.iid == iid, request.isOpen, glab.boardFilter.includes(request.webURL),
                  !settings.owns(request, username: username), request.webURL.isGitLabMergeRequest(host: host, iid: iid),
                  !settings.ignoredMergeRequests.contains(target), !settings.intakeFilterHolds(target) else { continue }
            let siblings = currentAccountTodos.filter {
                MRTodoIntent.kind(for: $0, username: username) == .review && $0.project.id == target.projectID && $0.target.iid == iid
            }
            trackReviewCandidate(target, projectPath: request.webURL.gitLabProjectPath, markNew: true, receipts: siblings)
            added = true
        }
        if added { attention.refresh(host: host, username: username, todos: visibleTodos) }
    }

    private func trackedReviewTarget(_ target: MRAutomationScope.Target) -> Bool {
        settings.automation.scope.isManaged(target) || settings.mrLifecycleLedger.request(for: target) != nil
            || settings.mrActionIntents.contains { $0.target == target && $0.grantsManagement }
            || settings.assistantHandoffs.contains {
                $0.key.work.host == target.host && $0.key.username == target.username
                    && $0.key.work.projectID == target.projectID && $0.key.work.iid == target.iid
            }
    }

    private func existingReviewTargets(host: String, username: String) -> Set<MRAutomationScope.Target> {
        guard incomingReviewFilter.isEnabled else { return [] }
        let scope = settings.automation.scope
        var targets = settings.mrLifecycleLedger.targets(host: host, username: username)
        targets.formUnion(scope.individualTargets(host: host, username: username).filter(scope.isManaged))
        targets.formUnion(settings.mrActionIntents.lazy.filter(\.grantsManagement).map(\.target))
        targets.formUnion(settings.pendingCommentReviews)
        targets.formUnion(settings.ignoredMergeRequests)
        targets.formUnion(settings.assistantHandoffs.map { job in
            job.key.automationTarget
        })
        return targets
    }

    private func isSuppressedByIncomingReviewFilter(_ todo: Todo, host: String, username: String) -> Bool {
        guard let target = IncomingReviewFilterLedger.target(for: todo, host: host, username: username) else { return false }
        return settings.intakeFilterHolds(target)
    }

    private func resumeIncomingReviews() {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return }
        if settings.onboardingCompleted {
            attention.refresh(host: host, username: username, todos: currentAccountTodos)
        }
        authoredMergeRequests.workflow.startNext()
        let revision = glab.accountRevision
        Task {
            guard glab.accountRevision == revision else { return }
            await routeMRTodos(host: host, username: username)
        }
    }

    private func routeMRTodos(host: String, username: String, manuallyAdopting target: MRAutomationScope.Target? = nil) async {
        guard glab.resolvedHost == host, glab.currentUsername == username else { return }
        let revision = glab.accountRevision
        let automatically = target == nil
        if automatically { await addNewReviewCandidates(host: host, username: username) }
        guard glab.accountRevision == revision, !automatically || settings.automaticWritesAllowed else { return }
        let todos: [Todo]
        if let target {
            guard let iid = target.iid, target.host == host, target.username == username else { return }
            todos = currentAccountTodos.filter { todo in
                todo.targetType == .mergeRequest && todo.project.id == target.projectID && todo.target.iid == iid
                    && todo.targetURL.gitLabTodoMergeRequestURL(host: host, iid: iid) != nil
            }
        } else if todoStore.isBoundToCurrentAccount {
            todos = allTodos.filter { !isSuppressedByIncomingReviewFilter($0, host: host, username: username) }
        } else {
            // Reconcile this account's durable intents without replaying another session's inbox.
            todos = []
        }
        let catalog = boardProjector?.browser.reviewed ?? []
        let managed = Set(catalog.compactMap { item -> MRAutomationScope.Target? in
            guard let target = scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url),
                  trackedReviewTarget(target), !settings.ignoredMergeRequests.contains(target) else { return nil }
            return target
        })
        let acknowledged = await mrTodoRouter.process(todos, host: host, username: username, managed: managed, automatically: automatically)
        guard glab.resolvedHost == host, glab.currentUsername == username,
              glab.accountRevision == revision else { return }
        // Apply confirmed GitLab acknowledgements even if a later step degraded persistence.
        todoStore.acknowledge(acknowledged, from: todos)
        if let error = mrTodoRouter.acknowledgementError { assistantJobActionError = error.localizedDescription }
        if automatically, settings.automaticWritesAllowed {
            await environmentRecovery.recover(host: host, username: username)
        }
    }

    func reviewingContext(for row: MergeRequestBoardSnapshot.Row) -> ReviewingContext {
        MRBoardProjector.reviewingContext(for: row, input: boardRowInput(for: row))
    }

    var ownMergeRequestItems: [MergeRequestAttentionMonitor.Item] { boardProjector?.ownItems ?? [] }
    var reviewedMergeRequestItems: [MergeRequestAttentionMonitor.Item] { boardProjector?.reviewedItems ?? [] }

    var inbox: InboxSnapshot {
        InboxSnapshot(todos: currentAccountTodos, attention: attentionItems, host: glab.resolvedHost, username: glab.currentUsername)
    }

    func confirmPipelineHandoff(for id: MergeRequestAttentionMonitor.Item.ID) {
        guard let entry = pipelineHandoffs.first(where: { $0.event.mergeRequest.projectID == id.projectID
            && $0.event.mergeRequest.iid == id.iid }) else { return }
        authoredMergeRequests.workflow.confirmPipelineHandoff(entry.id)
    }

    func recordBoardDisplayRequest(_ request: GitLabMergeRequest, for target: MRAutomationScope.Target,
                                   url: URL, accountRevision: UInt64, readStartedAt: Date) {
        guard let current = boardDisplayAccount else { return }
        let original = MRDisplayMetadataCache.Account(host: target.host, username: target.username, revision: accountRevision)
        var metadata = boardDisplayMetadata
        guard metadata.record(request, for: target, url: url, readStartedAt: readStartedAt,
                              account: original, currentAccount: current) else { return }
        boardDisplayMetadata = metadata
        if request.assignees != nil, !settings.owns(request, username: target.username) {
            cancelAuthorJobsAfterAssignmentChange(for: target)
        } else if request.isOpen, settings.owns(request, username: target.username) {
            cancelReviewJobsAfterAssignmentChange(for: target)
            if settings.automation.scope.awaitsAssignmentClaim(request, target: target) { cancelIneligibleDraftAutomation() }
        }
        mergeRequestIssues?.observe(request, target: target, revision: accountRevision, at: readStartedAt)
    }

    private var boardDisplayAccount: MRDisplayMetadataCache.Account? {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return nil }
        return .init(host: host, username: username, revision: glab.accountRevision)
    }

    func boardDisplayRequest(for target: MRAutomationScope.Target, url: URL) -> GitLabMergeRequest? {
        guard let account = boardDisplayAccount, target.host == account.host, target.username == account.username,
              let iid = target.iid, iid > 0, target.projectID > 0,
              url.isGitLabMergeRequest(host: account.host, iid: iid) else { return nil }
        if let managed = settings.mrLifecycleLedger.request(for: target), managed.webURL == url { return managed }
        return boardDisplayMetadata.request(for: target, url: url, account: account)
    }

    var boardDisplayRequests: [GitLabMergeRequest] {
        guard let account = boardDisplayAccount else { return [] }
        let filter = glab.boardFilter
        let managed = settings.mrLifecycleLedger.targets(host: account.host, username: account.username)
        let records = managed.compactMap { settings.mrLifecycleLedger.request(for: $0) }
        return records.filter { filter.includes($0.webURL) } + boardDisplayMetadata.requests(account: account).filter { request in
            filter.includes(request.webURL)
                && !managed.contains(.mergeRequest(host: account.host, username: account.username, projectID: request.projectID, iid: request.iid))
        }
    }

    func boardActivity(projectID: Int, iid: Int, url: URL, isDraft: Bool, isFinished: Bool = false) -> MRBoardActivity {
        .init(automation: settings.configuredAutomation, target: scopeTarget(projectID: projectID, iid: iid, url: url),
              isDraft: isDraft, isFinished: isFinished, grouping: settings.boardGrouping)
    }

    func boardActivityGroup(for row: MergeRequestBoardSnapshot.Row) -> MRBoardActivity.Group {
        if let entry = row.manualOrderEntry { return entry.activityGroup }
        return boardActivity(projectID: row.id.projectID, iid: row.id.iid, url: row.displayURL,
            isDraft: row.isDraft, isFinished: MergeRequestFinishedState(row.displayRequest) != nil).group
    }

    func isNewReviewAssignment(_ row: MergeRequestBoardSnapshot.Row) -> Bool {
        row.newReviewAssignedAt != nil
            || scopeTarget(projectID: row.id.projectID, iid: row.id.iid, url: row.item.url)
                .map(settings.newReviewTargets.contains) == true
    }

    func scopeTarget(projectID: Int, iid: Int, url: URL) -> MRAutomationScope.Target? {
        guard projectID > 0, iid > 0, let host = glab.resolvedHost, let username = glab.currentUsername,
              url.isGitLabMergeRequest(host: host, iid: iid) else { return nil }
        return .mergeRequest(host: host, username: username, projectID: projectID, iid: iid)
    }

    func addAutomationTarget(from address: String) async throws {
        if let host = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines))?.host,
           let owner = connections?.monitor(host: host), owner !== self {
            return try await owner.addAutomationTarget(from: address)
        }
        let result = try await resolveAutomationTarget(from: address)
        enableAutomationTarget(result.target, projectPath: result.projectPath)
        await refreshNow()
    }

    struct ReviewRemoval: Identifiable {
        let id = UUID()
        var reviews: [HiddenReview]
        let automatic: Bool
        let accountRevision: UInt64
    }

    private var reviewRemoval: ReviewRemoval?
    private var automaticReviewRemoval: ReviewRemoval?
    var undoableReviewRemovals: [ReviewRemoval] {
        return [reviewRemoval, automaticReviewRemoval].compactMap { removal in
            guard var removal, removal.accountRevision == glab.accountRevision else { return nil }
            removal.reviews = removal.reviews.filter(canRestoreHiddenReview)
            return removal.reviews.isEmpty ? nil : removal
        }
    }

    func dismissReviewRemoval(_ id: UUID) {
        if reviewRemoval?.id == id { reviewRemoval = nil }
        if automaticReviewRemoval?.id == id { automaticReviewRemoval = nil }
    }

    private func announceHiddenReviews(_ reviews: [HiddenReview], automatic: Bool) {
        let revision = glab.accountRevision
        let currentHides = reviews.compactMap { settings.hiddenReviewDetails[$0.target] }
        guard !currentHides.isEmpty else { return }
        if automatic {
            let previous = automaticReviewRemoval.flatMap { $0.accountRevision == revision ? $0.reviews : nil } ?? []
            let newTargets = Set(currentHides.map(\.target))
            automaticReviewRemoval = .init(reviews: previous.filter { !newTargets.contains($0.target) } + currentHides,
                automatic: true, accountRevision: revision)
        } else {
            reviewRemoval = .init(reviews: currentHides, automatic: false, accountRevision: revision)
        }
    }

    func undoReviewRemoval(_ removal: ReviewRemoval) {
        guard let current = undoableReviewRemovals.first(where: { $0.id == removal.id }) else { return }
        if restoreReviewedMergeRequests(current.reviews) { dismissReviewRemoval(removal.id) }
    }

    @discardableResult
    func markReviewAssignmentSeen(_ item: MergeRequestAttentionMonitor.Item) -> Bool {
        guard let target = scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url) else { return false }
        return !clearNewReviewAssignment(target) || settings.save()
    }

    @discardableResult
    private func clearNewReviewAssignment(_ target: MRAutomationScope.Target) -> Bool {
        let assignmentSeen = settings.reviewAssignments.markSeen(target)
        let candidateSeen = settings.newReviewTargets.remove(target) != nil
        return assignmentSeen || candidateSeen
    }

    func isCurrentHiddenReview(_ review: HiddenReview) -> Bool {
        guard let iid = review.target.iid,
              scopeTarget(projectID: review.target.projectID, iid: iid, url: review.url) == review.target else { return false }
        return settings.ignoredMergeRequests.contains(review.target)
            && settings.hiddenReviewDetails[review.target]?.hideID == review.hideID
    }

    func hideBoardTarget(for item: MergeRequestAttentionMonitor.Item) -> MRAutomationScope.Target? {
        guard let request = item.mergeRequest, request.isOpen, request.mergeRequestID == item.id, request.webURL == item.url,
              let target = scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url),
              glab.boardFilter.includes(item.url) else { return nil }
        return target
    }

    var hiddenOwnMergeRequests: [HiddenReview] {
        guard let account = boardDisplayAccount else { return [] }
        let filter = glab.boardFilter
        return settings.hiddenReviewDetails.values.filter {
            $0.isOwnMergeRequest == true && $0.target.account == .init(host: account.host, username: account.username)
                && filter.includes($0.url)
        }.sorted { ($0.url.gitLabProjectPath, $0.target.iid ?? 0) < ($1.url.gitLabProjectPath, $1.target.iid ?? 0) }
    }

    func canRestoreHiddenReview(_ review: HiddenReview) -> Bool {
        isCurrentHiddenReview(review) && settings.canRestoreHiddenReview(review.target)
    }

    func hiddenReviewDisplay(_ review: HiddenReview) -> (request: GitLabMergeRequest?, approvals: MergeRequestApprovalProgress?) {
        guard let account = boardDisplayAccount, review.target.host == account.host,
              review.target.username == account.username else { return (nil, nil) }
        let saved = review.request
        let cached = boardDisplayMetadata.request(for: review.target, url: review.url, account: account)
        let request = if let saved, let cached, saved.state != cached.state || saved.reviewers != cached.reviewers {
            saved
        } else {
            cached ?? saved ?? boardDisplayRequest(for: review.target, url: review.url)
        }
        return (request, request.flatMap { boardDisplayMetadata.approvalProgress(for: review.target, request: $0, account: account) })
    }

    func recordHiddenReviewDisplay(_ review: HiddenReview, request: GitLabMergeRequest, approvals: MergeRequestApprovalProgress?,
                                   accountRevision: UInt64, readStartedAt: Date) {
        guard let account = boardDisplayAccount, account.revision == accountRevision, isCurrentHiddenReview(review) else { return }
        var metadata = boardDisplayMetadata
        guard metadata.record(request, for: review.target, url: review.url, readStartedAt: readStartedAt,
                              account: account, currentAccount: account, approvalProgress: approvals) else { return }
        boardDisplayMetadata = metadata
    }

    var hiddenReviewNotifications: [HiddenReview] {
        guard let account = boardDisplayAccount else { return [] }
        let filter = glab.boardFilter
        return settings.filteredHiddenReviewDetails.values.filter {
            $0.target.account == .init(host: account.host, username: account.username) && $0.inboxNotification != nil
                && filter.includes($0.url) && settings.canRestoreHiddenReview($0.target)
        }.sorted { ($0.target.projectID, $0.target.iid ?? 0) < ($1.target.projectID, $1.target.iid ?? 0) }
    }

    @discardableResult
    func acknowledgeHiddenReviewNotifications(_ ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty, let host = glab.resolvedHost, let username = glab.currentUsername else { return false }
        return settings.acknowledgeHiddenReviewNotifications(ids, host: host, username: username)
    }

    @discardableResult
    func restoreHiddenReviewNotification(id: UUID) -> Bool {
        guard let review = hiddenReviewNotifications.first(where: { $0.inboxNotification?.id == id }) else { return false }
        return restoreReviewedMergeRequests([review])
    }

    /// Cached through observation tracking: every input (settings, ledgers, glab account) is `@Observable` state.
    var hiddenReviewAssignments: [HiddenReview] {
        hiddenReviewAssignmentsCache.value { computeHiddenReviewAssignments() }
    }

    private func computeHiddenReviewAssignments() -> [HiddenReview] {
        guard let account = boardDisplayAccount else { return [] }
        let filter = glab.boardFilter
        var hidden = settings.hiddenReviewDetails.filter {
            $0.key.account == .init(host: account.host, username: account.username)
        }
        let assigned = settings.reviewAssignments.entries(host: account.host, username: account.username)?.map(\.request) ?? []
        let retained = settings.ignoredMergeRequests.compactMap { target -> GitLabMergeRequest? in
            guard target.account == .init(host: account.host, username: account.username), hidden[target] == nil else { return nil }
            return settings.mrLifecycleLedger.request(for: target)
        }
        for request in assigned + retained where !settings.owns(request, username: account.username) {
            guard let target = scopeTarget(projectID: request.projectID, iid: request.iid, url: request.webURL),
                  hidden[target] == nil, settings.ignoredMergeRequests.contains(target) else { continue }
            hidden[target] = .init(target: target, title: request.title, url: request.webURL, request: request)
        }
        return hidden.values.filter { $0.isOwnMergeRequest != true && filter.includes($0.url) }.sorted {
            ($0.url.gitLabProjectPath, $0.target.iid ?? 0) < ($1.url.gitLabProjectPath, $1.target.iid ?? 0)
        }
    }

    @discardableResult
    func restoreReviewedMergeRequests(_ reviews: [HiddenReview]) -> Bool {
        let targets = Set(reviews.filter(canRestoreHiddenReview).map(\.target))
        guard settings.restoreHiddenReviews(targets) else { return false }
        for target in targets { clearNewReviewAssignment(target) }
        settings.save()
        resumeIncomingReviews()
        authoredMergeRequests.refreshIfNeeded()
        return true
    }

    func hasWorkInterruptedByHide(_ item: MergeRequestAttentionMonitor.Item) -> Bool {
        guard let target = hideBoardTarget(for: item), let request = item.mergeRequest else { return false }
        let work = AssistantAutomationRunner.MergeRequestWork(host: target.host, projectID: target.projectID, iid: request.iid)
        return assistantHandoffs.contains { $0.key.automationTarget == target && $0.execution?.state == .running }
            || automation.hasActiveAction(for: target)
            || authoredMergeRequests.isMerging(request) || authoredMergeRequests.conflictAutomationState(for: request) == .processing
            || authoredMergeRequests.workflow.isRunning(for: target)
            || attention.isCheckingAutomaticAction(for: target)
            || attention.confirmationStates[item.id]?.isBusy == true
            || attention.authorFeedbackCoordinator?.status(projectID: request.projectID, iid: request.iid)?.phase == .checking
            || attention.draftProofRecoveryCoordinator?.isChecking(work: work) == true
            || attention.aiOriginCoordinator.isChecking(work: work)
            || attention.currentOpenItems.first { $0.id == item.id }?.reReviewReadiness == .checking
    }

    @discardableResult
    func hideBoardMergeRequest(_ item: MergeRequestAttentionMonitor.Item, confirmedInterruption: Bool = false) -> Bool {
        guard let target = hideBoardTarget(for: item), let request = item.mergeRequest else { return false }
        guard !settings.ignoredMergeRequests.contains(target) else { return true }
        guard confirmedInterruption || !hasWorkInterruptedByHide(item) else { return false }
        let review = HiddenReview(target: target, title: request.title, url: request.webURL, request: request,
            isOwnMergeRequest: settings.owns(request, username: target.username) ? true : nil)
        guard settings.hideReviewedMergeRequest(review) else { return false }
        stopAutomationForHiddenRequests([target])
        if let saved = settings.hiddenReviewDetails[target], let approvals = item.approvalProgress {
            recordHiddenReviewDisplay(saved, request: request, approvals: approvals,
                accountRevision: glab.accountRevision, readStartedAt: .now)
        }
        if clearNewReviewAssignment(target) { settings.save() }
        announceHiddenReviews([review], automatic: false)
        return true
    }

    private func stopAutomationForHiddenRequests(_ targets: [MRAutomationScope.Target]) {
        let hidden = Set(targets)
        FollowUpVerificationStore.synchronizeRuns(settings: settings)
        let scope = currentAutomationCancellationScope
        authoredMergeRequests.cancelRuntimePreparation(outsideScope: scope)
        attention.cancelRuntimePreparation(outsideScope: scope)
        var hiddenScope = MRAutomationScope()
        hiddenScope.pauseDraftsByDefault = false
        hiddenScope.requiresAssignmentClaim = false
        for target in hidden { hiddenScope[target] = .paused }
        attention.automationConfigurationChanged(outsideScope: hiddenScope)
        attention.cancelAutomaticActionChecks(for: hidden)
        authoredMergeRequests.cancelAutomaticActionChecks(for: hidden)
        automation.cancelActions(for: hidden)
        authoredMergeRequests.workflow.cancelWork(for: hidden)
        for job in assistantHandoffs where hidden.contains(job.key.automationTarget) && job.execution?.state.isActive == true {
            cancelPolicyJob(job.id, settings)
        }
        authoredMergeRequests.workflow.synchronizeAssistantJobs()
    }

    func ignoreMergeRequestProposal(projectID: Int, iid: Int, url: URL) async {
        guard projectID > 0, iid > 0, let target = scopeTarget(projectID: projectID, iid: iid, url: url) else { return }
        let accountRevision = glab.accountRevision
        let review: HiddenReview
        do {
            async let user = glab.fetchAuthenticatedUser(host: target.host, expectedUsername: target.username)
            async let request = glab.fetchMergeRequest(projectID: projectID, iid: iid, host: target.host)
            let (currentUser, currentRequest) = try await (user, request)
            guard glab.resolvedHost == target.host, glab.currentUsername == target.username,
                  currentRequest.projectID == projectID, currentRequest.iid == iid,
                  currentRequest.webURL.isGitLabMergeRequest(host: target.host, iid: iid),
                  !settings.owns(currentRequest, userID: currentUser.id), glab.accountRevision == accountRevision else { return }
            review = .init(target: target, title: currentRequest.title, url: currentRequest.webURL, request: currentRequest)
        } catch {
            guard !(error is CancellationError), glab.accountRevision == accountRevision else { return }
            todoStore.reportActionFailure(error as? GlabError ?? .unknown(String(describing: error)))
            return
        }
        guard settings.hideReviewedMergeRequest(review) else { return }
        settings.automation.scope[target] = .paused
        settings.save()
        let work = AssistantAutomationRunner.MergeRequestWork(host: target.host, projectID: projectID, iid: iid)
        for job in assistantHandoffs where job.key.work == work && job.execution?.state.isActive == true {
            AssistantAutomationRunner.cancel(job.id, settings: settings)
        }
        for todo in visibleTodos where todo.targetType == .mergeRequest && todo.project.id == projectID
            && todo.target.iid == iid && todo.targetURL.gitLabTodoMergeRequestURL(host: target.host, iid: iid) != nil {
            guard glab.resolvedHost == target.host, glab.currentUsername == target.username,
                  glab.accountRevision == accountRevision else { return }
            await markDone(todo)
        }
    }

    struct ReviewerAssignmentConfirmation: Error {
        let request: GitLabMergeRequest
        fileprivate let target: MRAutomationScope.Target
        fileprivate let user: GitLabAuthenticatedUser
        fileprivate let accountRevision: UInt64
    }

    func addManagedMergeRequest(from address: String, projectID: Int? = nil) async throws -> GitLabMergeRequest {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { throw GlabError.notAuthenticated }
        let revision = glab.accountRevision
        let readStartedAt = Date()
        async let lookup = resolveManagedMergeRequest(from: address, projectID: projectID)
        async let identity = glab.fetchAuthenticatedUser(host: host, expectedUsername: username)
        let ((target, request), user) = try await (lookup, identity)
        try Task.checkCancellation()
        guard revision == glab.accountRevision, target.host == glab.resolvedHost,
              target.username == glab.currentUsername else { throw CancellationError() }

        if !settings.owns(request, userID: user.id) {
            guard let reviewers = request.reviewers else {
                throw GlabError.decoding("GitLab did not return the merge request reviewers")
            }
            guard reviewers.contains(where: { $0.id == user.id }) else {
                throw ReviewerAssignmentConfirmation(request: request, target: target, user: user, accountRevision: revision)
            }
        }
        try trackManuallyAddedMergeRequest(request, for: target, userID: user.id, observedAt: readStartedAt)
        return request
    }

    func assignSelfAndAddMergeRequest(_ confirmation: ReviewerAssignmentConfirmation) async throws -> GitLabMergeRequest {
        let target = confirmation.target
        let request = confirmation.request
        let authorized: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && self.glab.accountRevision == confirmation.accountRevision
                && self.glab.resolvedHost == target.host && self.glab.currentUsername == target.username
        }
        guard authorized(), reviewerEdits.insert(request.mergeRequestID).inserted else { throw CancellationError() }
        defer { reviewerEdits.remove(request.mergeRequestID) }

        let change = ReviewerChange(.add, reviewerID: confirmation.user.id, username: confirmation.user.username)
        let confirmed = try await glab.changeMergeRequestReviewers([change], of: request, host: target.host,
            username: target.username, intent: .assignSelf, shouldProceed: authorized)
        guard authorized() else { throw CancellationError() }
        try Self.requireOpenMergeRequest(confirmed)
        try trackManuallyAddedMergeRequest(confirmed, for: target, userID: confirmation.user.id,
                                           joinedReview: true, observedAt: .now)
        return confirmed
    }

    func addProposedMergeRequest(from address: String) async throws {
        let (target, request) = try await resolveManagedMergeRequest(from: address, projectID: nil)
        try Task.checkCancellation()
        enableAutomationTarget(target, projectPath: request.webURL.gitLabProjectPath)
        await refreshNow()
    }

    private func trackManuallyAddedMergeRequest(_ request: GitLabMergeRequest, for target: MRAutomationScope.Target,
                                                userID: Int, joinedReview: Bool = false, observedAt: Date) throws {
        guard settings.mrLifecycleLedger.accepts(request, for: target, observedAt: observedAt) else {
            throw CancellationError()
        }
        // The exact GitLab read supplies board evidence without waiting for the next inbox poll.
        if !settings.owns(request, userID: userID) {
            settings.reviewAssignments.recordConfirmedAssignment(request, for: target, reviewerID: userID,
                                                                  joinedReview: joinedReview, at: observedAt)
        }
        settings.mrLifecycleLedger.record(request, for: target, now: observedAt)
        enableAutomationTarget(target, projectPath: request.webURL.gitLabProjectPath)
        resumeIncomingReviews()
    }

    private func resolveManagedMergeRequest(from address: String, projectID: Int?) async throws
        -> (MRAutomationScope.Target, GitLabMergeRequest) {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = raw.hasPrefix(provider.numberPrefix) ? String(raw.dropFirst()) : raw
        let target: MRAutomationScope.Target
        let request: GitLabMergeRequest
        if let iid = Int(number), iid > 0, let projectID,
           let host = glab.resolvedHost, let username = glab.currentUsername {
            let revision = glab.accountRevision
            request = try await glab.fetchMergeRequest(projectID: projectID, iid: iid, host: host)
            guard glab.boardFilter.includes(request.webURL), request.projectID == projectID, request.iid == iid,
                  request.webURL.isGitLabMergeRequest(host: host, iid: iid),
                  glab.resolvedHost == host, glab.currentUsername == username,
                  glab.accountRevision == revision else { throw CancellationError() }
            try Self.requireOpenMergeRequest(request)
            target = .mergeRequest(host: host, username: username, projectID: projectID, iid: iid)
        } else {
            let result = try await resolveAutomationTarget(from: raw)
            guard let resolved = result.request else { throw GlabError.decoding("Enter a merge request URL, or a number and repository") }
            request = resolved
            target = result.target
        }
        return (target, request)
    }

    private func enableAutomationTarget(_ target: MRAutomationScope.Target, projectPath: String) {
        incomingReviewFilter.releaseForManualAdd(target)
        settings.ignoredMergeRequests.remove(target)
        settings.mrLifecycleLedger.restore(target)
        settings.automation.scope[target] = .active
        settings.automation.scope.rememberRepository(projectPath, for: target)
        settings.save()
    }

    private func resolveAutomationTarget(from address: String) async throws -> (target: MRAutomationScope.Target, projectPath: String, request: GitLabMergeRequest?) {
        let wrongHost = CodeHostError.decoding("Use a URL on the connected host")
        guard let host = glab.resolvedHost, let username = glab.currentUsername,
              let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let expected = URLComponents(string: "https://\(host)"),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme, ["https", "http"].contains(scheme),
              parts.host?.lowercased() == expected.host?.lowercased(), parts.user == nil, parts.password == nil
        else { throw wrongHost }
        let defaultPort = scheme == "https" ? 443 : 80
        let expectedPort = expected.port ?? defaultPort
        let port = parts.port ?? defaultPort
        guard port == expectedPort else { throw wrongHost }
        guard glab.boardFilter.includes(url) else { throw CodeHostError.decoding("Repository outside the selected board sources") }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let components: [String]
        if glab.provider == .gitHub {
            guard scheme == "https" else { throw wrongHost }
            if let pull = url.gitHubPullRequestInput {
                components = [pull.repository, String(pull.number)]
            } else if CodeHost.isGitHubRepository(path) {
                components = [path]
            } else { throw GlabError.decoding("Invalid GitHub repository or pull request URL") }
        } else {
            components = path.components(separatedBy: "/-/merge_requests/")
        }
        let projectPath = components[0]
        guard (components.count == 1 || components.count == 2), projectPath.contains("/"),
              !projectPath.contains("/-/"), !projectPath.hasSuffix(".git") else {
            throw GlabError.decoding("Enter a GitLab repository or merge request URL")
        }
        let revision = glab.accountRevision
        let projectID = try await glab.resolveAutomationProject(path: projectPath, host: host)
        var iid: Int? = nil
        var verified: GitLabMergeRequest?
        if components.count == 2 {
            guard let number = Int(components[1]), number > 0 else {
                throw GlabError.decoding("Invalid merge request URL")
            }
            let request = try await glab.fetchMergeRequest(projectID: projectID, iid: number, host: host)
            guard request.projectID == projectID, request.iid == number,
                  request.webURL.isGitLabMergeRequest(host: host, iid: number) else {
                throw CodeHostError.decoding("The service returned a different request")
            }
            iid = number
            verified = request
        }
        guard glab.resolvedHost == host, glab.currentUsername == username,
              glab.accountRevision == revision else { throw CancellationError() }
        if let verified { try Self.requireOpenMergeRequest(verified) }
        let target = iid.map { MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: projectID, iid: $0) }
            ?? .repository(host: host, username: username, projectID: projectID)
        return (target, projectPath, verified)
    }

    private static func requireOpenMergeRequest(_ request: GitLabMergeRequest) throws {
        if let finished = MergeRequestFinishedState(request) { throw finished }
        guard request.isOpen else { throw GlabError.decoding("The merge request is no longer open") }
    }

    var attentionItems: [MergeRequestAttentionMonitor.ItemPresentation] { boardProjector?.attentionItems ?? [] }

    var assistantHandoffs: [AssistantAutomationRunner.Handoff] {
        assistantHandoffsCache.value {
            _ = glab.accountRevision
            guard let host = glab.resolvedHost, let username = glab.currentUsername else { return [] }
            let filter = glab.boardFilter
            return settings.assistantHandoffs.filter {
                settings.handoffMatchesAccount($0, host: host, username: username) && filter.includes($0.mergeRequestURL)
            }
        }
    }

    func automaticConflictIsProcessing(for request: GitLabMergeRequest) -> Bool {
        guard selectedAssistantReady || checkingSelectedAssistant,
              let state = authoredMergeRequests.conflictAutomationState(for: request) else { return false }
        return state == .available || state == .processing
    }

    /// Shared semantic projection for the menu indicator and native notifications.
    private var pendingUserAttention: ConfirmedAttentionSnapshot.Input {
        boardProjector?.pendingUserAttention ?? .init(account: nil)
    }

    var hasUnseenTodos: Bool {
        guard !currentAccountTodos.isEmpty else { return false }
        guard let lastOpened = settings.lastMenuOpenedAt else { return false }
        return currentAccountTodos.contains { $0.createdAt > lastOpened }
    }

    // MARK: - Lifecycle

    /// Until the CLI confirms a numeric account, a managed session has no source
    /// selection. A transient failure can retry sign-in, never board work.
    private var shouldRetryStartup: Bool {
        settings.onboardingCompleted && glab.usesBoardSources && glab.boardAccount == nil
            && lastError?.isTransientReadFailure == true
    }

    func start() {
        guard sessionEnabled, !glab.boardFilter.isEmpty else { return }
        Task { await refreshNow() }
        restartTimer()
    }

    func restartTimer() {
        let hasSources = !glab.boardFilter.isEmpty
        guard sessionEnabled, hasSources || shouldRetryStartup else { return }
        if hasSources {
            incomingReviewFilter.resume()
            automaticRetryRuntimeStarted = true
            wakeAutomaticRetries()
        }
        timer?.invalidate()
        let interval = settings.refreshInterval.seconds
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshNow()
            }
        }
        if wakeObserver == nil, ApplicationLaunchMode.resolve(environment: ProcessInfo.processInfo.environment) == .application {
            if hasSources { assistantLimitRecovery.start() }
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                object: NSWorkspace.shared, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.refreshAfterSystemWake() }
            }
        }
    }

    func stopTimer() {
        stopAutomaticRetries()
        decisionChecks.values.forEach { $0.cancel() }
        checkDecisionsAgain.removeAll()
        waitingForChecks.removeAll()
        assistantLimitRecovery.stop()
        timer?.invalidate()
        timer = nil
        refreshAfterLoad = false
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    func refreshAfterSystemWake() async {
        guard timer != nil else { return }
        await refreshAfterChange()
    }

    func setKeepMacAwakeDuringAgentTasks(_ enabled: Bool) {
        guard settings.keepMacAwakeDuringAgentTasks != enabled else { return }
        settings.keepMacAwakeDuringAgentTasks = enabled
        settings.save()
        AssistantPowerActivity.configure(enabled: enabled)
    }

    func markMenuOpened() {
        settings.lastMenuOpenedAt = Date()
        settings.save()
    }

    // MARK: - Commands

    func recheckGitHubOrganizationAccess() async {
        guard sessionEnabled, let block = glab.gitHubOrganizationAccessBlock,
              !isRecheckingGitHubOrganizationAccess else { return }
        isRecheckingGitHubOrganizationAccess = true
        defer { isRecheckingGitHubOrganizationAccess = false }
        let revision = glab.accountRevision
        do {
            try await GitHubProvider(service: glab).checkBoardOrganizationAccess(host: block.host, force: true)
        } catch { return }
        guard sessionEnabled, revision == glab.accountRevision else { return }
        await refreshAfterChange()
    }

    /// A visible user request may join a background read. Its intent remains until the
    /// existing catalog children settle; it never changes their fetch or action policy.
    func refreshManually() async {
        guard sessionEnabled else { return }
        if glab.boardFilter.isEmpty {
            if awaitingSignIn { await checkConnection(onlyIfPending: true) }
            return
        }
        markBoardIssueRefresh()
        await refreshProgress.perform(scope: .global, accountRevision: glab.accountRevision,
            currentAccountRevision: { self.glab.accountRevision },
            isRefreshing: { self.isLoading || self.attention.isLoading || self.authoredMergeRequests.isLoading },
            refresh: { await self.refreshNow() })
    }

    func refreshFromGitLab(for id: MergeRequestAttentionMonitor.Item.ID) async {
        issueDetailsRefreshes += 1
        defer { issueDetailsRefreshes -= 1 }
        let host = glab.resolvedHost, username = glab.currentUsername, revision = glab.accountRevision
        await refreshProgress.perform(scope: .mergeRequest(id), accountRevision: glab.accountRevision,
            currentAccountRevision: { self.glab.accountRevision },
            isRefreshing: { self.isLoading || self.attention.isLoading || self.authoredMergeRequests.isLoading },
            refresh: { await self.forceRefreshFromGitLab() })
        if let host, let username, revision == glab.accountRevision {
            enqueueIssueMetadataRefresh(projectID: id.projectID, iid: id.iid, host: host, username: username)
        }
    }

    func refreshFeedbackDecisions(for target: MRAutomationScope.Target, revision: UInt64) async {
        guard let iid = target.iid else { return }
        let id = MergeRequestAttentionMonitor.Item.ID(projectID: target.projectID, iid: iid)
        await refreshProgress.perform(scope: .mergeRequest(id), accountRevision: revision,
            currentAccountRevision: { self.glab.accountRevision }, isRefreshing: { false },
            refresh: { await self.attention.refreshFeedbackDecision(id, target: target, revision: revision) })
    }

    /// The current read may predate a completed action. Coalesce changes into one
    /// follow-up pass while ordinary timer ticks keep joining the current read.
    private func refreshAfterChange() async {
        guard !Task.isCancelled else { return }
        if isLoading { refreshAfterLoad = true; return }
        await refreshNow()
    }

    func refreshNow() async {
        if timer != nil, shouldRetryStartup {
            guard !Task.isCancelled else { return }
            await checkConnection(onlyIfPending: true)
            return
        }
        repeat {
            guard sessionEnabled, !glab.boardFilter.isEmpty, !Task.isCancelled, todoStore.beginRefresh() else { return }
            refreshAfterLoad = false
            await refreshInbox()
        } while refreshAfterLoad
    }

    private func refreshInbox() async {
        authenticatedInboxRefresh = nil
        refreshAssistantRelay()
        defer {
            todoStore.finishRefresh()
            attention.reclaimRunsWhenBoardIsReady()
            wakeAutomaticRetries()
            boardAttentionPresenter.updateAttention(pendingUserAttention)
            scheduleUserAttentionNotifications()
        }

        // A launch-time probe can fail while offline. Fetching to-dos alone
        // cannot restore the account required by the MR monitors.
        if glab.currentUsername == nil || lastError == .notAuthenticated {
            if await recheckIntegration() != nil { return }
        }
        guard !Task.isCancelled else { return }
        let authenticatedUser = try? await glab.refreshAuthenticatedAccount()
        guard !glab.boardFilter.isEmpty else { return }
        if authenticatedUser != nil { await restorePrivateComments() }
        guard sessionEnabled else { return }
        let account = glab.evidenceAccountContext
        guard !Task.isCancelled else { return }
        authoredMergeRequests.refreshIfNeeded()
        guard let fetched = await todoStore.fetch() else { return }
        let host = fetched.host
        let username = fetched.username
        switch fetched.result {
        case .success(let inbox):
            let fetchedFiltered = inbox.todos
            let fetchedIDs = Set(fetchedFiltered.map(\.id))
            glab.resolveHostFromTodos(fetchedFiltered)
            settings.rememberConnection(glab)
            todoStore.bindAccount(host: host, username: username, revision: fetched.revision)

            if let failedAutomationTodoID, !fetchedIDs.contains(failedAutomationTodoID) {
                self.failedAutomationTodoID = nil
            }

            let authenticated = authenticatedUser != nil && account.binds(to: glab.evidenceAccountContext, policy: .accountSession)
            if authenticated, let host, let username {
                automation.prune(fetchedIDs: fetchedIDs.union(inbox.excludedIDs), host: host, username: username, settings: settings)
            }

            if provider == .gitLab, settings.lastSeenTodoIDs != fetchedIDs { settings.lastSeenTodoIDs = fetchedIDs }

            if authenticated, let host, let username {
                incomingReviewFilter.observeInbox(fetchedFiltered, host: host, username: username,
                    excluding: existingReviewTargets(host: host, username: username))
            }
            todoStore.accept(fetchedFiltered)
            if authenticated { authenticatedInboxRefresh = lastRefresh }
            // Accept the read before yielding, so an acknowledgement during persistence stays removed.
            await settings.saveAfterRefresh()
            guard !Task.isCancelled, sessionEnabled, glab.accountRevision == fetched.revision,
                  glab.currentUsername == username, username == nil || glab.resolvedHost == host else { return }
            if authenticated { wakeDeferredDecisions() }
            if let host, let username {
                if settings.onboardingCompleted {
                    attention.refresh(host: host, username: username, todos: currentAccountTodos)
                }
                if authenticated {
                    await routeMRTodos(host: host, username: username)
                    await acknowledgeHandledTodos(host: host, username: username)
                }
            }

        case .failure(let err):
            Log.monitor.error("Refresh failed: \(String(describing: err), privacy: .private)")
            lastError = err
            if settings.onboardingCompleted, let host, let username {
                attention.refresh(host: host, username: username, todos: currentAccountTodos)
            }
            // A transient read failure retains the last account-bound inbox.
        }
    }

    /// Reuse normal polling and its action fences. A forced read never resets proofs or retry receipts.
    func forceRefreshFromGitLab() async {
        await refreshAfterChange()
        if !isLoading, lastError != nil {
            authoredMergeRequests.refreshIfNeeded()
            if let host = glab.resolvedHost, let username = glab.currentUsername, settings.onboardingCompleted {
                attention.refresh(host: host, username: username, todos: currentAccountTodos)
            }
        }
    }

    var currentPipelineEvidence: [GitLabMergeRequest] {
        guard authoredMergeRequests.hasSyncedCurrentCatalog,
              let host = glab.resolvedHost, let username = glab.currentUsername else { return [] }
        return authoredMergeRequests.requests.map(\.request).filter {
            settings.owns($0, username: username) && $0.webURL.isGitLabMergeRequest(host: host, iid: $0.iid)
        }
    }

    var currentPipelineEvidenceDate: Date? {
        authoredMergeRequests.hasSyncedCurrentCatalog ? authoredMergeRequests.catalogReadStartedAt : nil
    }

    func currentRequest(for job: AssistantAutomationRunner.Handoff) -> GitLabMergeRequest? {
        guard glab.resolvedHost == job.key.work.host, glab.currentUsername == job.key.username else { return nil }
        let catalog = (attention.currentOpenItems + attention.currentItems).first {
            $0.id.projectID == job.key.work.projectID && $0.id.iid == job.key.work.iid
        }?.mergeRequest
        let details = currentPipelineEvidence.first { $0.projectID == job.key.work.projectID && $0.iid == job.key.work.iid }
        return PipelineJobReconciliation.matchingDetails(catalog ?? details, details: details,
            checkedAt: currentPipelineEvidenceDate, job: job) ?? catalog
    }

    func automationAction(for todo: Todo) -> TodoAutomationService.ActionState? {
        guard let host = glab.resolvedHost, let username = glab.currentUsername, inboxHost == host else { return nil }
        return automation.actionState(
            for: todo, host: host, username: username, settings: settings, available: availableAssistants
        )
    }

    func attentionFeedbackAction(for item: MergeRequestAttentionMonitor.Item) -> TodoAutomationService.ActionState? {
        feedbackLaunches.action(for: item)
    }

    func runAttentionFeedback(for item: MergeRequestAttentionMonitor.Item, manual: Bool = true) async {
        await feedbackLaunches.runAttentionFeedback(for: item, manual: manual)
    }

    func handleFeedbackManually(for item: MergeRequestAttentionMonitor.Item) async {
        if let status = item.verifiedFeedback.assessment, !status.followUpNoteIDs.isEmpty, let request = item.authoredRequest {
            await runVerifiedAuthorFeedback(request: request, noteIDs: status.followUpNoteIDs, fingerprint: status.fingerprint)
        } else {
            await runAttentionFeedback(for: item)
        }
    }

    func runVerifiedAuthorFeedback(request: GitLabMergeRequest, noteIDs: Set<Int>, fingerprint: String,
                                  residual: AuthorFeedbackResidual? = nil, manual: Bool = true) async {
        await feedbackLaunches.runVerifiedAuthorFeedback(request: request, noteIDs: noteIDs,
            fingerprint: fingerprint, residual: residual, manual: manual)
    }

    func isCheckingDecision(_ record: BusinessDecisionRecord) -> Bool {
        feedbackLaunches.isChecking(record)
    }

    func retryBusinessDecision(_ record: BusinessDecisionRecord) throws {
        try feedbackLaunches.retryDeferredDecision(record)
        wakeDeferredDecisions()
    }

    func removeBusinessDecision(_ record: BusinessDecisionRecord) throws {
        try feedbackLaunches.removeDecision(record)
        wakeDeferredDecisions()
    }

    func requestBusinessOptions(for record: BusinessDecisionRecord) async throws -> BusinessDecisionRecord {
        try await feedbackLaunches.requestOptions(for: record, verify: businessDecisionVerifier)
    }

    func submitBusinessDecision(_ record: BusinessDecisionRecord, selection: BusinessDecision.Selection,
                                confirmation: BusinessDecisionSubmission.Confirmation? = nil) throws {
        let target = try BusinessDecisionSubmission(record, settings: settings, glab: glab).target
        let activity = agentActivity(for: target)
        if let id = activity.id, confirmation?.activity.id != id {
            throw BusinessDecisionSubmission.Activity(id: id)
        }
        try feedbackLaunches.saveDecision(record, selection: selection)
        if confirmation?.restart == true, activity.id != nil {
            let restart = UUID()
            restartingDecisionChecks[restart] = target
            let key = record.key
            let replacement = restartAgentActivity(activity, for: target) { [self] in
                sessionEnabled && settings.agentContextKey(for: target) == key && glab.boardFilter.includes(record.evidence.request.url)
            }
            Task { [weak self] in
                let result = await replacement.value
                guard let self else { return }
                restartingDecisionChecks[restart] = nil
                if result == .restartFailed, settings.agentContextKey(for: target) == key, assistantJobActionError == nil {
                    assistantJobActionError = String(localized: .BusinessDecisions.decisionRestartFailed)
                }
                wakeDeferredDecisions()
            }
        }
        wakeDeferredDecisions()
    }

    private func hasDecisionActivity(for target: MRAutomationScope.Target) -> Bool {
        guard let id = target.mergeRequestID else { return false }
        return restartingDecisionChecks.values.contains(target)
            || settings.agentContextVerifications.isRunning(for: target)
            || !attention.agentContextVerificationIDs(for: target).isEmpty
            || attention.authorFeedbackCoordinator?.status(projectID: id.projectID, iid: id.iid)?.phase == .checking
            || attention.confirmationStates[id]?.isBusy == true
            || draftRegeneration.isSaving(id)
            || authoredMergeRequests.hasActiveAction(for: target)
            || automation.hasActiveAction(for: target)
    }

    /// Preflights and read-only checks have no jobFinished callback. Watch just
    /// the work blocking this answer, including a verifier draining on restart.
    private func canCheckDecision(_ submission: BusinessDecisionSubmission) -> Bool {
        let target = submission.target
        func busy() -> Bool {
            feedbackLaunches.isPreparing(submission.record.key) || hasDecisionActivity(for: target)
        }
        guard busy() else { return true }
        guard waitingForChecks.insert(target).inserted else { return false }
        _ = withObservationTracking { busy() } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.waitingForChecks.remove(target) != nil else { return }
                self.wakeDeferredDecisions()
            }
        }
        return false
    }

    /// One wakeup per MR, even if a refresh, a new answer and worker completion
    /// arrive together. Other MRs may use the remaining assistant slots.
    private func wakeDeferredDecisions() {
        guard sessionEnabled, !glab.boardFilter.isEmpty else { return }
        var seen = Set<MRAgentContextStore.Key>()
        for record in feedbackLaunches.waitingDecisions where seen.insert(record.key).inserted {
            let key = record.key
            if decisionChecks[key] != nil {
                checkDecisionsAgain.insert(key)
                continue
            }
            decisionChecks[key] = Task { [weak self] in
                guard let self else { return }
                defer { decisionChecks[key] = nil }
                repeat {
                    checkDecisionsAgain.remove(key)
                    await feedbackLaunches.resumeDeferredDecisions(on: key, verify: businessDecisionVerifier, whenReady: canCheckDecision)
                } while checkDecisionsAgain.contains(key) && !Task.isCancelled && sessionEnabled
            }
        }
    }

    private func acknowledgeHandledTodos(host: String, username: String) async {
        guard settings.automaticWritesAllowed else { return }
        let revision = glab.accountRevision
        var handled = Set(assistantHandoffs.flatMap(\.deliveredFeedbackTodos))
        handled.formUnion(settings.pendingTodoAcknowledgements.lazy
            .filter { $0.accountUserID == nil && $0.host == host && $0.username == username }.map(\.todo))
        for todo in visibleTodos where handled.contains(todo.feedbackIdentity) {
            if todo.targetType == .mergeRequest,
               !settings.routedMRTodoReceipts.contains(where: { $0.target.account == .init(host: host, username: username) && $0.event == todo.feedbackIdentity }),
               !settings.pendingTodoAcknowledgements.contains(where: { $0.accountUserID == nil && $0.host == host && $0.username == username && $0.todo == todo.feedbackIdentity }) { continue }
            guard settings.automaticWritesAllowed, glab.resolvedHost == host,
                  glab.currentUsername == username, glab.accountRevision == revision,
                  inboxHost == host else { return }
            await todoStore.markDone(todo, automatically: true)
        }
    }

    func runAutomationManually(for todo: Todo) async {
        guard case .ready = automationAction(for: todo),
              let host = glab.resolvedHost, let username = glab.currentUsername,
              let event = TodoAutomationEvent(todo: todo, username: username) else { return }
        await runAutomation(todo, event: event, host: host, username: username, manual: true)
    }

    private func runAutomation(
        _ todo: Todo, event: TodoAutomationEvent, host: String, username: String, manual: Bool
    ) async {
        let revision = glab.accountRevision
        @MainActor func isPending() -> Bool {
            glab.resolvedHost == host && glab.currentUsername == username && inboxHost == host
                && glab.accountRevision == revision && (manual || settings.automaticWritesAllowed)
                && todoStore.isPending(todo)
        }

        guard isPending() else { return }
        do {
            let shouldAcknowledge = try await automation.prepareToAcknowledge(
                todo, event: event, host: host, username: username,
                settings: settings, glab: glab, manual: manual, isPending: isPending
            )
            if failedAutomationTodoID == todo.id,
               settings.automationReceipts.contains(.init(host: host, username: username, todoID: todo.id)) {
                failedAutomationTodoID = nil
            }
            if shouldAcknowledge, isPending() { await todoStore.markDone(todo, automatically: !manual) }
        } catch {
            if isPending() { failedAutomationTodoID = todo.id }
            Log.monitor.error("Automation failed for todo \(todo.id, privacy: .public): \(String(describing: error), privacy: .private)")
        }
    }

    var hasActiveWorkForUpdate: Bool {
        AssistantAutomationRunner.hasActiveJobs || automation.hasActiveActions || draftRegeneration.hasActiveWork
            || authoredMergeRequests.workflow.hasActiveWork || attention.confirmationStates.values.contains(where: \.isBusy)
    }

    func prepareForTermination() {
        incomingReviewFilter.stop()
        stopTimer()
        attention.automationConfigurationChanged()
        automation.cancelRunningScripts()
        AssistantAutomationRunner.prepareForTermination(settings: settings)
        FollowUpVerificationStore.synchronizeRuns(settings: settings)
    }

    func automationConfigurationChanged(previous: AutomationSettings) {
        let current = settings.automation
        guard previous != current else { return }
        if previous.selectedAssistant != current.selectedAssistant
            || previous.isGloballySuspended != current.isGloballySuspended
            || previous.codexVerificationModel != current.codexVerificationModel
            || previous.claudeVerificationModel != current.claudeVerificationModel
            || previous.openCodeModel != current.openCodeModel
            || previous.verificationThinking != current.verificationThinking {
            incomingReviewFilter.configurationChanged()
        }
        if settings.boardOrderingMethod == .automatic {
            boardPolicyOrder.policyChanged(from: previous.ignoringGlobalSuspension, to: current.ignoringGlobalSuspension,
                grouping: settings.boardGrouping)
        }
        boardSnapshotCache.invalidate()
        var previousWithCurrentReviewStart = previous
        previousWithCurrentReviewStart.requireReviewStartConfirmation = current.requireReviewStartConfirmation
        if previousWithCurrentReviewStart == current {
            // This setting controls admission of new work, so an already launched job keeps its policy.
            if !current.requireReviewStartConfirmation, current.hasEnabledAutomation,
               let host = glab.resolvedHost, let username = glab.currentUsername {
                Task { await self.routeMRTodos(host: host, username: username) }
            }
            return
        }
        let scopeOnly = previous.preservingScope(from: current) == current
        let host = glab.resolvedHost ?? "", username = glab.currentUsername ?? ""
        let targets = Set(previous.scope.individualTargets(host: host, username: username)
            + current.scope.individualTargets(host: host, username: username)
            + previous.scope.repositoryOverrides(host: host, username: username)
            + current.scope.repositoryOverrides(host: host, username: username))
        let executionChanged = previous.scope.mode != current.scope.mode
            || previous.isGloballySuspended != current.isGloballySuspended
            || previous.scope.pauseDraftsByDefault != current.scope.pauseDraftsByDefault
            || targets.contains { target in
                previous.scope.resolve(target).active != current.scope.resolve(target).active
                    || previous.scope.resolve(target, isDraft: true).active != current.scope.resolve(target, isDraft: true).active
            }
        let cancellationScope = currentAutomationCancellationScope
        authoredMergeRequests.cancelRuntimePreparation(outsideScope: cancellationScope)
        attention.cancelRuntimePreparation(outsideScope: cancellationScope)
        // Revoke the helper's persisted permission before stopping an in-flight worker.
        FollowUpVerificationStore.synchronizeRuns(settings: settings)
        automation.cancelRunningScripts(outsideScope: scopeOnly ? cancellationScope : nil)
        for handoff in settings.assistantHandoffs where handoff.execution?.state.isActive == true {
            if connections != nil, handoff.key.work.host != host { continue }
            if scopeOnly {
                let target = handoff.key.automationTarget
                guard handoff.manual != true, !cancellationScope.resolve(target).active else { continue }
            }
            cancelPolicyJob(handoff.id, settings)
        }
        attention.automationConfigurationChanged(outsideScope: scopeOnly ? cancellationScope : nil)
        mergeRequestIssues?.cancelAssessments()
        refreshRuntimeAssistantAvailability(force: previous.selectedAssistant != current.selectedAssistant)
        authoredMergeRequests.automationConfigurationChanged(outsideScope: scopeOnly ? cancellationScope : nil)
        authoredMergeRequests.workflow.synchronizeAssistantJobs()
        wakeAutomaticRetries()
        if let host = glab.resolvedHost, let username = glab.currentUsername {
            attention.refresh(host: host, username: username, todos: visibleTodos)
            if current.hasEnabledAutomation && (!scopeOnly || executionChanged) {
                Task { await self.routeMRTodos(host: host, username: username) }
            }
        }
    }

    private var currentAutomationCancellationScope: MRAutomationScope {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return settings.automation.scope }
        let targets = settings.mrLifecycleLedger.targets(host: host, username: username)
        let latest = targets.compactMap { settings.mrLifecycleLedger.request(for: $0) }
        let fallback = attention.currentOpenItems.compactMap(\.mergeRequest).filter { request in
            !targets.contains(.mergeRequest(host: host, username: username, projectID: request.projectID, iid: request.iid))
        }
        return settings.automation.scope.cancellationScope(for: latest + fallback,
            host: host, username: username)
    }

    var hiddenBoardTargets: Set<MRAutomationScope.Target> {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return settings.ignoredMergeRequests }
        let filter = settings.reviewAssignments.incomingReviewFilter
        let suppressed = filter.entries.keys.filter { $0.host == host && $0.username == username && filter.suppresses($0) }
        return settings.ignoredMergeRequests.union(suppressed).union(settings.mrLifecycleLedger.targets(host: host, username: username)
            .filter { target in
                let state = settings.mrLifecycleLedger.request(for: target)?.state
                return state == .merged || state == .closed
            })
    }

    func confirmAssignedOwnership(of expected: GitLabMergeRequest, refresh: MRActionRefresh = .beforeReturning) async -> Bool {
        guard let target = scopeTarget(projectID: expected.projectID, iid: expected.iid, url: expected.webURL),
              let iid = target.iid else { return false }
        let revision = glab.accountRevision
        guard let user = try? await glab.fetchAuthenticatedUser(host: target.host, expectedUsername: target.username),
              let live = try? await glab.fetchMergeRequest(projectID: target.projectID, iid: iid, host: target.host),
              !Task.isCancelled, glab.accountRevision == revision, glab.resolvedHost == target.host,
              glab.currentUsername == target.username, live.webURL == expected.webURL,
              live.author.id != user.id, settings.owns(live, userID: user.id),
              settings.confirmAssignedOwnership(live, target: target) else { return false }
        cancelReviewJobsAfterAssignmentChange(for: target)
        boardAttentionPresenter.updateAttention(pendingUserAttention)
        await refresh.perform { [weak self] in
            guard let self, self.glab.accountRevision == revision else { return }
            self.authoredMergeRequests.refreshIfNeeded()
            let settings = self.settings
            if settings.automaticWritesAllowed, !settings.ignoredMergeRequests.contains(target),
               settings.effectiveAutomationScope.permits(live, host: target.host, username: target.username),
               AuthorFeedbackCoordinator.permitsBackgroundCheck(for: live, configuration: settings.automation,
                   host: target.host, username: target.username, mergeOptedIn: settings.autoMergePreference(for: target) == .on) {
                await self.refreshFeedbackDecisions(for: target, revision: revision)
            }
            await self.routeMRTodos(host: target.host, username: target.username)
        }
        return true
    }

    func setTreatAssignedMergeRequestsAsOwn(_ enabled: Bool) {
        guard settings.treatAssignedMergeRequestsAsOwn != enabled else { return }
        settings.treatAssignedMergeRequestsAsOwn = enabled
        settings.save()
        if !enabled { cancelAuthorJobsAfterAssignmentChange() }
        FollowUpVerificationStore.synchronizeRuns(settings: settings)
        for service in boardServices { Task { await service.forceRefreshFromGitLab() } }
    }

    private func cancelAuthorJobsAfterAssignmentChange(for target: MRAutomationScope.Target? = nil) {
        let active = settings.assistantHandoffs.filter { job in
            job.execution?.state.isActive == true && job.execution?.cancellationOrigin == nil
                && (target == nil ? job.dependsOnAssignment : job.requiresAuthorOwnership)
                && (target == nil || job.key.automationTarget == target)
        }
        guard !active.isEmpty else { return }
        for job in active { cancelPolicyJob(job.id, settings) }
        FollowUpVerificationStore.synchronizeRuns(settings: settings)
    }

    private func cancelReviewJobsAfterAssignmentChange(for target: MRAutomationScope.Target) {
        let active = settings.assistantHandoffs.filter { job in
            job.key.automationTarget == target && (job.workflow == .review || job.reviewModel != nil)
                && job.execution?.state.isActive == true && job.execution?.cancellationOrigin == nil
        }
        for job in active { cancelPolicyJob(job.id, settings) }
    }

    private func recordOwnedLifecycleObservations(_ requests: [GitLabMergeRequest], observedAt: Date) async {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return }
        for request in requests where settings.owns(request, username: username) {
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: request.projectID, iid: request.iid)
            guard !settings.ignoredMergeRequests.contains(target) else { continue }
            if request.isOpen, settings.mrLifecycleLedger.accepts(request, for: target, observedAt: observedAt) {
                cancelReviewJobsAfterAssignmentChange(for: target)
            }
            settings.mrLifecycleLedger.record(request, for: target, now: observedAt,
                autoRemoveFinished: true)
            mergeRequestIssues?.observe(request, target: target, revision: glab.accountRevision, at: observedAt)
        }
        deliverLifecycleTransitions(saveWithRefresh: true)
        cancelIneligibleDraftAutomation()
        await settings.saveAfterRefresh()
    }

    private func deliverLifecycleTransitions(saveWithRefresh: Bool = false) {
        guard let host = glab.resolvedHost, let username = glab.currentUsername,
              settings.mrLifecycleLedger.hasTransitions(host: host, username: username) else { return }
        let events = settings.mrLifecycleLedger.takeTransitions(host: host, username: username)
        for event in events where glab.boardFilter.includes(event.url) {
            guard let kind = AutoHandledEventBannerCenter.Kind(rawValue: event.kind.rawValue) else { continue }
            autoHandledEventBanners.receiveLifecycle(id: event.id, target: event.target, kind: kind,
                projectPath: event.url.gitLabProjectPath, enabled: settings.autoHandledEventBannersEnabled)
        }
        if !saveWithRefresh { settings.save() }
    }

    func canAcknowledgeFinishedMergeRequest(_ item: MergeRequestAttentionMonitor.Item) -> Bool {
        guard let target = scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url),
              let current = settings.mrLifecycleLedger.request(for: target), current.webURL == item.url,
              current.state == item.mergeRequest?.state,
              settings.mrLifecycleLedger.completionID(for: target) == item.lifecycleCompletionID,
              current.state == .merged || current.state == .closed else { return false }
        return !settings.mrLifecycleLedger.isSuppressed(target)
    }

    @discardableResult
    func acknowledgeFinishedMergeRequest(_ item: MergeRequestAttentionMonitor.Item) -> Bool {
        guard canAcknowledgeFinishedMergeRequest(item),
              let target = scopeTarget(projectID: item.id.projectID, iid: item.id.iid, url: item.url) else { return false }
        settings.mrLifecycleLedger.acknowledgeFinished(target)
        let saved = settings.save()
        boardAttentionPresenter.updateAttention(pendingUserAttention)
        return saved
    }

    @discardableResult
    func applySettings() -> Bool {
        if let host = glab.resolvedHost, let username = glab.currentUsername {
            settings.mrLifecycleLedger.prepareFinishedRemoval(host: host, username: username)
        }
        let saved = settings.save()
        boardAttentionPresenter.updateAttention(pendingUserAttention)
        return saved
    }

    var lifecycleCompletions: [MergeRequestLifecycleLedger.CompletionReceipt] {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return [] }
        let filter = glab.boardFilter
        return settings.mrLifecycleLedger.unreadCompletions(host: host, username: username,
            showMerged: true, showClosed: true).filter { filter.includes($0.url) }
    }

    @discardableResult
    func acknowledgeLifecycleCompletion(id: UUID) -> Bool {
        guard let host = glab.resolvedHost, let username = glab.currentUsername,
              lifecycleCompletions.contains(where: { $0.id == id }),
              settings.acknowledgeLifecycleCompletion(id: id, host: host, username: username) else { return false }
        boardAttentionPresenter.updateAttention(pendingUserAttention)
        return true
    }

    func boardOrderingEntries(_ board: MergeRequestBoardSnapshot) -> [BoardPolicyOrder.Entry] {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return [] }
        return [board.own, board.reviewed].flatMap { rows in
            rows.filter { $0.item.mergeRequest?.state == .opened }.enumerated().compactMap { rank, row in
                guard let request = row.item.mergeRequest else { return nil }
                let target = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: row.id.projectID, iid: row.id.iid)
                let pin = BoardCardPin.mergeRequest(host: host, username: username, projectID: row.id.projectID, iid: row.id.iid)
                return .init(target: target, rank: rank, request: request,
                    discussionFingerprint: row.item.observedDiscussionFingerprint, jobID: row.latestJob?.id,
                    pinned: pin.map { settings.boardPins.contains($0) } == true)
            }
        }
    }

    private func cancelIneligibleDraftAutomation() {
        let scope = currentAutomationCancellationScope
        authoredMergeRequests.cancelRuntimePreparation(outsideScope: scope)
        attention.cancelRuntimePreparation(outsideScope: scope)
        guard scope != settings.automation.scope else { return }
        automation.cancelRunningScripts(outsideScope: scope)
        FollowUpVerificationStore.synchronizeRuns(settings: settings)
        for handoff in settings.assistantHandoffs where handoff.execution?.state.isActive == true && handoff.manual != true {
            let target = handoff.key.automationTarget
            if !scope.resolve(target).active { cancelPolicyJob(handoff.id, settings) }
        }
        attention.authorFeedbackCoordinator?.cancel(outsideScope: scope)
        attention.draftProofRecoveryCoordinator?.cancel(outsideScope: scope)
        attention.aiOriginCoordinator.cancel(outsideScope: scope)
    }

    func refreshAssistantRelay() {
        FollowUpVerificationStore.synchronizeRuns(settings: settings)
        refreshRuntimeAssistantAvailability()
        AssistantAutomationRunner.resumePendingJobs()
    }

    /// The result of one retry request. Callers that report the outcome elsewhere (such as to a paired phone)
    /// must use this value: `assistantJobActionError` is shared UI state that concurrent actions overwrite.
    enum AssistantJobRetryOutcome: Equatable {
        case queued(UUID)
        /// The retry was not needed any more; a notice explains why.
        case obsolete
        case unavailable
        case failed
    }

    func recoverySuggestion(for job: AssistantAutomationRunner.Handoff) -> AssistantJobRecovery? {
        guard let suggestion = AssistantAutomationRunner.selectableRecovery(for: job, in: assistantHandoffs),
              suggestion.action != .skipCheckstyleOnce || AssistantRunReclamation.hasCheckout(for: job) else { return nil }
        return suggestion
    }

    func checkoutJobs(for work: AssistantAutomationRunner.MergeRequestWork, runID: UUID? = nil)
        -> [AssistantAutomationRunner.Handoff] {
        assistantHandoffs.filter { $0.key.work == work && (runID == nil || $0.id == runID) }
    }

    func localCheckout(for work: AssistantAutomationRunner.MergeRequestWork, runID: UUID? = nil) async throws -> URL? {
        let revision = glab.accountRevision
        let jobs = checkoutJobs(for: work, runID: runID)
        guard !jobs.isEmpty, work.host == glab.resolvedHost else { return nil }
        let head: String?
        if runID != nil {
            head = jobs.first?.expectedHeadSHA
        } else {
            let request = try await glab.fetchMergeRequest(projectID: work.projectID, iid: work.iid, host: work.host)
            head = request.sha
        }
        guard revision == glab.accountRevision,
              let checkout = await AssistantRunReclamation.checkout(in: checkoutJobs(for: work, runID: runID),
                at: head, includeLocalCommits: runID != nil),
              revision == glab.accountRevision, AssistantRunDirectory.open(checkout.path) != nil else { return nil }
        return checkout
    }

    func clearableRunFiles(for work: AssistantAutomationRunner.MergeRequestWork? = nil) -> [AssistantRunReclamation.Candidate] {
        AssistantRunReclamation.clearableRuns(in: settings.assistantHandoffs, for: work)
    }

    func clearRunFiles(_ selected: [AssistantRunReclamation.Candidate]) async -> Int {
        await AssistantRunReclamation.clearSelectedRuns(selected) { [settings] in settings.assistantHandoffs }
    }

    @discardableResult
    func retryAssistantJob(_ id: UUID, recovery: AssistantJobRecovery? = nil,
                           agentContextRestart: UUID? = nil) async -> AssistantJobRetryOutcome {
        guard let job = assistantHandoffs.first(where: { $0.id == id }), !job.isObsoleteReminder else { return .unavailable }
        let target = job.key.automationTarget
        settings.recordAutomationEvent(target: target, action: .retry, origin: .manual, state: .requested, jobID: id)
        assistantJobActionError = nil
        assistantJobActionNotices.removeValue(forKey: id)
        do {
            let replacement = try await AssistantAutomationRunner.retry(id, settings: settings,
                jobCoordinator: agentContextRestart == nil ? nil : reviewJobCoordinator,
                glab: agentContextRestart == nil ? nil : glab, manual: agentContextRestart == nil || job.manual == true,
                recovery: recovery, agentContextRestart: agentContextRestart)
            mrTodoRouter.rebindJob(oldID: id, replacement: replacement)
            authoredMergeRequests.workflow.synchronizeAssistantJobs()
            if let execution = replacement.execution, execution.prelaunchDiskFailure != nil {
                assistantJobActionError = execution.errorExplanation
                settings.recordAutomationEvent(target: target, action: .retry, origin: .manual, state: .failed,
                    message: execution.errorExplanation, jobID: replacement.id, relatedJobID: id)
                return .failed
            }
            settings.recordAutomationEvent(target: target, action: .retry, origin: .manual, state: .queued,
                jobID: replacement.id, relatedJobID: id)
            return .queued(replacement.id)
        } catch {
            if let pipelineError = error as? AssistantAutomationRunner.HandoffError, pipelineError.isObsoletePipelineRetry {
                assistantJobActionNotices[id] = pipelineError.localizedDescription
                settings.recordAutomationEvent(target: target, action: .retry, origin: .manual, state: .completed,
                    message: pipelineError.localizedDescription, jobID: id)
                await forceRefreshFromGitLab()
                return .obsolete
            } else if let known = error as? AssistantAutomationRunner.HandoffError {
                assistantJobActionError = known.localizedDescription
            } else if error as? AssistantJobExecutor.ExecutionError == .cliUnavailable {
                assistantJobActionError = String(localized: .AssistantJobs.assistantJobsActionFailed)
            } else if error as? AssistantJobExecutor.ExecutionError == .wrongAccount {
                assistantJobActionError = String(localized: .MRFreshness.mrFreshnessAccountChanged)
            } else if error as? AssistantJobExecutor.ExecutionError == .inactiveMergeRequest {
                assistantJobActionError = String(localized: .MRFreshness.mrFreshnessInactive)
            } else if error as? AssistantJobExecutor.ExecutionError == .headChanged {
                assistantJobActionError = String(localized: .MRFreshness.mrFreshnessStaleHead)
            } else {
                assistantJobActionError = String(localized: .MRFreshness.mrFreshnessStartFailed(
                    GlabService.redactWorkflowEvidence(String(describing: error))))
            }
            settings.recordAutomationEvent(target: target, action: .retry, origin: .manual, state: .failed,
                message: String(describing: error), jobID: id)
            Log.monitor.error("Could not retry assistant job: \(String(describing: error), privacy: .private)")
            return .failed
        }
    }

    func cancelAssistantJob(_ id: UUID) {
        guard assistantHandoffs.contains(where: { $0.id == id }) else { return }
        AssistantAutomationRunner.cancel(id, settings: settings)
    }

    func markDone(_ todo: Todo) async { await todoStore.markDone(todo, automatically: false) }

    func acknowledgeVisibleTodo(_ todo: Todo,
                                shouldProceed: @escaping @MainActor @Sendable () -> Bool) async -> InboxTodoStore.AcknowledgementResult {
        let stillVisible: @MainActor @Sendable () -> Bool = {
            shouldProceed() && self.boardSnapshot.otherTodos.contains(todo)
        }
        guard stillVisible() else { return .notStarted }
        return await todoStore.acknowledgeVisibleTodo(todo, shouldProceed: stillVisible)
    }

    func markInboxNotificationsRead(_ notifications: [MergeRequestBoardSnapshot.OtherCard], accountRevision: UInt64) async {
        let isCurrent: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && self.glab.accountRevision == accountRevision
        }
        var hiddenReviews: Set<UUID> = []
        for notification in notifications {
            guard isCurrent() else { return }
            guard notification.id.host == glab.resolvedHost, notification.id.username == glab.currentUsername else { continue }
            switch notification.content {
            case .todo(let todo):
                _ = await acknowledgeVisibleTodo(todo, shouldProceed: isCurrent)
            case .completion(let receipt):
                acknowledgeLifecycleCompletion(id: receipt.id)
            case .hiddenReview(_, let notice):
                hiddenReviews.insert(notice.id)
            case .proposal, .job:
                continue
            }
        }
        guard isCurrent() else { return }
        acknowledgeHiddenReviewNotifications(hiddenReviews)
    }

    /// Hides the to-do immediately but waits `undoWindow` before calling GitLab.
    func markDoneWithUndo(_ todo: Todo) { todoStore.markDoneWithUndo(todo) }

    func undoMarkDone() { todoStore.undoMarkDone() }

    /// Also used when returning from Terminal. Repeated activations share the
    /// same check, and only a successful login can trigger a board refresh.
    func checkConnection(
        onlyIfPending: Bool = false,
        using locate: @MainActor (CodeHost, URL?) async -> URL? = OnboardingDetector.findExecutable
    ) async {
        guard sessionEnabled, !isCheckingConnection, !onlyIfPending || awaitingSignIn else { return }
        let generation = connectionGeneration
        isCheckingConnection = true
        defer { if generation == connectionGeneration { isCheckingConnection = false } }
        let recovering = timer != nil && shouldRetryStartup
        guard await updateExecutable(using: locate) else { return }
        let failure = await recheckIntegration(starting: recovering)
        guard generation == connectionGeneration, sessionEnabled, !Task.isCancelled else { return }
        if recovering {
            // End the sign-in-only timer on success or an explicit sign-out.
            // A selected account below will start its normal polling lifecycle.
            guard timer != nil, failure?.isTransientReadFailure != true else { return }
            stopTimer()
        }
        guard failure == nil, signedIn else { return }
        guard settings.onboardingCompleted, !glab.boardFilter.isEmpty else {
            await restorePrivateComments()
            return
        }
        if timer == nil { restartTimer() }
        await refreshManually()
    }

    /// A slow PATH lookup must not change a session that was disconnected or switched.
    private func updateExecutable(
        using locate: @MainActor (CodeHost, URL?) async -> URL? = OnboardingDetector.findExecutable
    ) async -> Bool {
        guard sessionEnabled else { return false }
        let generation = connectionGeneration
        let previous = glab.executableURL
        let path = await locate(provider, previous)
        guard sessionEnabled, generation == connectionGeneration, !Task.isCancelled,
              previous == glab.executableURL else { return false }
        if previous != nil && previous != path { glab.disconnect() }
        glab.executableURL = path
        return true
    }

    /// Refreshes CLI authentication and shares the current host with settings.
    @discardableResult
    func recheckIntegration(starting: Bool = false) async -> GlabError? {
        guard sessionEnabled else { return .notAuthenticated }
        let generation = connectionGeneration
        var probeError = await glab.recheck()
        // glab auth status supplies a name but no numeric identity. Only
        // identify the account here, without requesting any board content.
        if probeError == nil, glab.usesBoardSources, provider == .gitLab, glab.authStatus == .authenticated,
           sessionEnabled, generation == connectionGeneration {
            let revision = glab.accountRevision
            do { _ = try await glab.refreshAuthenticatedAccount() }
            catch {
                guard generation == connectionGeneration, revision == glab.accountRevision else { return .notAuthenticated }
                probeError = error as? CodeHostError ?? .unknown(error.localizedDescription)
                if probeError == .notAuthenticated { glab.authStatus = .notAuthenticated }
                else if glab.authenticatedUserID == nil { glab.authStatus = .unknown }
            }
        }
        guard sessionEnabled, generation == connectionGeneration, !Task.isCancelled else { return .notAuthenticated }
        let error = probeError ?? (glab.currentUsername == nil ? .notAuthenticated : nil)
        if !starting || settings.onboardingCompleted { lastError = error }
        settings.rememberConnection(glab)
        settings.save()
        if error == nil && !starting { authoredMergeRequests.refreshIfNeeded() }
        return error
    }
}
