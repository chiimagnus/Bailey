import Foundation

/// Builds browser links from Git transport addresses without contacting the remote.
nonisolated struct GitHostedRemoteURL: Sendable {
    enum Provider: String, Sendable {
        case github, gitlab, bitbucket, gitea, forgejo, gitee, gitcode, codeup, azure, sourcehut, gogs, generic

        var title: String {
            switch self {
            case .github: "GitHub"
            case .gitlab: "GitLab"
            case .bitbucket: "Bitbucket"
            case .gitea: "Gitea"
            case .forgejo: "Forgejo"
            case .gitee: "Gitee"
            case .gitcode: "GitCode"
            case .codeup: "Codeup"
            case .azure: "Azure DevOps"
            case .sourcehut: "SourceHut"
            case .gogs: "Gogs"
            case .generic: "Repository"
            }
        }
    }

    let repositoryURL: URL
    let provider: Provider

    init?(remoteURL: String, hostProviders: [String: Provider] = [:]) {
        let input = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !remoteURL.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) else { return nil }

        let host: String
        let path: String
        let webScheme: String
        let port: Int?
        if let url = URLComponents(string: input), let scheme = url.scheme {
            let lower = scheme.lowercased()
            guard ["http", "https", "ssh", "git"].contains(lower),
                  let remoteHost = url.host, !remoteHost.isEmpty else { return nil }
            host = remoteHost.lowercased()
            path = url.path
            webScheme = lower == "http" ? "http" : "https"
            port = lower == "http" || lower == "https" ? url.port : nil
        } else {
            let fields = input.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2, !fields[1].isEmpty,
                  !fields[0].contains("/"), !fields[0].contains("\\"),
                  let name = fields[0].split(separator: "@").last, !name.isEmpty else { return nil }
            host = String(name).lowercased()
            path = "/" + fields[1]
            webScheme = "https"
            port = nil
        }

        let detected = hostProviders[host] ?? Self.detectProvider(host)
        var parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var browserHost = host
        if detected == .azure, host == "ssh.dev.azure.com", parts.count == 4,
           parts.first == "v3" {
            browserHost = "dev.azure.com"
            parts = [parts[1], parts[2], "_git", parts[3]]
        }
        guard parts.count >= (detected == .generic ? 1 : 2),
              !parts.contains(where: { $0 == "." || $0 == ".." || $0.contains("\\") }),
              !host.contains(" "), !host.isEmpty else { return nil }
        if let last = parts.last, last.lowercased().hasSuffix(".git") {
            let repository = String(last.dropLast(4))
            guard !repository.isEmpty else { return nil }
            parts[parts.count - 1] = repository
        }
        var components = URLComponents()
        components.scheme = webScheme
        components.host = browserHost
        components.port = port
        components.path = "/" + parts.joined(separator: "/")
        guard let webURL = components.url else { return nil }
        repositoryURL = webURL
        provider = detected
    }

    /// Encode each component so a Git ref's slash, literal percent, and
    /// fragment characters cannot change the website destination.
    static func segment(_ value: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    func branchURL(_ name: String) -> URL? {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, !name.hasPrefix("-"), !name.contains(".."), !name.contains("@{"),
              !name.unicodeScalars.contains(where: { CharacterSet(charactersIn: " ~^:?*[\\").union(.controlCharacters).contains($0) }),
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".lock") }),
              !name.hasSuffix(".") else { return nil }
        guard var url = URLComponents(url: repositoryURL, resolvingAgainstBaseURL: false) else { return nil }
        let route: String
        switch provider {
        case .github, .gitee, .gitcode, .sourcehut: route = "/tree/"
        case .gitlab: route = "/-/tree/"
        case .gitea, .forgejo: route = "/src/branch/"
        case .gogs: route = "/src/"
        case .bitbucket where url.host == "bitbucket.org": route = "/src/"
        case .azure:
            url.percentEncodedQuery = "version=GB" + Self.segment(name)
            return url.url
        case .bitbucket, .codeup, .generic: return nil
        }
        url.percentEncodedPath += route + parts.map { Self.segment(String($0)) }.joined(separator: "/")
        return url.url
    }

    func reviewURL(_ number: Int) -> URL? {
        guard number > 0 else { return nil }
        switch provider {
        case .github: return repositoryURL.appendingPathComponent("pull").appendingPathComponent(String(number))
        case .gitlab: return repositoryURL.appendingPathComponent("-").appendingPathComponent("merge_requests")
            .appendingPathComponent(String(number))
        default: return nil
        }
    }

    func commitURL(_ oid: String) -> URL? {
        guard Self.validOID(oid) else { return nil }
        switch provider {
        case .github, .gitea, .forgejo, .gitee, .gitcode, .azure, .sourcehut, .gogs:
            return repositoryURL.appendingPathComponent("commit").appendingPathComponent(oid)
        case .gitlab:
            return repositoryURL.appendingPathComponent("-")
                .appendingPathComponent("commit").appendingPathComponent(oid)
        case .bitbucket, .codeup:
            return repositoryURL.appendingPathComponent("commits").appendingPathComponent(oid)
        case .generic:
            return nil
        }
    }

    static func validOID(_ oid: String) -> Bool {
        (oid.utf8.count == 40 || oid.utf8.count == 64) && oid.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    /// Custom hosts cover GitLab, GitHub Enterprise and self-hosted forges.
    static func validateHostProviders(_ entries: [String]) throws -> [String: Provider] {
        var overrides: [String: Provider] = [:]
        for entry in entries {
            let fields = entry.split(separator: "=", omittingEmptySubsequences: false)
            guard fields.count == 2 else { throw HostRuleError.invalid(entry) }
            let host = fields[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let name = fields[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let provider = Provider(rawValue: name), provider != .generic,
                  !host.isEmpty, !host.contains("/"), !host.contains(":"),
                  !host.contains("@"), !host.contains(" "),
                  URLComponents(string: "https://" + host)?.host == host,
                  overrides[host] == nil else { throw HostRuleError.invalid(entry) }
            overrides[host] = provider
        }
        return overrides
    }

    enum HostRuleError: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self {
            case .invalid(let value):
                String(localized: "Invalid Git hosting rule", table: "Settings") + ": "
                    + value + ". "
                    + String(localized: "Use host=provider, for example git.company.com=gitlab.", table: "Settings")
            }
        }
    }

    private static func detectProvider(_ host: String) -> Provider {
        if host == "github.com" || host.hasSuffix(".github.com") { return .github }
        if host == "gitlab.com" || host == "jihulab.com" || host.hasPrefix("gitlab.") { return .gitlab }
        if host == "bitbucket.org" || host.hasPrefix("bitbucket.") { return .bitbucket }
        if host == "codeberg.org" || host.hasPrefix("forgejo.") { return .forgejo }
        if host == "gitee.com" { return .gitee }
        if host == "gitcode.com" || host == "atomgit.com"
            || host == "hub.gitcode.com" || host == "hub.atomgit.com" { return .gitcode }
        if host == "codeup.aliyun.com" { return .codeup }
        if host == "dev.azure.com" || host == "ssh.dev.azure.com"
            || host.hasSuffix(".visualstudio.com") { return .azure }
        if host == "git.sr.ht" { return .sourcehut }
        if host.hasPrefix("gogs.") { return .gogs }
        if host == "gitea.com" || host.hasPrefix("gitea.") { return .gitea }
        return .generic
    }
}
