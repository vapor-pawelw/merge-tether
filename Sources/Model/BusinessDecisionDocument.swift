import Foundation
import MergeTetherRemote

/// Private editor data requested by the paired device. No account keys, agent instructions or execution settings.
struct BusinessDecisionDocument: Codable, Equatable, Sendable {
    struct Entry: BusinessDecisionEditing, Codable, Equatable {
        let id: UUID
        let question: BusinessDecision.Question
        let answer: BusinessDecision.Answer?
        let change: BusinessDecision.Change?
        let requestURL: URL
        let requestLabel: String
        let noteID: Int
        let excerpt: String
        let canVerify: Bool
        let isPending: Bool
        let isContextOnly: Bool
        let state: RemoteBusinessDecisions.State

        func save(_ selection: BusinessDecision.Selection, confirmation: BusinessDecision.Confirmation?) -> RemoteBusinessDecisionChange? {
            guard let answer = newAnswer(for: selection) else { return nil }
            let index: Int?
            if case .option(let chosen) = selection.choice { index = chosen } else { index = nil }
            return .init(recordID: id, operation: .save(option: index, detail: answer.detail,
                activityID: confirmation?.activity.id, restart: confirmation?.restart == true))
        }
    }

    let revision: String
    let activityID: String?
    let entries: [Entry]

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    static func decode(_ data: Data, for target: RemoteBusinessDecisionTarget) throws -> Self {
        let result = try JSONDecoder().decode(Self.self, from: data)
        guard !result.entries.isEmpty, !result.revision.isEmpty,
              Set(result.entries.map(\.id)).count == result.entries.count,
              result.entries.allSatisfy({ entry in
                  entry.requestURL == target.url && entry.question.isValid && entry.question.business != nil
              }) else { throw BusinessDecision.SubmissionError.stale }
        return result
    }
}
