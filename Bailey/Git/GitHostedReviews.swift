import Foundation

/// Explicit user action only. Query the selected forge's documented read API;
/// never interpret a subject line, a branch name, or a login page as a review ID.
nonisolated enum GitHostedReviews {
    enum Revision: Sendable {
        case commit(String)
        case branch(name: String, oid: String, source: GitHostedRemoteURL)
    }

    enum Failure: Error { case unavailable }
    typealias Read = @Sendable (URL) async throws -> Data

    static func supports(_ remote: GitHostedRemoteURL) -> Bool {
        api(for: remote) != nil
    }

    static func sameForge(_ lhs: GitHostedRemoteURL, _ rhs: GitHostedRemoteURL) -> Bool {
        lhs.provider == rhs.provider && sameOrigin(lhs.repositoryURL, rhs.repositoryURL)
    }

    @concurrent
    static func numbers(base: GitHostedRemoteURL, revision: Revision,
                        read: Read = readPublic) async throws -> [Int] {
        guard var request = api(for: base) else { throw Failure.unavailable }
        let branch: (name: String, oid: String, source: GitHostedRemoteURL)?
        let oid: String
        switch revision {
        case .commit(let commit):
            oid = commit
            branch = nil
        case .branch(let name, let tip, let source):
            guard sameForge(source, base), source.branchURL(name) != nil else { throw Failure.unavailable }
            oid = tip
            branch = (name, tip, source)
        }
        guard GitHostedRemoteURL.validOID(oid) else { throw Failure.unavailable }
        var sourceProject: Int?
        if let branch {
            switch base.provider {
            case .github:
                guard let owner = githubIdentity(branch.source).split(separator: "/").first else {
                    throw Failure.unavailable
                }
                request.percentEncodedPath += "/pulls"
                request.percentEncodedQuery = "per_page=30&state=all&head="
                    + GitHostedRemoteURL.segment("\(owner):\(branch.name)")
            case .gitlab:
                guard let projectURL = api(for: branch.source)?.url else { throw Failure.unavailable }
                let project = try JSONDecoder().decode(LabProject.self, from: await read(projectURL))
                guard project.id > 0,
                      project.path_with_namespace == repositoryPath(branch.source) else { throw Failure.unavailable }
                sourceProject = project.id
                request.percentEncodedPath += "/merge_requests"
                request.percentEncodedQuery = "per_page=30&scope=all&source_branch="
                    + GitHostedRemoteURL.segment(branch.name)
            default: throw Failure.unavailable
            }
        } else {
            request.percentEncodedPath += base.provider == .github
                ? "/commits/\(oid)/pulls" : "/repository/commits/\(oid)/merge_requests"
            request.percentEncodedQuery = "per_page=30"
        }
        guard let url = request.url else { throw Failure.unavailable }
        let data = try await read(url)
        let numbers: [Int]
        if base.provider == .github {
            numbers = try JSONDecoder().decode([HubReview].self, from: data).compactMap { item in
                guard item.number > 0, let destination = item.base.repo?.full_name,
                      destination.caseInsensitiveCompare(githubIdentity(base)) == .orderedSame else { return nil }
                if let branch {
                    guard let source = item.head?.repo?.full_name,
                          source.caseInsensitiveCompare(githubIdentity(branch.source)) == .orderedSame,
                          item.head?.ref == branch.name, item.head?.sha == branch.oid else { return nil }
                }
                return item.number
            }
        } else {
            numbers = try JSONDecoder().decode([LabReview].self, from: data).compactMap { item in
                guard item.iid > 0, let expected = base.reviewURL(item.iid),
                      let advertised = URL(string: item.web_url), sameOrigin(expected, advertised),
                      advertised.user == nil, advertised.password == nil,
                      advertised.query == nil, advertised.fragment == nil,
                      [expected.path, base.repositoryURL.path + "/merge_requests/\(item.iid)"]
                        .contains(advertised.path) else { return nil }
                if let branch {
                    guard item.source_project_id == sourceProject,
                          item.source_branch == branch.name, item.sha == branch.oid else { return nil }
                }
                return item.iid
            }
        }
        return Set(numbers).sorted()
    }

    static func headRefPrefix(_ provider: GitHostedRemoteURL.Provider) -> String? {
        switch provider {
        case .github: "refs/pull/"
        case .gitlab: "refs/merge-requests/"
        default: nil
        }
    }

    /// A server-advertised head ref identifies a real request even when
    /// anonymous HTTP cannot read it. It proves only this exact object ID.
    static func advertisedHeads(in refs: String, prefix: String, oid: String) -> [Int] {
        let numbers = refs.split(separator: "\n").compactMap { line -> Int? in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 2, fields[0] == oid, fields[1].hasPrefix(prefix),
                  fields[1].hasSuffix("/head") else { return nil }
            let id = fields[1].dropFirst(prefix.count).dropLast("/head".count)
            guard let number = Int(id), number > 0, String(number) == id else { return nil }
            return number
        }
        return Set(numbers).sorted()
    }

    private static func repositoryPath(_ remote: GitHostedRemoteURL) -> String {
        remote.repositoryURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func githubIdentity(_ remote: GitHostedRemoteURL) -> String {
        repositoryPath(remote).split(separator: "/").suffix(2).joined(separator: "/")
    }

    private static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        a.scheme == b.scheme && a.host?.lowercased() == b.host?.lowercased()
            && (a.port ?? (a.scheme == "https" ? 443 : 80)) == (b.port ?? (b.scheme == "https" ? 443 : 80))
    }

    private static func api(for remote: GitHostedRemoteURL) -> URLComponents? {
        guard var url = URLComponents(url: remote.repositoryURL, resolvingAgainstBaseURL: false),
              url.scheme == "https" else { return nil }
        switch remote.provider {
        case .github:
            let parts = repositoryPath(remote).split(separator: "/").map { GitHostedRemoteURL.segment(String($0)) }
            guard parts.count >= 2 else { return nil }
            if url.host == "github.com" {
                guard parts.count == 2, url.port == nil || url.port == 443 else { return nil }
                url.host = "api.github.com"
                url.port = nil
                url.percentEncodedPath = "/repos/" + parts.joined(separator: "/")
            } else {
                let prefix = parts.dropLast(2)
                url.percentEncodedPath = (prefix.isEmpty ? "" : "/" + prefix.joined(separator: "/"))
                    + "/api/v3/repos/" + parts.suffix(2).joined(separator: "/")
            }
        case .gitlab:
            url.percentEncodedPath = "/api/v4/projects/" + GitHostedRemoteURL.segment(repositoryPath(remote))
        default: return nil
        }
        return url
    }

    private struct HubReview: Decodable {
        struct Repo: Decodable { let full_name: String }
        struct Ref: Decodable {
            let repo: Repo?
            let ref: String?
            let sha: String?
        }
        let number: Int
        let base: Ref
        let head: Ref?
    }

    private struct LabProject: Decodable {
        let id: Int
        let path_with_namespace: String
    }

    private struct LabReview: Decodable {
        let iid: Int
        let web_url: String
        let source_project_id: Int?
        let source_branch: String?
        let sha: String?
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func readPublic(_ url: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bailey", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.value(forHTTPHeaderField: "X-Next-Page")?.isEmpty != false,
              response.value(forHTTPHeaderField: "Link")?.contains("rel=\"next\"") != true else {
            throw Failure.unavailable
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 512 * 1024 else { throw Failure.unavailable }
            data.append(byte)
        }
        return data
    }
}
