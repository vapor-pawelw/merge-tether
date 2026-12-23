import Foundation

struct GitHubOrganizationAccessBlock: Equatable, Sendable {
    enum Reason: Equatable, Sendable { case sso, ipAllowList }

    let host: String
    let organization: String
    let reason: Reason

    var signInURL: URL? {
        guard reason == .sso, CodeHost.gitHubHostname(host) == host,
              BoardRepositoryFilter.normalizedOwner(organization) == organization else { return nil }
        let cloud = host == CodeHost.defaultGitHubHost || host.hasSuffix(".ghe.com")
        return URL(string: cloud ? "https://\(host)/orgs/\(organization)/sso" : "https://\(host)/\(organization)")
    }
}

extension GitHubProvider {
    /// Organization-scoped searches may return a successful empty page when access is blocked.
    /// Share the probe across notification and catalog reads for the same account and selection.
    func checkBoardOrganizationAccess(host: String, force: Bool = false) async throws {
        guard let account = service.boardAccount, account.host == host,
              let owners = service.boardFilter.owners else { return }
        let organizations = owners.subtracting([account.username.lowercased()]).sorted()
        guard !organizations.isEmpty else { return }
        let revision = service.accountRevision
        if force {
            // A response started before the app was reactivated cannot verify the new network.
            await service.githubState.organizationAccessRead?.value
            try Task.checkCancellation()
            guard revision == service.accountRevision else { throw CancellationError() }
        }
        let recentlyChecked = service.githubState.organizationAccessCheckedAt.map { $0.duration(to: .now) < .seconds(15) } ?? false
        if service.githubState.organizationAccessRead == nil, force || !recentlyChecked {
            service.githubState.organizationAccessRead = Task {
                let block = await organizationAccessBlock(organizations: organizations, host: host)
                guard revision == service.accountRevision, !Task.isCancelled else { return }
                service.gitHubOrganizationAccessBlock = block
                service.githubState.organizationAccessCheckedAt = .now
                service.githubState.organizationAccessRead = nil
            }
        }
        await service.githubState.organizationAccessRead?.value
        try Task.checkCancellation()
        guard revision == service.accountRevision else { throw CancellationError() }
        if let block = service.gitHubOrganizationAccessBlock { throw CodeHostError.gitHubOrganizationAccess(block.reason) }
    }

    private func organizationAccessBlock(organizations: [String], host: String) async -> GitHubOrganizationAccessBlock? {
        let previous = service.gitHubOrganizationAccessBlock
        for organization in organizations {
            guard !Task.isCancelled else { return previous }
            switch await organizationAccess(organization, host: host) {
            case .available: continue
            case .blocked(let reason): return .init(host: host, organization: organization, reason: reason)
            case .unconfirmed:
                // A failed probe cannot clear a previously confirmed block.
                if previous?.organization == organization { return previous }
            }
        }
        return nil
    }

    private enum OrganizationAccess {
        case available, blocked(GitHubOrganizationAccessBlock.Reason), unconfirmed
    }

    private func organizationAccess(_ organization: String, host: String) async -> OrganizationAccess {
        struct Response: Decodable {
            struct Organization: Decodable {
                struct Repositories: Decodable { let totalCount: Int }
                let login: String
                let repositories: Repositories
            }
            struct Snapshot: Decodable {
                let viewer: Viewer
                let organization: Organization?
            }
            struct Failure: Decodable {
                struct Restrictions: Decodable {
                    let saml_failure: Bool?
                    let ip_allow_list_failure: Bool?
                }
                let type: String?
                let path: [String]?
                let extensions: Restrictions?
            }
            let data: Snapshot?
            let errors: [Failure]?
        }
        let query = """
            query BoardOrganizationAccess($login:String!) {
              viewer { databaseId login }
              organization(login:$login) { login repositories(first:1, privacy:PRIVATE) { totalCount } }
            }
            """
        guard let output = try? await requestOutput("graphql", host: host,
            arguments: ["-f", "query=\(query)", "-f", "login=\(organization)"]),
            let response = try? JSONDecoder().decode(Response.self, from: output.stdout),
            let data = response.data, (try? validateViewer(data.viewer)) != nil else { return .unconfirmed }
        for error in response.errors ?? [] where error.type == "FORBIDDEN" && error.path?.first == "organization" {
            if error.extensions?.ip_allow_list_failure == true { return .blocked(.ipAllowList) }
            if error.extensions?.saml_failure == true { return .blocked(.sso) }
        }
        guard output.exitCode == 0, response.errors?.isEmpty != false,
              data.organization?.login.caseInsensitiveCompare(organization) == .orderedSame,
              let count = data.organization?.repositories.totalCount, count >= 0 else { return .unconfirmed }
        return .available
    }
}
