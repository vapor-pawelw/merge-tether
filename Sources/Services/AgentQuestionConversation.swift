import Foundation
import MergeTetherRemote
import Observation
import OSLog

@MainActor @Observable
final class AgentQuestionConversation {
    struct Owner: Codable, Hashable, Sendable {
        let assistant: AutomationAssistant
        let host: String?
        let username: String?
        struct Account: Codable, Hashable, Sendable {
            let service: CodeHost
            let host: String?
            let username: String?
            let userID: Int?
        }
        var accounts: [Account]? = nil
    }

    struct Message: Codable, Equatable, Identifiable {
        enum Role: String, Codable { case user, agent, refusal }
        var id = UUID()
        let role: Role
        let text: String
        var sourceNotice: AgentQuestionSource.Notice?
        var people: [URL: RemotePerson]?
        var noteLinks: Set<URL>?
    }

    private struct Transcript: Codable {
        let owner: Owner
        var session: UUID?
        var privateCodexSession: Bool?
        var messages: [Message] = []
        var unansweredMessageIDs: [UUID]?
    }

    private struct Prompt: Encodable {
        var question: String
        var earlierQuestions: [String]?
        var priorConversation: [String]?
        var snapshot: AgentQuestionContext?
        var mergeRequestDetails: [AgentQuestionContext.Detail]
        var installedHelp: [String]
        var source: AgentQuestionSource.Evidence?
        var evidenceResponse = false

        var mentionedIIDs: [Int] {
            ((earlierQuestions ?? []) + [question]).flatMap(AgentQuestionConversation.mentionedIIDs)
        }

        mutating func useQuestions(_ messages: [Message]) {
            guard let last = messages.last else { return }
            question = last.text
            earlierQuestions = messages.count > 1 ? messages.dropLast().map(\.text) : nil
        }
    }

    enum Failure: String, Equatable {
        case answer, invalidResponse, timedOut, storage

        init(answerError: Error) {
            if let processError = answerError as? ProcessRunner.RunError, case .timedOut = processError {
                self = .timedOut
            } else if (answerError as? AgentQuestionCLI.Failure) == .invalidResponse || answerError is DecodingError {
                self = .invalidResponse
            } else {
                self = .answer
            }
        }

        var message: LocalizedStringResource {
            switch self {
            case .answer: .AgentQuestion.agentQuestionFailed
            case .invalidResponse: .AgentQuestion.agentQuestionInvalidResponse
            case .timedOut: .AgentQuestion.agentQuestionTimedOut(AgentQuestionCLI.timeoutSeconds)
            case .storage: .AgentQuestion.agentQuestionStorageFailed
            }
        }
    }

    private static let log = Logger(subsystem: "com.vaporpw.MergeTether", category: "agent-question")
    private static let messageLimit = 160
    private enum AnswerStage: String { case question, requestedEvidence }

    private struct Answer {
        let turn: AgentQuestionCLI.Turn
        var notice: AgentQuestionSource.Notice? = nil
        let details: [AgentQuestionContext.Detail]
    }

    private final class SteeringRequest {
        let transport: AgentQuestionCLI.Transport
        let revision: [UInt64]
        var wire: AgentQuestionProcess?
        var included = Set<UUID>()
        var priorReplies: [AgentQuestionCLI.Reply] = []

        init(transport: AgentQuestionCLI.Transport, revision: [UInt64]) {
            self.transport = transport
            self.revision = revision
        }
    }

    @ObservationIgnored private let root: URL
    @ObservationIgnored private let source: AgentQuestionSource
    @ObservationIgnored private let codexHome: URL
    @ObservationIgnored private var transcript: Transcript?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var requestID: UUID?
    @ObservationIgnored private var steering: SteeringRequest?
    private var owner: Owner?
    private(set) var messages: [Message] = []
    private(set) var isRunning = false
    private(set) var failure: Failure?

    var unansweredQuestion: String? {
        guard !isRunning else { return nil }
        let unanswered = unansweredMessages
        guard let last = unanswered.last, last.text != "?" || unanswered.count > 1 else { return nil }
        return last.text
    }

    private var unansweredMessages: [Message] {
        if let ids = transcript?.unansweredMessageIDs {
            let pending = Set(ids)
            return messages.filter { $0.role == .user && pending.contains($0.id) }
        }
        // Conversations saved before follow-ups only had one unanswered question.
        guard let last = messages.last, last.role == .user, AgentQuestionInput(last.text) != nil else { return [] }
        return [last]
    }

    init(root: URL = InstallationStorage.current.root.appending(path: "Agent Questions"),
         source: AgentQuestionSource = .init(), codexHome: URL = AgentQuestionCLI.installedCodexHome) {
        self.root = root
        self.source = source
        self.codexHome = codexHome
    }

    func activate(_ owner: Owner?) {
        guard self.owner != owner else { return }
        cancel()
        self.owner = owner
        failure = nil
        messages = []
        guard let owner else { return }
        if transcript == nil {
            transcript = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Transcript.self, from: $0) }
        }
        if transcript?.owner != owner {
            transcript = .init(owner: owner)
            discardSavedTranscript()
        }
        messages = transcript?.messages ?? []
    }

    func clear() {
        guard let owner else { return }
        cancel()
        failure = nil
        transcript = .init(owner: owner)
        messages = []
        discardSavedTranscript()
    }

    func submit(_ text: String, owner: Owner, executable: URL,
                configuration: AgentQuestionCLI.Configuration, monitor: TodoMonitorService) {
        guard self.owner == owner, monitor.agentQuestionOwner == owner else { return }
        let cleaned = GlabService.redactWorkflowEvidence(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !cleaned.isEmpty, let questions = recordSubmission(cleaned), let latest = questions.last else { return }
        let revision = monitor.agentQuestionRevisions
        if let steering, steering.revision == revision {
            steering.wire?.offer(.init(id: latest.id, question: latest.text))
            return
        }
        let transport = AgentQuestionCLI.Transport.select(owner.assistant, codexHome: codexHome)
        let steering = transport.map { SteeringRequest(transport: $0, revision: revision) }
        self.steering = steering
        let directory = root.appending(path: "Workspace", directoryHint: .isDirectory)
        let id = UUID()
        let previous = pending
        requestID = id
        isRunning = true
        previous?.cancel()
        let privateSession = transport?.usesPrivateCodexSession == true
        let migratingSession = owner.assistant == .codex && (transcript?.privateCodexSession == true) != privateSession
        let savedSession = migratingSession ? nil : transcript?.session
        let history = owner.assistant == .opencode || (migratingSession && transcript?.session != nil)
            ? migrationHistory() : nil
        pending = Task {
            defer { if requestID == id { cancel() } }
            await previous?.value
            let started = ContinuousClock.now
            var stage = AnswerStage.question
            let isCurrent = { self.current(id, owner: owner, revision: revision, monitor: monitor) }
            do {
                var batch = questions
                var session = savedSession
                var priorConversation = history
                while let question = batch.last, isCurrent() {
                    stage = .question
                    try Self.createPrivateDirectory(directory)
                    steering?.included = Set(batch.map(\.id))
                    steering?.priorReplies = []
                    var initial = Prompt(question: question.text, priorConversation: priorConversation,
                                         snapshot: monitor.agentQuestionContext(), mergeRequestDetails: [], installedHelp: [])
                    initial.useQuestions(batch)
                    initial.mergeRequestDetails = await monitor.freshAgentQuestionDetails(for: initial.mentionedIIDs)
                    guard isCurrent() else { return }
                    var helpTopics = batch.reversed().prefix(4).map(\.text)
                    if initial.mergeRequestDetails.contains(where: \.assignmentClaimOffered) { helpTopics.append("Claim merge request") }
                    initial.installedHelp = AgentQuestionSource.installedHelp(for: helpTopics)
                    let request: (Prompt, UUID?) async throws -> AgentQuestionCLI.Turn = { prompt, session in
                        guard isCurrent() else { throw CancellationError() }
                        return try await self.ask(prompt, owner: owner, executable: executable, session: session,
                                                  configuration: configuration, directory: directory, steering: steering)
                    }
                    let first = try await request(initial, session)
                    guard isCurrent() else { return }
                    if first.reply.requestsEvidence { stage = .requestedEvidence }
                    let response = try await complete(first, prompt: initial, request: request,
                        monitor: monitor, steering: steering, isCurrent: isCurrent)
                    guard isCurrent() else { return }
                    guard let answer = response.turn.reply.answer else {
                        throw AgentQuestionCLI.Failure.invalidResponse
                    }
                    session = response.turn.session
                    transcript?.session = session
                    transcript?.privateCodexSession = privateSession
                    let answered = steering?.included ?? Set(batch.map(\.id))
                    transcript?.unansweredMessageIDs?.removeAll(where: answered.contains)
                    for reply in steering?.priorReplies ?? [] where !reply.requestsEvidence {
                        if let text = reply.answer { append(answerMessage(text, response: response)) }
                    }
                    append(answerMessage(answer, response: response))
                    priorConversation = owner.assistant == .opencode ? migrationHistory() : nil
                    batch = unansweredMessages
                }
            } catch {
                guard isCurrent() else { return }
                let cause = Failure(answerError: error)
                let seconds = started.duration(to: .now).components.seconds
                Self.log.warning("Agent question failed provider=\(owner.assistant.rawValue, privacy: .public) model=\(configuration.model, privacy: .public) effort=\(configuration.thinking.rawValue, privacy: .public) stage=\(stage.rawValue, privacy: .public) elapsedSeconds=\(seconds, privacy: .public) reason=\(cause.rawValue, privacy: .public)")
                failure = cause
            }
        }
    }

    private func recordSubmission(_ text: String) -> [Message]? {
        failure = nil
        if let original = unansweredQuestion, text == "?" || text == original {
            return unansweredMessages
        }
        let message = Message(role: .user, text: String(text.prefix(AgentQuestionInput.maximumLength)))
        guard AgentQuestionInput(text) != nil else {
            if !isRunning { transcript?.unansweredMessageIDs = [] }
            append(message)
            append(.init(role: .refusal, text: ""))
            return nil
        }
        let unanswered = ((isRunning ? unansweredMessages : []) + [message]).suffix(Self.messageLimit)
        transcript?.unansweredMessageIDs = unanswered.map(\.id)
        append(message)
        return Array(unanswered)
    }

    private func complete(_ first: AgentQuestionCLI.Turn, prompt: Prompt,
                          request: (Prompt, UUID?) async throws -> AgentQuestionCLI.Turn,
                          monitor: TodoMonitorService, steering: SteeringRequest?, isCurrent: () -> Bool)
        async throws -> Answer {
        guard first.reply.requestsEvidence else { return .init(turn: first, details: prompt.mergeRequestDetails) }
        guard isCurrent() else { throw CancellationError() }

        var turn = first
        var followUp = prompt
        if first.session != nil {
            followUp.snapshot = nil
            followUp.priorConversation = nil
        }
        var iids = prompt.mentionedIIDs
        updateQuestions(in: &followUp, steering: steering)
        let requestedIIDs = (followUp.mentionedIIDs + (first.reply.mergeRequestIIDs ?? [])).filter { !iids.contains($0) }
        if !requestedIIDs.isEmpty {
            iids += requestedIIDs
            followUp.mergeRequestDetails = await monitor.freshAgentQuestionDetails(for: iids)
        }
        guard isCurrent() else { throw CancellationError() }
        let additionalHelp = AgentQuestionSource.installedHelp(for: first.reply.sourceTerms ?? [], matching: .topics)
            .filter { !prompt.installedHelp.contains($0) }
        if !additionalHelp.isEmpty {
            followUp.installedHelp += additionalHelp
            turn = try await request(followUp, turn.session)
            guard isCurrent() else { throw CancellationError() }
            guard turn.reply.requestsEvidence else { return .init(turn: turn, details: followUp.mergeRequestDetails) }
            updateQuestions(in: &followUp, steering: steering)
            let additionalIIDs = (followUp.mentionedIIDs + (turn.reply.mergeRequestIIDs ?? [])).filter { !iids.contains($0) }
            if !additionalIIDs.isEmpty {
                iids += additionalIIDs
                followUp.mergeRequestDetails = await monitor.freshAgentQuestionDetails(for: iids)
            }
        }

        if let terms = turn.reply.sourceTerms, !terms.isEmpty {
            followUp.source = try await source.evidence(for: terms, build: .installed)
        }
        guard isCurrent() else { throw CancellationError() }
        followUp.evidenceResponse = true
        let includedBeforeEvidence = steering?.included
        let finished = try await request(followUp, turn.session)
        if finished.reply.requestsEvidence, includedBeforeEvidence != steering?.included {
            followUp.evidenceResponse = false
            followUp.source = nil
            return try await complete(finished, prompt: followUp, request: request, monitor: monitor,
                                      steering: steering, isCurrent: isCurrent)
        }
        return .init(turn: finished, notice: followUp.source?.notice, details: followUp.mergeRequestDetails)
    }

    private func updateQuestions(in prompt: inout Prompt, steering: SteeringRequest?) {
        if let steering {
            prompt.useQuestions(unansweredMessages.filter { steering.included.contains($0.id) })
        }
    }

    private func migrationHistory() -> [String] {
        let pending = Set(unansweredMessages.map(\.id))
        let safeIndices = messages.indices.filter { index in
            let message = messages[index]
            if message.role == .agent { return true }
            guard message.role == .user, !pending.contains(message.id), AgentQuestionInput(message.text) != nil else { return false }
            return messages.dropFirst(index + 1).first?.role != .refusal
        }
        return safeIndices.suffix(8).map {
            let message = messages[$0]
            return "\(message.role.rawValue): \(String(message.text.prefix(2_000)))"
        }
    }

    private func answerMessage(_ answer: String, response: Answer) -> Message {
        let text = String(GlabService.redactWorkflowEvidence(answer).prefix(16_000))
        var people: [URL: RemotePerson] = [:]
        var noteLinks = Set<URL>()
        for message in messages {
            people.merge((message.people ?? [:]).filter { text.contains($0.key.absoluteString) },
                         uniquingKeysWith: { _, latest in latest })
            noteLinks.formUnion((message.noteLinks ?? []).filter { text.contains($0.absoluteString) })
        }
        for detail in response.details {
            for link in detail.people where text.contains(link.url.absoluteString) {
                if people[link.url]?.avatarURL == nil || link.person.avatarURL != nil { people[link.url] = link.person }
            }
            noteLinks.formUnion(detail.eventLog.compactMap(\.noteURL).filter { text.contains($0.absoluteString) })
            noteLinks.formUnion((detail.openDiscussions ?? []).compactMap(\.noteURL).filter { text.contains($0.absoluteString) })
        }
        return .init(role: .agent, text: text, sourceNotice: response.notice,
                     people: people.isEmpty ? nil : people, noteLinks: noteLinks.isEmpty ? nil : noteLinks)
    }

    private func ask(_ prompt: Prompt, owner: Owner, executable: URL, session: UUID?,
                     configuration: AgentQuestionCLI.Configuration, directory: URL,
                     steering: SteeringRequest?) async throws -> AgentQuestionCLI.Turn {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let input = try encoder.encode(prompt)
        if let steering {
            let wire = AgentQuestionProcess()
            steering.wire = wire
            defer { steering.wire = nil }
            for message in unansweredMessages where !steering.included.contains(message.id) {
                wire.offer(.init(id: message.id, question: message.text))
            }
            var turn = try await AgentQuestionCLI.runSteerable(steering.transport, wire: wire, executable: executable,
                session: session, configuration: configuration, directory: directory, input: input)
            steering.included.formUnion(turn.steeredIDs)
            steering.priorReplies += turn.priorReplies
            let evidenceRequests = (turn.priorReplies + [turn.reply]).filter(\.requestsEvidence)
            if !evidenceRequests.isEmpty {
                turn = .init(session: turn.session, reply: .init(answer: turn.reply.answer,
                    sourceTerms: evidenceRequests.flatMap { $0.sourceTerms ?? [] },
                    mergeRequestIIDs: evidenceRequests.flatMap { $0.mergeRequestIIDs ?? [] }))
            }
            return turn
        }
        return try await AgentQuestionCLI.run(owner.assistant, executable: executable, session: session,
                                             configuration: configuration, directory: directory, input: input)
    }

    private func current(_ id: UUID, owner: Owner, revision: [UInt64], monitor: TodoMonitorService) -> Bool {
        !Task.isCancelled && requestID == id && self.owner == owner
            && monitor.agentQuestionOwner == owner && monitor.agentQuestionRevisions == revision
    }

    func prepareForTermination() -> Task<Void, Never>? {
        let task = pending
        cancel()
        return task
    }

    private func cancel() {
        requestID = nil
        pending?.cancel()
        pending = nil
        steering = nil
        isRunning = false
    }

    private var file: URL { root.appending(path: "conversation.json") }

    private func append(_ message: Message) {
        guard var transcript else { return }
        transcript.messages.append(message)
        if transcript.messages.count > Self.messageLimit {
            transcript.messages.removeFirst(transcript.messages.count - Self.messageLimit)
        }
        self.transcript = transcript
        messages = transcript.messages
        do {
            try Self.createPrivateDirectory(root)
            try JSONEncoder().encode(transcript).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { failure = .storage }
    }

    private func discardSavedTranscript() {
        do { try FileManager.default.removeItem(at: file) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
        catch { failure = .storage }
    }

    private static func createPrivateDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    nonisolated static func mentionedIIDs(in text: String) -> [Int] {
        text.matches(of: /[!#]([0-9]{1,10})\b/).compactMap { Int($0.1) }
    }
}

@MainActor extension TodoMonitorService {
    var agentQuestionRevisions: [UInt64] { boardServices.map(\.glab.accountRevision) }

    var agentQuestionOwner: AgentQuestionConversation.Owner? {
        let sessions = boardServices
        guard let assistant = settings.automation.selectedAssistant,
              let first = sessions.first, sessions.contains(where: {
                  $0.glab.currentUsername != nil || $0.glab.authStatus != .unknown
              }) else { return nil }
        var owner = AgentQuestionConversation.Owner(assistant: assistant, host: first.glab.resolvedHost,
                                                   username: first.glab.currentUsername)
        if sessions.contains(where: { $0.provider == .gitHub }) {
            owner.accounts = sessions.map {
                .init(service: $0.provider, host: $0.glab.resolvedHost, username: $0.glab.currentUsername,
                      userID: $0.glab.authenticatedUserID)
            }
        }
        return owner
    }

    var agentQuestionConfiguration: AgentQuestionCLI.Configuration {
        .init(assistant: settings.automation.assistant, settings: settings.automation)
    }
}
