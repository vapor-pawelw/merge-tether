import Darwin
import Foundation
import os
import Testing
@testable import MergeTether

@Suite("ProcessRunner")
struct ProcessRunnerTests {
    #if DEBUG
    @Test(arguments: ["glab", "gh", "codex", "claude", "GLAB"])
    func testHostsRejectInstalledServiceCLIsButAllowTemporaryFixtures(_ name: String) throws {
        let testEnvironment = ["XCTestSessionIdentifier": "fixture-session"]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let installed = URL(fileURLWithPath: "/opt/homebrew/bin/\(name)")
        #expect(!ProcessRunner.permitsTestExecutable(installed, environment: testEnvironment, temporaryDirectory: root))
        #expect(ProcessRunner.permitsTestExecutable(root.appendingPathComponent(name), environment: testEnvironment,
                                                   temporaryDirectory: root))
        #expect(ProcessRunner.permitsTestExecutable(installed, environment: [:], temporaryDirectory: root))
        #expect(ProcessRunner.permitsTestExecutable(URL(fileURLWithPath: "/bin/sh"), environment: testEnvironment,
                                                   temporaryDirectory: root))
    }

    @Test func testHostCannotBypassTheServiceCLIGuardWithASymlink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixtures = root.appendingPathComponent("fixtures")
        try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: false)
        let link = fixtures.appendingPathComponent("cli")
        let forbidden = root.appendingPathComponent("glab")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: forbidden)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: forbidden)
        #expect(!ProcessRunner.permitsTestExecutable(link, environment: ["XCTestSessionIdentifier": "fixture-session"],
                                                    temporaryDirectory: fixtures))
    }

    @Test func serviceFixturesInAnExplicitlyIsolatedHomeRemainUsable() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = ["XCTestSessionIdentifier": "fixture-session", "HOME": home.path,
                           "CFFIXED_USER_HOME": home.path, "MERGETETHER_TEST_FIXTURE_HOME": home.path]
        let otherTemporary = home.appendingPathComponent("other-temporary")
        let fixture = home.appendingPathComponent(".local/bin/claude")
        #expect(!ProcessRunner.permitsTestExecutable(fixture, environment: environment, temporaryDirectory: otherTemporary))
        try Data("MergeTether test home\n".utf8).write(to: home.appendingPathComponent(".mergetether-test-home"))
        #expect(ProcessRunner.permitsTestExecutable(fixture, environment: environment, temporaryDirectory: otherTemporary))
        #expect(!ProcessRunner.permitsTestExecutable(URL(fileURLWithPath: "/opt/homebrew/bin/glab"),
                                                     environment: environment, temporaryDirectory: otherTemporary))
    }

    @Test func testHostsDoNotDiscoverInstalledCLIsOrProbeTheLoginShell() async {
        for provider in CodeHost.allCases {
            #expect(await OnboardingDetector.findExecutable(for: provider) == nil)
        }
    }
    #endif

    @Test func installationStatusRequiresAnExecutableFileAndTracksRemoval() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let file = directory.appendingPathComponent("gh")
        #expect(!OnboardingDetector.isExecutable(directory))
        #expect(!OnboardingDetector.isExecutable(file))
        try Data().write(to: file)
        #expect(!OnboardingDetector.isExecutable(file))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        #expect(OnboardingDetector.isExecutable(file))
        try files.removeItem(at: file)
        #expect(!OnboardingDetector.isExecutable(file))
    }

    @Test("durable output is readable while running and survives cancellation")
    func durableOutputSurvivesCancellation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let task = Task {
            try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf 'completed step'; printf 'diagnostic' >&2; /bin/sleep 20"],
                environment: [:], timeout: 30, outputDirectory: folder)
        }
        let stdout = folder.appendingPathComponent("stdout")
        for _ in 0..<100 where (try? Data(contentsOf: stdout).count) != 14 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try String(contentsOf: stdout, encoding: .utf8) == "completed step")
        task.cancel()
        do { _ = try await task.value; Issue.record("Expected cancellation") } catch is CancellationError {}
        #expect(try String(contentsOf: stdout, encoding: .utf8) == "completed step")
        #expect(try String(contentsOf: folder.appendingPathComponent("stderr"), encoding: .utf8) == "diagnostic")
        let attributes = try FileManager.default.attributesOfItem(atPath: stdout.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("drains output while the process is running")
    func drainsLargeOutput() async throws {
        let output = try await ProcessRunner.run(
            URL(fileURLWithPath: "/usr/bin/awk"),
            arguments: [
                "BEGIN { for (i = 0; i < 20000; i++) print \"0123456789abcdef0123456789abcdef\" }",
            ],
            environment: [:],
            timeout: 2
        )

        #expect(output.exitCode == 0)
        #expect(output.stdout.count == 660_000)
        #expect(output.stderr.isEmpty)
    }

    @Test(arguments: [false, true])
    func losingTheWorkspaceStopsTheWorker(_ replaced: Bool) async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = parent.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let command = replaced ? "/bin/mv \"$WORK\" \"$WORK.old\"; /bin/mkdir \"$WORK\"" : "/bin/rm -rf \"$WORK\""
        do {
            _ = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c",
                "printf checkpoint; \(command); /bin/sleep 10"],
                environment: ["WORK": workspace.path], currentDirectory: workspace, timeout: 1,
                outputDirectory: workspace.appendingPathComponent("cli-output"))
            Issue.record("The worker returned after losing its workspace")
        } catch let interruption as ProcessRunner.WorkerInterruption {
            guard case .workspaceLost(let lost) = interruption.reason else {
                Issue.record("Expected workspace loss, got \(interruption.reason)")
                return
            }
            #expect(lost == workspace)
            #expect(interruption.output?.stdout == Data("checkpoint".utf8))
        }
    }

    @Test func normalTemporaryChangesAndAtomicResultWritesLeaveTheWorkspaceUsable() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let output = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c",
            "printf stale > result.json; printf done > result.tmp; /bin/mv -f result.tmp result.json; /bin/sleep 0.2; printf complete"],
            environment: [:], currentDirectory: workspace, timeout: 2,
            outputDirectory: workspace.appendingPathComponent("cli-output"))
        #expect(output.exitCode == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "complete")
        #expect(try String(contentsOf: workspace.appendingPathComponent("result.json"), encoding: .utf8) == "done")
    }

    @Test func oversizedPersistentOutputIsDrainedAndReported() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let outputs = workspace.appendingPathComponent("cli-output")
        do {
            _ = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", """
                /bin/dd if=/dev/zero bs=1048576 count=17 2>/dev/null
                /bin/dd if=/dev/zero bs=1048576 count=2 1>&2 2>/dev/null
                /usr/bin/touch complete
                """], environment: [:], currentDirectory: workspace, timeout: 8, outputDirectory: outputs)
            Issue.record("Oversized machine output was accepted")
        } catch let interruption as ProcessRunner.WorkerInterruption {
            guard case .standardOutputLimitExceeded = interruption.reason else {
                Issue.record("Expected output limit failure, got \(interruption.reason)")
                return
            }
            #expect(interruption.output?.stderr.contains("stderr exceeded its capture limit") == true)
        }
        #expect(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("complete").path))
        #expect(try Data(contentsOf: outputs.appendingPathComponent("stdout")).count == 16 * 1_048_576)
        #expect(try Data(contentsOf: outputs.appendingPathComponent("stderr")).count == 1_048_576)
    }

    @Test("returns the command output even when a background child inherits it", arguments: [false, true])
    func returnsWhileBackgroundChildIsRunning(_ persistent: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = ContinuousClock()
        let start = clock.now
        let output = try await ProcessRunner.run(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "/bin/sleep 3 & printf ready; printf diagnostic >&2"],
            environment: [:],
            timeout: 1,
            outputDirectory: persistent ? folder : nil
        )

        #expect(output.exitCode == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "ready")
        #expect(output.stderr == "diagnostic")
        #expect(start.duration(to: clock.now) < .seconds(2))
    }

    @Test("a command that exited successfully is not reported as timed out")
    func successfulExitWinsAgainstTheDeadline() async throws {
        for _ in 0..<10 {
            for deadline in [0.0005, 0.001, 0.002, 0.004] {
                let exitCode = OSAllocatedUnfairLock(initialState: Int32?.none)
                do {
                    let output = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/true"),
                        environment: [:], timeout: deadline, onOutput: { output in exitCode.withLock { $0 = output.exitCode } })
                    #expect(output.exitCode == 0)
                } catch ProcessRunner.RunError.timedOut {
                    #expect(exitCode.withLock { $0 } != 0)
                }
            }
        }
    }

    @Test("force-stops a process that ignores termination after timing out")
    func forceStopsAfterTimeout() async throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProcessRunnerTests-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }

        var childPID: pid_t?
        defer {
            if let childPID, kill(childPID, 0) == 0 {
                kill(childPID, SIGKILL)
            }
        }

        do {
            _ = try await ProcessRunner.run(
                URL(fileURLWithPath: "/bin/sh"),
                arguments: [
                    "-c",
                    "trap '' TERM; echo $$ > \"$PID_FILE\"; while :; do :; done",
                ],
                environment: ["PID_FILE": pidFile.path],
                timeout: 0.2
            )
            Issue.record("Expected the process to time out")
        } catch ProcessRunner.RunError.timedOut {
            // Expected.
        } catch {
            Issue.record("Expected timedOut, got \(error)")
        }

        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPID = try #require(pid_t(pidText))
        childPID = parsedPID

        #expect(kill(parsedPID, 0) != 0)
    }

    @Test("force-stops a process that ignores termination after cancellation")
    func forceStopsAfterCancellation() async throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProcessRunnerTests-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }

        var childPID: pid_t?
        defer {
            if let childPID, kill(childPID, 0) == 0 {
                kill(childPID, SIGKILL)
            }
        }

        let task = Task {
            try await ProcessRunner.run(
                URL(fileURLWithPath: "/bin/sh"),
                arguments: [
                    "-c",
                    "trap '' TERM; echo $$ > \"$PID_FILE\"; while :; do :; done",
                ],
                environment: ["PID_FILE": pidFile.path],
                timeout: 2
            )
        }

        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPID = try #require(pid_t(pidText))
        childPID = parsedPID

        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }

        #expect(kill(parsedPID, 0) != 0)
    }
    @Test("cancellation terminates descendant commands in the isolated process group")
    func cancellationStopsDescendants() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("ProcessRunnerChild-\(UUID()).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let task = Task {
            try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c",
                "trap '' TERM; /bin/sh -c 'trap \"\" TERM; echo $$ > \"$PID_FILE\"; while :; do /bin/sleep 1; done' & wait"],
                environment: ["PID_FILE": pidFile.path], timeout: 10)
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let child = try #require(pid_t(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { if kill(child, 0) == 0 { kill(child, SIGKILL) } }
        task.cancel()
        do { _ = try await task.value; Issue.record("Expected cancellation") }
        catch is CancellationError {}
        try await Task.sleep(for: .milliseconds(650))
        #expect(kill(child, 0) != 0)
    }

    @Test("cancellation stops a grandchild that detached into a new session")
    func cancellationStopsDetachedGrandchild() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("DetachedChild-\(UUID()).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let script = try detachedTreeScript(parentLifetime: 30)
        let task = Task {
            try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", script],
                                        environment: ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "PID_FILE": pidFile.path], timeout: 10)
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) { try await Task.sleep(for: .milliseconds(10)) }
        let child = try #require(pid_t(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { if kill(child, 0) == 0 { kill(child, SIGKILL) } }
        // Let the tracker observe the descendant before it becomes orphaned.
        try await Task.sleep(for: .milliseconds(80))
        task.cancel()
        do { _ = try await task.value; Issue.record("Expected cancellation") } catch is CancellationError {}
        try await Task.sleep(for: .milliseconds(650))
        #expect(kill(child, 0) != 0)
    }

    @Test("normal completion stops a tracked detached grandchild")
    func normalCompletionStopsDetachedGrandchild() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("DetachedChild-\(UUID()).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let output = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", try detachedTreeScript(parentLifetime: 0.3)],
            environment: ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "PID_FILE": pidFile.path], timeout: 10)
        #expect(output.exitCode == 0)
        let child = try #require(pid_t(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { if kill(child, 0) == 0 { kill(child, SIGKILL) } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(kill(child, 0) != 0)
    }

    private func detachedTreeScript(parentLifetime: Double) throws -> String {
        let leaf = #"import os,time; open(os.environ["PID_FILE"],"w").write(str(os.getpid())); time.sleep(30)"#
        let leafLiteral = String(decoding: try JSONEncoder().encode(leaf), as: UTF8.self)
        let middle = "import subprocess,sys,time; subprocess.Popen([sys.executable,'-c',\(leafLiteral)],start_new_session=True); time.sleep(30)"
        let middleLiteral = String(decoding: try JSONEncoder().encode(middle), as: UTF8.self)
        return "import subprocess,sys,time; subprocess.Popen([sys.executable,'-c',\(middleLiteral)]); time.sleep(\(parentLifetime))"
    }

}

extension ProcessRunnerTests {
    @Test(arguments: CodeHost.allCases)
    func terminalSignInUsesTheDetectedCLIAndRemovesItsOwnScript(_ provider: CodeHost) async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("MergeTether's CLI \(UUID())")
        let tool = folder.appendingPathComponent(provider.executable)
        let record = folder.appendingPathComponent("arguments.txt")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$ARGUMENTS\"\n".utf8).write(to: tool)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let login = try #require(CodeHostLogin(provider: provider, executable: tool, host: "Hub.Example.Test"))
        let script = try login.writeScript(in: folder)
        let other = try login.writeScript(in: folder)
        #expect(script != other)
        let mode = try #require(files.attributesOfItem(atPath: script.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue == 0o700)
        let result = try await ProcessRunner.run(script, environment: [
            "ARGUMENTS": record.path, "HOME": folder.path, "PATH": "/usr/bin:/bin"
        ], timeout: 5)
        #expect(result.exitCode == 0)
        let arguments = try String(contentsOf: record, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(arguments == (provider == .gitHub ? ["auth", "login", "--hostname", "hub.example.test"] : ["auth", "login"]))
        #expect(login.command == ([provider.executable] + arguments).joined(separator: " "))
        #expect(!files.fileExists(atPath: script.path) && files.fileExists(atPath: other.path))
    }

    @Test func terminalSignInRejectsInvalidOrMismatchedGitHubTargets() {
        let tool = URL(fileURLWithPath: "/fixture/gh")
        for host in [nil, "", "https://github.com", "hub.example.test/path", "example.test --web", "-w"] {
            #expect(CodeHostLogin(provider: .gitHub, executable: tool, host: host) == nil)
        }
        #expect(CodeHostLogin(provider: .gitLab, executable: tool, host: nil) == nil)
    }
}
