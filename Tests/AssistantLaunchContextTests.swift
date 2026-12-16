import Foundation
import Testing
@testable import MergeTether

struct AssistantLaunchContextTests {
    @Test func shellArgumentsPreserveUntrustedTextLiterally() async throws {
        let text = "title'; printf unwanted\n$(printf unwanted) `printf unwanted` + 🐈"
        let output = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf %s " + AssistantLaunchContext.shellQuote(text)], environment: [:])
        #expect(output.exitCode == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self) == text)
    }

    @Test func appleScriptPreservesCommandsPathsAndUntrustedPromptLiterally() async throws {
        let text = "cd -- '/tmp/a path' && '/opt/homebrew/bin/codex' 'quote \" hello\n\t\\ $() 🐈'"
        let output = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/osascript"),
            arguments: ["-e", "return " + AssistantLaunchContext.appleScriptLiteral(text)], environment: [:])
        #expect(output.exitCode == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self) == text + "\n")
    }

    @Test func terminalConversationRequiresTheUsersOwnMessage() throws {
        let mrURL = URL(string: "https://gitlab.example.org/team/repo/-/merge_requests/7")!
        let context = AssistantLaunchContext(url: mrURL)
        let executable = URL(fileURLWithPath: "/tools with spaces/codex")
        let directory = URL(fileURLWithPath: "/tmp/a directory")
        #expect(context.terminalCommand(assistant: .codex, executable: executable, directory: directory, message: "  \n ") == nil)
        let command = try #require(context.terminalCommand(assistant: .codex, executable: executable, directory: directory,
                                                            message: "Explain the change"))
        #expect(command == "cd -- '/tmp/a directory' && '/tools with spaces/codex' '\(mrURL.absoluteString)\n\nExplain the change'")
    }

    @Test func openCodeStartsInTerminalWithTheMessageAsItsPrompt() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "\(UUID()) + workspace")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "fixture's CLI")
        try Data("#!/bin/sh\nprintf '%s\\000' \"$@\"\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let mrURL = URL(string: "https://gitlab.example.org/team+owner/repo/-/merge_requests/7?tab=changes&view=inline")!
        let context = AssistantLaunchContext(url: mrURL)
        let message = "What's changing?\n$(printf unwanted) + 🐈"
        let command = try #require(context.terminalCommand(assistant: .opencode, executable: executable, directory: directory,
                                                            message: message))
        let output = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", command], environment: [:])
        #expect(output.exitCode == 0)
        #expect(output.stdout == Data("--prompt\u{0}\(mrURL.absoluteString)\n\n\(message)\u{0}".utf8))
    }

    @Test func t3CodeDraftLinkPrefillsAConversationStarterAndPreservesURLCharacters() throws {
        let mrURL = URL(string: "https://gitlab.example.org/team+owner/repo/-/merge_requests/7?tab=changes&view=inline#diff")!
        let context = AssistantLaunchContext(url: mrURL)
        let url = try #require(context.t3CodeDraftURL)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(components.scheme == "t3code")
        #expect(components.host == "new")
        #expect(components.path.isEmpty)
        #expect(components.fragment == nil)
        #expect(components.queryItems == [URLQueryItem(name: "prompt", value: "Regarding \(mrURL.absoluteString), ")])
        #expect(components.percentEncodedQuery?.contains("+") == false)
    }

    @Test func openCodeDesktopDraftLinkPreservesWorkspaceAndMRLink() throws {
        let directory = URL(fileURLWithPath: "/tmp/team+owner/A & B")
        let mrURL = URL(string: "https://github.example.org/team+owner/repo/pull/42?tab=changes&view=inline#diff")!
        let context = AssistantLaunchContext(url: mrURL)
        let url = try #require(context.openCodeDraftURL(directory: directory))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(components.scheme == "opencode")
        #expect(components.host == "new-session")
        #expect(components.fragment == nil)
        #expect(components.queryItems == [
            URLQueryItem(name: "directory", value: directory.path),
            URLQueryItem(name: "prompt", value: "Regarding \(mrURL.absoluteString), ")
        ])
        #expect(components.percentEncodedQuery?.contains("+") == false)
    }

    @MainActor @Test func openCodeDesktopRequiresTheRestoredDraftLink() {
        #expect(!AssistantContextLauncher.supportsOpenCodeDraftLinks(version: "2.3.2"))
        #expect(AssistantContextLauncher.supportsOpenCodeDraftLinks(version: "2.4.0"))
        #expect(AssistantContextLauncher.supportsOpenCodeDraftLinks(version: "2.10.0"))
        #expect(!AssistantContextLauncher.Destination.openCodeDesktop.isCLI)
        #expect(AssistantContextLauncher.Destination.openCodeCLI.isCLI)
    }

    @MainActor @Test func desktopContextIsAnAttachmentWithOnlyTheMRURL() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mrURL = URL(string: "https://gitlab.example.org/team/repo/-/merge_requests/7")!
        let context = AssistantLaunchContext(url: mrURL)
        let file = try AssistantContextLauncher.writeAttachment(context, in: root)
        #expect(file.pathExtension == "txt")
        #expect(try String(contentsOf: file, encoding: .utf8) == mrURL.absoluteString)
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        let directoryPermissions = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.posixPermissions] as? Int
        #expect(directoryPermissions == 0o700)
        let secondFile = try AssistantContextLauncher.writeAttachment(context, in: root)
        #expect(secondFile != file)
        #expect(try String(contentsOf: secondFile, encoding: .utf8) == mrURL.absoluteString)
    }

    @MainActor @Test func aPreparedDiscussionReachesTheSupportedDesktopDestinations() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mrURL = try #require(URL(string: "https://gitlab.example.test/team+owner/repo/-/merge_requests/7"))
        let message = "Which decision is required? Compare A + B & C.\nUse the recorded evidence."
        let context = AssistantLaunchContext(url: mrURL, initialMessage: message)
        let expected = "\(mrURL.absoluteString)\n\n\(message)"

        for draft in [context.t3CodeDraftURL, context.openCodeDraftURL(directory: root)] {
            let query = try #require(draft.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            #expect(query.queryItems?.first(where: { $0.name == "prompt" })?.value == expected)
            #expect(query.percentEncodedQuery?.contains("+") == false)
        }
        let attachment = try AssistantContextLauncher.writeAttachment(context, in: root)
        #expect(try String(contentsOf: attachment, encoding: .utf8) == expected)
    }
}
