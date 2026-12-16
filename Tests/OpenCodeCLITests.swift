import Foundation
import Testing
@testable import MergeTether

struct OpenCodeCLITests {
    /// Python expression used by the local CLI fixtures to emit a completed v2 step.
    static let emitResult = #"""
        print(json.dumps({'type':'step_start','sessionID':'ses_fixture','part':{'messageID':'result'}}), json.dumps({'type':'text','sessionID':'ses_fixture','part':{'messageID':'result','text':json.dumps(result)}}), json.dumps({'type':'step_finish','sessionID':'ses_fixture','part':{'messageID':'result','reason':'stop'}}), sep='\n')
        """#

    private static let events = """
        {"type":"step_start","sessionID":"ses_fixture","part":{"messageID":"first"}}
        {"type":"text","sessionID":"ses_fixture","part":{"messageID":"first","text":"Earlier commentary."}}
        {"type":"tool_use","sessionID":"ses_fixture","part":{"tool":"mergetether_mergetether","state":{"output":"ignored"}}}
        {"type":"step_finish","sessionID":"ses_fixture","part":{"messageID":"first","reason":"tool-calls","tokens":{"input":10,"output":2,"reasoning":1,"cache":{"read":5,"write":2}},"cost":0.001}}
        {"type":"step_start","sessionID":"ses_fixture","part":{"messageID":"last"}}
        {"type":"text","sessionID":"ses_fixture","part":{"messageID":"last","text":"{\\"status\\":\\"succeeded\\",\\"summary\\":\\"Reviewed.\\"}"}}
        {"type":"step_finish","sessionID":"ses_fixture","part":{"messageID":"last","reason":"stop","tokens":{"input":6,"output":4,"reasoning":1,"cache":{"read":9,"write":0}},"cost":0.002}}
        """

    @Test func workerAcceptsOnlyCompletedResultAndRecordsOpenCodeUsage() throws {
        let data = Data(Self.events.utf8)
        let result = try AssistantJobResult.codex(OpenCodeCLI.response(data, access: .tools))
        #expect(result.summary == "Reviewed.")
        let usage = AssistantUsageParser.parse(data, assistant: .opencode, model: "fixture/coder")
        #expect(usage.tokens == .init(input: 32, cachedInput: 14, output: 8))
        #expect(usage.estimatedUSD == 0.003)
        #expect(usage.terminalComplete == true)
        let partial = Data(Self.events.split(separator: "\n").dropLast().joined(separator: "\n").utf8)
        #expect(throws: OpenCodeCLI.Failure.self) { try OpenCodeCLI.response(partial, access: .tools) }
        let mixed = Data(Self.events.replacingOccurrences(of: #""sessionID":"ses_fixture","part":{"messageID":"last","reason""#,
            with: #""sessionID":"other","part":{"messageID":"last","reason""#).utf8)
        #expect(throws: OpenCodeCLI.Failure.self) { try OpenCodeCLI.response(mixed, access: .tools) }
    }

    @Test func restrictedReviewOnlyAcceptsItsReadTool() throws {
        let helper = URL(fileURLWithPath: "/tmp/MergeTether")
        let access = OpenCodeCLI.Access.review(helper: helper)
        let environment = try OpenCodeCLI.environment(["HOME": "/tmp/home", "GIT_CONFIG_COUNT": "2", "OPENCODE_DB": "/tmp/provider.db"], access: access)
        #expect(environment["OPENCODE_DB"] == "/tmp/provider.db")
        #expect(environment["GIT_CONFIG_COUNT"] == "2")
        let content = try #require(environment["OPENCODE_CONFIG_CONTENT"])
        let config = try #require(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        let permissions = try #require(config["permissions"] as? [[String: String]])
        #expect(permissions == [
            ["action": "*", "resource": "*", "effect": "deny"],
            ["action": "mergetether_mergetether", "resource": "*", "effect": "allow"]
        ])
        _ = try OpenCodeCLI.response(Data(Self.events.utf8), access: access)
        let shell = Self.events.replacingOccurrences(of: "mergetether_mergetether", with: "shell")
        #expect(throws: OpenCodeCLI.Failure.self) { try OpenCodeCLI.response(Data(shell.utf8), access: access) }
        #expect(throws: OpenCodeCLI.Failure.self) {
            try OpenCodeCLI.response(Data(Self.events.utf8), access: .evidenceOnly)
        }
    }

    @Test func requiresAnExplicitModelAndCompatibleStandaloneCLI() throws {
        let help = "--standalone --format --model --agent --auto --title --archived"
        #expect(OpenCodeCLI.supports(version: "opencode v2.5.1\n", help: help))
        #expect(!OpenCodeCLI.supports(version: "1.19.6", help: help))
        #expect(!OpenCodeCLI.supports(version: "2.5.1", help: "--format"))
        #expect(throws: OpenCodeCLI.Failure.self) { try OpenCodeCLI.arguments(model: "", access: .tools) }
        let arguments = try OpenCodeCLI.arguments(model: "company/coder#high", access: .tools)
        #expect(arguments.contains("company/coder#high"))
        #expect(arguments.contains("--standalone"))
        #expect(arguments.contains("--archived"))
        #expect(!arguments.contains("--continue"))
    }

    @Test func recognizesProviderHealthErrorsWithoutParsingToolText() {
        let error = #"{"type":"error","sessionID":"ses_fixture","error":{"type":"provider.auth","status":401,"message":"Unauthorized"}}"#
        let output = ProcessRunner.Output(stdout: Data(error.utf8), stderr: "", exitCode: 1)
        #expect(AssistantCLIHealthIssue.parse(output, assistant: .opencode)?.kind == .loginRequired)
        let success = ProcessRunner.Output(stdout: Data(Self.events.utf8), stderr: "", exitCode: 0)
        #expect(AssistantCLIHealthIssue.confirmsSuccess(success, assistant: .opencode))
    }

    @Test func recommendationsIntersectAvailableNonFreeModelsAcrossBothAgentsAndRoles() throws {
        let catalog = try Self.catalog([
            Self.model("openai", "gpt-6.2-sol"),
            Self.model("openai", "gpt-6.2-astra"),
            Self.model("openai", "gpt-6.1-terra"),
            Self.model("openrouter", "anthropic/claude-opus-5-5"),
            Self.model("proxy", "fast-review", modelID: "claude-haiku-5-5"),
            Self.model("opencode", "big-pickle", input: 0),
            Self.model("openrouter", "other/model:free", input: 0)
        ])
        #expect(catalog.hasNonFreeModels)
        let recommended = catalog.options(showAll: false)
        #expect(recommended.nonFree == [
            "openai/gpt-6.1-terra", "openai/gpt-6.2-sol", "openrouter/anthropic/claude-opus-5-5", "proxy/fast-review"
        ])
        #expect(recommended.free.isEmpty)
        let all = catalog.options(showAll: true)
        #expect(all.nonFree == [
            "openai/gpt-6.1-terra", "openai/gpt-6.2-astra", "openai/gpt-6.2-sol",
            "openrouter/anthropic/claude-opus-5-5", "proxy/fast-review"
        ])
        #expect(all.free == ["opencode/big-pickle", "openrouter/other/model:free"])
    }

    @Test func freeOnlyCatalogShowsAllModelsWithoutAFilter() throws {
        let catalog = try Self.catalog([
            Self.model("opencode", "big-pickle", input: 0),
            Self.model("opencode", "big-pickle", input: 0),
            Self.model("opencode", "unpriced-offer", input: nil),
            Self.model("openrouter", "openai/gpt-6.2-sol", input: 0)
        ])
        #expect(!catalog.hasNonFreeModels)
        let options = catalog.options(showAll: false)
        #expect(options.nonFree.isEmpty)
        #expect(options.free == ["opencode/big-pickle", "opencode/unpriced-offer", "openrouter/openai/gpt-6.2-sol"])
    }

    @Test func mixedCatalogWithoutRecommendationsKeepsTheFilterAndDoesNotShowFreeModelsByDefault() throws {
        let catalog = try Self.catalog([
            Self.model("custom", "unpriced", input: nil),
            Self.model("custom", "output-priced", input: 0, output: 1),
            Self.model("opencode", "big-pickle", input: 0)
        ])
        #expect(catalog.hasNonFreeModels)
        #expect(catalog.options(showAll: false).nonFree.isEmpty)
        #expect(catalog.options(showAll: false).free.isEmpty)
        #expect(catalog.options(showAll: true).nonFree == ["custom/output-priced", "custom/unpriced"])
        #expect(catalog.options(showAll: true).free == ["opencode/big-pickle"])
    }

    @Test(arguments: [true, false])
    func catalogWaitsForProviderPluginsAndClosesItsPrivateServerLease(apiSucceeds: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = folder.appending(path: "opencode")
        let script = """
            #!/bin/sh
            test "$OPENCODE_CONFIG_PROJECT_DISABLE" = 1 && test -n "$OPENCODE_PASSWORD" || exit 1
            case "$*" in
              "serve --stdio --hostname 127.0.0.1 --port 0")
                echo '{"url":"http://127.0.0.1:49152"}'
                read -r ignored
                touch "\(folder.appending(path: "closed").path)"
                ;;
              "models --server http://127.0.0.1:49152")
                touch plugins-ready
                ;;
              "api --server http://127.0.0.1:49152 GET /api/model")
                test -f plugins-ready || exit 2
                echo '{"data":[]}'
                exit \(apiSucceeds ? 0 : 3)
                ;;
              *) exit 4 ;;
            esac
            """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        if apiSucceeds {
            let catalog = try await OpenCodeCLI.modelCatalog(executable: executable)
            #expect(!catalog.hasNonFreeModels)
            #expect(catalog.options(showAll: false).free.isEmpty)
        } else {
            await #expect(throws: OpenCodeCLI.Failure.self) {
                try await OpenCodeCLI.modelCatalog(executable: executable)
            }
        }
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "closed").path))
    }

    private static func catalog(_ models: [[String: Any]]) throws -> OpenCodeCLI.ModelCatalog {
        let data = try JSONSerialization.data(withJSONObject: ["data": models])
        return try JSONDecoder().decode(OpenCodeCLI.ModelCatalog.self, from: data)
    }

    private static func model(_ provider: String, _ id: String, modelID: String? = nil,
                              input: Double? = 1, output: Double = 0) -> [String: Any] {
        let cost: [[String: Any]] = input.map { [["input": $0, "output": output, "cache": ["read": 0, "write": 0]]] } ?? []
        return ["providerID": provider, "id": id, "modelID": modelID ?? id, "cost": cost]
    }

    @Test func modelRoundTripsInAgentPreferencesAndAutomation() throws {
        var settings = AutomationSettings()
        #expect(settings.openCodeModel.isEmpty)
        settings.selectedAssistant = .opencode
        var agent = settings.codingAgentPreferences
        agent.openCodeModel = "company/coder"
        settings.codingAgentPreferences = agent
        let restored = try JSONDecoder().decode(AutomationSettings.self, from: JSONEncoder().encode(settings))
        #expect(restored.codingAgentPreferences == agent)
        #expect(restored.verificationModel(for: .opencode) == "company/coder")
        #expect(restored.codingPolicy == "opencode|company/coder")
    }
}
