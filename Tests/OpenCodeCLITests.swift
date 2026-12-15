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
