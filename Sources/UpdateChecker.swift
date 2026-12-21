import Foundation

enum UpdateChecker {
    enum Error: Swift.Error, Equatable {
        case invalidRepositoryID
        case invalidResponse
        case httpStatus(Int)
        case invalidTag(String)
    }

    static let timeout: TimeInterval = 10

    static func latest(repositoryID: Int64) async throws -> (tag: String, page: URL) {
        let session = URLSession(configuration: makeConfiguration())
        defer { session.invalidateAndCancel() }
        return try await latest(repositoryID: repositoryID, session: session)
    }

    static func latest(repositoryID: Int64, session: URLSession) async throws -> (tag: String, page: URL) {
        guard repositoryID > 0,
              let url = URL(string: "https://api.github.com/repositories/\(repositoryID)/releases/latest")
        else { throw Error.invalidRepositoryID }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Pass", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw Error.invalidResponse }
        guard response.statusCode == 200 else { throw Error.httpStatus(response.statusCode) }

        struct Release: Decodable {
            let tagName: String
            let htmlURL: String?

            enum CodingKeys: String, CodingKey {
                case tagName = "tag_name"
                case htmlURL = "html_url"
            }
        }

        guard let release = try? JSONDecoder().decode(Release.self, from: data) else {
            throw Error.invalidResponse
        }
        guard Version(release.tagName) != nil else {
            throw Error.invalidTag(release.tagName)
        }
        guard let page = releasePage(release.htmlURL, tag: release.tagName) else { throw Error.invalidResponse }
        return (release.tagName, page)
    }

    static func releasePage(_ raw: String?, tag: String) -> URL? {
        guard Version(tag) != nil, let raw, let url = URL(string: raw),
              let owner = url.pathComponents.dropFirst().first,
              owner.range(of: "^[a-zA-Z0-9-]+$", options: .regularExpression) != nil,
              raw == "https://github.com/\(owner)/Pass/releases/tag/\(tag)" else { return nil }
        return url
    }

    static func isNewer(_ remote: String, than current: String) -> Bool {
        guard let remote = Version(remote), let current = Version(current) else { return false }
        return remote > current
    }

    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        return configuration
    }

    private struct Version: Comparable {
        let components: [String]

        init?(_ text: String) {
            guard !text.isEmpty else { return nil }
            let body = text.first == "v" ? text.dropFirst() : text[...]
            let parts = body.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            var components: [String] = []
            for part in parts {
                guard !part.isEmpty,
                      part.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                      part.count == 1 || part.first != "0"
                else { return nil }
                components.append(String(part))
            }
            self.components = components
        }

        static func < (lhs: Version, rhs: Version) -> Bool {
            for (left, right) in zip(lhs.components, rhs.components) where left != right {
                if left.count != right.count { return left.count < right.count }
                return left < right
            }
            return false
        }
    }
}
