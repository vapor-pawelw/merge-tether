import Foundation

/// A recommendation is advice. The owner must select an option or write an answer.
struct BusinessDecision: Codable, Equatable, Sendable {
    struct Option: Codable, Equatable, Sendable {
        let title: String
        let outcome: String
        let tradeOff: String
        let scope: String
        let nextStep: String
        var recommendation: String?
        var followUpQuestion: String?

        var isComplete: Bool {
            BusinessDecision.valid(title, 120) && BusinessDecision.valid(outcome, 600) && BusinessDecision.valid(tradeOff, 600) && BusinessDecision.valid(scope, 600)
                && BusinessDecision.valid(nextStep, 600) && (recommendation.map { BusinessDecision.valid($0, 500) } ?? true)
                && (followUpQuestion.map { BusinessDecision.valid($0, 400) } ?? true)
        }
    }

    struct Source: Codable, Equatable, Sendable {
        let title: String
        var url: String?

        var link: URL? {
            guard let url, url.utf8.count <= 2_048,
                  let link = URL(string: url, encodingInvalidCharacters: false),
                  link.scheme?.lowercased() == "https", link.host?.isEmpty == false,
                  link.user == nil, link.password == nil, link.query == nil else { return nil }
            return link
        }
    }

    let requirement: String
    let consequence: String
    let options: [Option]
    let sources: [Source]
    var baselineOutcome: String?
    var ruleAuthority: String?

    private static func valid(_ text: String, _ limit: Int) -> Bool {
        text.count <= limit && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasContext: Bool {
        isValid && !sources.isEmpty && Self.valid(requirement, 1_000) && Self.valid(consequence, 300)
    }

    /// One supported suggestion can inform a written answer, but cannot be selected on its own.
    var singleSuggestion: Option? {
        guard hasContext, options.count == 1, let option = options.first, option.isComplete else { return nil }
        return option
    }

    var availableOptions: [Option] {
        func normalized(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard hasContext, (2...4).contains(options.count), options.allSatisfy(\.isComplete),
              Set(options.map { normalized($0.title) }).count == options.count,
              Set(options.map { [$0.outcome, $0.tradeOff, $0.scope].map(normalized) }).count == options.count,
              options.filter({ $0.recommendation != nil }).count == 1 else { return [] }
        return options
    }

    var isValid: Bool {
        requirement.count <= 1_000 && consequence.count <= 300 && options.count <= 4 && sources.count <= 6
            && (baselineOutcome.map { Self.valid($0, 600) } ?? true)
            && (ruleAuthority.map { Self.valid($0, 600) } ?? true)
            && sources.allSatisfy { Self.valid($0.title, 300) && ($0.url?.utf8.count ?? 0) <= 2_048 }
            && options.allSatisfy { option in
                option.title.count <= 120 && option.outcome.count <= 600 && option.tradeOff.count <= 600
                    && option.scope.count <= 600 && option.nextStep.count <= 600
                    && (option.recommendation?.count ?? 0) <= 500 && (option.followUpQuestion?.count ?? 0) <= 400
            }
    }
}

extension BusinessDecision {
    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        requirement = try data.decodeIfPresent(String.self, forKey: .requirement) ?? ""
        consequence = try data.decodeIfPresent(String.self, forKey: .consequence) ?? ""
        baselineOutcome = try data.decodeIfPresent(String.self, forKey: .baselineOutcome)
        ruleAuthority = try data.decodeIfPresent(String.self, forKey: .ruleAuthority)
        // A malformed option could hide a necessary follow-up. Disable the entire comparison.
        options = (try? data.decode([Option].self, forKey: .options)) ?? []
        sources = (try? data.decode([Source].self, forKey: .sources)) ?? []
    }
}

extension BusinessDecision {
    struct Answer: Codable, Equatable, Sendable {
        let option: Option?
        let detail: String?

        func isComplete(for decision: BusinessDecision) -> Bool {
            guard decision.isValid else { return false }
            if let option {
                guard decision.availableOptions.contains(option) else { return false }
                if option.followUpQuestion == nil { return detail == nil }
            }
            return detail.map { BusinessDecision.valid($0, Selection.maximumLength) } ?? false
        }
    }

    struct Selection: Equatable, Sendable {
        enum Choice: Hashable, Sendable { case option(Int), custom }
        var choice: Choice?
        private var entries: [Choice: String] = [:]
        static let maximumLength = 2_000

        init() {}

        var text: String {
            get { entries[choice ?? .custom] ?? "" }
            set { entries[choice ?? .custom] = newValue }
        }

        func option(in decision: BusinessDecision) -> Option? {
            guard case .option(let index) = choice, decision.availableOptions.indices.contains(index) else { return nil }
            return decision.availableOptions[index]
        }

        func answer(for decision: BusinessDecision) -> Answer? {
            guard let choice = choice ?? (decision.availableOptions.isEmpty ? .custom : nil) else { return nil }
            let option = option(in: decision)
            guard choice == .custom || option != nil else { return nil }
            let detail = choice == .custom || option?.followUpQuestion != nil
                ? text.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let answer = Answer(option: option, detail: detail)
            return answer.isComplete(for: decision) ? answer : nil
        }
    }
}

extension BusinessDecision {
    struct Question: Codable, Equatable, Sendable {
        let context: String
        let verifiedFacts: String
        let missingEvidence: String
        let question: String
        let mergeImpact: String
        var business: BusinessDecision? = nil

        var isValid: Bool {
            business?.isValid != false && [(context, 2_000), (verifiedFacts, 2_000), (missingEvidence, 2_000),
             (question, 1_000), (mergeImpact, 1_000)].allSatisfy {
                !$0.0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.0.count <= $0.1
            }
        }
    }

    struct Change: Codable, Equatable, Sendable {
        let previousRequirement: String
        let previousQuestion: String
        let previousSource: String
        let previousChoice: String?
        let reason: String
    }

    enum SubmissionError: Swift.Error, Equatable {
        case incomplete, busy, stale, unavailable, noOptions, comparisonUnavailable
    }

    struct Activity: Swift.Error, Equatable, Identifiable {
        let id: String
    }

    struct Confirmation {
        let activity: Activity
        let restart: Bool
    }
}

/// The editor only needs presentation data. Ownership, revisions and execution permissions stay on the Mac.
protocol BusinessDecisionEditing: Identifiable, Sendable where ID == UUID {
    var question: BusinessDecision.Question { get }
    var answer: BusinessDecision.Answer? { get }
    var change: BusinessDecision.Change? { get }
    var requestURL: URL { get }
    var requestLabel: String { get }
    var noteID: Int { get }
    var excerpt: String { get }
    var canVerify: Bool { get }
    var isPending: Bool { get }
    var isContextOnly: Bool { get }
}

extension BusinessDecisionEditing {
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

    var currentQuestion: BusinessDecision.Question {
        guard hasPreviousQuestionOnly, let change else { return question }
        let title = String(localized: .BusinessDecisions.decisionCurrentQuestion)
        let guidance = String(localized: .BusinessDecisions.decisionReviewChange)
        let latest = change.reason.isEmpty ? guidance : change.reason
        return .init(context: guidance, verifiedFacts: latest, missingEvidence: guidance,
            question: title, mergeImpact: String(localized: .BusinessDecisions.decisionCurrentImpact),
            business: .init(requirement: title, consequence: String(latest.prefix(300)), options: [], sources: []))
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
        guard canVerify, question.isValid, let business = question.business, let answer = selection.answer(for: business),
              answer != self.answer else { return nil }
        return answer
    }
}
