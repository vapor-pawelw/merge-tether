import Foundation

/// OpenCode v2 runs with a private server so that the worker's environment and
/// tool policy apply to every request.
enum OpenCodeCLI {
    static let minimumVersion = [2, 5, 1]

    enum Access {
        case tools
        case evidenceOnly
        case review(helper: URL)

        var allowedTool: String? {
            if case .review = self { return "mergetether_mergetether" }
            return nil
        }

        var restrictsTools: Bool {
            if case .tools = self { return false }
            return true
        }
    }

    enum Failure: Error, CustomStringConvertible {
        case modelRequired, modelUnavailable, processFailed(Int32), invalidEvents, incompleteResponse, invalidResponse, unexpectedTool

        var description: String {
            switch self {
            case .modelRequired: "Choose an OpenCode model in Agent settings (provider/model)."
            case .modelUnavailable: "OpenCode cannot use the selected model. Check opencode models and Agent settings."
            case .processFailed(let code): "OpenCode CLI exit \(code)."
            case .invalidEvents: "OpenCode returned invalid or failed run events."
            case .incompleteResponse: "OpenCode did not finish its response."
            case .invalidResponse: "OpenCode did not return the requested JSON result."
            case .unexpectedTool: "OpenCode attempted a tool outside this run's tool policy."
            }
        }
    }

    static func supports(version: String, help: String) -> Bool {
        let label = version.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").last ?? ""
        let number = label.hasPrefix("v") ? label.dropFirst() : label
        let components = number.split(separator: ".", omittingEmptySubsequences: false)
        let parts = components.compactMap { Int($0) }
        return components.count == 3 && parts.count == 3 && parts.first == minimumVersion.first
            && !parts.lexicographicallyPrecedes(minimumVersion)
            && ["--standalone", "--format", "--model", "--agent", "--auto", "--title", "--archived"].allSatisfy(help.contains)
    }

    static func validModel(_ model: String) -> Bool {
        let parts = model.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        return model.utf8.count <= 256 && parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
            && !model.hasPrefix("-") && !model.unicodeScalars.contains {
                CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
            }
    }

    static func arguments(model: String, access: Access) throws -> [String] {
        guard validModel(model) else { throw Failure.modelRequired }
        return ["run", "--standalone", "--format", "json", "--archived", "--title", "MergeTether",
                "--model", model, "--agent", access.restrictsTools ? "mergetether" : "build", "--auto"]
    }

    static func environment(_ base: [String: String], access: Access) throws -> [String: String] {
        var environment = base
        // OpenCode uses the same database for saved provider accounts and sessions.
        // Leave its native store in use so Desktop and CLI see the same accounts.
        environment["OPENCODE_CONFIG_PROJECT_DISABLE"] = "1"
        var config: [String: Any] = ["snapshots": false]
        var policies = [rule("mcp.use", "*", "deny")]
        if access.restrictsTools {
            var permissions = [rule("*", "*", "deny")]
            if let tool = access.allowedTool { permissions.append(rule(tool, "*", "allow")) }
            config["agents"] = ["mergetether": ["mode": "primary", "permissions": permissions]]
            config["permissions"] = permissions
            policies += [rule("skill.use", "*", "deny"), rule("plugin.use", "*", "deny"),
                         rule("websearch.use", "*", "deny")]
        }
        if case .review(let helper) = access {
            policies.append(rule("mcp.use", "mergetether", "allow"))
            config["mcp"] = ["servers": ["mergetether": ["type": "local", "command": [helper.path, "--review-mcp"],
                "codemode": false, "protocol": "legacy"]]]
        }
        config["policies"] = policies
        environment["OPENCODE_CONFIG_CONTENT"] = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
        return environment
    }

    private static func rule(_ action: String, _ resource: String, _ effect: String) -> [String: String] {
        ["action": action, "resource": resource, "effect": effect]
    }

    static func prompt(_ input: Data, schema: String) -> Data {
        input + Data(("""

            Return the final result as one JSON object matching the schema below. Do not wrap it in Markdown,
            and do not include explanatory text before or after the JSON object. Use earlier steps for tool calls.

            """ + schema + "\n").utf8)
    }

    static func run(executable: URL, model: String, schema: String, input: Data, environment: [String: String],
                    directory: URL, timeout: TimeInterval, usage: AssistantUsageRunner.Context,
                    authorizeLaunch: (@MainActor @Sendable () -> Bool)? = nil) async throws -> Data {
        let output = try await AssistantUsageRunner.run(executable, arguments: arguments(model: model, access: .tools),
            environment: self.environment(environment, access: .tools), currentDirectory: directory,
            timeout: timeout, input: prompt(input, schema: schema), usage: usage, authorizeLaunch: authorizeLaunch)
        try checkExit(output)
        try Task.checkCancellation()
        return try response(output.stdout, access: .tools)
    }

    static func checkExit(_ output: ProcessRunner.Output) throws {
        guard output.exitCode != 0 else { return }
        struct ErrorEvent: Decodable {
            struct ProviderError: Decodable { let type: String }
            let type: String
            let error: ProviderError?
        }
        let decoder = JSONDecoder()
        for line in output.stdout.suffix(131_072).split(separator: 10).reversed() {
            if let event = try? decoder.decode(ErrorEvent.self, from: Data(line)), event.type == "error",
               event.error?.type == "provider.no-route" { throw Failure.modelUnavailable }
        }
        throw Failure.processFailed(output.exitCode)
    }

    static func checkModel(executable: URL, model: String) async -> AssistantCLIHealthCheck {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let output = try await ProcessRunner.run(executable, arguments: arguments(model: model, access: .evidenceOnly),
                environment: environment(AgentProcessEnvironment.readOnly(AssistantCLI.environment), access: .evidenceOnly),
                currentDirectory: directory, timeout: 30, input: Data(#"Reply with only {"ready":true}."#.utf8))
            if let issue = AssistantCLIHealthIssue.parse(output, assistant: .opencode) { return .held(issue) }
            if AssistantCLIHealthIssue.confirmsSuccess(output, assistant: .opencode) { return .available }
        } catch {}
        return .unavailable
    }

    struct Event: Decodable {
        struct Part: Decodable {
            struct Tokens: Decodable {
                struct Cache: Decodable { let read: Int; let write: Int }
                let input: Int
                let output: Int
                let reasoning: Int
                let cache: Cache
            }

            let messageID: String?
            let text: String?
            let reason: String?
            let tool: String?
            let tokens: Tokens?
            let cost: Double?
        }

        let type: String
        let sessionID: String?
        let part: Part?
    }

    /// Take only the final completed step's assistant text. Earlier commentary,
    /// tool output, and a response cut off by a tool call are never results.
    static func response(_ data: Data, access: Access) throws -> Data {
        var session: String?
        var message: String?
        var chunks: [String] = []
        var inStep = false
        var complete = false
        let decoder = JSONDecoder()
        for line in data.split(separator: 10) {
            guard let event = try? decoder.decode(Event.self, from: Data(line)),
                  let sessionID = event.sessionID, session == nil || session == sessionID,
                  event.type != "error" else { throw Failure.invalidEvents }
            session = sessionID
            let part = event.part
            switch event.type {
            case "step_start":
                guard !inStep, let messageID = part?.messageID else { throw Failure.invalidEvents }
                message = messageID
                inStep = true
                chunks = []
                complete = false
            case "text":
                guard inStep, let message, message == part?.messageID, let text = part?.text else {
                    throw Failure.invalidEvents
                }
                chunks.append(text)
            case "tool_use":
                guard inStep, let tool = part?.tool else { throw Failure.invalidEvents }
                if access.restrictsTools, tool != access.allowedTool {
                    throw Failure.unexpectedTool
                }
            case "step_finish":
                guard inStep, let message, message == part?.messageID else { throw Failure.invalidEvents }
                inStep = false
                complete = part?.reason == "stop"
            default: break
            }
        }
        guard complete else { throw Failure.incompleteResponse }
        let result = Data(chunks.joined().utf8)
        guard result.count <= 1_000_000, (try? JSONSerialization.jsonObject(with: result)) is [String: Any] else {
            throw Failure.invalidResponse
        }
        return result
    }
}
