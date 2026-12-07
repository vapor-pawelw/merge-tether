import Darwin
import Foundation

@MainActor
final class AgentQuestionProcess {
    struct FollowUp: Sendable {
        let id: UUID
        let question: String

        func prompt() throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: [
                "question": question, "mergeRequestDetails": [], "installedHelp": [], "evidenceResponse": false
            ]), as: UTF8.self)
        }
    }

    enum Event: Sendable {
        case followUp(FollowUp)
        case output(Data)
    }

    private let events = AsyncThrowingStream<Event, Error>.makeStream(bufferingPolicy: .bufferingOldest(512))
    private lazy var reader = EventReader(events.stream)
    private var writer: FileHandle?
    private let writes = DispatchQueue(label: "MergeTether.agent-question-input")

    func offer(_ followUp: FollowUp) {
        if case .dropped = events.continuation.yield(.followUp(followUp)) {
            events.continuation.finish(throwing: AgentQuestionCLI.Failure.invalidResponse)
        }
    }

    func send(_ object: [String: Any]) async throws {
        guard let writer else { throw AgentQuestionCLI.Failure.nonzeroExit }
        var encoded = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        encoded.append(0x0A)
        let data = encoded
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            writes.async {
                completion.resume(with: Result { try writer.write(contentsOf: data) })
            }
        }
    }

    func next() async throws -> Event {
        guard let event = try await reader.next() else { throw AgentQuestionCLI.Failure.nonzeroExit }
        return event
    }

    func run(executable: URL, arguments: [String], environment: [String: String], directory: URL,
             exchange: () async throws -> AgentQuestionCLI.Turn) async throws -> AgentQuestionCLI.Turn {
        #if DEBUG
        guard ProcessRunner.permitsTestExecutable(executable, environment: ProcessInfo.processInfo.environment,
                temporaryDirectory: FileManager.default.temporaryDirectory) else {
            try? FileHandle.standardError.write(contentsOf: Data(
                "MergeTether test guard rejected service CLI \(executable.path)\n".utf8))
            throw ProcessRunner.RunError.launchFailed("Test hosts must use temporary service CLI fixtures")
        }
        #endif
        try Task.checkCancellation()
        let input = Pipe(), output = Pipe()
        let stdin = input.fileHandleForWriting
        guard fcntl(stdin.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw ProcessRunner.RunError.launchFailed("Could not prepare question input")
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        let tree = OwnedProcessTree()
        let exited = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in
            tree.finish()
            exited.continuation.finish()
        }

        let continuation = events.continuation
        let reader = LineReader(continuation: continuation)
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            } else {
                reader.append(data)
            }
        }
        defer {
            output.fileHandleForReading.readabilityHandler = nil
            events.continuation.finish()
            writer = nil
        }

        try process.run()
        tree.start(process.processIdentifier)
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        writer = stdin

        let deadline = Task.detached {
            do { try await Task.sleep(for: .seconds(AgentQuestionCLI.timeoutSeconds)) }
            catch { return }
            continuation.finish(throwing: ProcessRunner.RunError.timedOut)
            tree.terminate()
        }
        defer { deadline.cancel() }

        let result: Result<AgentQuestionCLI.Turn, Error>
        do {
            result = .success(try await withTaskCancellationHandler(operation: exchange, onCancel: {
                continuation.finish(throwing: CancellationError())
                tree.terminate()
            }, isolation: MainActor.shared))
        } catch {
            tree.terminate()
            result = .failure(error)
        }

        // Let the CLI flush its resumable history after the last result.
        try? stdin.close()
        let stop = Task.detached {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            tree.terminate()
        }
        defer { stop.cancel() }
        let waitForExit = Task { for await _ in exited.stream {} }
        await waitForExit.value
        return try result.get()
    }

    // Both protocol handlers await one event at a time on macOS 14.
    private final class EventReader: @unchecked Sendable {
        private var iterator: AsyncThrowingStream<Event, Error>.Iterator

        init(_ stream: AsyncThrowingStream<Event, Error>) { iterator = stream.makeAsyncIterator() }

        func next() async throws -> Event? { try await iterator.next() }
    }

    private final class LineReader: @unchecked Sendable {
        private let continuation: AsyncThrowingStream<Event, Error>.Continuation
        private let lock = NSLock()
        private var buffer = Data()
        private var received = 0

        init(continuation: AsyncThrowingStream<Event, Error>.Continuation) {
            self.continuation = continuation
        }

        func append(_ data: Data) {
            lock.lock()
            defer { lock.unlock() }
            received += data.count
            guard received <= 8_000_000 else {
                continuation.finish(throwing: AgentQuestionCLI.Failure.invalidResponse)
                return
            }
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                guard !line.isEmpty else { continue }
                if case .dropped = continuation.yield(.output(line)) {
                    continuation.finish(throwing: AgentQuestionCLI.Failure.invalidResponse)
                    return
                }
            }
        }
    }
}
