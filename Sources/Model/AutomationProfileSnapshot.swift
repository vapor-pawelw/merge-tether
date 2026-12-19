import Foundation

/// Only profile-managed permissions; restoring this leaves account, filters and task configuration intact.
struct AutomationProfileSnapshot: Codable, Equatable, Sendable {
    struct Rule: Codable, Equatable, Sendable {
        let enabled: Bool
        let markDone: Bool
        init(_ rule: AutomationRule) { enabled = rule.isEnabled; markDone = rule.markDoneOnSuccess }
        func apply(to rule: inout AutomationRule) { rule.isEnabled = enabled; rule.markDoneOnSuccess = markDone }
    }

    let packageDecision: AutomationPackageDecision
    let publicActions: Bool
    let verification: Bool
    let reReview: Bool
    let approval: Bool
    let merge: Bool
    let approvalByPrompt: Bool?
    let mergeByPrompt: Bool?
    let mergeAuthorOnly: Bool?
    let mergeWithOtherAssignees: Bool?
    let requiresAssignmentClaim: Bool?
    let followUpPush: Bool
    let ownThreadResolution: Bool
    let acceptedFeedbackResolution: Bool
    let conflicts: Bool
    let tools: Bool
    let conflictPush: Bool
    let pipelineOwnership: Bool
    private(set) var startNewReviews: Bool?
    let publication: AutomationPublicationMode
    let publicationModeBeforeDisabling: AutomationPublicationMode?
    let rulesBeforePublishAll: PausedPublicationRules?
    let independentPublicationRules: Bool?
    let requireAI: Bool
    let botReplies: Bool?
    let otherReviewThreadReplies: Bool?
    private var reviewStartConfirmation: Bool?
    let reviewRule: Rule
    let feedbackRule: Rule
    let eventModes: [String: MergeWorkflowMode]
    let infrastructureRetry: Bool

    init(_ configuration: AutomationSettings) {
        packageDecision = configuration.packageDecision
        publicActions = configuration.allowAutomaticPublicActions
        verification = configuration.autoVerifyReReview
        reReview = configuration.autoReReviewEnabled
        approval = configuration.autoApproveEnabled
        merge = configuration.autoMergeEnabled
        approvalByPrompt = configuration.autoApproveMode == .prompt
        mergeByPrompt = configuration.autoMergeMode == .prompt
        mergeAuthorOnly = configuration.autoMergeAuthorOnly
        mergeWithOtherAssignees = configuration.autoMergeWithOtherAssignees ? true : nil
        requiresAssignmentClaim = configuration.requiresAssignmentClaim
        followUpPush = configuration.allowFollowUpPush
        ownThreadResolution = configuration.autoResolveOwnReviewThreads
        acceptedFeedbackResolution = configuration.autoResolveAcceptedFeedback
        conflicts = configuration.conflictTasksEnabled
        tools = configuration.allowAssistantTools
        conflictPush = configuration.allowConflictPush
        pipelineOwnership = configuration.autoClaimPipelineFailures
        startNewReviews = configuration.startNewReviewsAutomatically
        publication = configuration.publicationMode
        publicationModeBeforeDisabling = configuration.publicationModeBeforeDisabling
        rulesBeforePublishAll = configuration.rulesBeforePublishAll
        independentPublicationRules = configuration.hasIndependentPublicationRules ? true : nil
        requireAI = configuration.publicationRestrictions.requireAI
        botReplies = configuration.publicationRestrictions.allowBotReplies
        otherReviewThreadReplies = configuration.publishOtherReviewThreadReplies ? true : nil
        reviewStartConfirmation = nil
        reviewRule = Rule(configuration.reviewRequested)
        feedbackRule = Rule(configuration.authorFeedback)
        eventModes = Dictionary(uniqueKeysWithValues: MergeWorkflowTrigger.allCases.map { ($0.rawValue, configuration.workflowRules[$0].mode) })
        infrastructureRetry = configuration.workflowRules[.pipelineFailure].retryInfrastructureFailure
    }

    func normalizingReviewStart() -> Self {
        guard let reviewStartConfirmation else { return self }
        var normalized = self
        normalized.startNewReviews = startNewReviews ?? !reviewStartConfirmation
        normalized.reviewStartConfirmation = nil
        return normalized
    }

    var isValid: Bool {
        packageDecision == .enabled
            && Set(eventModes.keys) == Set(MergeWorkflowTrigger.allCases.map(\.rawValue))
            && MergeWorkflowTrigger.allCases.allSatisfy { trigger in
                eventModes[trigger.rawValue].map { trigger.allowedModes.contains($0) } == true
            }
    }

    static func custom(from configuration: AutomationSettings) -> Self? {
        configuration.hasAutomaticActionConsent && configuration.matchingPreset == nil ? Self(configuration) : nil
    }

    static func remembering(previous: AutomationSettings, current: AutomationSettings, last: Self?) -> Self? {
        custom(from: current) ?? custom(from: previous) ?? last
    }

    func apply(to configuration: inout AutomationSettings) {
        guard isValid else { return }
        configuration.packageDecision = packageDecision
        configuration.allowAutomaticPublicActions = publicActions
        configuration.autoVerifyReReview = verification
        configuration.autoReReviewEnabled = reReview
        configuration.autoApproveEnabled = approval
        configuration.autoMergeEnabled = merge
        configuration.autoApprovePrompt.required = approvalByPrompt == true
        configuration.autoMergePrompt.required = mergeByPrompt == true
        configuration.autoMergeAuthorOnly = mergeAuthorOnly ?? true
        configuration.autoMergeWithOtherAssignees = mergeWithOtherAssignees ?? false
        configuration.requiresAssignmentClaim = requiresAssignmentClaim ?? true
        configuration.allowFollowUpPush = followUpPush
        configuration.autoResolveOwnReviewThreads = ownThreadResolution
        configuration.autoResolveAcceptedFeedback = acceptedFeedbackResolution
        configuration.conflictTasksEnabled = conflicts
        configuration.allowAssistantTools = tools
        configuration.allowConflictPush = conflictPush
        configuration.autoClaimPipelineFailures = pipelineOwnership
        configuration.startNewReviewsAutomatically = startNewReviews ?? reviewStartConfirmation.map { !$0 } ?? true
        configuration.restoreProfilePublication(from: self)
        reviewRule.apply(to: &configuration.reviewRequested)
        feedbackRule.apply(to: &configuration.authorFeedback)
        for trigger in MergeWorkflowTrigger.allCases {
            if let mode = eventModes[trigger.rawValue] { configuration.workflowRules[trigger].mode = mode }
        }
        configuration.workflowRules[.pipelineFailure].retryInfrastructureFailure = infrastructureRetry
    }
}
