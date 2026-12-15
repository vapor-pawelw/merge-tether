import Foundation

/// A login may be renamed or reused. Persist the choice against the verified
/// numeric account, while resolving its personal namespace from the current login.
struct BoardSourceAccount: Hashable, Identifiable, Sendable {
    let provider: CodeHost
    let host: String
    let userID: Int
    let username: String

    var id: String { "\(provider.rawValue)/\(host.lowercased())/\(userID)" }
}

/// Everything also includes repositories shared directly by users outside
/// the listed organizations. Selecting every individual row is more specific.
enum BoardSources: Codable, Equatable, Sendable {
    case all
    case selected(personal: Bool, groups: Set<String>)

    static let none = Self.selected(personal: false, groups: [])

    var personal: Bool {
        if case .selected(let personal, _) = self { return personal }
        return false
    }

    var groups: Set<String> {
        if case .selected(_, let groups) = self { return groups }
        return []
    }

    mutating func setPersonal(_ isOn: Bool) {
        self = .selected(personal: isOn, groups: groups)
    }

    mutating func setGroup(_ group: String, isOn: Bool) {
        var selected = groups
        if isOn { selected.insert(group.lowercased()) }
        else { selected.remove(group.lowercased()) }
        self = .selected(personal: personal, groups: selected)
    }

    func filter(for username: String) -> BoardRepositoryFilter {
        if self == .all { return .all }
        var names = groups
        if personal { names.insert(username) }
        return BoardRepositoryFilter(owners: Set(names.compactMap(BoardRepositoryFilter.normalizedOwner)))
    }
}

/// Match an entire owner component, including all subgroups below a GitLab root.
struct BoardRepositoryFilter: Equatable, Sendable {
    /// Nil allows everything. An empty set allows no board reads.
    let owners: Set<String>?
    static let all = Self(owners: nil)
    static let none = Self(owners: [])
    var isEmpty: Bool { owners?.isEmpty == true }

    static func normalizedOwner(_ name: String) -> String? {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255,
              name.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || [45, 46, 95].contains($0) }) else { return nil }
        return name.lowercased()
    }

    static func topLevelGroups(_ paths: [String]) -> [String] {
        var names: [String: String] = [:]
        for path in paths {
            guard let first = path.split(separator: "/", omittingEmptySubsequences: false).first,
                  let owner = normalizedOwner(String(first)) else { continue }
            names[owner] = String(first)
        }
        return names.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func includes(path: String) -> Bool {
        guard let owners else { return true }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, let first = parts.first, let owner = Self.normalizedOwner(String(first)),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
        return owners.contains(owner)
    }

    func includes(_ url: URL?) -> Bool {
        guard owners != nil else { return true }
        guard let url else { return false }
        return includes(path: url.codeHostProjectPath)
    }
}
