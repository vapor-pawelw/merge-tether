import Foundation
import Testing
@testable import MergeTether

@MainActor
struct ReviewChangeVerifierTests {
    private let change = ReviewChangeCheck(reviewedHead: String(repeating: "a", count: 40),
        currentHead: String(repeating: "b", count: 40), reviewedBase: nil, currentBase: nil,
        paths: ["Client.swift"], discussionFingerprint: "fixture")

    @Test(arguments: [AutomationAssistant.codex, .claude, .opencode], CodeHost.allCases)
    func configuredVerifierComparesEachHostsDiffVersionsWithReadOnlyInstructions(
        _ assistant: AutomationAssistant, _ provider: CodeHost
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "fixture")
        var automation = AutomationSettings()
        automation.applyPreset(.full, for: assistant)
        if assistant == .opencode { automation.openCodeModel = "fixture/test" }
        let configuration = StructuredVerifierCLI.Configuration(automation)
        let github = provider == .gitHub
        let host = github ? "github.com" : "gitlab.example.test"
        let url = try #require(URL(string: "https://\(host)/team/repo/" + (github ? "pull/11" : "-/merge_requests/11")))
        let input = ReviewChangeVerifier.Input(host: host, userID: 1, username: "me", projectID: 7, iid: 11,
            url: url, targetBranch: "main", change: change)
        try Data("""
            #!/usr/bin/python3
            import json,sys
            args=sys.argv[1:]
            text=sys.stdin.read()
            assert args[args.index('--model')+1]=='\(configuration.model)'
            if args[0]=='exec':
                assert '--dangerously-bypass-approvals-and-sandbox' in args
                schema=json.load(open(args[args.index('--output-schema')+1]))
            elif args[0]=='run':
                assert args[args.index('--agent')+1]=='build'
                schema=json.loads(text[text.index('{"type":"object","additionalProperties"'):])
            else:
                assert args[args.index('--tools')+1]=='default' and '--dangerously-skip-permissions' in args
                schema=json.loads(args[args.index('--json-schema')+1])
                text=args[args.index('-p')+1]+text
            assert set(schema['required'])=={'reviewedHead','currentHead','decision','locations'}
            assert schema['additionalProperties']==False
            assert '\(provider.executable) api --method GET --hostname \(host)' in text
            assert '\(github ? "each PR patch against its own merge base" : "head_commit_sha")' in text
            assert 'read-only' in text and 'conflict resolutions' in text and 'Client.swift' in text
            assert 'a'*40 in text and 'b'*40 in text and 'Never change files' in text
            result={'reviewedHead':'a'*40,'currentHead':'b'*40,'decision':'review','locations':[{'path':'Client.swift','line':9}]}
            if args[0]=='exec': json.dump(result,open(args[args.index('-o')+1],'w'))
            elif args[0]=='run':
                \(OpenCodeCLITests.emitResult)
            else: print(json.dumps({'is_error':False,'structured_output':result}))
            """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let result = try await ReviewChangeVerifier.run(input, configuration: configuration, executable: script)

        #expect(result.decision == .review)
        #expect(result.locations == [.init(path: "Client.swift", line: 9)])
    }

    @Test(arguments: CodeHost.allCases, [false, true])
    func privateReviewCanTraceANewEditIntoApprovedCode(_ provider: CodeHost, newlyReachableCrash: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appending(path: "fixture")
        var automation = AutomationSettings()
        automation.applyPreset(.full, for: .codex)
        let configuration = StructuredVerifierCLI.Configuration(reviewing: automation)
        let github = provider == .gitHub
        let host = github ? "github.com" : "gitlab.example.test"
        let url = try #require(URL(string: "https://\(host)/team/repo/" + (github ? "pull/11" : "-/merge_requests/11")))
        let input = ReviewChangeVerifier.Input(host: host, userID: 1, username: "me", projectID: 7, iid: 11,
            url: url, targetBranch: "main", change: change)
        try Data("""
            #!/usr/bin/python3
            import json,sys
            args=sys.argv[1:]
            text=sys.stdin.read()
            assert args[args.index('--model')+1]=='\(automation.codingModel(for: .codex))'
            assert 'model_reasoning_effort="\(automation.codingThinking(for: .codex).rawValue)"' in args
            schema=json.load(open(args[args.index('--output-schema')+1]))
            assert set(schema['required'])=={'reviewedHead','currentHead','decision','path','introducedChange','impact'}
            assert '\(provider.executable) api --method GET --hostname \(host)' in text
            assert '\(github ? "each PR patch against its own merge base" : "head_commit_sha")' in text
            assert 'only confirmed merge blockers' in text and 'Never report pre-existing issues' in text
            assert 'failure in unchanged code' in text and 'makes it reachable' in text
            assert 'path of the file containing the new edit' in text
            assert 'read-only' in text and 'Never change files' in text and 'withdraw' in text
            assert 'a'*40 in text and 'b'*40 in text
            result={'reviewedHead':'a'*40,'currentHead':'b'*40,'decision':'clear','path':None,'introducedChange':None,'impact':None}
            if \(newlyReachableCrash ? "True" : "False"):
                result.update(decision='blocker', path='Client.swift',
                              introducedChange='Removing the guard passes empty results to the renderer.',
                              impact='Renderer.swift now crashes on items[0] when a search has no matches.')
            json.dump(result,open(args[args.index('-o')+1],'w'))
            """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let result = try await PostApprovalReviewer.run(input, configuration: configuration, executable: script)
        let outcome = try result.outcome(for: change)
        if newlyReachableCrash {
            #expect(change.paths == ["Client.swift"])
            guard case .blocker(let finding) = outcome else { Issue.record("Lost a regression in approved code"); return }
            #expect(finding.path == "Client.swift")
            #expect(finding.impact.contains("Renderer.swift"))
        } else {
            #expect(outcome == .clear)
        }
    }

    @Test func noBlockerWithoutTheCorrectRevisionChangedPathCauseAndImpact() {
        typealias Result = PostApprovalReviewer.Result
        for result in [
            Result(reviewedHead: "stale", currentHead: change.currentHead, decision: .clear,
                   path: nil, introducedChange: nil, impact: nil),
            Result(reviewedHead: change.reviewedHead, currentHead: "other", decision: .blocker,
                   path: "Client.swift", introducedChange: "edit", impact: "failure"),
            Result(reviewedHead: change.reviewedHead, currentHead: change.currentHead, decision: .blocker,
                   path: "Unrelated.swift", introducedChange: "edit", impact: "failure"),
            Result(reviewedHead: change.reviewedHead, currentHead: change.currentHead, decision: .blocker,
                   path: "Client.swift", introducedChange: " ", impact: "failure"),
            Result(reviewedHead: change.reviewedHead, currentHead: change.currentHead, decision: .blocker,
                   path: "Client.swift", introducedChange: "edit", impact: nil),
            Result(reviewedHead: change.reviewedHead, currentHead: change.currentHead, decision: .clear,
                   path: "Client.swift", introducedChange: "edit", impact: "failure")
        ] {
            #expect(throws: StructuredVerifierCLI.Failure.self) { try result.outcome(for: change) }
        }
    }

    @Test func malformedOrUnrelatedLocationsCannotSuppressTheCheckOrSteerTheWorker() {
        typealias Result = ReviewChangeVerifier.Result
        let location = ReviewChangeVerifier.Location(path: "Client.swift", line: 9)
        for result in [
            Result(reviewedHead: "stale", currentHead: change.currentHead, decision: .skip, locations: []),
            Result(reviewedHead: change.reviewedHead, currentHead: "other", decision: .skip, locations: []),
            Result(reviewedHead: change.reviewedHead, currentHead: change.currentHead, decision: .skip, locations: [location]),
            Result(reviewedHead: change.reviewedHead, currentHead: change.currentHead, decision: .review,
                locations: [.init(path: "Unrelated.swift", line: 1)]),
            Result(reviewedHead: change.reviewedHead, currentHead: change.currentHead, decision: .review,
                locations: [.init(path: "Client.swift", line: -1)]),
            Result(reviewedHead: change.reviewedHead, currentHead: change.currentHead, decision: .review,
                locations: Array(repeating: location, count: 13))
        ] {
            #expect(throws: ReviewChangeVerifier.Failure.self) { try result.validate(for: change) }
        }
    }
}
