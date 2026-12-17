import Foundation
import MergeTetherRemote

struct AgentQuestionContext: Encodable, Sendable {
    struct Settings: Encodable, Sendable {
        let profile: String?
        let decision: String
        let automationOn: Bool
        let automaticPublicActionsAllowed: Bool
        let autoMerge: Bool
        let autoMergeWithOtherAssignees: Bool
        let treatAssignedMergeRequestsAsOwn: Bool
        let publicationMode: String
        let autoApproval: Bool
        let followUpPush: Bool
        let conflictPush: Bool
        let autoReReview: Bool
        let autoClaimPipelineFailures: Bool
    }

    struct Card: Encodable, Sendable {
        struct BusinessQuestion: Encodable, Sendable {
            let noteID: Int
            let question: String
            let consequence: String
            let options: [BusinessDecision.Option]
            let whereToChoose: String
        }
        struct Freshness: Encodable, Sendable {
            let boardCurrent: Bool
            let matchesCatalog: Bool
            let attentionReadFailed: Bool
            let refreshingAttention: Bool

            var isCurrent: Bool { boardCurrent && matchesCatalog && !attentionReadFailed && !refreshingAttention }
        }

        struct StoppedRun: Encodable, Sendable {
            struct Action: Encodable, Sendable {
                let kind: String
                let label: String
                let onClick: String
                var confirmationLabel: String? = nil
                var onConfirmation: String? = nil
                var manualPrerequisite: String? = nil
                var retryNormallyEffect: String? = nil
            }

            let state: AssistantJobExecution.State
            let blocker: String?
            let primaryAction: Action?
            let runResultAvailable: Bool
            let runFilesAvailable: Bool
        }

        let lane: String
        let project: String?
        let iid: Int
        let title: String
        let url: URL
        let state: String?
        let draft: Bool
        let pipeline: String?
        let pipelineCheckedAt: Date?
        let approvalsCompleted: Int?
        let approvalsRequired: Int?
        let unresolvedDiscussions: Bool?
        let privateDrafts: Int
        let effectiveRules: [String]
        let autoMergeConfigured: Bool
        let eligibleForAutoMerge: Bool?
        let mergeBlockers: [String]?
        let mergeSubmission: String?
        let gitLabMergeStatus: String?
        let gitLabHasConflicts: Bool?
        let evidenceCurrent: Bool
        let freshness: Freshness
        let stoppedRun: StoppedRun?
        var businessQuestions: [BusinessQuestion]? = nil
        var activeAgentStartedAt: Date? = nil
    }

    struct Detail: Encodable, Sendable {
        enum ActivityRead: String, Encodable {
            case cached, live, partial, unavailable
        }

        struct PersonLink: Encodable, Sendable {
            let person: RemotePerson
            let url: URL

            init?(_ person: PersonIdentity, on source: URL) {
                guard let url = person.remotePerson.profileURL(on: source),
                      GlabService.redactWorkflowEvidence(url.absoluteString) == url.absoluteString else { return nil }
                self.url = url
                self.person = person.remotePerson
            }

            enum CodingKeys: CodingKey { case name, username, url }

            func encode(to encoder: any Encoder) throws {
                var fields = encoder.container(keyedBy: CodingKeys.self)
                try fields.encodeIfPresent(person.name.map(GlabService.redactWorkflowEvidence), forKey: .name)
                try fields.encodeIfPresent(person.username, forKey: .username)
                try fields.encode(url, forKey: .url)
            }
        }

        struct Event: Encodable, Sendable {
            let id: String
            let date: Date
            let source: String
            let title: String
            var status: String? = nil
            var state: String? = nil
            var origin: String? = nil
            var reason: String? = nil
            var waitReason: String? = nil
            var trigger: String? = nil
            var currentHead: Bool? = nil
            var matchesLiveDiff: Bool? = nil
            var head: String? = nil
            var actor: String? = nil
            var actorURL: URL? = nil
            var noteURL: URL? = nil
            var discussionID: String? = nil
            var draftID: Int? = nil
            var location: String? = nil
            var updatedAt: Date? = nil
            var resolved: Bool? = nil
            var body: String? = nil
            var bodyTruncated: Bool? = nil
            var publishedBody: String? = nil
            var publishedBodyTruncated: Bool? = nil
            var jobID: UUID? = nil
            var relatedJobID: UUID? = nil
            var intentID: UUID? = nil
            var startedAt: Date? = nil
            var finishedAt: Date? = nil
            var pipelineID: Int? = nil
            var noteIDs: [Int]? = nil
        }
        struct OpenDiscussion: Encodable, Sendable {
            let noteURL: URL?
            let actor: String?
            let actorURL: URL?
            let location: String?
            let body: String?
            let bodyTruncated: Bool?
        }
        struct GitLabStatus: Encodable, Sendable {
            let gitLabStatusCheckedAt: Date?
            let gitLabMergeStatus: String?
            let hasConflicts: Bool?
            let blockingDiscussionsResolved: Bool?
            let state: String
            let pipelineStatus: String?
            let headSHA: String?
            let reviewTarget: ReviewTargetBinding?

            init(request: GitLabMergeRequest, checkedAt: Date?) {
                gitLabStatusCheckedAt = checkedAt
                gitLabMergeStatus = request.detailedMergeStatus?.rawValue
                hasConflicts = request.hasConflicts
                blockingDiscussionsResolved = request.blockingDiscussionsResolved
                state = request.state.rawValue
                pipelineStatus = request.headPipeline?.status.rawValue
                headSHA = request.sha
                reviewTarget = ReviewTargetBinding(request)
            }
        }
        struct ReviewAutomation: Encodable, Sendable {
            struct CardObservation: Encodable, Sendable {
                let nextStep: String
                let nextStepMessage: String
                let actionLabel: String?
                let reviewReasons: [ReviewLaunchReason]
                let matchesLiveReviewContext: Bool?
            }

            let card: CardObservation
            let viewerAssignedAsReviewer: Bool?
            let reviewStartHeld: Bool
            let automaticReviewActionsAllowed: Bool
            let scopeSource: String
            let reviewRequestScopeAllowsMR: Bool
            let reviewUpdateScopeAllowsMR: Bool
            let heldByIncomingReviewFilter: Bool
            let selectedAssistant: AutomationAssistant?
            let assistantReady: Bool
            let assistantChecking: Bool
            let assistantHold: AssistantCLIHealthIssue.Kind?
            let reviewRequestEnabled: Bool
            let reviewRequestRunner: AutomationRunner
            let reviewRequestConfigured: Bool
            let reviewRequestIncludesProject: Bool
            let reviewRequestNeedsConfirmation: Bool
            let reviewUpdateMode: MergeWorkflowMode
            let reviewUpdateIncludesMR: Bool
            let automaticApprovalPolicyAllowsMR: Bool
            let automaticApprovalThreshold: AutoApprovalThreshold
            let latestReviewRequest: Event?
            let latestReviewUpdate: Event?
            let latestReviewWorker: Event?
        }
        let iid: Int
        let url: URL
        let author: String?
        let assignees: [String]?
        let currentUserIsAuthor: Bool?
        let currentUserIsAssignee: Bool?
        let visibleReason: String?
        let sourceBranch: String?
        let targetBranch: String?
        let gitLabStatus: GitLabStatus?
        let reviewAutomation: ReviewAutomation?
        let recordedConflictWarning: Bool
        let assignmentClaimOffered: Bool
        let evidenceMatchesCurrentCatalog: Bool
        let followUpPolicyHold: String?
        let activityRead: ActivityRead
        let missingActivitySources: [String]
        let cachedDiscussionsReadAt: Date?
        let openDiscussionCount: Int?
        let openDiscussions: [OpenDiscussion]?
        let people: [PersonLink]
        let eventLog: [Event]
        let omittedEvents: Int
    }

    let capturedAt: Date
    let lastInboxRefresh: Date?
    let lastAuthoredRefresh: Date?
    let boardState: String
    let settings: Settings
    let cards: [Card]
    let omittedCards: Int
}

@MainActor extension TodoMonitorService {
    func agentQuestionContext() -> AgentQuestionContext {
        let sessions = visibleServices
        guard sessions.count > 1 else { return (sessions.first ?? self).localAgentQuestionContext() }
        let parts = sessions.map { $0.localAgentQuestionContext() }
        let allCards = parts.flatMap(\.cards)
        let board = connectedBoard
        let byURL = Dictionary(allCards.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = board.own + board.reviewed + board.otherMergeRequests
        let cards = rows.prefix(180).compactMap { byURL[$0.displayURL] }
        let inboxDates = parts.compactMap(\.lastInboxRefresh)
        let requestDates = parts.compactMap(\.lastAuthoredRefresh)
        return .init(capturedAt: .now, lastInboxRefresh: inboxDates.count == sessions.count ? inboxDates.min() : nil,
            lastAuthoredRefresh: requestDates.count == sessions.count ? requestDates.min() : nil,
            boardState: String(describing: board.state), settings: parts[0].settings, cards: cards,
            omittedCards: rows.count - cards.count)
    }

    private func localAgentQuestionContext() -> AgentQuestionContext {
        let board = boardSnapshot
        let configured = settings.configuredAutomation
        let options = AgentQuestionContext.Settings(profile: configured.baselinePreset?.rawValue,
            decision: configured.packageDecision.rawValue, automationOn: settings.automationGloballyEnabled,
            automaticPublicActionsAllowed: self.settings.automaticPublicWritesAllowed,
            autoMerge: configured.autoMergeEnabled, autoMergeWithOtherAssignees: configured.autoMergeWithOtherAssignees,
            treatAssignedMergeRequestsAsOwn: self.settings.treatAssignedMergeRequestsAsOwn,
            publicationMode: configured.publicationMode.rawValue, autoApproval: configured.autoApproveEnabled,
            followUpPush: configured.allowFollowUpPush, conflictPush: configured.allowConflictPush,
            autoReReview: configured.autoReReviewEnabled, autoClaimPipelineFailures: configured.autoClaimPipelineFailures)
        let boardState = menuBarGitLabStatus
        let lanes = [("Own", board.own), ("Reviewing", board.reviewed), ("Inbox", board.otherMergeRequests)]
        let authoredByID = Dictionary(authoredMergeRequests.requests.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = lanes.flatMap { lane, rows in rows.map { (lane, $0) } }
        let cards = rows.prefix(180).compactMap { lane, row in
            agentQuestionCard(row, lane: lane, authored: authoredByID[row.id], boardCurrent: boardState == .current)
        }
        return .init(capturedAt: .now, lastInboxRefresh: lastRefresh, lastAuthoredRefresh: authoredMergeRequests.lastRefresh,
            boardState: String(describing: boardState), settings: options, cards: cards, omittedCards: rows.count - cards.count)
    }

    private struct QuestionActivity: Sendable {
        let readStartedAt: Date
        let request: GitLabMergeRequest?
        let discussions: [GitLabMergeRequestDiscussion]?
        let resources: [MRGitLabActivity.Resource: [MRGitLabActivity]]
    }

    private func agentQuestionRows(for iids: [Int]) -> [MergeRequestBoardSnapshot.Row] {
        var unique = Set<Int>()
        let selected = Set(iids.filter { $0 > 0 && unique.insert($0).inserted }.prefix(4))
        guard !selected.isEmpty else { return [] }
        let board = boardSnapshot
        var seen = Set<URL>()
        return Array((board.own + board.reviewed + board.otherMergeRequests)
            .filter { selected.contains($0.id.iid) && seen.insert($0.displayURL).inserted }
            .prefix(8))
    }

    func freshAgentQuestionDetails(for iids: [Int]) async -> [AgentQuestionContext.Detail] {
        let sessions = visibleServices
        let rows = sessions.map { $0.agentQuestionRows(for: iids) }
        let count = rows.reduce(0) { $0 + $1.count }
        guard count > 0 else { return [] }
        var details: [AgentQuestionContext.Detail] = []
        for (index, service) in sessions.enumerated() {
            let limit = sessions.count == 1 ? 8 : max(4, 8 - (count - rows[index].count))
            details += await service.localAgentQuestionDetails(Array(rows[index].prefix(limit)), bodyBudget: 48_000 / min(8, count))
        }
        return details
    }

    private func localAgentQuestionDetails(_ rows: [MergeRequestBoardSnapshot.Row], bodyBudget: Int) async -> [AgentQuestionContext.Detail] {
        guard !rows.isEmpty, let host = glab.resolvedHost, let username = glab.currentUsername else { return [] }
        let targets = rows.compactMap { row -> MRDiscussionTarget? in
            guard row.displayURL.isGitLabMergeRequest(host: host, iid: row.id.iid),
                  row.displayURL.query == nil, row.displayURL.fragment == nil, row.id.projectID > 0 else { return nil }
            return .init(host: host, username: username, projectID: row.id.projectID, iid: row.id.iid, url: row.displayURL)
        }
        guard !targets.isEmpty, !Task.isCancelled else { return [] }
        let revision = glab.accountRevision, executable = glab.executableURL
        func isCurrent() -> Bool {
            !Task.isCancelled && glab.accountRevision == revision && glab.executableURL == executable
                && glab.resolvedHost == host && glab.currentUsername == username
        }
        let user: GitLabAuthenticatedUser
        do {
            user = try await glab.fetchAuthenticatedUser(host: host, expectedUsername: username)
        } catch {
            guard isCurrent() else { return [] }
            return rows.compactMap {
                agentQuestionDetail($0, bodyBudget: bodyBudget, permitsCachedActivity: (error as? GlabError) != .notAuthenticated)
            }
        }
        guard isCurrent() else { return [] }
        let activity = await withTaskGroup(of: (URL, QuestionActivity).self) { group in
            for target in targets {
                group.addTask { [glab] in
                    let startedAt = Date()
                    async let status = try? glab.fetchMergeRequest(projectID: target.projectID, iid: target.iid, host: target.host)
                    async let discussions = try? glab.fetchMergeRequestDiscussions(projectID: target.projectID,
                        iid: target.iid, host: target.host, timeout: 15, cacheResult: false)
                    async let resources = MRGitLabActivityStore.readResources(for: target, glab: glab, timeout: 15)
                    let (request, threads, events) = await (status, discussions, resources)
                    return (target.url, .init(readStartedAt: startedAt, request: request, discussions: threads, resources: events))
                }
            }
            var results: [URL: QuestionActivity] = [:]
            for await (url, activity) in group { results[url] = activity }
            return results
        }
        guard isCurrent() else { return [] }
        let verified = try? await glab.fetchAuthenticatedUser(host: host, expectedUsername: username, expectedUserID: user.id)
        guard isCurrent() else { return [] }
        return rows.compactMap {
            agentQuestionDetail($0, bodyBudget: bodyBudget, live: verified == nil ? nil : activity[$0.displayURL],
                                permitsCachedActivity: verified != nil, verifiedUser: verified)
        }
    }

    private func agentQuestionDetail(_ row: MergeRequestBoardSnapshot.Row, bodyBudget: Int,
                                     live: QuestionActivity? = nil, permitsCachedActivity: Bool = true,
                                     verifiedUser: GitLabAuthenticatedUser? = nil) -> AgentQuestionContext.Detail? {
        let url = row.displayURL
        guard let target = scopeTarget(projectID: row.id.projectID, iid: row.id.iid, url: url),
              url.query == nil, url.fragment == nil else { return nil }
        let liveRequest = live?.request.flatMap { $0.webURL == url ? $0 : nil }
        let request = liveRequest ?? row.displayRequest
        let policyHold = row.displayRequest.flatMap {
            settings.configuredAutomation.followUpAutomationHold(for: $0, target: target,
                ignored: settings.ignoredMergeRequests.contains(target),
                requiresTodoRouting: row.attentionIntents.contains { $0.kind == .followUp })
        }
        let cached = live?.discussions == nil && permitsCachedActivity
            ? glab.cachedDiscussions(projectID: target.projectID, iid: row.id.iid) : nil
        let notes = (live?.discussions ?? cached?.discussions).map(MRGitLabActivity.notes(in:))
        var missing = MRGitLabActivity.Resource.allCases.filter { live?.resources[$0] == nil }.map(\.rawValue)
        if live?.discussions == nil { missing.append("discussions") }
        let read: AgentQuestionContext.Detail.ActivityRead
        if live != nil {
            read = missing.isEmpty ? .live : .partial
        } else {
            read = notes == nil ? .unavailable : .cached
        }
        let history = MRAutomationHistory(target: target, handoffs: assistantHandoffs,
            workflows: authoredMergeRequests.workflow.entries, events: settings.automationEvents,
            gitLab: (notes ?? []) + (live?.resources.values.flatMap { $0 } ?? []))
        let recent = history.entries.prefix(50)
        let latestLocalFailures = history.entries.dropFirst(recent.count).lazy.filter { entry in
            guard case .event(let event) = entry.source, event.origin == .automatic else { return false }
            return (event.action == .verification && event.state == .failed)
                || (event.action == .retry && event.state == .blocked)
        }.prefix(5)
        let excerpt = Array(recent) + latestLocalFailures
        var remaining = bodyBudget
        let events = excerpt.map { entry in
            agentQuestionEvent(entry, url: url, head: request?.sha, target: target, remaining: &remaining)
        }
        let openNotes = live?.discussions.map { threads in
            threads.compactMap { thread in
                thread.notes.first { $0.system != true && $0.resolvable == true && $0.resolved == false }
            }
        }
        let openExcerpt = openNotes?.prefix(12)
        var discussionBudget = bodyBudget / 4
        let openDiscussions = openExcerpt?.map { note -> AgentQuestionContext.Detail.OpenDiscussion in
            let actor = note.author?.person
            let (body, truncated) = questionBody(note.body, budget: &discussionBudget)
            return .init(noteURL: note.id.flatMap(url.reviewNoteURL), actor: actor?.displayName.map(cleanQuestionEvidence),
                actorURL: actor.flatMap { AgentQuestionContext.Detail.PersonLink($0, on: url)?.url },
                location: note.position?.location.map(cleanQuestionEvidence), body: body, bodyTruncated: truncated)
        }
        var people: [PersonIdentity] = []
        if let request {
            people = ([request.author] + (request.assignees ?? []) + (request.reviewers ?? [])).prefix(40).map(\.person)
        }
        for entry in excerpt {
            if case .gitLab(let activity, _) = entry.source, let person = activity.person { people.append(person) }
        }
        if let openExcerpt { people.append(contentsOf: openExcerpt.compactMap { $0.author?.person }) }
        people.append(.init(name: nil, username: target.username))
        let directory = PersonDirectory(people)
        var seen = Set<URL>()
        let links = people.compactMap { person -> AgentQuestionContext.Detail.PersonLink? in
            guard let username = person.normalizedUsername,
                  let link = AgentQuestionContext.Detail.PersonLink(directory.person(username: username), on: url),
                  seen.insert(link.url).inserted else { return nil }
            return link
        }
        let explanation = confirmedHumanAction(for: row)?.explanation
            ?? row.latestJob?.operationalExecution?.attentionExplanation
        let checkedAt = liveRequest == nil ? nil : live?.readStartedAt
        let status = request.map { AgentQuestionContext.Detail.GitLabStatus(request: $0, checkedAt: checkedAt) }
        let review = verifiedUser.flatMap { user in
            request.flatMap { request in
                agentQuestionReview(for: row, request: request, liveRequest: liveRequest, discussions: live?.discussions,
                                    target: target, user: user, history: history)
            }
        }
        return .init(iid: row.id.iid, url: url,
            author: request.map { cleanQuestionEvidence($0.author.username) },
            assignees: request?.assignees.map { $0.prefix(20).map { cleanQuestionEvidence($0.username) } },
            currentUserIsAuthor: request.map { $0.author.username == target.username },
            currentUserIsAssignee: request?.assignees.map { $0.contains { $0.username == target.username } },
            visibleReason: explanation.map(cleanQuestionEvidence),
            sourceBranch: request.map { cleanQuestionEvidence($0.sourceBranch) },
            targetBranch: request.map { cleanQuestionEvidence($0.targetBranch) },
            gitLabStatus: status, reviewAutomation: review,
            recordedConflictWarning: row.item.hasConflict || row.attentionIntents.contains { $0.kind == .conflict },
            assignmentClaimOffered: row.waitsForAssignmentClaim,
            evidenceMatchesCurrentCatalog: row.evidenceMatchesCatalogContext,
            followUpPolicyHold: policyHold.map { String(localized: $0.message) },
            activityRead: read, missingActivitySources: missing, cachedDiscussionsReadAt: cached?.readAt,
            openDiscussionCount: openNotes?.count, openDiscussions: openDiscussions,
            people: links, eventLog: events, omittedEvents: history.entries.count - events.count)
    }

    private func agentQuestionReview(for row: MergeRequestBoardSnapshot.Row, request: GitLabMergeRequest,
                                     liveRequest: GitLabMergeRequest?, discussions: [GitLabMergeRequestDiscussion]?,
                                     target: MRAutomationScope.Target, user: GitLabAuthenticatedUser,
                                     history: MRAutomationHistory) -> AgentQuestionContext.Detail.ReviewAutomation? {
        guard !settings.owns(request, userID: user.id) else { return nil }
        let configuration = settings.configuredAutomation
        let reviewRequest = configuration.reviewRequested
        let reviewUpdate = configuration.workflowRules[.reviewUpdate]
        let scope = configuration.scope.resolve(target, isDraft: request.isDraft)
        let reviewing = reviewingContext(for: row)
        let card = AgentQuestionContext.Detail.ReviewAutomation.CardObservation(
            nextStep: String(describing: reviewing.nextStep),
            nextStepMessage: cleanQuestionEvidence(String(localized: reviewing.nextStepMessage)),
            actionLabel: reviewing.actionLabel.map { String(localized: $0) }, reviewReasons: reviewing.reviewReasons,
            matchesLiveReviewContext: questionReviewContextMatches(row: row, liveRequest: liveRequest, discussions: discussions))

        let reviewIntent = row.intents.filter {
            $0.kind == .review && $0.request.webURL == row.displayURL && $0.target.account.matches(user.account(on: target.host))
        }.max { $0.updatedAt < $1.updatedAt }.map { intent in
            AgentQuestionContext.Detail.Event(id: "intent/\(intent.id)", date: intent.updatedAt,
                source: "MergeTether", title: "Review request", state: intent.state.rawValue,
                reason: intent.error.map(cleanQuestionEvidence), waitReason: intent.isDeferredReview ? "draft" : nil,
                trigger: ReviewLaunchReason.message(for: intent.reviewLaunchReasons),
                currentHead: liveRequest?.sha.map { intent.headSHA == $0 }, head: intent.headSHA,
                jobID: intent.jobID, intentID: intent.id)
        }

        var latestWorker: AgentQuestionContext.Detail.Event?
        var latestUpdate: AgentQuestionContext.Detail.Event?
        for entry in history.entries {
            var remaining = 0
            switch entry.source {
            case .job(let job, _) where latestWorker == nil && job.mergeRequestURL == row.displayURL
                && (job.accountUserID == nil || job.accountUserID == user.id)
                && AssistantAutomationRunner.recordsReviewVerdict(for: job, history: settings.assistantHandoffs):
                var worker = agentQuestionEvent(entry, url: row.displayURL, head: liveRequest?.sha, target: target, remaining: &remaining)
                if job.operationalExecution?.state == .succeeded, let liveDiff = liveRequest.flatMap(ReviewTargetBinding.init),
                   let reviewedDiff = AssistantJobJournal.reviewTarget(for: job) {
                    worker.matchesLiveDiff = reviewedDiff == liveDiff
                }
                latestWorker = worker
            case .workflow(let workflow) where latestUpdate == nil && workflow.event.kind == .reviewUpdate
                && workflow.user.id == user.id && workflow.event.mergeRequest.webURL == row.displayURL:
                latestUpdate = agentQuestionEvent(entry, url: row.displayURL, head: liveRequest?.sha, target: target, remaining: &remaining)
            default: continue
            }
            if latestWorker != nil && latestUpdate != nil { break }
        }

        return .init(card: card, viewerAssignedAsReviewer: request.reviewers.map { $0.contains { $0.id == user.id } },
            reviewStartHeld: row.waitsForReviewStart, automaticReviewActionsAllowed: settings.automaticWritesAllowed,
            scopeSource: String(describing: scope.source),
            reviewRequestScopeAllowsMR: settings.automation.scope.permits(request, host: target.host, username: target.username),
            reviewUpdateScopeAllowsMR: settings.effectiveAutomationScope.permits(request, host: target.host, username: target.username),
            heldByIncomingReviewFilter: settings.intakeFilterHolds(target),
            selectedAssistant: configuration.selectedAssistant, assistantReady: selectedAssistantReady,
            assistantChecking: checkingSelectedAssistant,
            assistantHold: configuration.selectedAssistant.flatMap { cliHealth.hold(for: $0)?.issue.kind },
            reviewRequestEnabled: reviewRequest.isEnabled, reviewRequestRunner: reviewRequest.runner,
            reviewRequestConfigured: reviewRequest.isConfigured, reviewRequestIncludesProject: reviewRequest.includes(project: request.webURL.gitLabProjectPath),
            reviewRequestNeedsConfirmation: configuration.requireReviewStartConfirmation,
            reviewUpdateMode: reviewUpdate.mode, reviewUpdateIncludesMR: reviewUpdate.includes(request),
            automaticApprovalPolicyAllowsMR: settings.permitsAutomaticAction(.approval, for: request, target: target),
            automaticApprovalThreshold: configuration.autoApprovalThreshold,
            latestReviewRequest: reviewIntent, latestReviewUpdate: latestUpdate, latestReviewWorker: latestWorker)
    }

    private func questionReviewContextMatches(row: MergeRequestBoardSnapshot.Row, liveRequest: GitLabMergeRequest?,
                                              discussions: [GitLabMergeRequestDiscussion]?) -> Bool? {
        guard let observed = row.item.mergeRequest, let liveRequest,
              observed.sha?.isEmpty == false, liveRequest.sha?.isEmpty == false else { return nil }
        guard row.evidenceMatchesCatalogContext, MRAttentionRecord.sameContext(observed, liveRequest) else { return false }
        guard let observedTarget = ReviewTargetBinding(observed), let liveTarget = ReviewTargetBinding(liveRequest) else { return nil }
        guard observedTarget == liveTarget else { return false }
        guard let observedContent = row.item.observedDiscussionFingerprint,
              let liveContent = discussions.flatMap({ ReviewVerdict.fingerprint($0) }) else { return nil }
        return observedContent == liveContent
    }

    private func agentQuestionEvent(_ event: MRAutomationHistory.Entry, url: URL, head: String?,
                                    target: MRAutomationScope.Target, remaining: inout Int) -> AgentQuestionContext.Detail.Event {
        var detail: AgentQuestionContext.Detail.Event
        func actorURL(_ person: PersonIdentity?) -> URL? {
            person.flatMap { AgentQuestionContext.Detail.PersonLink($0, on: url)?.url }
        }
        switch event.source {
        case .job(let job, _):
            let execution = job.operationalExecution
            detail = .init(id: event.id, date: event.createdAt, source: "agent job", title: cleanQuestionEvidence(job.title),
                status: execution.map { String(localized: $0.statusTitle) }, state: execution?.state.rawValue,
                origin: job.manual == nil && job.pipelineHandoffConfirmation == nil ? nil : (event.isAutomatic ? "automatic" : "manual"),
                reason: (execution?.attentionExplanation ?? execution?.summary ?? execution?.errorExplanation).map(cleanQuestionEvidence),
                trigger: ReviewLaunchReason.message(for: job.reviewLaunchReasons ?? []),
                head: job.expectedHeadSHA, jobID: job.id, relatedJobID: job.retryOf,
                startedAt: execution?.startedAt, finishedAt: execution?.finishedAt, noteIDs: job.feedbackNoteIDs.map { Array($0.prefix(30)) })
        case .workflow(let workflow):
            detail = .init(id: event.id, date: event.createdAt, source: "workflow", title: String(localized: workflow.event.kind.displayLabel),
                status: workflow.state.rawValue, origin: "automatic", reason: workflow.summary.map(cleanQuestionEvidence),
                trigger: cleanQuestionEvidence(workflow.event.context), head: workflow.event.mergeRequest.sha,
                jobID: workflow.assistantJobID ?? workflow.preparedReviewJobID,
                pipelineID: workflow.event.pipelineID, noteIDs: Array(workflow.event.noteIDs.prefix(30)))
            if workflow.waitingForCodingAssistant == true { detail.waitReason = "codingAssistant" }
            else if workflow.deferredForWorker == true { detail.waitReason = "anotherWorker" }
            else if workflow.deferredForCapacity == true { detail.waitReason = "workflowQueueCapacity" }
        case .event(let decision):
            let person = PersonIdentity(name: nil, username: target.username)
            detail = .init(id: event.id, date: event.createdAt, source: "MergeTether", title: String(localized: decision.title),
                status: decision.state.rawValue, origin: decision.origin.rawValue, reason: decision.message.map(cleanQuestionEvidence),
                head: decision.approvedHeadSHA, actor: person.displayName, actorURL: actorURL(person),
                noteURL: decision.publishedNoteID.flatMap(url.reviewNoteURL), discussionID: decision.publication?.discussionID,
                draftID: decision.publication?.draftID, location: decision.publication?.location.map(cleanQuestionEvidence),
                jobID: decision.jobID, relatedJobID: decision.relatedJobID, intentID: decision.intentID)
            (detail.body, detail.bodyTruncated) = questionBody(decision.publication?.body, budget: &remaining,
                                                               alreadyTruncated: decision.publication?.bodyTruncated == true)
        case .gitLab(let activity, let receipt):
            detail = .init(id: event.id, date: event.createdAt, source: url.requestProvider.name,
                title: String(localized: receipt?.action == .publication ? receipt?.title ?? activity.title : activity.title),
                status: receipt?.state.rawValue, origin: receipt?.origin.rawValue, actor: activity.actor.map(cleanQuestionEvidence),
                actorURL: actorURL(activity.person), noteURL: activity.noteID.flatMap(url.reviewNoteURL),
                discussionID: activity.discussionID, draftID: receipt?.publication?.draftID,
                location: (activity.location ?? receipt?.publication?.location).map(cleanQuestionEvidence),
                updatedAt: activity.updatedAt, resolved: activity.resolved)
            (detail.body, detail.bodyTruncated) = questionBody(activity.body, budget: &remaining)
            if let publication = receipt?.publication, publication.body != activity.body.map(GlabService.redactWorkflowEvidence) {
                (detail.publishedBody, detail.publishedBodyTruncated) = questionBody(publication.body, budget: &remaining,
                    alreadyTruncated: publication.bodyTruncated == true)
            }
        }
        detail.currentHead = detail.head.flatMap { sha in head.map { $0 == sha } }
        return detail
    }

    private func questionBody(_ body: String?, budget: inout Int, alreadyTruncated: Bool = false) -> (String?, Bool?) {
        guard let body else { return (nil, nil) }
        let clean = GlabService.redactWorkflowEvidence(body)
        let length = min(clean.utf8.count, budget, 16_384)
        budget -= length
        let truncated = alreadyTruncated || clean.utf8.count > length
        return (length > 0 ? String(decoding: clean.utf8.prefix(length), as: UTF8.self) : nil, truncated ? true : nil)
    }

    private func cleanQuestionEvidence(_ text: String) -> String {
        String(GlabService.redactWorkflowEvidence(text).prefix(2_000))
    }

    private func agentQuestionCard(_ row: MergeRequestBoardSnapshot.Row, lane: String,
                                   authored: AuthoredMergeRequestStatus?, boardCurrent: Bool) -> AgentQuestionContext.Card? {
        let url = row.displayURL
        guard let target = scopeTarget(projectID: row.id.projectID, iid: row.id.iid, url: url),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        let request = row.displayRequest
        let freshness = AgentQuestionContext.Card.Freshness(boardCurrent: boardCurrent,
            matchesCatalog: row.evidenceMatchesCatalogContext, attentionReadFailed: attentionRefreshFailed(for: row),
            refreshingAttention: isRecheckingAttention(for: row))
        let current = freshness.isCurrent
        let status = request.flatMap { request in current && authored?.matchesCurrentRequest(request) == true ? authored : nil }
        let reading: MREffectivePolicyPresentation.ReadState = current ? .current : .unavailable
        let input = MREffectivePolicyPresentation.Input(request: request, target: target, settings: settings,
            assistantReady: selectedAssistantReady, readState: reading,
            submission: status?.displayedSubmissionState ?? (request?.hasQueuedMerge == true ? .queued : .none),
            cliHold: MREffectivePolicyPresentation.cliHold(for: row, monitor: self))
        let approval = current ? row.item.approvalProgress : nil
        let questions = lane == "Own" ? settings.businessDecisions(for: target).filter {
            $0.isPending && $0.evidence.request.url == url
        }.prefix(3).map { record in
            AgentQuestionContext.Card.BusinessQuestion(noteID: record.noteID, question: record.currentQuestion.question,
                consequence: record.cardMessage, options: record.question.business?.availableOptions ?? [],
                whereToChoose: String(localized: .BusinessDecisions.decisionOnMac))
        } : []
        let blockers = status.map { status in
            var blockers = status.blockers.map { String(describing: $0) }
            if let observed = row.item.manualMergeBlocker(using: status) {
                let description = String(localized: observed.title)
                if !blockers.contains(description) { blockers.append(description) }
            }
            return blockers
        }
        return .init(lane: lane, project: url.gitLabProjectPath, iid: row.id.iid,
            title: String(GlabService.redactWorkflowEvidence(row.displayTitle).prefix(160)), url: url,
            state: request.map { String(describing: $0.state) }, draft: row.isDraft,
            pipeline: (row.pipelineEvidence?.headPipeline ?? request?.headPipeline)?.status.rawValue,
            pipelineCheckedAt: row.pipelineEvidenceCheckedAt, approvalsCompleted: approval?.completed,
            approvalsRequired: approval?.required,
            unresolvedDiscussions: request?.blockingDiscussionsResolved.map { !$0 },
            privateDrafts: current ? row.item.draftCount : 0,
            effectiveRules: MREffectivePolicyPresentation(input: input).clauses.map { String(localized: $0.message) },
            autoMergeConfigured: input.mergeAllowed,
            eligibleForAutoMerge: status == nil ? nil : row.isEligibleForAutomaticMerge,
            mergeBlockers: blockers, mergeSubmission: input.submission == .none ? nil : input.submission.rawValue,
            gitLabMergeStatus: request?.detailedMergeStatus?.rawValue, gitLabHasConflicts: request?.hasConflicts,
            evidenceCurrent: current, freshness: freshness,
            stoppedRun: lane == "Own" ? agentQuestionStoppedRun(for: row, target: target) : nil,
            businessQuestions: questions.isEmpty ? nil : questions,
            activeAgentStartedAt: row.latestJob?.progressStartedAt(processStarts: settings.assistantProcessStarts))
    }

    private func agentQuestionStoppedRun(for row: MergeRequestBoardSnapshot.Row, target: MRAutomationScope.Target)
        -> AgentQuestionContext.Card.StoppedRun? {
        guard row.stoppedJobNeedsAttention, let job = row.latestJob, let execution = job.operationalExecution,
              job.key.automationTarget == target, job.mergeRequestURL == row.displayURL else { return nil }
        let presentation = MRCardPresentation(row: row, monitor: self, allowsRemoval: false)
        let decisions = BusinessDecisionPresentation(row: row, monitor: self)
        let action = presentation.boardPrimary == .workflow && !decisions.replaces(presentation.humanAction)
            ? presentation.humanAction : nil
        let recovery = action?.retryJob.flatMap(recoverySuggestion(for:))
        let instructions = recovery.flatMap {
            $0.action == .manualSteps ? AssistantRecoveryInstructions(recovery: $0, job: job) : nil
        }
        let primary: AgentQuestionContext.Card.StoppedRun.Action?
        switch action?.action {
        case .retryRun:
            if let recovery, let kind = recovery.action {
                primary = .init(kind: kind.rawValue, label: String(localized: recovery.actionTitle),
                    onClick: String(localized: .AssistantJobs.assistantJobsRecoveryOpen),
                    confirmationLabel: String(localized: recovery.acceptTitle),
                    onConfirmation: String(localized: recovery.confirmationEffect),
                    manualPrerequisite: instructions.map { cleanQuestionEvidence($0.prerequisite) },
                    retryNormallyEffect: String(localized: .AssistantJobs.assistantJobsRecoveryNormalEffect(
                        String(localized: .AssistantJobs.assistantJobsRecoveryRetryNormally))))
            } else if let action {
                primary = .init(kind: "retryRun", label: String(localized: action.actionLabel), onClick: MRActionCTA.retryRun.help)
            } else { primary = nil }
        case .reviewRun:
            let label = String(localized: .MRHumanAction.mrHumanActionActionReviewRun)
            primary = .init(kind: "reviewRun", label: label, onClick: label)
        default: primary = nil
        }
        let runFiles = AssistantRunReclamation.runPath(for: job).flatMap(AssistantRunDirectory.open)
        return .init(state: execution.state, blocker: execution.attentionExplanation.map(cleanQuestionEvidence),
            primaryAction: primary, runResultAvailable: true, runFilesAvailable: runFiles != nil)
    }
}
