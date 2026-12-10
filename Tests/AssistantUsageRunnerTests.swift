import Foundation
import Testing
@testable import MergeTether

@Suite("Assistant usage process capture")
struct AssistantUsageRunnerTests {
    @Test("Verifier requests record their purpose, originating attempt, and estimate diagnostic")
    func verifierAttributionAndEstimateDiagnostics() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = AssistantUsageStore(file: file)
        let target = AssistantUsageMergeRequest(host: "gitlab.example.test", username: "me", projectID: 7, iid: 11)
        let attempt = UUID()
        let turn = #"{"type":"turn.completed","usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":0}}"#
        let error = #"{"type":"error","message":"provider interruption"}"#

        _ = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/usr/bin/printf"),
            arguments: ["%s\n", error, turn], environment: [:],
            usage: .init(role: .verifier, assistant: .codex, model: "gpt-6-luna", mergeRequest: target,
                purpose: .draftProofRecovery, correlationID: attempt), store: store)
        _ = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/bin/echo"),
            arguments: [turn], environment: [:],
            usage: .init(role: .verifier, assistant: .codex, model: "unpriced-fixture", mergeRequest: target,
                purpose: .reReview), store: store)
        _ = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/bin/echo"),
            arguments: ["no usage"], environment: [:],
            usage: .init(role: .verifier, assistant: .claude, mergeRequest: target,
                purpose: .commentOrigin), store: store)

        let snapshot = try await AssistantUsageStore(file: file).snapshot()
        let total = snapshot.total(for: target, role: .verifier)
        #expect(total.estimatedUSD == 0.1 && total.unknownCostRuns == 3)
        #expect(total.estimateIssues == [.incompleteUsage: 1, .unpricedModel: 1, .missingUsage: 1])
        let entries = snapshot.recentVerifierRequests(for: target)
        #expect(entries.count == 3)
        #expect(entries.first { $0.purpose == .draftProofRecovery }?.correlationID == attempt)
        #expect(entries.first { $0.purpose == .draftProofRecovery }?.total.inputTokens == 1_000_000)
    }

    @MainActor @Test func latePersistenceHoldPreventsTheExecutableAfterUsagePreparation() async throws {
        // given
        let file = temporaryFile()
        let folder = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appending(path: "fixture-cli")
        let started = folder.appending(path: "started")
        try Data("#!/bin/sh\n/usr/bin/touch \"$1\"\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let suite = "LateWorkerPersistence.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let store = AssistantUsageStore(file: file)

        // when
        await #expect(throws: CancellationError.self) {
            _ = try await AssistantUsageRunner.run(script, arguments: [started.path], environment: [:],
                usage: .init(role: .codingAgent, assistant: .codex), store: store,
                beforeLaunch: { @MainActor in
                    let prepared = try await store.snapshot()
                    #expect(prepared.total(for: .codingAgent).runs == 1)
                    settings.recordPersistenceFailure("assistantHandoffs")
                    guard settings.automaticActionsAllowed else { throw CancellationError() }
                })
        }

        // then
        #expect(!settings.automaticActionsAllowed)
        #expect(!FileManager.default.fileExists(atPath: started.path))
        let snapshot = try await store.snapshot()
        #expect(snapshot.total(for: .codingAgent).runs == 0)
    }

    @MainActor @Test func aRefusedAtomicSpawnDoesNotRunTheCLIOrCountAnAttempt() async throws {
        let file = temporaryFile(), folder = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appending(path: "fixture-cli"), started = folder.appending(path: "started")
        try Data("""
        #!/bin/sh
        /usr/bin/touch "$1"
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let store = AssistantUsageStore(file: file)
        var activity: [Date?] = []
        await #expect(throws: CancellationError.self) {
            _ = try await AssistantUsageRunner.run(script, arguments: [started.path], environment: [:],
                usage: .init(role: .codingAgent, assistant: .codex), store: store, authorizeLaunch: { false },
                onProcessActivity: { activity.append($0) })
        }
        #expect(activity.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: started.path))
        #expect(try await store.snapshot().total(for: .codingAgent).runs == 0)
    }

    @MainActor @Test func processActivityEndsBeforePostExitDiagnostics() async throws {
        @MainActor final class Activity {
            var dates: [Date?] = []
        }
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let activity = Activity()
        let output = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/usr/bin/false"), environment: [:],
            usage: .init(role: .codingAgent, assistant: .codex), store: AssistantUsageStore(file: file),
            authorizeLaunch: { activity.dates.isEmpty }, onProcessActivity: { activity.dates.append($0) },
            codexProbe: { _, _ in
                await MainActor.run { #expect(activity.dates.count == 2 && activity.dates.last == .some(nil)) }
                return nil
            })
        #expect(output.exitCode != 0)
        #expect(activity.dates.first?.map { $0 <= Date() } == true)
    }

    @MainActor @Test func cancellationBeforeTheAuthorizationTurnDoesNotCountAnUnstartedCLI() async throws {
        let file = temporaryFile(), folder = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appending(path: "fixture-cli"), started = folder.appending(path: "started")
        try Data("""
        #!/bin/sh
        /usr/bin/touch "$1"
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let store = AssistantUsageStore(file: file)
        var authorizations = 0
        let task = Task {
            try await AssistantUsageRunner.run(script, arguments: [started.path], environment: [:],
                usage: .init(role: .codingAgent, assistant: .codex), store: store,
                beforeLaunch: { withUnsafeCurrentTask { $0?.cancel() } },
                authorizeLaunch: { authorizations += 1; return true })
        }
        do { _ = try await task.value; Issue.record("Expected cancellation before spawn") } catch is CancellationError {}
        #expect(authorizations == 0 && !FileManager.default.fileExists(atPath: started.path))
        #expect(try await store.snapshot().total(for: .codingAgent).runs == 0)
    }

    @Test("MR request counts follow CLI attempts rather than internal completed turns", arguments: AssistantUsageRole.allCases)
    func mergeRequestAttempts(_ role: AssistantUsageRole) async throws {
        // given
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = AssistantUsageStore(file: file)
        let target = AssistantUsageMergeRequest(host: "gitlab.example.test", username: "me", projectID: 7, iid: 11)
        let turn = #"{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":60,"output_tokens":20}}"#

        // when: one failed attempt reports two turns; the fresh retry reports one
        let failed = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"printf '%s\n' "$1" "$1"; exit 7"#, "fixture", turn],
            environment: [:], usage: .init(role: role, assistant: .codex, model: "gpt-6.1-sol", mergeRequest: target), store: store)
        let retry = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/bin/echo"), arguments: [turn],
            environment: [:], usage: .init(role: role, assistant: .codex, model: "gpt-6.1-sol", mergeRequest: target), store: store)
        let snapshot = try await AssistantUsageStore(file: file).snapshot()
        let total = snapshot.total(for: target, role: role)

        // then
        #expect(failed.exitCode == 7 && retry.exitCode == 0)
        #expect(total.runs == 2 && total.unknownCostRuns == 1)
        #expect(total.inputTokens == 300 && total.cachedInputTokens == 180 && total.outputTokens == 60)
        let otherRole: AssistantUsageRole = role == .codingAgent ? .verifier : .codingAgent
        #expect(snapshot.total(for: target, role: otherRole).runs == 0)
    }

    @Test("Transient accounting failures retain measured runs for the next successful write")
    func transientAccountingRecovery() async throws {
        let file = temporaryFile()
        let parent = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: parent) }
        // A regular file blocks creation of the usage directory without changing global permissions.
        try Data("temporary blocker".utf8).write(to: parent)
        let store = AssistantUsageStore(file: file)
        let first = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/bin/echo"), arguments: [#"{"total_cost_usd":0.25}"#],
            environment: [:], usage: .init(role: .codingAgent, assistant: .claude), store: store)
        #expect(first.exitCode == 0)
        await #expect(throws: (any Error).self) { try await store.snapshot() }
        try FileManager.default.removeItem(at: parent)
        let second = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/bin/echo"), arguments: [#"{"total_cost_usd":0.5}"#],
            environment: [:], usage: .init(role: .codingAgent, assistant: .claude), store: store)
        #expect(second.exitCode == 0)
        let restarted = AssistantUsageStore(file: file)
        let total = try await restarted.snapshot().total(for: .codingAgent)
        #expect(total.runs == 2 && total.estimatedUSD == 0.75 && total.unknownCostRuns == 0)
    }

    @Test("Codex failure after a completed turn retains a partial subtotal", arguments: [0, 1])
    func incompleteCodexExit(_ exitCode: Int) async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = AssistantUsageStore(file: file)
        let output = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", """
            printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":0}}' '{"type":"turn.failed","error":{"message":"later request failed"}}'; exit \(exitCode)
            """], environment: [:], usage: .init(role: .codingAgent, assistant: .codex, model: "gpt-6-luna"), store: store)
        #expect(output.exitCode == exitCode)
        let total = try await store.snapshot().total(for: .codingAgent)
        #expect(total.estimatedUSD == 0.1)
        #expect(total.inputTokens == 1_000_000)
        #expect(total.unknownCostRuns == 1)
    }

    @Test("Nonzero CLI exits still retain reported usage")
    func failingProcess() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = AssistantUsageStore(file: file)
        let output = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"printf '%s' '{"total_cost_usd":0.25}'; exit 7"#], environment: [:],
            usage: .init(role: .codingAgent, assistant: .claude), store: store)
        #expect(output.exitCode == 7)
        let total = try await store.snapshot().total(for: .codingAgent)
        #expect(total.runs == 1 && total.estimatedUSD == 0.25 && total.unknownCostRuns == 0)
    }

    @Test("Timeout preserves completed-turn usage and marks the run as partial")
    func timeout() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = AssistantUsageStore(file: file)
        do {
            _ = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c",
                #"printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":0}}'; /bin/sleep 10"#],
                environment: [:], timeout: 0.3, usage: .init(role: .verifier, assistant: .codex, model: "gpt-6-luna"), store: store)
            Issue.record("Expected timeout")
        } catch ProcessRunner.RunError.timedOut {}
        let total = try await store.snapshot().total(for: .verifier)
        #expect(total.runs == 1 && total.estimatedUSD == 0.1 && total.unknownCostRuns == 1)
        #expect(total.inputTokens == 1_000_000)
    }

    @Test("Cancellation is retained as unknown instead of zero; launch failure adds no run")
    func cancellationAndLaunchFailure() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = AssistantUsageStore(file: file)
        let task = Task {
            try await AssistantUsageRunner.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"], environment: [:],
                usage: .init(role: .verifier, assistant: .codex), store: store)
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do { _ = try await task.value; Issue.record("Expected cancellation") } catch is CancellationError {}
        do {
            _ = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/missing/cli"), environment: [:],
                usage: .init(role: .codingAgent, assistant: .codex), store: store)
            Issue.record("Expected launch failure")
        } catch ProcessRunner.RunError.launchFailed {}
        let snapshot = try await store.snapshot()
        #expect(snapshot.total(for: .verifier).runs == 1)
        #expect(snapshot.total(for: .verifier).unknownCostRuns == 1)
        #expect(snapshot.total(for: .codingAgent).runs == 0)
    }

    @Test("Accounting failure cannot turn a successful CLI run into failed automation")
    func accountingFailure() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: file)
        let output = try await AssistantUsageRunner.run(URL(fileURLWithPath: "/bin/echo"), arguments: ["ready"], environment: [:],
            usage: .init(role: .verifier, assistant: .codex), store: AssistantUsageStore(file: file))
        #expect(output.exitCode == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "ready\n")
        #expect(try Data(contentsOf: file) == Data("broken".utf8))
    }

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "UsageRunnerTests-\(UUID())/usage.json")
    }
}
