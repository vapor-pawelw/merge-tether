import Foundation

/// A recommendation is evidence for the owner. Only an explicit selection can create an answer.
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

        fileprivate var redacted: Self {
            let clean = GlabService.redactWorkflowEvidence
            return .init(title: clean(title), outcome: clean(outcome), tradeOff: clean(tradeOff),
                scope: clean(scope), nextStep: clean(nextStep), recommendation: recommendation.map(clean),
                followUpQuestion: followUpQuestion.map(clean))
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

    private static func valid(_ text: String, _ limit: Int) -> Bool {
        text.count <= limit && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Missing comparison data keeps the question open and leaves only free-form clarification available.
    var availableOptions: [Option] {
        func normalized(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard isValid, (2...4).contains(options.count), options.allSatisfy(\.isComplete),
              Set(options.map { normalized($0.title) }).count == options.count,
              Set(options.map { [$0.outcome, $0.tradeOff, $0.scope].map(normalized) }).count == options.count,
              options.filter({ $0.recommendation != nil }).count == 1, !sources.isEmpty,
              Self.valid(requirement, 1_000), Self.valid(consequence, 300) else { return [] }
        return options
    }

    var isValid: Bool {
        requirement.count <= 1_000 && consequence.count <= 300 && options.count <= 4 && sources.count <= 6
            && sources.allSatisfy { Self.valid($0.title, 300) && ($0.url?.utf8.count ?? 0) <= 2_048 }
            && options.allSatisfy { option in
                option.title.count <= 120 && option.outcome.count <= 600 && option.tradeOff.count <= 600
                    && option.scope.count <= 600 && option.nextStep.count <= 600
                    && (option.recommendation?.count ?? 0) <= 500 && (option.followUpQuestion?.count ?? 0) <= 400
            }
    }

    var redacted: Self {
        let clean = GlabService.redactWorkflowEvidence
        return .init(requirement: clean(requirement), consequence: clean(consequence), options: options.map(\.redacted),
            sources: sources.map { .init(title: clean($0.title), url: $0.link.map { clean($0.absoluteString) }) })
    }
}

extension ReReviewAssessment.Note.ManualDecision {
    var redacted: Self {
        let clean = GlabService.redactWorkflowEvidence
        return .init(context: clean(context), verifiedFacts: clean(verifiedFacts), missingEvidence: clean(missingEvidence),
                     question: clean(question), mergeImpact: clean(mergeImpact), business: business?.redacted)
    }
}

extension BusinessDecision {
    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        requirement = try data.decodeIfPresent(String.self, forKey: .requirement) ?? ""
        consequence = try data.decodeIfPresent(String.self, forKey: .consequence) ?? ""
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

        var redacted: Self {
            .init(option: option?.redacted, detail: detail.map(GlabService.redactWorkflowEvidence))
        }
    }

    struct Selection: Equatable, Sendable {
        enum Choice: Hashable, Sendable { case option(Int), custom }
        var choice: Choice?
        private var entries: [Choice: String] = [:]
        static let maximumLength = 2_000

        init() {}

        var text: String {
            get { choice.flatMap { entries[$0] } ?? "" }
            set { if let choice { entries[choice] = newValue } }
        }

        func option(in decision: BusinessDecision) -> Option? {
            guard case .option(let index) = choice, decision.availableOptions.indices.contains(index) else { return nil }
            return decision.availableOptions[index]
        }

        func answer(for decision: BusinessDecision) -> Answer? {
            guard let choice else { return nil }
            let option = option(in: decision)
            guard choice == .custom || option != nil else { return nil }
            let detail = choice == .custom || option?.followUpQuestion != nil
                ? text.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let answer = Answer(option: option, detail: detail)
            return answer.isComplete(for: decision) ? answer : nil
        }
    }
}
