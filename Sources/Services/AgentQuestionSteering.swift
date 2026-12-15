import Foundation

extension AgentQuestionCLI {
    enum Transport {
        case codex(credential: URL)
        case claude

        var usesPrivateCodexSession: Bool {
            if case .codex = self { return true }
            return false
        }

        static func select(_ assistant: AutomationAssistant, codexHome: URL) -> Self? {
            if assistant == .claude { return .claude }
            guard assistant == .codex else { return nil }
            let credential = codexHome.appending(path: "auth.json")
            let target = credential.resolvingSymlinksInPath()
            guard (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
            return .codex(credential: credential)
        }
    }

    static var installedCodexHome: URL {
        if let configured = AssistantCLI.environment["CODEX_HOME"], configured.hasPrefix("/") {
            return URL(fileURLWithPath: configured, isDirectory: true)
        }
        return URL.homeDirectory.appending(path: ".codex", directoryHint: .isDirectory)
    }

    @MainActor static func runSteerable(_ transport: Transport, wire: AgentQuestionProcess,
                                      executable: URL, session: UUID?, configuration: Configuration,
                                      directory: URL, input: Data) async throws -> Turn {
        var environment = AgentProcessEnvironment.readOnly(AssistantCLI.environment)
        let prompt = String(decoding: input, as: UTF8.self)
        switch transport {
        case .claude:
            var arguments = arguments(for: .claude, session: session, configuration: configuration)
            if let format = arguments.firstIndex(of: "--output-format") { arguments[format + 1] = "stream-json" }
            arguments += ["--input-format", "stream-json", "--verbose"]
            return try await wire.run(executable: executable, arguments: arguments, environment: environment, directory: directory) {
                try await ClaudeQuestionSession(wire: wire).run(prompt, session: session)
            }
        case .codex(let credential):
            let home = directory.appending(path: "Codex", directoryHint: .isDirectory)
            let config = home.appending(path: ".codex", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let link = config.appending(path: "auth.json")
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) {
                if target != credential.path {
                    try FileManager.default.removeItem(at: link)
                    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: credential)
                }
            } else {
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: credential)
            }
            environment["HOME"] = home.path
            environment["CODEX_HOME"] = config.path
            environment.removeValue(forKey: "XDG_CONFIG_HOME")
            let arguments = ["app-server", "--strict-config", "-c", "cli_auth_credentials_store=\"file\""] +
                codexRestrictions(configuration: configuration)
            return try await wire.run(executable: executable, arguments: arguments, environment: environment, directory: home) {
                try await CodexQuestionSession(wire: wire).run(prompt, session: session, directory: home)
            }
        }
    }
}

@MainActor private final class CodexQuestionSession {
    private let wire: AgentQuestionProcess
    private var nextRequestID = 0
    private var queued: [AgentQuestionProcess.FollowUp] = []
    private var earlyEvents: [[String: Any]] = []

    init(wire: AgentQuestionProcess) { self.wire = wire }

    func run(_ prompt: String, session: UUID?, directory: URL) async throws -> AgentQuestionCLI.Turn {
        _ = try await request("initialize", ["clientInfo": ["name": "MergeTether", "version": "1"]])
        try await wire.send(["method": "initialized"])
        var options: [String: Any] = ["sandbox": "read-only", "approvalPolicy": "never", "cwd": directory.path,
                                      "developerInstructions": AgentQuestionCLI.instructions]
        if let session {
            options["threadId"] = session.uuidString.lowercased()
            options["excludeTurns"] = true
        }
        let result = try await request(session == nil ? "thread/start" : "thread/resume", options)
        guard let thread = result["thread"] as? [String: Any], let threadID = thread["id"] as? String,
              let id = UUID(uuidString: threadID), session == nil || session == id else {
            throw AgentQuestionCLI.Failure.invalidResponse
        }
        let schema = try JSONSerialization.jsonObject(with: Data(AgentQuestionCLI.schema.utf8))
        var accepted = Set<UUID>()
        var replies: [AgentQuestionCLI.Reply] = []

        repeat {
            let starting = replies.isEmpty ? [] : queued
            let prompts = starting.isEmpty ? [prompt] : try starting.map { try $0.prompt() }
            if !starting.isEmpty { queued.removeAll() }
            let started = try await request("turn/start", [
                "threadId": threadID, "input": prompts.map(Self.textInput), "outputSchema": schema
            ], keepingEvents: true)
            guard let turn = started["turn"] as? [String: Any], let turnID = turn["id"] as? String else {
                throw AgentQuestionCLI.Failure.invalidResponse
            }
            let reply = try await answerTurn(threadID: threadID, turnID: turnID, accepted: &accepted)
            replies.append(reply)
            accepted.formUnion(starting.map(\.id))
        } while !queued.isEmpty

        return .init(session: id, reply: replies.removeLast(), priorReplies: replies, steeredIDs: accepted)
    }

    private func answerTurn(threadID: String, turnID: String, accepted: inout Set<UUID>) async throws -> AgentQuestionCLI.Reply {
        var waiting = Set<Int>()
        var sent: [AgentQuestionProcess.FollowUp] = []
        var seen = Set<UUID>()
        var answered = Set<UUID>()
        var answer: String?
        var completed = false
        let buffered = earlyEvents
        earlyEvents.removeAll()
        var bufferedIndex = 0

        while !completed || !waiting.isEmpty {
            if !completed {
                for input in queued {
                    let id = try await send("turn/steer", [
                        "threadId": threadID, "expectedTurnId": turnID, "input": [Self.textInput(try input.prompt())],
                        "clientUserMessageId": input.id.uuidString.lowercased()
                    ])
                    waiting.insert(id)
                    sent.append(input)
                }
                queued.removeAll()
            }
            let message: [String: Any]
            if bufferedIndex < buffered.count {
                message = buffered[bufferedIndex]
                bufferedIndex += 1
            } else {
                guard let next = try await nextOutput() else { continue }
                message = next
            }
            if let id = message["id"] as? Int, waiting.remove(id) != nil,
               (message["result"] as? [String: Any])?["turnId"] as? String != turnID, message["error"] == nil {
                throw AgentQuestionCLI.Failure.invalidResponse
            }
            guard let params = message["params"] as? [String: Any], params["threadId"] as? String == threadID else { continue }
            switch message["method"] as? String {
            case "item/started", "item/completed":
                guard let item = params["item"] as? [String: Any], let type = item["type"] as? String,
                      ["userMessage", "agentMessage", "reasoning", "plan", "contextCompaction"].contains(type) else {
                    throw AgentQuestionCLI.Failure.unexpectedTool
                }
                guard params["turnId"] as? String == turnID, message["method"] as? String == "item/completed" else { continue }
                if type == "userMessage", let clientID = item["clientId"] as? String, let id = UUID(uuidString: clientID) {
                    seen.insert(id)
                }
                if type == "agentMessage" {
                    answer = item["text"] as? String
                    answered = seen
                }
            case "turn/completed":
                if let turn = params["turn"] as? [String: Any], turn["id"] as? String == turnID {
                    guard turn["status"] as? String == "completed" else { throw AgentQuestionCLI.Failure.invalidResponse }
                    completed = true
                }
            default: break
            }
        }
        // A steer acknowledgment precedes delivery. Keep messages still waiting at the last answer.
        accepted.formUnion(sent.map(\.id).filter(answered.contains))
        queued = sent.filter { !answered.contains($0.id) } + queued
        return try AgentQuestionCLI.validated(AgentQuestionCLI.decodeMessage(answer))
    }

    private func request(_ method: String, _ params: [String: Any], keepingEvents: Bool = false) async throws -> [String: Any] {
        let id = try await send(method, params)
        while true {
            guard let message = try await nextOutput() else { continue }
            if message["id"] as? Int == id {
                guard let result = message["result"] as? [String: Any] else { throw AgentQuestionCLI.Failure.invalidResponse }
                return result
            }
            if keepingEvents { earlyEvents.append(message) }
        }
    }

    private func send(_ method: String, _ params: [String: Any]) async throws -> Int {
        nextRequestID += 1
        let id = nextRequestID
        try await wire.send(["id": id, "method": method, "params": params])
        return id
    }

    private func nextOutput() async throws -> [String: Any]? {
        switch try await wire.next() {
        case .followUp(let input):
            queued.append(input)
            return nil
        case .output(let data):
            let message = try questionObject(data)
            if message["id"] != nil, message["method"] != nil { throw AgentQuestionCLI.Failure.unexpectedTool }
            return message
        }
    }

    private static func textInput(_ text: String) -> [String: String] { ["type": "text", "text": text] }
}

@MainActor private struct ClaudeQuestionSession {
    let wire: AgentQuestionProcess

    func run(_ prompt: String, session: UUID?) async throws -> AgentQuestionCLI.Turn {
        let initial = UUID()
        var awaiting = Set([initial])
        var accepted = Set<UUID>()
        var replies: [AgentQuestionCLI.Reply] = []
        var boundSession = session
        try await send(prompt, id: initial)

        while !awaiting.isEmpty {
            switch try await wire.next() {
            case .followUp(let input):
                awaiting.insert(input.id)
                try await send(input.prompt(), id: input.id)
            case .output(let data):
                let message = try questionObject(data)
                switch message["type"] as? String {
                case "control_request":
                    throw AgentQuestionCLI.Failure.unexpectedTool
                case "assistant":
                    try checkToolUse(message)
                case "result":
                    let result = try AgentQuestionCLI.decode(data, assistant: .claude, expectedSession: boundSession)
                    boundSession = result.session
                    let ids = (message["user_message_uuids"] as? [String] ?? []) + [message["user_message_uuid"] as? String].compactMap { $0 }
                    let matched = awaiting.intersection(ids.compactMap(UUID.init(uuidString:)))
                    guard !matched.isEmpty || (ids.isEmpty && awaiting.count == 1) else {
                        throw AgentQuestionCLI.Failure.invalidResponse
                    }
                    let answered = matched.isEmpty ? awaiting : matched
                    awaiting.subtract(answered)
                    accepted.formUnion(answered)
                    replies.append(result.reply)
                default: break
                }
            }
        }
        guard let boundSession else { throw AgentQuestionCLI.Failure.invalidResponse }
        accepted.remove(initial)
        return .init(session: boundSession, reply: replies.removeLast(), priorReplies: replies, steeredIDs: accepted)
    }

    private func send(_ prompt: String, id: UUID) async throws {
        try await wire.send([
            "type": "user", "message": ["role": "user", "content": prompt], "uuid": id.uuidString.lowercased(),
            "session_id": "", "parent_tool_use_id": NSNull()
        ])
    }

    private func checkToolUse(_ event: [String: Any]) throws {
        let message = event["message"] as? [String: Any]
        let blocks = message?["content"] as? [[String: Any]] ?? []
        guard !blocks.contains(where: {
            $0["type"] as? String == "tool_use" && $0["name"] as? String != "StructuredOutput"
        }) else { throw AgentQuestionCLI.Failure.unexpectedTool }
    }
}

private func questionObject(_ data: Data) throws -> [String: Any] {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw AgentQuestionCLI.Failure.invalidResponse
    }
    return object
}
