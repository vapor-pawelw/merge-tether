import Foundation

/// Local to one authenticated account. The answer stays out of stored job prompts, the journal and MR text.
struct BusinessDecisionRecord: Codable, Equatable, Identifiable, Sendable {
    typealias Question = ReReviewAssessment.Note.ManualDecision

    struct Evidence: Codable, Equatable, Sendable {
        let request: MergeRequestDependencySummary.Context
        let authorID: Int
        let base: String?
        let semanticContext: String
        let fingerprint: String
        let discussionID: String
        let noteID: Int
        let noteRevision: String
        let excerpt: String
        let agentContextRevision: UUID?
        let templateDigest: String

        init?(request: GitLabMergeRequest, discussions: [GitLabMergeRequestDiscussion], noteID: Int,
              agentContextRevision: UUID?, template: String) {
            let threads = GitLabMergeRequestDiscussion.activeForReview(discussions)
            let matches = threads.filter { $0.notes.contains { $0.id == noteID } }
            guard request.isOpen, let head = request.sha, !head.isEmpty, matches.count == 1,
                  let thread = matches.first, let id = thread.id, !id.isEmpty,
                  let note = thread.notes.first(where: { $0.id == noteID }), note.resolved != true,
                  let revision = IgnoredFeedbackSuggestion.revision(of: note),
                  let fingerprint = ReviewVerdict.fingerprint(discussions) else { return nil }
            self.request = .init(request)
            authorID = request.author.id
            base = request.evidenceTarget?.base
            semanticContext = request.semanticContextFingerprint
            self.fingerprint = fingerprint
            discussionID = id
            self.noteID = noteID
            noteRevision = revision
            excerpt = String(GlabService.redactWorkflowEvidence(note.body ?? "").prefix(500))
            self.agentContextRevision = agentContextRevision
            templateDigest = UserAttentionSnapshot.digest(template)
        }

        var canVerify: Bool {
            guard let head = request.head, let base else { return false }
            return GlabService.isFullGitSHA(head) && GlabService.isFullGitSHA(base)
        }

        /// A note revision alone cannot attest to the requirement, branch, remaining discussion or
        /// private instructions that a read-only check considered before a job waited in the queue.
        var digest: String? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(self) else { return nil }
            return UserAttentionSnapshot.digest(String(decoding: data, as: UTF8.self))
        }

        /// A changed head or base needs a new semantic check. A different concern receives no old answer.
        func sameConcern(as other: Self) -> Bool {
            noteID == other.noteID && discussionID == other.discussionID && noteRevision == other.noteRevision
                && authorID == other.authorID && request.url == other.request.url
                && request.projectID == other.request.projectID && request.iid == other.request.iid
                && request.sourceProjectID == other.request.sourceProjectID && request.source == other.request.source
                && request.targetProjectID == other.request.targetProjectID && request.target == other.request.target
        }
    }

    /// The verifier gets only the selected product rule. No unselected recommendation can become consent.
    struct Proposal: Encodable, Sendable {
        let id: UUID
        let noteID: Int
        let requirement: String
        let question: String
        let answer: BusinessDecision.Answer
        let originalHead: String?
        let originalBase: String?
        let rechecking: Bool
    }

    struct Change: Codable, Equatable, Sendable {
        let previousRequirement: String
        let previousQuestion: String
        let previousSource: String
        let previousChoice: String?
        let reason: String
    }

    /// A saved rule is private context immediately. It cannot authorize work or a
    /// reply until the queue checks the live MR with the original permissions.
    struct DeferredCheck: Codable, Equatable, Sendable {
        let assistant: AutomationAssistant?
        let tools: Bool
        let push: Bool
        let ignoredRevision: String
        var requiresRetry = false
    }

    let id: UUID
    let key: MRAgentContextStore.Key
    let question: Question
    let original: Evidence
    var evidence: Evidence
    var answer: BusinessDecision.Answer?
    var change: Change?
    var deferredCheck: DeferredCheck?
    var holdsWork: Bool { isPending || deferredCheck != nil }
    // Resolved threads keep the owner's decision as private context only. Older records were active.
    var sourceResolved: Bool?
    var isContextOnly: Bool { sourceResolved == true }
    var noteID: Int { evidence.noteID }
    var needsComparison: Bool {
        isPending && question.business?.availableOptions.isEmpty == true
    }

    /// Earlier releases kept the old question after withdrawing the options on changed
    /// evidence. Keep it as history, never as the premise of a new written answer.
    var hasPreviousQuestionOnly: Bool {
        guard answer == nil, let change, let business = question.business else { return false }
        return business.options.isEmpty && change.previousQuestion == question.question
            && change.previousRequirement == business.requirement
    }

    var currentQuestion: Question {
        guard hasPreviousQuestionOnly, let change else { return question }
        let title = String(localized: .BusinessDecisions.decisionCurrentQuestion)
        let guidance = String(localized: .BusinessDecisions.decisionReviewChange)
        let latest = change.reason.isEmpty ? guidance : change.reason
        return .init(context: guidance, verifiedFacts: latest, missingEvidence: guidance,
            question: title, mergeImpact: String(localized: .BusinessDecisions.decisionCurrentImpact),
            business: .init(requirement: title, consequence: String(latest.prefix(300)), options: [], sources: []))
    }

    var needsScopeReview: Bool {
        guard answer == nil, let business = question.business else { return false }
        return business.baselineOutcome == nil || business.availableOptions.isEmpty
    }

    var isPending: Bool {
        guard let answer, let business = question.business else { return true }
        return !question.isValid || !answer.isComplete(for: business) || !evidence.canVerify
            || !original.canVerify || !original.sameConcern(as: evidence)
    }

    init(key: MRAgentContextStore.Key, question: Question, evidence: Evidence,
         answer: BusinessDecision.Answer? = nil, change: Change? = nil) {
        id = UUID()
        self.key = key
        self.question = question
        original = evidence
        self.evidence = evidence
        self.answer = answer
        self.change = change
    }

    /// Only a complete user answer may prefill the editor. Recommendations never select a choice.
    var savedSelection: BusinessDecision.Selection {
        var selection = BusinessDecision.Selection()
        guard !isPending, let answer, let business = question.business else { return selection }
        if let option = answer.option, let index = business.availableOptions.firstIndex(of: option) {
            selection.choice = .option(index)
        } else if !business.availableOptions.isEmpty {
            selection.choice = .custom
        }
        if let detail = answer.detail { selection.text = detail }
        return selection
    }

    func newAnswer(for selection: BusinessDecision.Selection) -> BusinessDecision.Answer? {
        guard evidence.canVerify, question.isValid, let business = question.business, let answer = selection.answer(for: business),
              answer != self.answer else { return nil }
        return answer
    }

    func answering(_ selection: BusinessDecision.Selection) -> Self? {
        guard let answer = newAnswer(for: selection) else { return nil }
        var updated = Self(key: key, question: currentQuestion, evidence: evidence, answer: answer)
        updated.sourceResolved = sourceResolved
        return updated
    }

    func proposal(for current: Evidence) -> Proposal? {
        guard !isContextOnly, !isPending, current.canVerify, original.sameConcern(as: current),
              let business = question.business, let answer else { return nil }
        return .init(id: id, noteID: noteID, requirement: business.requirement, question: question.question,
                     answer: answer.redacted, originalHead: original.request.head, originalBase: original.base,
                     rechecking: current != evidence)
    }

    func changed(reason: String) -> Change {
        let previous = [answer?.option?.title, answer?.detail].compactMap { $0 }.joined(separator: "\n")
        return .init(previousRequirement: question.business?.requirement ?? "", previousQuestion: question.question,
              previousSource: evidence.excerpt, previousChoice: previous.isEmpty ? nil : previous,
              reason: String(GlabService.redactWorkflowEvidence(reason).prefix(600)))
    }
}
