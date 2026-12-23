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
                let (block, checks) = await organizationAccessBlock(organizations: organizations, host: host)
                guard revision == service.accountRevision, !Task.isCancelled else { return }
                service.githubRefreshDiagnostics.recordOrganizationCheck(checks, selected: organizations.count,
                    recheck: force, revision: revision)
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

    private func organizationAccessBlock(organizations: [String], host: String) async
        -> (GitHubOrganizationAccessBlock?, [OrganizationAccess]) {
        let previous = service.gitHubOrganizationAccessBlock
        var checks: [OrganizationAccess] = []
        for organization in organizations {
            guard !Task.isCancelled else { return (previous, checks) }
            let check = await organizationAccess(organization, host: host)
            checks.append(check)
            switch check {
            case .available: continue
            case .blocked(let reason):
                return (.init(host: host, organization: organization, reason: reason), checks)
            case .unconfirmed:
                // A failed probe cannot clear a previously confirmed block.
                if previous?.organization == organization { return (previous, checks) }
            }
        }
        return (nil, checks)
    }

    enum OrganizationAccess {
        case available, blocked(GitHubOrganizationAccessBlock.Reason), unconfirmed(String)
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
        do {
            let output = try await requestOutput("graphql", host: host,
                arguments: ["-f", "query=\(query)", "-f", "login=\(organization)"])
            // gh also exits nonzero for structured GraphQL denials. Verify the viewer before
            // trusting any restriction, even when stderr suggests a particular cause.
            let response = try? JSONDecoder().decode(Response.self, from: output.stdout)
            if let data = response?.data {
                try validateViewer(data.viewer)
                let denials = (response?.errors ?? []).filter { $0.type == "FORBIDDEN" && $0.path?.first == "organization" }
                for error in denials {
                    if error.extensions?.ip_allow_list_failure == true { return .blocked(.ipAllowList) }
                    if error.extensions?.saml_failure == true { return .blocked(.sso) }
                }
                if !denials.isEmpty { return .unconfirmed("GraphQL FORBIDDEN without a recognized restriction") }
                if output.exitCode == 0, response?.errors?.isEmpty != false,
                   data.organization?.login.caseInsensitiveCompare(organization) == .orderedSame,
                   let count = data.organization?.repositories.totalCount, count >= 0 { return .available }
            }
            if output.exitCode != 0 { throw Self.requestFailure(output) }
            return .unconfirmed(response == nil ? "Invalid GraphQL response" : "Incomplete organization response")
        } catch {
            return .unconfirmed(GitHubRefreshDiagnostics.reason(error))
        }
    }
}
