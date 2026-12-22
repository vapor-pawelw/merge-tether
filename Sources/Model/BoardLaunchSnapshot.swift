import Foundation
import MergeTetherRemote

/// A read-only preview of the last complete Mac board, separate from the live catalog and its actions.
struct BoardLaunchSnapshot: Codable, Equatable, Sendable {
    struct Account: Codable, Equatable, Sendable {
        let provider: CodeHost
        let host: String
        let username: String
        let userID: Int
        let sources: BoardSources

        var sourceAccount: BoardSourceAccount {
            .init(provider: provider, host: host, userID: userID, username: username)
        }

        func matches(_ current: BoardSourceAccount) -> Bool {
            sourceAccount == current
        }
    }

    struct Appearance: Codable, Equatable, Sendable {
        let locale: String
        let dark: Bool
        let rightToLeft: Bool
    }

    struct Tile: Codable, Equatable, Sendable {
        let label: String?
        let height: Double
        let png: Data
    }

    struct Lane: Codable, Equatable, Sendable {
        let count: Int
        let filters: Filters
        let hiddenExpanded: Bool
        let tiles: [Tile]
    }

    struct Filters: Codable, Equatable, Sendable {
        let attention: Bool
        let new: Bool
        let pinned: Bool
        let regular: Bool
        let lower: Bool

        init(_ selection: RemoteBoardLaneFilter) {
            attention = selection.cards.contains(.needsAttention)
            new = selection.cards.contains(.new)
            pinned = selection.cards.contains(.pinned)
            regular = selection.sections.contains(.regular)
            lower = selection.sections.contains(.inactive)
        }

        var selection: RemoteBoardLaneFilter {
            var value = RemoteBoardLaneFilter()
            if attention { value.cards.insert(.needsAttention) }
            if new { value.cards.insert(.new) }
            if pinned { value.cards.insert(.pinned) }
            if regular { value.sections.insert(.regular) }
            if lower { value.sections.insert(.inactive) }
            return value
        }
    }

    let accounts: [Account]
    let filter: CodeHost?
    let appearance: Appearance
    let width: Double
    let reviewingSelected: Bool
    let own: Lane
    let reviewing: Lane
}

actor BoardLaunchSnapshotStore {
    static let shared = BoardLaunchSnapshotStore(directory: InstallationStorage.current.root
        .appending(path: "Board Preview", directoryHint: .isDirectory))
    private static let maximumFileSize = 48 * 1024 * 1024
    private let directory: URL
    private var file: URL { directory.appending(path: "board-v1.plist") }

    init(directory: URL) { self.directory = directory }

    func load() -> BoardLaunchSnapshot? {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= Self.maximumFileSize, let bytes = try? Data(contentsOf: file, options: .mappedIfSafe)
        else { return nil }
        guard let snapshot = try? PropertyListDecoder().decode(BoardLaunchSnapshot.self, from: bytes),
              snapshot.width.isFinite, snapshot.width > 2,
              (snapshot.own.tiles + snapshot.reviewing.tiles).allSatisfy({ $0.height.isFinite && $0.height > 0 })
        else { return nil }
        return snapshot
    }

    func save(_ snapshot: BoardLaunchSnapshot) throws {
        try Task.checkCancellation()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(snapshot)
        guard bytes.count <= Self.maximumFileSize else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Task.checkCancellation()
        try bytes.write(to: file, options: .atomic)
    }
}
