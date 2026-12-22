import Foundation
import MergeTetherRemote

/// A card's message and its arguments, resolved when a view needs to display it.
indirect enum MRCardMessage: Codable, Equatable, Sendable {
    enum Separator: String, Codable, Sendable {
        case space = " "
        case bullet = " · "
    }

    case localized(LocalizedStringResource)
    case source(String)
    case joined([MRCardMessage], Separator)
    case reviewReasons([ReviewLaunchReason])
    case assistant(LocalizedStringResource, AutomationAssistant)
    case date(Date)
    case refreshFailure(RefreshFailure)
    case retry(MRCardMessage, attempts: Int?, at: Date?)
    case postApprovalFinding(PostApprovalReview.Finding)

    var rendered: String {
        switch self {
        case .localized(let key): String(localized: key)
        case .source(let text): text
        case .joined(let messages, let separator): messages.map(\.rendered).joined(separator: separator.rawValue)
        case .reviewReasons(let reasons): ReviewLaunchReason.message(for: reasons) ?? ""
        case .assistant(let title, let assistant): MRActivity.agentStatus(title, assistant: assistant)
        case .date(let date): date.formatted(date: .abbreviated, time: .shortened)
        case .refreshFailure(let failure): failure.summary
        case let .retry(failure, attempts, at):
            RefreshFailure.retryNotice(failure.rendered, attempts: attempts, retryAt: at)
        case .postApprovalFinding(let finding): finding.detail
        }
    }

    static func joined(_ messages: [Self], by separator: Separator = .bullet) -> Self? {
        guard let first = messages.first else { return nil }
        return messages.count == 1 ? first : .joined(messages, separator)
    }
}

struct MRCardPeople: Codable, Equatable, Sendable {
    let prefix: LocalizedStringResource
    let people: [RemotePerson]
    let remainingCount: Int

    init?(_ prefix: LocalizedStringResource, people: [PersonIdentity]) {
        guard !people.isEmpty else { return nil }
        self.prefix = prefix
        self.people = people.prefix(2).map {
            .init(name: $0.name, username: $0.normalizedUsername, avatarURL: $0.avatarURL)
        }
        remainingCount = max(0, people.count - 2)
    }

    var remote: RemotePeopleMessage {
        .init(prefix: String(localized: prefix), people: people, remainingCount: remainingCount)
    }
}
