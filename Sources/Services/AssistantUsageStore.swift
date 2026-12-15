import Darwin
import Foundation

/// Stores numeric usage receipts and workflow attribution. Recent IDs deduplicate completion callbacks.
/// Older receipts become hourly UTC totals by role, provider, purpose and MR.
actor AssistantUsageStore {
    static let didChange = Notification.Name("MergeTetherAssistantUsageDidChange")
    static let shared: AssistantUsageStore = {
        // Direct Xcode runs must not add synthetic CLI receipts to a running installation.
        let testing = Bundle.allBundles.contains { $0.bundleURL.pathExtension == "xctest" }
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let file = testing
            ? FileManager.default.temporaryDirectory.appending(path: "MergeTether-UsageTests-\(UUID())/usage.json")
            : InstallationStorage.current.usageFile
        return AssistantUsageStore(file: file)
    }()
    let file: URL
    private var cached: State?
    private var writeFailed = false
    private let receiptLimit: Int

    private struct State: Codable {
        var version = 1
        var startedAt: Date?
        var receipts: [AssistantUsageReceipt] = []
        var archived: [AssistantUsageBucket] = []
    }
    enum StoreError: Error { case unsupportedVersion, writeFailed }

    init(file: URL, receiptLimit: Int = 4096) {
        self.file = file
        self.receiptLimit = max(1, receiptLimit)
    }

    func begin(id: UUID, role: AssistantUsageRole, assistant: AutomationAssistant, date: Date,
               mergeRequest: AssistantUsageMergeRequest? = nil, purpose: AssistantUsagePurpose? = nil,
               correlationID: UUID? = nil) throws {
        var state = try load()
        guard !state.receipts.contains(where: { $0.id == id }) else { return }
        state.startedAt = min(state.startedAt ?? date, date)
        state.receipts.append(.init(id: id, date: date, role: role, assistant: assistant, mergeRequest: mergeRequest,
            purpose: purpose, correlationID: correlationID))
        compact(&state)
        try save(state)
    }

    func finish(id: UUID, measurement: AssistantUsageMeasurement, complete: Bool) throws {
        var state = try load()
        guard let index = state.receipts.firstIndex(where: { $0.id == id }), !state.receipts[index].finished else { return }
        state.receipts[index].measurement = measurement
        state.receipts[index].complete = complete
        state.receipts[index].finished = true
        try save(state)
    }

    func discard(id: UUID) throws {
        var state = try load()
        let removed = state.receipts.first { $0.id == id }
        state.receipts.removeAll { $0.id == id }
        if state.archived.isEmpty, removed?.date == state.startedAt {
            state.startedAt = state.receipts.map(\.date).min()
        }
        try save(state)
    }

    func snapshot() throws -> AssistantUsageSnapshot {
        guard !writeFailed else { throw StoreError.writeFailed }
        let state = try load()
        return Self.snapshot(state)
    }

    /// Historical counters may include more than one installation. Reading them
    /// never creates, compacts or rewrites the shared source file.
    nonisolated static func legacySharedSnapshot(storage: InstallationStorage = .current) throws -> AssistantUsageSnapshot? {
        guard storage.usageFile != storage.legacy.usageFile else { return nil }
        let file = open(storage.legacy.usageFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(file) }
        var info = stat()
        let limit = 16 * 1024 * 1024
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= limit else { throw StoreError.unsupportedVersion }
        let reader = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        let bytes = try reader.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw StoreError.unsupportedVersion }
        let state = try JSONDecoder().decode(State.self, from: bytes)
        guard state.version == 1 else { throw StoreError.unsupportedVersion }
        return snapshot(state)
    }

    nonisolated private static func snapshot(_ state: State) -> AssistantUsageSnapshot {
        let entries = state.archived.map {
            AssistantUsageEntry(date: $0.hour, role: $0.role, assistant: $0.assistant, total: $0.total,
                mergeRequest: $0.mergeRequest, purpose: $0.purpose)
        } + state.receipts.map {
            AssistantUsageEntry(date: $0.date, role: $0.role, assistant: $0.assistant, total: $0.total,
                mergeRequest: $0.mergeRequest, purpose: $0.purpose, receiptID: $0.id, correlationID: $0.correlationID)
        }
        return .init(startedAt: state.startedAt, entries: entries)
    }

    private func load() throws -> State {
        if let cached { return cached }
        guard FileManager.default.fileExists(atPath: file.path) else { return State() }
        var state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
        guard state.version == 1 else { throw StoreError.unsupportedVersion }
        // A new store belongs to a new app lifetime. Its previous unfinished
        // processes cannot report completion, but their unknown usage must survive.
        for index in state.receipts.indices where !state.receipts[index].finished {
            state.receipts[index].finished = true
            state.receipts[index].complete = false
        }
        cached = state
        return state
    }

    private func save(_ state: State) throws {
        // Keep failed writes in memory so a later successful write includes
        // every observed run, rather than silently erasing an accounting gap.
        cached = state
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            writeFailed = false
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        } catch {
            writeFailed = true
            NotificationCenter.default.post(name: Self.didChange, object: nil)
            throw error
        }
    }

    private func compact(_ state: inout State) {
        while state.receipts.count > receiptLimit {
            // Live work is never compacted before its completion callback can arrive.
            guard let index = state.receipts.firstIndex(where: \.finished) else { return }
            let receipt = state.receipts.remove(at: index)
            let hour = AssistantUsageCalendar.utc.dateInterval(of: .hour, for: receipt.date)?.start ?? receipt.date
            let version = receipt.measurement?.pricingVersion
            if let bucket = state.archived.firstIndex(where: {
                $0.hour == hour && $0.role == receipt.role && $0.assistant == receipt.assistant && $0.pricingVersion == version
                    && $0.mergeRequest?.id == receipt.mergeRequest?.id && $0.purpose == receipt.purpose
            }) {
                state.archived[bucket].total.add(receipt.total)
                if receipt.mergeRequest?.title != nil || receipt.mergeRequest?.url != nil {
                    state.archived[bucket].mergeRequest = receipt.mergeRequest
                }
            } else {
                state.archived.append(.init(hour: hour, role: receipt.role, assistant: receipt.assistant,
                    pricingVersion: version, total: receipt.total, mergeRequest: receipt.mergeRequest, purpose: receipt.purpose))
            }
        }
    }
}

fileprivate struct AssistantUsageReceipt: Codable, Sendable {
    let id: UUID
    let date: Date
    let role: AssistantUsageRole
    let assistant: AutomationAssistant
    var mergeRequest: AssistantUsageMergeRequest? = nil
    var purpose: AssistantUsagePurpose? = nil
    var correlationID: UUID? = nil
    var measurement: AssistantUsageMeasurement?
    var finished = false
    var complete = false

    var total: AssistantUsageTotal {
        .init(runs: 1, estimatedUSD: measurement?.estimatedUSD ?? 0,
            unknownCostRuns: complete && measurement?.estimatedUSD != nil ? 0 : 1,
            inputTokens: measurement?.tokens?.input ?? 0,
            cachedInputTokens: measurement?.tokens?.cachedInput ?? 0, outputTokens: measurement?.tokens?.output ?? 0,
            tokensUnavailable: measurement?.tokens == nil ? true : nil,
            estimateIssues: estimateIssue.map { [$0: 1] })
    }

    private var estimateIssue: AssistantUsageEstimateIssue? {
        guard finished else { return nil }
        if measurement?.estimatedUSD != nil { return complete ? nil : .incompleteUsage }
        if assistant != .claude, measurement?.tokens != nil { return .unpricedModel }
        return .missingUsage
    }
}

fileprivate struct AssistantUsageBucket: Codable, Sendable {
    let hour: Date
    let role: AssistantUsageRole
    let assistant: AutomationAssistant
    let pricingVersion: String?
    var total: AssistantUsageTotal
    var mergeRequest: AssistantUsageMergeRequest? = nil
    var purpose: AssistantUsagePurpose? = nil
}
