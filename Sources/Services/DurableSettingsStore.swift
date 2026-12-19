import CryptoKit
import Foundation
import Observation
import os

/// A point-in-time copy of the collections changed by a refresh. The encoder never reads live settings.
struct SettingsRefresh: Sendable {
    struct Encoded: Sendable {
        var values: [(key: String, data: Data)] = []
        var connection: [(key: String, value: String?)] = []
        var archive: MRSettingsArchive?
        var archiveStart: Int?
    }

    struct EncodingFailure: Error { let key: String }

    private var values: [(key: String, encode: @Sendable () throws -> Data)] = []
    var connection: [(key: String, value: String?)] = []
    var records: (archive: MRSettingsArchive, key: String, legacyKey: String?)?
    var updatedKeys: Set<String> = []

    mutating func append<Value: Encodable & Sendable>(_ value: Value, forKey key: String) {
        values.append((key, { try JSONEncoder().encode(value) }))
    }

    @concurrent func encode() async throws(EncodingFailure) -> Encoded {
        var result = Encoded(connection: connection)
        var archive = records?.archive
        var key = ""
        do {
            for value in values {
                key = value.key
                let data = try value.encode()
                result.values.append((key, data))
                if updatedKeys.contains(key) { archive?.mirrorFingerprints[key] = Data(SHA256.hash(data: data)) }
            }
            if let archive, let records {
                result.archiveStart = result.values.count
                key = records.key
                result.values.append((key, try JSONEncoder().encode(archive)))
                if let legacyKey = records.legacyKey {
                    key = legacyKey
                    result.values.append((key, try JSONEncoder().encode(archive.legacyApprovals)))
                }
                result.archive = archive
            }
            return result
        } catch { throw EncodingFailure(key: key) }
    }
}

/// Only the preferences commit is serialized. A synchronous user action can finish it once,
/// without waiting for any JSON preparation or for a callback on the main actor.
private final class RefreshCommit: Sendable {
    struct Outcome: Sendable {
        var rejected: [String] = []
        var synchronized = false
    }
    private struct State {
        let defaults: UserDefaults
        var result: Outcome?
    }
    private let state: OSAllocatedUnfairLock<State>
    let encoded: SettingsRefresh.Encoded

    init(_ encoded: SettingsRefresh.Encoded, defaults: UserDefaults) {
        self.encoded = encoded
        state = .init(uncheckedState: State(defaults: defaults))
    }

    @concurrent func write() async { _ = finish() }

    func finish() -> Outcome {
        state.withLockUnchecked { state in
            if let result = state.result { return result }
            var result = Outcome()
            for (key, value) in encoded.connection { state.defaults.set(value, forKey: key) }
            for (index, value) in encoded.values.enumerated() {
                // Never publish an archive with a fingerprint for a rejected mirror.
                // Independent writes, including pending reviews, must still be attempted.
                if index == encoded.archiveStart,
                   result.rejected.contains(where: { encoded.archive?.mirrorFingerprints[$0] != nil }) { break }
                let (key, data) = value
                state.defaults.set(data, forKey: key)
                if state.defaults.data(forKey: key) != data { result.rejected.append(key) }
            }
            result.synchronized = state.defaults.synchronize()
            state.result = result
            return result
        }
    }
}

/// Keeps unsupported/corrupt records intact. Missing fields remain the Codable model's
/// compatibility decision; a failed decode is never a migration to an empty journal.
@MainActor @Observable
final class DurableSettingsStore {
    enum Failure: String { case decode, encode, write, synchronize, journal }
    private static let failureKey = "settingsPersistenceFailures"
    private let defaults: UserDefaults
    private(set) var failures: [String: Failure] = [:]
    // Historical failures keep automation paused even after saving becomes possible again.
    private(set) var synchronizationFailed = false
    @ObservationIgnored private var corrupt: [String: NSObject] = [:]
    @ObservationIgnored private var backups: [String: String] = [:]
    @ObservationIgnored private var savedValues: [String: Data] = [:]

    @ObservationIgnored private var savedFingerprints: [String: Data] = [:]
    @ObservationIgnored private var pendingRefresh: (commit: RefreshCommit, accept: () -> Void)?

    func saveRefresh(_ encoded: SettingsRefresh.Encoded, accept: @escaping () -> Void) async {
        guard !encoded.values.isEmpty || !encoded.connection.isEmpty, !synchronizationFailed,
              !encoded.values.contains(where: { corrupt[$0.key] != nil }) else { return }
        let commit = RefreshCommit(encoded, defaults: defaults)
        pendingRefresh = (commit, accept)
        await commit.write()
        if pendingRefresh?.commit === commit { finishRefresh() }
    }

    func finishRefresh() {
        guard let (commit, accept) = pendingRefresh else { return }
        pendingRefresh = nil
        let result = commit.finish()
        for key in result.rejected { recordFailure(key, .write) }
        guard result.synchronized else {
            synchronizationFailed = true
            recordFailure("settingsPersistence", .synchronize)
            return
        }
        guard result.rejected.isEmpty else { return }
        for (key, data) in commit.encoded.values {
            savedValues[key] = data
            savedFingerprints[key] = commit.encoded.archive?.mirrorFingerprints[key]
        }
        accept()
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let saved = defaults.object(forKey: Self.failureKey) {
            if let keys = saved as? [String] {
                for key in keys { failures[key] = .write }
            } else {
                corrupt[Self.failureKey] = saved as? NSObject
                failures[Self.failureKey] = .decode
            }
        }
    }

    func load<Value: Decodable>(_ key: String, fallback: @autoclosure () -> Value) -> Value {
        guard let raw = defaults.object(forKey: key) else { return fallback() }
        do {
            guard let data = raw as? Data else { throw CocoaError(.coderReadCorrupt) }
            let value = try JSONDecoder().decode(Value.self, from: data)
            savedValues[key] = data
            return value
        } catch {
            corrupt[key] = raw as? NSObject
            recordFailure(key, .decode)
            return fallback()
        }
    }

    func savedFingerprint(forKey key: String) -> Data? {
        if let fingerprint = savedFingerprints[key] { return fingerprint }
        guard let data = savedValues[key] else { return nil }
        let fingerprint = Data(SHA256.hash(data: data))
        savedFingerprints[key] = fingerprint
        return fingerprint
    }

    func hasUnreadableValue(forKey key: String) -> Bool {
        corrupt[key] != nil
    }

    var canRecheckSynchronization: Bool {
        synchronizationFailed && corrupt[Self.failureKey] == nil
    }

    /// Called by explicit save, never by view evaluation or initialization.
    func preserveCorruptValues() {
        finishRefresh()
        for (key, raw) in corrupt {
            let base = key + ".corrupt"
            let backup = backups[key] ?? (defaults.object(forKey: base) == nil
                || (defaults.object(forKey: base) as? NSObject)?.isEqual(raw) == true
                ? base : base + "." + UUID().uuidString)
            backups[key] = backup
            if (defaults.object(forKey: backup) as? NSObject)?.isEqual(raw) != true {
                defaults.set(raw, forKey: backup)
            }
            if (defaults.object(forKey: backup) as? NSObject)?.isEqual(raw) != true {
                recordFailure(key, .write)
            }
        }
    }

    @discardableResult
    /// Mutation tracking belongs to the caller; unchanged values still verify their accepted bytes.
    func save<Value: Encodable>(_ value: Value, forKey key: String, changed: Bool = true) -> Bool {
        finishRefresh()
        guard corrupt[key] == nil else { return false }
        if !changed, let saved = savedValues[key] {
            guard defaults.data(forKey: key) == saved else { recordFailure(key, .write); return false }
            return true
        }
        let data: Data
        do { data = try JSONEncoder().encode(value) }
        catch { recordFailure(key, .encode); return false }
        defaults.set(data, forKey: key)
        guard defaults.data(forKey: key) == data else { recordFailure(key, .write); return false }
        savedValues[key] = data
        savedFingerprints[key] = nil
        return true
    }

    @discardableResult
    func synchronize() -> Bool {
        finishRefresh()
        if canRecheckSynchronization { return recheckSynchronization() }
        synchronizationFailed = !defaults.synchronize()
        guard !synchronizationFailed else {
            recordFailure("settingsPersistence", .synchronize)
            return false
        }
        return true
    }

    /// An empty synchronize() can succeed during an outage. Retry the key-only hold,
    /// never either editor's draft, and keep the hold in place on success.
    func recheckSynchronization() -> Bool {
        guard canRecheckSynchronization else { return !synchronizationFailed }
        synchronizationFailed = !persistFailureKeys()
        return !synchronizationFailed
    }

    /// Write failures can leave a valid but obsolete journal. Retain a key-only hold
    /// across restart when preferences are writable; an unrelated save cannot clear it.
    func recordFailure(_ key: String, _ failure: Failure = .journal) {
        if failures[key] != failure {
            Log.monitor.error("Persistence failure: \(key, privacy: .public) [\(failure.rawValue, privacy: .public)]")
            failures[key] = failure
        }
        guard failure != .decode, corrupt[Self.failureKey] == nil else { return }
        if !persistFailureKeys() {
            failures["settingsPersistence"] = .synchronize
            synchronizationFailed = true
        }
    }

    private func persistFailureKeys() -> Bool {
        let previous = defaults.stringArray(forKey: Self.failureKey) ?? []
        let keys = Set(previous).union(failures.filter { $0.value != .decode }.keys).sorted()
        defaults.set(keys, forKey: Self.failureKey)
        return defaults.stringArray(forKey: Self.failureKey) == keys && defaults.synchronize()
    }
}
