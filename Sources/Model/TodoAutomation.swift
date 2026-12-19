import Foundation

enum AutomationAssistant: String, CaseIterable, Codable, Sendable, Identifiable {
    case codex
    case claude
    case opencode
    var id: String { rawValue }

    var displayName: LocalizedStringResource {
        switch self {
        case .codex: .Settings.settingsAutomationAssistantCodex
        case .claude: .Settings.settingsAutomationAssistantClaude
        case .opencode: .Settings.settingsAutomationAssistantOpenCode
        }
    }
}

enum AutomationRunner: String, Codable, Sendable {
    case assistant
    case shell
}

protocol AgentModel: CaseIterable, Hashable {
    var name: String { get }
}

extension AgentModel {
    func pickerOptions(recommended: [Self], showAll: Bool) -> [Self] {
        if showAll { return Array(Self.allCases) }
        return recommended.contains(self) ? recommended : recommended + [self]
    }
}

enum CodexReviewModel: String, AgentModel, Codable, Sendable {
    case sol62 = "gpt-6.2-sol"
    case astra63 = "gpt-6.3-astra"
    case astra62 = "gpt-6.2-astra"
    case sol = "gpt-6.1-sol"
    case astra = "gpt-6-astra"
    case terra = "gpt-6.1-terra"
    case luna = "gpt-6-luna"
    case luna56 = "gpt-5.6-luna"

    static let recommendedForCoding: [Self] = [.sol62, .astra63]
    static let recommendedForVerification: [Self] = [.luna, .terra, .sol62]

    var name: String {
        switch self {
        case .sol62: "GPT-6.2 Sol"
        case .astra63: "GPT-6.3 Astra"
        case .astra62: "GPT-6.2 Astra"
        case .sol: "GPT-6.1 Sol"
        case .astra: "GPT-6 Astra"
        case .terra: "GPT-6.1 Terra"
        case .luna: "GPT-6 Luna"
        case .luna56: "GPT-5.6 Luna"
        }
    }
}

enum ClaudeModel: String, AgentModel, Codable, Sendable {
    case fable = "claude-fable-5-2"
    case opus = "claude-opus-5-5"
    case sonnet = "claude-sonnet-5-5"
    case haiku = "claude-haiku-5-5"

    static let recommendedForCoding: [Self] = [.opus, .fable]
    static let recommendedForVerification: [Self] = [.haiku, .sonnet, .opus]

    var name: String {
        switch self {
        case .fable: "Claude Fable 5.2"
        case .opus: "Claude Opus 5.5"
        case .sonnet: "Claude Sonnet 5.5"
        case .haiku: "Claude Haiku 5.5"
        }
    }
}

enum VerificationThinking: String, CaseIterable, Codable, Sendable {
    case low, medium, high

    var name: LocalizedStringResource {
        switch self {
        case .low: .Settings.settingsAutomationThinkingLow
        case .medium: .Settings.settingsAutomationThinkingMedium
        case .high: .Settings.settingsAutomationThinkingHigh
        }
    }
}

enum CodexReviewThinking: String, CaseIterable, Codable, Sendable {
    case low, medium, high, xhigh, max

    var name: LocalizedStringResource {
        switch self {
        case .low: .Settings.settingsAutomationThinkingLow
        case .medium: .Settings.settingsAutomationThinkingMedium
        case .high: .Settings.settingsAutomationThinkingHigh
        case .xhigh: .Settings.settingsAutomationThinkingExtraHigh
        case .max: .Settings.settingsAutomationThinkingMax
        }
    }
}

struct AutomationRule: Codable, Equatable, Sendable {
    var isEnabled = false
    var runner: AutomationRunner = .assistant
    var command = ""
    var projects = ""
    var markDoneOnSuccess = false
    var titleTemplate = "{repo} !{iid} ({author})"
    var promptTemplate: String

    init(promptTemplate: String) {
        self.promptTemplate = promptTemplate
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(promptTemplate: try values.decode(String.self, forKey: .promptTemplate))
        isEnabled = try values.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        runner = try values.decodeIfPresent(AutomationRunner.self, forKey: .runner) ?? .assistant
        command = try values.decodeIfPresent(String.self, forKey: .command) ?? ""
        projects = try values.decodeIfPresent(String.self, forKey: .projects) ?? ""
        titleTemplate = try values.decodeIfPresent(String.self, forKey: .titleTemplate) ?? titleTemplate
        markDoneOnSuccess = try values.decodeIfPresent(Bool.self, forKey: .markDoneOnSuccess) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, runner, command, projects, titleTemplate, promptTemplate, markDoneOnSuccess
    }

    var isConfigured: Bool {
        switch runner {
        case .assistant:
            !titleTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !promptTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .shell:
            !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !MergeWorkflowRule.projectPaths(projects).isEmpty
        }
    }

    func includes(project: String) -> Bool {
        let paths = MergeWorkflowRule.projectPaths(projects)
        return paths.contains(project) || (runner == .assistant && paths.isEmpty)
    }
}

enum AutomationPreset: String, CaseIterable, Codable, Hashable, Sendable {
    case full, checkpoints, manual, safe, trusted

    static let allCases: [Self] = [.safe, .trusted, .full]

    var defaultPublicationMode: AutomationPublicationMode {
        switch self {
        case .full: .all
        case .checkpoints, .trusted: .aiReplies
        case .manual, .safe: .manual
        }
    }

    var defaultPublishOtherReviewThreadReplies: Bool { self == .full }
}

enum AutomationPublicationMode: String, CaseIterable, Codable, Hashable, Sendable {
    // The persisted "manual" value has always meant private drafts.
    case all, filtered, aiReplies, manual, disabled
}

/// Only needed when saved exceptions alone cannot reconstruct the previous permissions.
struct PausedPublicationRules: Codable, Equatable, Sendable {
    let mode: AutomationPublicationMode
    let independent: Bool
}

enum AutoApprovalThreshold: String, Codable, Sendable {
    case noMajorIssues, noCodeIssues, noIssues

    var title: LocalizedStringResource {
        switch self {
        case .noMajorIssues: .Settings.settingsAutomationApprovalNoMajorIssues
        case .noCodeIssues: .Settings.settingsAutomationApprovalNoCodeIssues
        case .noIssues: .Settings.settingsAutomationApprovalNoIssues
        }
    }
}

struct CodingAgentPreferences: Equatable, Sendable {
    var selectedAssistant: AutomationAssistant?
    var codexReviewModel: CodexReviewModel
    var codexReviewThinking: CodexReviewThinking
    var claudeCodingModel: ClaudeModel
    var claudeCodingThinking: CodexReviewThinking
    var openCodeModel: String
    var codexVerificationModel: CodexReviewModel
    var claudeVerificationModel: ClaudeModel
    var verificationThinking: VerificationThinking
    var workerExecutionTimeout: WorkerExecutionTimeout
}

struct AutomationSettings: Codable, Equatable, Sendable {
    var publicationRestrictions = AutomaticPublicationRestrictions()
    var publishOtherReviewThreadReplies = false
    var baselinePreset: AutomationPreset?
    var autoVerifyReReview = true
    var codexVerificationModel: CodexReviewModel = .luna
    var claudeVerificationModel: ClaudeModel = .haiku
    var verificationThinking: VerificationThinking = .high
    private var customAICommentCriteria: String?

    var aiCommentCriteria: String {
        get { customAICommentCriteria ?? AICommentOriginAssessor.criteriaInstructions }
        set { customAICommentCriteria = newValue == AICommentOriginAssessor.criteriaInstructions ? nil : newValue }
    }

    var aiCommentCriteriaOverride: String? {
        guard let customAICommentCriteria, !customAICommentCriteria.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              customAICommentCriteria != AICommentOriginAssessor.criteriaInstructions else { return nil }
        return customAICommentCriteria
    }
    var assistant: AutomationAssistant = .codex {
        didSet { assistantSelectionCleared = false }
    }
    private var assistantSelectionCleared = false
    var selectedAssistant: AutomationAssistant? {
        get { assistantSelectionCleared ? nil : assistant }
        set {
            if let newValue { assistant = newValue }
            else { assistantSelectionCleared = true }
        }
    }
    var codexReviewModel: CodexReviewModel = .sol62
    var codexReviewThinking: CodexReviewThinking = .high
    var claudeCodingModel: ClaudeModel = .opus
    var claudeCodingThinking: CodexReviewThinking = .high
    var openCodeModel = ""
    var workerExecutionTimeout = WorkerExecutionTimeout()
    var codingAgentPreferences: CodingAgentPreferences {
        get {
            .init(selectedAssistant: selectedAssistant, codexReviewModel: codexReviewModel,
                codexReviewThinking: codexReviewThinking, claudeCodingModel: claudeCodingModel,
                claudeCodingThinking: claudeCodingThinking, openCodeModel: openCodeModel, codexVerificationModel: codexVerificationModel,
                claudeVerificationModel: claudeVerificationModel, verificationThinking: verificationThinking,
                workerExecutionTimeout: workerExecutionTimeout)
        }
        set {
            selectedAssistant = newValue.selectedAssistant
            codexReviewModel = newValue.codexReviewModel
            codexReviewThinking = newValue.codexReviewThinking
            claudeCodingModel = newValue.claudeCodingModel
            claudeCodingThinking = newValue.claudeCodingThinking
            openCodeModel = newValue.openCodeModel
            codexVerificationModel = newValue.codexVerificationModel
            claudeVerificationModel = newValue.claudeVerificationModel
            verificationThinking = newValue.verificationThinking
            workerExecutionTimeout = newValue.workerExecutionTimeout
        }
    }
    var assistantWorkspace = ""
    var autoMergeEnabled = false
    var autoMergePrompt = AutomaticActionPrompt()
    var autoMergeMode: AutomaticActionMode {
        get { autoMergePrompt.mode(enabled: autoMergeEnabled) }
        set {
            autoMergeEnabled = newValue != .off
            autoMergePrompt.required = newValue == .prompt
        }
    }
    var autoMergeAuthorOnly = true
    var requiresAssignmentClaim: Bool {
        get { scope.requiresAssignmentClaim }
        set { scope.requiresAssignmentClaim = newValue }
    }
    var autoMergeWithOtherAssignees = false
    var autoReReviewEnabled = false
    /// Stored publication flags stay compatible; the selected profile determines new defaults.
    var publishDraftsWithoutConfirmation = false {
        didSet { publicationPolicyMode = nil }
    }
    /// Explicit modes distinguish unconditional publication from legacy filtered flags.
    private var publicationPolicyMode: AutomationPublicationMode?
    private(set) var publicationModeBeforeDisabling: AutomationPublicationMode?
    private(set) var rulesBeforePublishAll: PausedPublicationRules?
    // Old saved rules remain gated by the public-actions setting until explicitly edited or reset.
    private(set) var hasIndependentPublicationRules = false

    var publicationMode: AutomationPublicationMode {
        get {
            if let publicationPolicyMode { return publicationPolicyMode }
            if publishDraftsWithoutConfirmation {
                return publicationRestrictions.hasConditions ? .filtered : .all
            }
            return publishAIRepliesWithoutConfirmation ? .aiReplies : .manual
        }
        set {
            switch newValue {
            case .all:
                publishDraftsWithoutConfirmation = true
                publishAIRepliesWithoutConfirmation = true
            case .filtered:
                publishDraftsWithoutConfirmation = true
                publishAIRepliesWithoutConfirmation = false
            case .aiReplies:
                publishDraftsWithoutConfirmation = false
                publishAIRepliesWithoutConfirmation = true
            case .manual, .disabled:
                publishDraftsWithoutConfirmation = false
                publishAIRepliesWithoutConfirmation = false
            }
            publicationPolicyMode = newValue
            publicationModeBeforeDisabling = nil
            if newValue != .disabled && newValue != .all { rulesBeforePublishAll = nil }
        }
    }

    /// Keep the persisted mode authoritative for workers and older installations.
    var autoReplyEnabled: Bool {
        get { publicationMode != .disabled }
        set {
            guard newValue != autoReplyEnabled else { return }
            if newValue {
                publicationMode = publicationModeBeforeDisabling ?? .manual
            } else {
                let previous = publicationMode
                publicationMode = .disabled
                publicationModeBeforeDisabling = previous
            }
        }
    }

    mutating func setPublishAllComments(_ enabled: Bool) {
        guard autoReplyEnabled, enabled != publishesAllComments else { return }
        if enabled {
            // Legacy AI settings can be implicit. Drafts and the public-actions
            // switch can also leave saved rules inactive. Restore either exactly.
            if publicationMode != publicationRestrictions.conditionalMode
                || (!allowAutomaticPublicActions && !hasIndependentPublicationRules) {
                rulesBeforePublishAll = .init(mode: publicationMode, independent: hasIndependentPublicationRules)
            }
            configurePublicationRulesIndependently()
            publicationMode = .all
        } else if let previous = rulesBeforePublishAll {
            hasIndependentPublicationRules = previous.independent
            publicationMode = previous.mode
        } else {
            publicationMode = publicationRestrictions.conditionalMode
        }
    }

    /// Whether any of these drafts could be published without the user's confirmation.
    /// The AI-feedback rule only ever covers replies in existing threads.
    func publishesAutomatically(any drafts: [GitLabDraftNote]) -> Bool {
        guard hasGlobalPublicationConsent else { return false }
        return switch publicationMode {
        case .all: true
        case .filtered:
            publicationRestrictions.hasConditions
                && (!(publicationRestrictions.requireAI || publicationRestrictions.allowBotReplies || !publicationRestrictions.sourceCommentAuthors.isEmpty)
                    || drafts.contains { $0.discussionID != nil })
        case .aiReplies: drafts.contains { $0.discussionID != nil }
        case .manual, .disabled: false
        }
    }
    /// Publishes only verified replies to AI feedback; general findings still wait for confirmation.
    var publishAIRepliesWithoutConfirmation = true {
        didSet { publicationPolicyMode = nil }
    }
    /// Off unless a delivering profile or the user turns it on; a review verdict alone never approves.
    var autoApproveEnabled = false
    var autoApprovePrompt = AutomaticActionPrompt()
    var autoApproveMode: AutomaticActionMode {
        get { autoApprovePrompt.mode(enabled: autoApproveEnabled) }
        set {
            autoApproveEnabled = newValue != .off
            autoApprovePrompt.required = newValue == .prompt
        }
    }
    /// The strictest threshold unless the user chose another one. Stored choices are preserved.
    var autoApprovalThreshold: AutoApprovalThreshold = .noMajorIssues
    var autoResolveOwnReviewThreads = true
    var autoResolveAcceptedFeedback = true
    var autoMergeProjects = ""
    var conflictTasksEnabled = false
    var allowConflictPush = false
    /// Independent of conflict resolution: author follow-ups may push verified in-scope corrections.
    var allowFollowUpPush = true
    /// Claim unreserved failed-pipeline work automatically; independent of push permission.
    var autoClaimPipelineFailures = false
    /// A review candidate that just arrived in Reviewing starts its review without a click.
    /// Otherwise it waits, with its automation paused, until the user starts it.
    var startNewReviewsAutomatically = true
    var conflictPushProjects = ""
    var allowAssistantTools = false
    var assistantToolProjects = ""
    var packageDecision: AutomationPackageDecision = .undecided
    var hasAutomaticActionConsent: Bool { packageDecision == .enabled && !isGloballySuspended }
    /// The app-wide killswitch makes the app behave as Manual without changing persisted settings or presets.
    var isGloballySuspended: Bool {
        get { scope.isGloballySuspended }
        set { scope.isGloballySuspended = newValue }
    }
    /// The configured automation as it would run with the global killswitch on.
    var ignoringGlobalSuspension: Self {
        var configured = self
        configured.isGloballySuspended = false
        return configured
    }

    /// Reasoning effort the coding agent uses for review and repair work with the given CLI.
    func codingThinking(for assistant: AutomationAssistant) -> CodexReviewThinking {
        assistant == .codex ? codexReviewThinking : claudeCodingThinking
    }

    func verificationModel(for assistant: AutomationAssistant) -> String {
        switch assistant {
        case .codex: codexVerificationModel.rawValue
        case .claude: claudeVerificationModel.rawValue
        case .opencode: openCodeModel
        }
    }

    func codingModel(for assistant: AutomationAssistant) -> String {
        switch assistant {
        case .codex: codexReviewModel.rawValue
        case .claude: claudeCodingModel.rawValue
        case .opencode: openCodeModel
        }
    }

    /// Identifies the coding policy so a changed model or effort invalidates cached repair outcomes.
    var codingPolicy: String {
        let model = codingModel(for: assistant)
        let policy = "\(assistant.rawValue)|\(model)"
        return assistant == .opencode ? policy : policy + "|\(codingThinking(for: assistant).rawValue)"
    }

    // Job permissions describe what a worker may do. A job the user starts needs the permission and a chosen
    // preset (Manual included), so untouched defaults never grant writes; an automatic job also needs
    // automation consent (a non-Manual preset and the global switch on).

    private func permitsJobWrites(manual: Bool) -> Bool {
        manual ? packageDecision != .undecided : hasAutomaticPublicActionConsent
    }

    func permitsFollowUpPush(manual: Bool) -> Bool {
        allowFollowUpPush && permitsJobWrites(manual: manual)
    }

    func permitsOwnThreadResolution(manual: Bool) -> Bool {
        autoResolveOwnReviewThreads && permitsJobWrites(manual: manual)
    }
    var allowAutomaticPublicActions = true
    var hasAutomaticPublicActionConsent: Bool { hasAutomaticActionConsent && allowAutomaticPublicActions }
    var hasGlobalPublicationConsent: Bool {
        hasAutomaticActionConsent && (allowAutomaticPublicActions || hasIndependentPublicationRules)
    }

    mutating func configurePublicationRulesIndependently() {
        if !allowAutomaticPublicActions { hasIndependentPublicationRules = true }
    }

    mutating func restoreProfilePublication(from snapshot: AutomationProfileSnapshot) {
        publicationMode = snapshot.publication
        publicationModeBeforeDisabling = snapshot.publicationModeBeforeDisabling
        rulesBeforePublishAll = snapshot.rulesBeforePublishAll
        hasIndependentPublicationRules = snapshot.independentPublicationRules ?? false
        publicationRestrictions.requireAI = snapshot.requireAI
        publicationRestrictions.allowBotReplies = snapshot.botReplies ?? false
        publishOtherReviewThreadReplies = snapshot.otherReviewThreadReplies ?? false
    }

    var workflowRules = MergeWorkflowRules()
    var scope = MRAutomationScope()
    private var assistantDefaultsVersion = 1
    private var projectPermissionsVersion = 1

    var requireReviewStartConfirmation: Bool {
        get { !startNewReviewsAutomatically }
        set { startNewReviewsAutomatically = !newValue }
    }

    private static let previousReviewPrompt = """
        Review the GitLab merge request at {url} using the installed MR skill and repository instructions.
        Verify findings against the current head and save warranted comments as private GitLab drafts via glab.
        """

    var reviewRequested = AutomationRule(promptTemplate: """
        Review the change at {url} using the installed review skill and repository instructions.
        Verify findings against the current head and save warranted comments as private review drafts.
        """)

    var authorFeedback = AutomationRule(promptTemplate: """
        Follow up on @{actorUsername}'s feedback on my merge request at {url} using the installed MR skill.
        Implement, test, commit and push justified fixes when follow-up push is enabled. Re-fetch the remote MR head and verify the claimed code before saving private reply drafts. If push is off, pending or failed, report the result in the run summary and save no completion drafts.
        """)

    private static let previousFeedbackPrompt = """
        Follow up on @{actorUsername}'s feedback on my merge request at {url} using the installed MR skill.
        Implement, test, commit and push justified fixes when follow-up push is enabled. Re-fetch the remote MR head and verify the claimed code before saving private reply drafts. If push is off, pending or failed, report in chat only and save no completion drafts.
        """

    init() {}

    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        publicationRestrictions = try values.decodeIfPresent(AutomaticPublicationRestrictions.self, forKey: .publicationRestrictions) ?? .init()
        baselinePreset = try values.decodeIfPresent(AutomationPreset.self, forKey: .baselinePreset)
        autoClaimPipelineFailures = try values.decodeIfPresent(Bool.self, forKey: .autoClaimPipelineFailures)
            ?? (baselinePreset == .full)
        projectPermissionsVersion = try values.decodeIfPresent(Int.self, forKey: .projectPermissionsVersion) ?? 0
        autoVerifyReReview = try values.decodeIfPresent(Bool.self, forKey: .autoVerifyReReview) ?? true
        codexVerificationModel = (try? values.decode(CodexReviewModel.self, forKey: .codexVerificationModel)) ?? .luna
        claudeVerificationModel = (try? values.decode(ClaudeModel.self, forKey: .claudeVerificationModel)) ?? .haiku
        verificationThinking = (try? values.decode(VerificationThinking.self, forKey: .verificationThinking)) ?? .high
        customAICommentCriteria = try? values.decode(String.self, forKey: .aiCommentCriteria)
        customAICommentCriteria = aiCommentCriteriaOverride
        assistant = try values.decodeIfPresent(AutomationAssistant.self, forKey: .assistant) ?? assistant
        assistantSelectionCleared = try values.decodeIfPresent(Bool.self, forKey: .assistantSelectionCleared) ?? false
        codexReviewModel = (try? values.decode(CodexReviewModel.self, forKey: .codexReviewModel)) ?? codexReviewModel
        codexReviewThinking = (try? values.decode(CodexReviewThinking.self, forKey: .codexReviewThinking)) ?? codexReviewThinking
        claudeCodingModel = (try? values.decode(ClaudeModel.self, forKey: .claudeCodingModel)) ?? claudeCodingModel
        claudeCodingThinking = (try? values.decode(CodexReviewThinking.self, forKey: .claudeCodingThinking)) ?? claudeCodingThinking
        openCodeModel = try values.decodeIfPresent(String.self, forKey: .openCodeModel) ?? ""
        workerExecutionTimeout = (try? values.decode(WorkerExecutionTimeout.self, forKey: .workerExecutionTimeout)) ?? .init()
        assistantWorkspace = try values.decodeIfPresent(String.self, forKey: .assistantWorkspace) ?? assistantWorkspace
        autoMergeEnabled = try values.decodeIfPresent(Bool.self, forKey: .autoMergeEnabled) ?? false
        autoMergePrompt = try values.decodeIfPresent(AutomaticActionPrompt.self, forKey: .autoMergePrompt) ?? .init()
        autoApprovePrompt = try values.decodeIfPresent(AutomaticActionPrompt.self, forKey: .autoApprovePrompt) ?? .init()
        let storedAuthorOnly = try values.decodeIfPresent(Bool.self, forKey: .autoMergeAuthorOnly)
        let storedSharedAutoMerge = try values.decodeIfPresent(Bool.self, forKey: .autoMergeWithOtherAssignees)
        autoReReviewEnabled = try values.decodeIfPresent(Bool.self, forKey: .autoReReviewEnabled) ?? false
        publishDraftsWithoutConfirmation = try values.decodeIfPresent(Bool.self, forKey: .publishDraftsWithoutConfirmation) ?? false
        autoResolveOwnReviewThreads = try values.decodeIfPresent(Bool.self, forKey: .autoResolveOwnReviewThreads) ?? true
        autoResolveAcceptedFeedback = try values.decodeIfPresent(Bool.self, forKey: .autoResolveAcceptedFeedback) ?? true
        // Every encoded blob stores this key, so its value is preserved. A blob without it predates
        // the setting; it inherits only an explicitly stored delivering profile, otherwise it stays off.
        if let stored = try values.decodeIfPresent(Bool.self, forKey: .autoApproveEnabled) {
            autoApproveEnabled = stored
        }
        if let threshold = try values.decodeIfPresent(String.self, forKey: .autoApprovalThreshold) {
            autoApprovalThreshold = AutoApprovalThreshold(rawValue: threshold) ?? .noIssues
        }
        autoMergeProjects = try values.decodeIfPresent(String.self, forKey: .autoMergeProjects) ?? ""
        conflictTasksEnabled = try values.decodeIfPresent(Bool.self, forKey: .conflictTasksEnabled) ?? false
        allowFollowUpPush = try values.decodeIfPresent(Bool.self, forKey: .allowFollowUpPush) ?? true
        allowConflictPush = try values.decodeIfPresent(Bool.self, forKey: .allowConflictPush) ?? false
        conflictPushProjects = try values.decodeIfPresent(String.self, forKey: .conflictPushProjects) ?? ""
        allowAssistantTools = try values.decodeIfPresent(Bool.self, forKey: .allowAssistantTools) ?? false
        assistantToolProjects = try values.decodeIfPresent(String.self, forKey: .assistantToolProjects) ?? ""
        packageDecision = try values.decodeIfPresent(AutomationPackageDecision.self, forKey: .packageDecision) ?? .undecided
        let requiresStartConfirmation = try values.decodeIfPresent(Bool.self, forKey: .requireReviewStartConfirmation)
        startNewReviewsAutomatically = try values.decodeIfPresent(Bool.self, forKey: .startNewReviewsAutomatically)
            ?? requiresStartConfirmation.map { !$0 }
            ?? (packageDecision == .enabled)
        if !values.contains(.autoApproveEnabled) {
            let storedPreset = (try? values.decodeIfPresent(AutomationPreset.self, forKey: .selectedPreset)) ?? nil
            autoApproveEnabled = packageDecision == .enabled && (storedPreset == .trusted || storedPreset == .full)
        }
        allowAutomaticPublicActions = try values.decodeIfPresent(Bool.self, forKey: .allowAutomaticPublicActions) ?? true
        publishAIRepliesWithoutConfirmation = try values.decodeIfPresent(Bool.self, forKey: .publishAIRepliesWithoutConfirmation)
            ?? (packageDecision != .disabled)
        if packageDecision == .disabled {
            if !values.contains(.allowFollowUpPush) { allowFollowUpPush = false }
            if !values.contains(.autoResolveOwnReviewThreads) { autoResolveOwnReviewThreads = false }
        }
        workflowRules = try values.decodeIfPresent(MergeWorkflowRules.self, forKey: .workflowRules) ?? MergeWorkflowRules()
        scope = try values.decodeIfPresent(MRAutomationScope.self, forKey: .scope) ?? MRAutomationScope()
        if var storedReview = try values.decodeIfPresent(AutomationRule.self, forKey: .reviewRequested) {
            if storedReview.promptTemplate == Self.previousReviewPrompt {
                storedReview.promptTemplate = reviewRequested.promptTemplate
            }
            reviewRequested = storedReview
        }
        if var storedFeedback = try values.decodeIfPresent(AutomationRule.self, forKey: .authorFeedback) {
            if storedFeedback.promptTemplate == Self.previousFeedbackPrompt {
                storedFeedback.promptTemplate = authorFeedback.promptTemplate
            }
            authorFeedback = storedFeedback
        }
        let storedDefaults = try values.decodeIfPresent(Int.self, forKey: .assistantDefaultsVersion) ?? 0
        if storedDefaults == 0, hasAutomaticActionConsent {
            let previousReReview = autoReReviewEnabled
            let previousConflicts = conflictTasksEnabled
            let previousReview = reviewRequested
            let previousFeedback = authorFeedback
            enableAssistantDefaults()
            if values.contains(.autoReReviewEnabled) { autoReReviewEnabled = previousReReview }
            if values.contains(.conflictTasksEnabled) { conflictTasksEnabled = previousConflicts }
            if let stored = try? values.nestedContainer(keyedBy: RuleMigrationKeys.self, forKey: .reviewRequested) {
                if stored.contains(.isEnabled) { reviewRequested.isEnabled = previousReview.isEnabled }
                if stored.contains(.markDoneOnSuccess) { reviewRequested.markDoneOnSuccess = previousReview.markDoneOnSuccess }
            }
            if let stored = try? values.nestedContainer(keyedBy: RuleMigrationKeys.self, forKey: .authorFeedback) {
                if stored.contains(.isEnabled) { authorFeedback.isEnabled = previousFeedback.isEnabled }
                if stored.contains(.markDoneOnSuccess) { authorFeedback.markDoneOnSuccess = previousFeedback.markDoneOnSuccess }
            }
        }
        assistantDefaultsVersion = max(assistantDefaultsVersion, storedDefaults)
        if projectPermissionsVersion < 1 {
            // Empty lists previously granted nothing. An upgrade must not turn
            // an ineffective old toggle into permission for every repository.
            if MergeWorkflowRule.projectPaths(assistantToolProjects).isEmpty { allowAssistantTools = false }
            if MergeWorkflowRule.projectPaths(conflictPushProjects).isEmpty { allowConflictPush = false }
            if MergeWorkflowRule.projectPaths(autoMergeProjects).isEmpty { autoMergeEnabled = false }
        }
        projectPermissionsVersion = 1
        publicationPolicyMode = try values.decodeIfPresent(AutomationPublicationMode.self, forKey: .publicationPolicyMode)
        publicationModeBeforeDisabling = try values.decodeIfPresent(AutomationPublicationMode.self, forKey: .publicationModeBeforeDisabling)
        rulesBeforePublishAll = try values.decodeIfPresent(PausedPublicationRules.self, forKey: .rulesBeforePublishAll)
        hasIndependentPublicationRules = try values.decodeIfPresent(Bool.self, forKey: .hasIndependentPublicationRules) ?? false
        if publicationPolicyMode == nil, publicationMode == .filtered {
            // Removing a legacy condition must not revive the old publish-all flag.
            publicationPolicyMode = .filtered
        }
        // A new source condition must not reinterpret the legacy publish-all flag.
        let loadedPublicationMode = publicationMode
        let storedOtherThreadPublication = try values.decodeIfPresent(Bool.self, forKey: .publishOtherReviewThreadReplies)
        let selectedPreset: AutomationPreset?
        if values.contains(.selectedPreset) {
            selectedPreset = try values.decodeIfPresent(AutomationPreset.self, forKey: .selectedPreset)
        } else {
            selectedPreset = AutomationPreset.allCases.first { preset in
                var candidate = self
                candidate.publicationMode = loadedPublicationMode
                candidate.autoMergeWithOtherAssignees = storedSharedAutoMerge ?? (preset == .full)
                candidate.autoMergeAuthorOnly = storedAuthorOnly ?? (preset != .full)
                candidate.requiresAssignmentClaim = scope.assignedOwnershipConfirmation ?? (preset != .full)
                candidate.publicationRestrictions.allowBotReplies = AutomaticPublicationRestrictions.defaults(for: preset).allowBotReplies
                candidate.publishOtherReviewThreadReplies = storedOtherThreadPublication ?? preset.defaultPublishOtherReviewThreadReplies
                return candidate.matchingPreset == preset
            }
        }
        publishOtherReviewThreadReplies = storedOtherThreadPublication ?? selectedPreset?.defaultPublishOtherReviewThreadReplies ?? false
        let restrictionKeys = try values.decodeIfPresent(PublicationMigration.self, forKey: .publicationRestrictions)
        if restrictionKeys?.allowBotReplies == nil {
            let botReplies = AutomaticPublicationRestrictions.defaults(for: selectedPreset).allowBotReplies
            if botReplies != publicationRestrictions.allowBotReplies { publicationMode = loadedPublicationMode }
            publicationRestrictions.allowBotReplies = botReplies
        }
        let maxProfile = packageDecision == .enabled && selectedPreset == .full
        autoMergeWithOtherAssignees = storedSharedAutoMerge ?? maxProfile
        autoMergeAuthorOnly = storedAuthorOnly ?? !maxProfile
        requiresAssignmentClaim = scope.assignedOwnershipConfirmation ?? !maxProfile
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(assistant, forKey: .assistant)
        if assistantSelectionCleared { try values.encode(true, forKey: .assistantSelectionCleared) }
        try values.encodeIfPresent(assistantWorkspace, forKey: .assistantWorkspace)
        try values.encodeIfPresent(autoMergeEnabled, forKey: .autoMergeEnabled)
        try values.encode(autoMergePrompt, forKey: .autoMergePrompt)
        try values.encode(autoApprovePrompt, forKey: .autoApprovePrompt)
        try values.encode(autoMergeAuthorOnly, forKey: .autoMergeAuthorOnly)
        try values.encodeIfPresent(autoMergeWithOtherAssignees, forKey: .autoMergeWithOtherAssignees)
        try values.encodeIfPresent(conflictTasksEnabled, forKey: .conflictTasksEnabled)
        try values.encodeIfPresent(reviewRequested, forKey: .reviewRequested)
        try values.encodeIfPresent(authorFeedback, forKey: .authorFeedback)
        try values.encodeIfPresent(allowAssistantTools, forKey: .allowAssistantTools)
        try values.encodeIfPresent(assistantToolProjects, forKey: .assistantToolProjects)
        try values.encodeIfPresent(packageDecision, forKey: .packageDecision)
        try values.encodeIfPresent(workflowRules, forKey: .workflowRules)
        try values.encodeIfPresent(allowAutomaticPublicActions, forKey: .allowAutomaticPublicActions)
        try values.encodeIfPresent(autoMergeProjects, forKey: .autoMergeProjects)
        try values.encodeIfPresent(allowConflictPush, forKey: .allowConflictPush)
        try values.encodeIfPresent(allowFollowUpPush, forKey: .allowFollowUpPush)
        try values.encodeIfPresent(conflictPushProjects, forKey: .conflictPushProjects)
        try values.encodeIfPresent(autoReReviewEnabled, forKey: .autoReReviewEnabled)
        try values.encodeIfPresent(publishDraftsWithoutConfirmation, forKey: .publishDraftsWithoutConfirmation)
        try values.encodeIfPresent(publishAIRepliesWithoutConfirmation, forKey: .publishAIRepliesWithoutConfirmation)
        try values.encodeIfPresent(autoApproveEnabled, forKey: .autoApproveEnabled)
        try values.encode(autoApprovalThreshold, forKey: .autoApprovalThreshold)
        try values.encodeIfPresent(autoResolveOwnReviewThreads, forKey: .autoResolveOwnReviewThreads)
        try values.encodeIfPresent(codexReviewModel, forKey: .codexReviewModel)
        try values.encodeIfPresent(codexReviewThinking, forKey: .codexReviewThinking)
        try values.encodeIfPresent(claudeCodingModel, forKey: .claudeCodingModel)
        try values.encodeIfPresent(claudeCodingThinking, forKey: .claudeCodingThinking)
        try values.encode(openCodeModel, forKey: .openCodeModel)
        try values.encodeIfPresent(assistantDefaultsVersion, forKey: .assistantDefaultsVersion)
        try values.encodeIfPresent(scope, forKey: .scope)
        try values.encodeIfPresent(workerExecutionTimeout, forKey: .workerExecutionTimeout)
        try values.encodeIfPresent(autoVerifyReReview, forKey: .autoVerifyReReview)
        try values.encodeIfPresent(codexVerificationModel, forKey: .codexVerificationModel)
        try values.encodeIfPresent(claudeVerificationModel, forKey: .claudeVerificationModel)
        try values.encodeIfPresent(verificationThinking, forKey: .verificationThinking)
        try values.encodeIfPresent(aiCommentCriteriaOverride, forKey: .aiCommentCriteria)
        try values.encodeIfPresent(autoResolveAcceptedFeedback, forKey: .autoResolveAcceptedFeedback)
        try values.encodeIfPresent(publicationRestrictions, forKey: .publicationRestrictions)
        try values.encodeIfPresent(publicationPolicyMode, forKey: .publicationPolicyMode)
        try values.encodeIfPresent(publicationModeBeforeDisabling, forKey: .publicationModeBeforeDisabling)
        try values.encodeIfPresent(rulesBeforePublishAll, forKey: .rulesBeforePublishAll)
        if hasIndependentPublicationRules { try values.encode(true, forKey: .hasIndependentPublicationRules) }
        try values.encode(publishOtherReviewThreadReplies, forKey: .publishOtherReviewThreadReplies)
        try values.encodeIfPresent(baselinePreset, forKey: .baselinePreset)
        try values.encodeIfPresent(projectPermissionsVersion, forKey: .projectPermissionsVersion)
        try values.encodeIfPresent(autoClaimPipelineFailures, forKey: .autoClaimPipelineFailures)
        try values.encodeIfPresent(startNewReviewsAutomatically, forKey: .startNewReviewsAutomatically)
        // Explicit null preserves Custom; an absent key belongs to legacy inference.
        try values.encode(matchingPreset, forKey: .selectedPreset)
    }

    private enum CodingKeys: String, CodingKey {
        case assistant, assistantSelectionCleared, assistantWorkspace, autoMergeEnabled, conflictTasksEnabled, reviewRequested, authorFeedback
        case autoMergeWithOtherAssignees, autoMergeAuthorOnly, autoApprovePrompt, autoMergePrompt
        case requireReviewStartConfirmation
        case allowAssistantTools, assistantToolProjects, packageDecision, workflowRules, allowAutomaticPublicActions
        case autoApprovalThreshold
        case autoMergeProjects, allowConflictPush, allowFollowUpPush, conflictPushProjects, autoReReviewEnabled, publishDraftsWithoutConfirmation, publishAIRepliesWithoutConfirmation, autoApproveEnabled, autoResolveOwnReviewThreads
        case codexReviewModel, codexReviewThinking, claudeCodingModel, claudeCodingThinking, openCodeModel, assistantDefaultsVersion, scope
        case workerExecutionTimeout
        case autoVerifyReReview, codexVerificationModel, claudeVerificationModel, verificationThinking, aiCommentCriteria
        case autoResolveAcceptedFeedback, publicationRestrictions, publicationPolicyMode, hasIndependentPublicationRules, baselinePreset, projectPermissionsVersion, autoClaimPipelineFailures, startNewReviewsAutomatically, selectedPreset
        case publishOtherReviewThreadReplies, publicationModeBeforeDisabling, rulesBeforePublishAll
    }

    private struct PublicationMigration: Decodable { let allowBotReplies: Bool? }

    private enum RuleMigrationKeys: String, CodingKey { case isEnabled, markDoneOnSuccess }

    mutating func applyPreset(_ preset: AutomationPreset, for assistant: AutomationAssistant?) {
        selectedAssistant = assistant
        autoMergeAuthorOnly = preset != .full
        requiresAssignmentClaim = preset != .full
        autoMergeWithOtherAssignees = preset == .full
        if preset == .manual {
            let firstChoice = packageDecision == .undecided
            disableAssistantPackage()
            // A first-time Manual choice starts without worker permissions; switching an existing
            // configuration to Manual keeps them for jobs the user starts.
            if firstChoice { removeJobPermissions() }
        } else {
            let delivers = preset == .full || preset == .trusted
            packageDecision = .enabled
            allowAutomaticPublicActions = preset != .safe
            autoVerifyReReview = true
            autoReReviewEnabled = preset != .safe
            autoApproveMode = delivers ? .on : .off
            autoMergeMode = preset == .full ? .on : .off
            allowFollowUpPush = delivers
            autoResolveOwnReviewThreads = delivers
            autoResolveAcceptedFeedback = delivers
            conflictTasksEnabled = true
            allowAssistantTools = preset != .checkpoints
            allowConflictPush = delivers
            autoClaimPipelineFailures = preset != .checkpoints
            startNewReviewsAutomatically = true
            workflowRules[.pipelineFailure].retryInfrastructureFailure = delivers
            reviewRequested.isEnabled = true
            authorFeedback.isEnabled = true
            reviewRequested.markDoneOnSuccess = preset != .safe
            authorFeedback.markDoneOnSuccess = preset != .safe
            for trigger in MergeWorkflowTrigger.allCases {
                let passive = trigger == .reviewWaiting || (preset == .checkpoints && trigger == .blockerChange)
                workflowRules[trigger].mode = passive ? .notify : .assistant
            }
        }
        hasIndependentPublicationRules = false
        rulesBeforePublishAll = nil
        publicationMode = preset.defaultPublicationMode
        publishOtherReviewThreadReplies = preset.defaultPublishOtherReviewThreadReplies
        baselinePreset = preset
        publicationRestrictions.requireAI = AutomaticPublicationRestrictions.defaults(for: preset).requireAI
        publicationRestrictions.allowBotReplies = AutomaticPublicationRestrictions.defaults(for: preset).allowBotReplies
    }

    mutating func completeOnboardingAutomation(with preset: AutomationPreset?, assistant: AutomationAssistant?) {
        guard packageDecision == .undecided else { return }
        applyPreset(preset ?? .manual, for: assistant)
    }

    var matchingPreset: AutomationPreset? {
        guard packageDecision != .undecided else { return nil }
        if packageDecision == .disabled { return .manual }
        guard reviewRequested.runner == .assistant, authorFeedback.runner == .assistant else { return nil }
        return AutomationPreset.allCases.first { matchesPreset($0) }
    }

    private func matchesPreset(_ preset: AutomationPreset) -> Bool {
        var actual = ignoringGlobalSuspension
        actual.requiresAssignmentClaim = requiresAssignmentClaim
        var expected = actual
        expected.applyPreset(preset, for: selectedAssistant)
        expected.baselinePreset = baselinePreset
        let expectedBotReplies = expected.publicationRestrictions.allowBotReplies
        expected.publicationRestrictions = publicationRestrictions
        if publicationMode == .aiReplies || publicationMode == .filtered {
            expected.publicationRestrictions.allowBotReplies = expectedBotReplies
        }
        actual.publicationMode = publicationMode
        guard (actual.publicationMode == .disabled) == (expected.publicationMode == .disabled) else { return false }
        if !actual.hasAutomaticPublicActionConsent && !expected.hasAutomaticPublicActionConsent {
            actual.removePublicPermissions()
            expected.removePublicPermissions()
        }
        return expected == actual
    }

    private mutating func removePublicPermissions() {
        publicationMode = .manual
        publishOtherReviewThreadReplies = false
        autoMergeMode = .off
        autoMergeWithOtherAssignees = false
        autoMergeAuthorOnly = true
        autoApproveMode = .off
        autoReReviewEnabled = false
        allowFollowUpPush = false
        allowConflictPush = false
        autoResolveOwnReviewThreads = false
        autoResolveAcceptedFeedback = false
        reviewRequested.markDoneOnSuccess = false
        authorFeedback.markDoneOnSuccess = false
        workflowRules[.pipelineFailure].retryInfrastructureFailure = false
    }

    mutating func applyRecommended(for assistant: AutomationAssistant) {
        let workspace = assistantWorkspace
        let scope = scope
        self = AutomationSettings()
        self.assistant = assistant
        assistantWorkspace = workspace
        self.scope = scope
        packageDecision = .enabled
        enableAssistantDefaults()
    }

    private mutating func enableAssistantDefaults() {
        autoReReviewEnabled = true
        conflictTasksEnabled = true
        if reviewRequested.runner == .assistant {
            reviewRequested.isEnabled = true
            reviewRequested.markDoneOnSuccess = true
        }
        if authorFeedback.runner == .assistant {
            authorFeedback.isEnabled = true
            authorFeedback.markDoneOnSuccess = true
        }
        for trigger in MergeWorkflowTrigger.allCases where !workflowRules.hasSetting(for: trigger) {
            switch trigger {
            case .pipelineFailure, .reviewUpdate, .newDiscussion, .stackDependencyMerged:
                workflowRules[trigger].mode = .assistant
            case .blockerChange, .reviewWaiting:
                workflowRules[trigger].mode = .notify
            }
        }
    }

    /// Turns off automatic behavior. Job permissions stay, because they also govern jobs the user starts.
    mutating func disableAssistantPackage() {
        packageDecision = .disabled
        allowAutomaticPublicActions = false
        autoMergeMode = .off
        autoReReviewEnabled = false
        publishDraftsWithoutConfirmation = false
        publishAIRepliesWithoutConfirmation = false
        autoApproveMode = .off
        autoResolveAcceptedFeedback = false
        conflictTasksEnabled = false
        autoClaimPipelineFailures = false
        startNewReviewsAutomatically = false
        autoVerifyReReview = false
        reviewRequested.isEnabled = false
        authorFeedback.isEnabled = false
        for trigger in MergeWorkflowTrigger.allCases {
            workflowRules[trigger].mode = .off
        }
    }

    mutating func removeJobPermissions() {
        allowFollowUpPush = false
        autoResolveOwnReviewThreads = false
        allowAssistantTools = false
        allowConflictPush = false
    }

    func waitsForReviewStart(on request: GitLabMergeRequest?, target: MRAutomationScope.Target) -> Bool {
        guard requireReviewStartConfirmation, hasAutomaticActionConsent, let request,
              reviewRequested.isEnabled, reviewRequested.runner == .assistant, reviewRequested.isConfigured,
              reviewRequested.includes(project: request.webURL.gitLabProjectPath) else { return false }
        return scope.permits(request, host: target.host, username: target.username)
    }

    var usesAssistant: Bool {
        conflictTasksEnabled || [reviewRequested, authorFeedback].contains { $0.isEnabled && $0.runner == .assistant }
            || workflowRules.enabled.contains { workflowRules[$0].mode == .assistant }
    }

    var canClassifyIncomingNotices: Bool { selectedAssistant != nil && hasAutomaticActionConsent && usesAssistant }

    var hasEnabledAutomation: Bool {
        hasAutomaticActionConsent && (usesAssistant || reviewRequested.isEnabled || authorFeedback.isEnabled || !workflowRules.enabled.isEmpty
            || autoMergeEnabled || autoReReviewEnabled || autoApproveEnabled || autoResolveAcceptedFeedback
            || automaticPublicationPolicy.hasAutomaticPublication)
    }

    func requiresAssistantSetup(comparedTo current: Self) -> Bool {
        let features = [
            (usesAssistant, current.usesAssistant),
            (autoVerifyReReview, current.autoVerifyReReview),
            (autoReReviewEnabled, current.autoReReviewEnabled),
            (autoMergeEnabled, current.autoMergeEnabled),
            (autoApproveEnabled, current.autoApproveEnabled),
            (autoApproveMode == .prompt, current.autoApproveMode == .prompt),
            (autoMergeMode == .prompt, current.autoMergeMode == .prompt),
            (publishDraftsWithoutConfirmation, current.publishDraftsWithoutConfirmation),
            (publishAIRepliesWithoutConfirmation, current.publishAIRepliesWithoutConfirmation)
        ]
        guard features.contains(where: { $0.0 }) else { return false }
        if assistant != current.assistant || (hasAutomaticActionConsent && !current.hasAutomaticActionConsent) {
            return true
        }
        return features.contains { enabled, wasEnabled in enabled && !wasEnabled }
    }

    func preservingScope(from current: Self) -> Self {
        var updated = self
        updated.scope = current.scope
        updated.scope.assignedOwnershipConfirmation = scope.assignedOwnershipConfirmation
        return updated
    }

    func permitsAutoMerge(project: String, optedIn: Bool = false, hasOtherAssignees: Bool = false,
                          isAuthor: Bool = true) -> Bool {
        guard hasAutomaticPublicActionConsent else { return false }
        if optedIn { return true }
        return autoMergeEnabled
            && (!autoMergeAuthorOnly || isAuthor)
            && (!hasOtherAssignees || autoMergeWithOtherAssignees)
            && matchesOptionalProjectRestriction(project, paths: autoMergeProjects)
    }

    func permitsAssistantTools(project: String) -> Bool {
        allowAssistantTools && matchesOptionalProjectRestriction(project, paths: assistantToolProjects)
    }

    /// Automatic conflict tasks also need consent and the conflict-task trigger; a conflict job the user starts does not.
    func permitsConflictPush(project: String, manual: Bool = false) -> Bool {
        permitsJobWrites(manual: manual) && (manual || conflictTasksEnabled)
            && permitsAssistantTools(project: project) && allowConflictPush
            && matchesOptionalProjectRestriction(project, paths: conflictPushProjects)
    }

    private func matchesOptionalProjectRestriction(_ project: String, paths: String) -> Bool {
        let projects = MergeWorkflowRule.projectPaths(paths)
        return projects.isEmpty || projects.contains(project)
    }

    subscript(event: TodoAutomationEvent) -> AutomationRule {
        switch event {
        case .reviewRequested: reviewRequested
        case .authorFeedback: authorFeedback
        }
    }
}

enum TodoAutomationEvent: String, Sendable {
    case reviewRequested = "review_requested"
    case authorFeedback = "author_feedback"

    init?(todo: Todo, username: String) {
        guard todo.mergeRequestState == .opened,
              todo.author.username != username
        else { return nil }

        switch todo.actionName {
        case .reviewRequested:
            self = .reviewRequested
        case .reviewSubmitted:
            self = .authorFeedback
        case .mentioned, .directlyAddressed:
            guard todo.linkedNoteID != nil else { return nil }
            self = .authorFeedback
        default:
            return nil
        }
    }

    func accepts(author: Todo.Author, username: String) -> Bool {
        switch self {
        case .reviewRequested: true
        case .authorFeedback: author.username == username
        }
    }

    static func feedbackWithoutTodo(
        _ notes: [GitLabMergeRequestDiscussion.Note], todos: [Todo], host: String,
        projectID: Int, iid: Int, username: String
    ) -> [GitLabMergeRequestDiscussion.Note] {
        let feedbackTodos = todos.filter {
            $0.project.id == projectID && $0.target.iid == iid
                && $0.targetURL.isGitLabMergeRequest(host: host, iid: iid)
                && Self(todo: $0, username: username) == .authorFeedback
        }
        let coveredIDs = Set(feedbackTodos.compactMap(\.linkedNoteID))
        let coveredActors = Set(feedbackTodos.filter { $0.linkedNoteID == nil }.map(\.author.id))
        return notes.filter { note in
            guard let id = note.id, let actor = note.author?.id else { return false }
            return !coveredIDs.contains(id) && !coveredActors.contains(actor)
        }
    }
}

struct TodoAutomationReceipt: Codable, Hashable, Sendable {
    let host: String
    var username: String
    var accountUserID: Int? = nil
    let todoID: Int
}

struct TodoActionAcknowledgement: Codable, Hashable {
    let host: String
    var username: String
    var accountUserID: Int? = nil
    let todo: Todo.FeedbackIdentity
}

struct TodoAutomationContext {
    let event: TodoAutomationEvent
    let author: Todo.Author
    let iid: Int
    let project: String
    let url: URL
    let title: String
    let actorName: String
    let actorUsername: String
    let todoID: Int?

    init(todo: Todo, event: TodoAutomationEvent, author: Todo.Author, iid: Int) {
        self.event = event
        self.author = author
        self.iid = iid
        project = todo.project.pathWithNamespace
        url = todo.targetURL
        title = todo.displayTitle
        actorName = todo.author.name
        actorUsername = todo.author.username
        todoID = todo.id
    }

    init(request: GitLabMergeRequest, feedback: [GitLabMergeRequestDiscussion.Note]) {
        event = .authorFeedback
        author = request.author
        iid = request.iid
        project = request.webURL.gitLabProjectPath
        title = request.title
        let link = feedback.count == 1 ? feedback.first?.id.flatMap(request.webURL.reviewNoteURL) : nil
        url = link ?? request.webURL
        let reviewers = Dictionary(grouping: feedback.compactMap(\.author), by: \.id)
            .values.compactMap(\.first).sorted { $0.id < $1.id }
        actorName = reviewers.compactMap { $0.name ?? $0.username }.joined(separator: ", ")
        actorUsername = reviewers.compactMap(\.username).joined(separator: ", @")
        todoID = nil
    }

    private var repository: String {
        project.split(separator: "/").last.map(String.init) ?? project
    }

    func render(_ template: String, titleAuthor: String? = nil) -> String {
        let values = [
            "{repo}": repository,
            "{iid}": String(iid),
            "{author}": titleAuthor ?? author.shortName,
            "{url}": url.absoluteString,
            "{actor}": actorName,
            "{actorUsername}": actorUsername,
            "{title}": title,
            "{todoId}": todoID.map(String.init) ?? "",
            "{project}": project,
        ]
        let template = template.replacingOccurrences(of: "!{iid}", with: url.requestProvider.numberPrefix + "{iid}")
        return template.replacing(/\{[a-zA-Z]+\}/) { values[String($0.output)] ?? String($0.output) }
    }

    func environment(taskTitle: String) -> [String: String] {
        let provider = url.requestProvider
        let request = provider == .gitHub ? "PR" : "MR"
        var environment = [
            "MERGETETHER_CODE_HOST": provider.rawValue,
            "MERGETETHER_REQUEST_NUMBER": String(iid),
            "MERGETETHER_REQUEST_URL": url.absoluteString,
            "MERGETETHER_REQUEST_TITLE": title,
            "MERGETETHER_REQUEST_AUTHOR": author.name,
        ]
        let values = [
            "TODO_ID": todoID.map(String.init) ?? "",
            "TODO_EVENT": event.rawValue,
            "TODO_ACTOR": actorName,
            "TODO_ACTOR_USERNAME": actorUsername,
            "\(request)_IID": String(iid),
            "\(request)_URL": url.absoluteString,
            "\(request)_TITLE": title,
            "\(request)_AUTHOR": author.name,
            "PROJECT_PATH": project,
            "TASK_TITLE": taskTitle,
        ]
        for (key, value) in values {
            environment[provider.name.uppercased() + "_" + key] = value
            environment["MERGETETHER_" + key] = value
        }
        return environment
    }
}

extension URL {
    // Compatibility for the existing GitLab workflows and imported evidence.
    var gitLabProjectPath: String { codeHostProjectPath }

    var codeHostProjectPath: String {
        if let pull = gitHubPullRequest { return pull.repository }
        return path.components(separatedBy: "/-/merge_requests/").first?
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
    }

    func belongsToCodeHost(_ host: String) -> Bool {
        guard let expected = URLComponents(string: "https://\(host)"),
              let target = URLComponents(url: self, resolvingAgainstBaseURL: false),
              let actualHost = target.host, let expectedHost = expected.host,
              actualHost.caseInsensitiveCompare(expectedHost) == .orderedSame,
              target.user == nil, target.password == nil,
              target.scheme == "https" || target.scheme == "http"
        else { return false }

        let defaultPort = target.scheme == "https" ? 443 : 80
        return (target.port ?? defaultPort) == (expected.port ?? defaultPort)
    }

    func isGitLabMergeRequest(host: String, iid: Int) -> Bool {
        isChangeRequest(host: host, iid: iid)
    }

    func isChangeRequest(host: String, iid: Int) -> Bool {
        belongsToCodeHost(host) && (path.hasSuffix("/-/merge_requests/\(iid)") || gitHubPullRequest?.number == iid)
    }
}
