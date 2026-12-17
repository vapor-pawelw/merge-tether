import CryptoKit
import Foundation
import LocalAuthentication
import Security
import os

/// Only authenticated, app-validated completions can restore execution state.
@MainActor
enum AssistantJobJournal {
    private struct Checkpoint: Codable {
        let runID: UUID
        let key: AssistantAutomationRunner.JobKey
        let head: String?
        let result: AssistantJobResult
        let output: String
        let finishedAt: Date
        var reviewVerdict: ReviewVerdict? = nil
        var reviewDrafts: [GitLabDraftNote]? = nil
        /// Captured by the app from its own live read; older checkpoints have none and need a fresh review.
        var reviewTarget: ReviewTargetBinding? = nil
        var reviewLaunchTarget: ReviewTargetBinding? = nil
        var awaitingWorkerAudit: Bool? = nil
        var agentContextRevision: UUID? = nil
        var businessDecisionNoteIDs: [Int]? = nil
    }
    private struct Sealed: Codable { let payload: Data; let signature: Data }
    private static let testing = EvidenceSeal.testing
    private static let directory = testing
        ? FileManager.default.temporaryDirectory.appendingPathComponent("MergeTether-CheckpointTests-\(UUID())")
        : InstallationStorage.current.checkpoints
    private static let keyLoader: AssistantCheckpointKeyLoader = {
        if let bytes = EvidenceSeal.testingKey {
            return AssistantCheckpointKeyLoader(initial: bytes) { bytes }
        }
        return AssistantCheckpointKeyLoader(publish: EvidenceSeal.install) { try? AssistantJobJournal.readKey() }
    }()
    static var isKeyReady: Bool { keyLoader.cached != nil }
    static func hasCheckpoint(_ id: UUID) -> Bool {
        checkpointCandidates(id).contains { FileManager.default.fileExists(atPath: $0.path) }
    }
    static func loadKey() async -> Bool { await keyLoader.key(timeout: .seconds(3)) != nil }
    private static var savedInThisProcess: Set<UUID> = []
    private static var preparedInThisProcess: Set<UUID> = []

    static func checkpointURL(for id: UUID) -> URL { directory.appendingPathComponent("\(id).json") }
    static func didSave(_ id: UUID) -> Bool { savedInThisProcess.contains(id) }
    static func prepare(_ id: UUID) throws {
        preparedInThisProcess.insert(id)
        savedInThisProcess.remove(id)
        let file = checkpointURL(for: id)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    static func save(_ outcome: AssistantJobCoordinator.Outcome, for handoff: AssistantAutomationRunner.Handoff,
                     reviewVerdict: ReviewVerdict? = nil, reviewDrafts: [GitLabDraftNote]? = nil,
                     reviewTarget: ReviewTargetBinding? = nil, reviewLaunchTarget: ReviewTargetBinding? = nil,
                     awaitingWorkerAudit: Bool = false, agentContextRevision: UUID? = nil) async throws {
        guard await loadKey() else { throw KeyError(status: errSecInteractionNotAllowed) }
        try saveWithLoadedKey(outcome, for: handoff, reviewVerdict: reviewVerdict, reviewDrafts: reviewDrafts,
            reviewTarget: reviewTarget, reviewLaunchTarget: reviewLaunchTarget, awaitingWorkerAudit: awaitingWorkerAudit,
            agentContextRevision: agentContextRevision)
    }

    static func saveWithLoadedKey(_ outcome: AssistantJobCoordinator.Outcome, for handoff: AssistantAutomationRunner.Handoff,
                                  reviewVerdict: ReviewVerdict? = nil, reviewDrafts: [GitLabDraftNote]? = nil,
                                  reviewTarget: ReviewTargetBinding? = nil, reviewLaunchTarget: ReviewTargetBinding? = nil,
                                  awaitingWorkerAudit: Bool = false, agentContextRevision: UUID? = nil) throws {
        guard let bytes = keyLoader.cached else { throw KeyError(status: errSecInteractionNotAllowed) }
        let checkpoint = Checkpoint(runID: handoff.id, key: handoff.key, head: handoff.expectedHeadSHA,
            result: .init(status: outcome.result.status,
                summary: String(GlabService.redactWorkflowEvidence(outcome.summary).prefix(32_000)),
                blocker: outcome.result.blocker.map { String(GlabService.redactWorkflowEvidence($0).prefix(300)) },
                recovery: outcome.result.blockedRecovery),
            output: String(GlabService.redactWorkflowEvidence(outcome.output).prefix(262_144)), finishedAt: Date(),
            reviewVerdict: reviewVerdict, reviewDrafts: reviewDrafts,
            reviewTarget: reviewVerdict == nil ? nil : reviewTarget,
            reviewLaunchTarget: reviewVerdict == nil ? nil : reviewLaunchTarget,
            awaitingWorkerAudit: awaitingWorkerAudit ? true : nil,
            agentContextRevision: reviewVerdict == nil ? nil : agentContextRevision,
            businessDecisionNoteIDs: outcome.result.blockedBusinessNotes)
        try write(checkpoint, key: bytes)
    }

    static func completeAuditedRun(_ handoff: AssistantAutomationRunner.Handoff) throws -> AssistantJobExecution? {
        guard let bytes = keyLoader.cached, var checkpoint = checkpoint(for: handoff) else { return nil }
        if checkpoint.awaitingWorkerAudit == true {
            checkpoint.awaitingWorkerAudit = nil
            try write(checkpoint, key: bytes)
        }
        return recover(handoff)
    }

    private static func write(_ checkpoint: Checkpoint, key: Data) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let payload = try JSONEncoder().encode(checkpoint)
        let sealed = Sealed(payload: payload, signature: Data(HMAC<SHA256>.authenticationCode(for: payload, using: SymmetricKey(data: key))))
        let file = checkpointURL(for: checkpoint.runID)
        try JSONEncoder().encode(sealed).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        savedInThisProcess.insert(checkpoint.runID)
    }

    /// Authentication proves which validated completion captured these bytes, not review correctness.
    static func reviewVerdict(for handoff: AssistantAutomationRunner.Handoff, settings: SettingsManager? = nil) -> ReviewVerdict? {
        guard AssistantAutomationRunner.recordsReviewVerdict(for: handoff),
              let checkpoint = checkpoint(for: handoff), checkpoint.awaitingWorkerAudit != true, checkpoint.result.status == .succeeded,
              let verdict = checkpoint.reviewVerdict, verdict.runID == handoff.id,
              verdict.host == handoff.key.work.host, verdict.projectID == handoff.key.work.projectID,
              verdict.iid == handoff.key.work.iid, verdict.username == handoff.key.username,
              handoff.accountUserID == nil || handoff.accountUserID == verdict.userID,
              verdict.userID.map({ $0 > 0 }) == true, verdict.headSHA == handoff.expectedHeadSHA,
              verdict.discussionFingerprint != nil else { return nil }
        if let settings, checkpoint.agentContextRevision != settings.agentContextRevision(for: settings.scopedTarget(for: handoff)) {
            return nil
        }
        return verdict
    }

    /// The target the app observed when it sealed this review; nil for legacy or unbound completions.
    static func reviewTarget(for handoff: AssistantAutomationRunner.Handoff) -> ReviewTargetBinding? {
        guard let verdict = reviewVerdict(for: handoff), let target = checkpoint(for: handoff)?.reviewTarget,
              target.headSHA == verdict.headSHA else { return nil }
        return target
    }

    static func targetForReviewUpdates(for handoff: AssistantAutomationRunner.Handoff) -> ReviewTargetBinding? {
        guard let verdict = reviewVerdict(for: handoff), let checkpoint = checkpoint(for: handoff),
              let target = checkpoint.reviewTarget ?? checkpoint.reviewLaunchTarget,
              target.headSHA == verdict.headSHA else { return nil }
        return target
    }

    static func reviewDrafts(for handoff: AssistantAutomationRunner.Handoff) -> [GitLabDraftNote]? {
        guard reviewVerdict(for: handoff) != nil else { return nil }
        return checkpoint(for: handoff)?.reviewDrafts
    }

    static func sealEvidence(_ payload: Data, context: String) throws -> Data {
        guard let bytes = keyLoader.cached else { throw KeyError(status: errSecInteractionNotAllowed) }
        let authenticated = Data((context + "\0").utf8) + payload
        return try JSONEncoder().encode(Sealed(payload: payload,
            signature: Data(HMAC<SHA256>.authenticationCode(for: authenticated, using: SymmetricKey(data: bytes)))))
    }

    static func authenticatedEvidence(_ data: Data, context: String) -> Data? {
        guard data.count < 1_500_000, let bytes = keyLoader.cached,
              let sealed = try? JSONDecoder().decode(Sealed.self, from: data),
              HMAC<SHA256>.isValidAuthenticationCode(sealed.signature,
                authenticating: Data((context + "\0").utf8) + sealed.payload, using: SymmetricKey(data: bytes)) else { return nil }
        return sealed.payload
    }

    private static func checkpoint(for handoff: AssistantAutomationRunner.Handoff) -> Checkpoint? {
        for path in checkpointCandidates(handoff.id) {
            guard let data = boundedData(path, limit: 1_048_576),
              let sealed = try? JSONDecoder().decode(Sealed.self, from: data), let bytes = keyLoader.cached,
              HMAC<SHA256>.isValidAuthenticationCode(sealed.signature, authenticating: sealed.payload, using: SymmetricKey(data: bytes)),
              let checkpoint = try? JSONDecoder().decode(Checkpoint.self, from: sealed.payload),
              checkpoint.runID == handoff.id, checkpoint.key == handoff.key, checkpoint.head == handoff.expectedHeadSHA,
              !checkpoint.result.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            return checkpoint
        }
        return nil
    }

    private static func checkpointCandidates(_ id: UUID) -> [URL] {
        let current = checkpointURL(for: id)
        guard !testing, !preparedInThisProcess.contains(id), !FileManager.default.fileExists(atPath: current.path) else { return [current] }
        return [current, URL.homeDirectory.appending(path: "Library/Application Support/MergeTether/Worker Checkpoints/\(id).json")]
    }

    static func recover(_ handoff: AssistantAutomationRunner.Handoff, allowCompletion: Bool = true) -> AssistantJobExecution? {
        guard var execution = handoff.execution else { return nil }
        if allowCompletion, let checkpoint = checkpoint(for: handoff), checkpoint.awaitingWorkerAudit != true {
            execution.state = checkpoint.result.status == .succeeded ? .succeeded : .blocked
            execution.summary = checkpoint.result.summary
            execution.blocker = checkpoint.result.blocker
            execution.recovery = checkpoint.result.blockedRecovery
            execution.businessDecisionNoteIDs = checkpoint.businessDecisionNoteIDs
            execution.output = checkpoint.output
            execution.finishedAt = checkpoint.finishedAt
            execution.error = nil
            return execution
        }
        execution = execution.recoverAfterRestart()
        guard execution.output?.isEmpty != false, let path = execution.workingDirectory else { return execution }
        let folder = URL(fileURLWithPath: path)
        let output = ["stdout", "stderr"].compactMap {
            boundedData(folder.appendingPathComponent("cli-output/\($0)"), limit: 131_072, tail: true)
                .map { String(decoding: $0, as: UTF8.self) }
        }.joined(separator: "\n")
        if !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            execution.output = GlabService.redactWorkflowEvidence(output)
        }
        return execution
    }

    private static func boundedData(_ file: URL, limit: Int, tail: Bool = false) -> Data? {
        guard let reader = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? reader.close() }
        if tail, let size = try? reader.seekToEnd() { try? reader.seek(toOffset: size > UInt64(limit) ? size - UInt64(limit) : 0) }
        return try? reader.read(upToCount: limit)
    }

    nonisolated private static func readKey() throws -> Data {
        let authentication = LAContext()
        authentication.interactionNotAllowed = true
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MergeTether") + ".worker-checkpoints",
            kSecAttrAccount as String: "signing-v1", kSecUseAuthenticationContext as String: authentication]
        var read = query
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &value)
        let data: Data
        if status == errSecItemNotFound {
            data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(add as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeyError(status: added) }
        } else {
            guard status == errSecSuccess, let stored = value as? Data, stored.count == 32 else { throw KeyError(status: status) }
            data = stored
        }
        return data
    }
    private struct KeyError: Error { let status: OSStatus }
}

/// Keychain consent must never block startup, result capture, or Quit on the main actor.
@MainActor
final class AssistantCheckpointKeyLoader {
    private(set) var cached: Data? { didSet { publish?(cached) } }
    private var loading = false
    private let load: @Sendable () -> Data?
    private let publish: (@Sendable (Data?) -> Void)?
    init(initial: Data? = nil, publish: (@Sendable (Data?) -> Void)? = nil, load: @escaping @Sendable () -> Data?) {
        cached = initial; self.load = load; self.publish = publish
        publish?(initial)
    }

    func key(timeout: Duration) async -> Data? {
        if let cached { return cached }
        if !loading {
            loading = true
            let read = Task.detached(priority: .utility, operation: load)
            Task { @MainActor [weak self] in
                let value = await read.value
                self?.cached = value
                self?.loading = false
            }
        }
        let clock = ContinuousClock(), deadline = ContinuousClock.now.advanced(by: timeout)
        while cached == nil && loading && clock.now < deadline {
            if Task.isCancelled { return nil }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return cached
    }
}

/// Seals trust records written off the main actor with the checkpoint signing key once the app has loaded it.
/// Workers share the user account but not this Keychain-held key, so they cannot forge a sealed record.
/// Until the key is available, sealing fails and reads treat records as unauthenticated.
enum EvidenceSeal {
    private struct Sealed: Codable { let payload: Data; let signature: Data }
    nonisolated static let testing = Bundle.allBundles.contains { $0.bundleURL.pathExtension == "xctest" }
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    nonisolated static let testingKey: Data? = testing ? SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } : nil
    private nonisolated static let key = OSAllocatedUnfairLock<Data?>(initialState: testingKey)

    nonisolated static func install(_ bytes: Data?) {
        guard let bytes, bytes.count == 32 else { return }
        key.withLock { $0 = bytes }
    }

    nonisolated static var isReady: Bool { key.withLock { $0 != nil } }
    nonisolated static let maximumRecordSize = 1_500_000

    struct Unavailable: Error {}

    nonisolated static func seal(_ payload: Data, context: String) throws -> Data {
        guard let bytes = key.withLock({ $0 }) else { throw Unavailable() }
        let authenticated = Data((context + "\0").utf8) + payload
        return try JSONEncoder().encode(Sealed(payload: payload,
            signature: Data(HMAC<SHA256>.authenticationCode(for: authenticated, using: SymmetricKey(data: bytes)))))
    }

    /// The authenticated payload, or nil for a plain, forged, re-contexted or unverifiable record.
    nonisolated static func open(_ data: Data, context: String) -> Data? {
        guard data.count < maximumRecordSize, let bytes = key.withLock({ $0 }),
              let sealed = try? JSONDecoder().decode(Sealed.self, from: data),
              HMAC<SHA256>.isValidAuthenticationCode(sealed.signature,
                authenticating: Data((context + "\0").utf8) + sealed.payload, using: SymmetricKey(data: bytes)) else { return nil }
        return sealed.payload
    }
}
