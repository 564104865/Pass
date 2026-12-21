import Foundation
import XCTest
@testable import Pass

final class StubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class UpdateCheckerTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    func testNewerStableVersionsCompareNumerically() {
        XCTAssertTrue(UpdateChecker.isNewer("v1.3.0", than: "v1.2.9"))
        XCTAssertTrue(UpdateChecker.isNewer("2.0.0", than: "v1.99.99"))
        XCTAssertTrue(UpdateChecker.isNewer("1.2.3", than: "v1.2.2"))
        XCTAssertTrue(UpdateChecker.isNewer("v0.0.1", than: "0.0.0"))
    }

    func testSameOrOlderVersionsAreNotNewer() {
        XCTAssertFalse(UpdateChecker.isNewer("v1.2.0", than: "1.2.0"))
        XCTAssertFalse(UpdateChecker.isNewer("v1.1.9", than: "v1.2.0"))
        XCTAssertFalse(UpdateChecker.isNewer("1.2.0", than: "1.2.1"))
    }

    func testNonReleaseAndMalformedVersionsAreRejected() {
        let invalid = [
            "", "v", "1", "1.2", "1.2.3.4", "V1.2.3", "vv1.2.3",
            " v1.2.3", "v1.2.3 ", "1.02.3", "1.2.03", "01.2.3",
            "1.2.3-beta", "1.2.3+build", "1.2.x", "1.2.3\n", "١.2.3",
        ]
        for version in invalid {
            XCTAssertFalse(UpdateChecker.isNewer(version, than: "1.0.0"), version)
            XCTAssertFalse(UpdateChecker.isNewer("1.0.0", than: version), version)
        }
    }

    func testLargeStableVersionComponentsDoNotOverflow() {
        XCTAssertTrue(UpdateChecker.isNewer(
            "v184467440737095516160.0.0",
            than: "v184467440737095516159.999.999"
        ))
    }

    func testDefaultSessionConfigurationIsEphemeralAndBounded() {
        let configuration = UpdateChecker.makeConfiguration()
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertEqual(configuration.httpCookieAcceptPolicy, .never)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, UpdateChecker.timeout)
        XCTAssertEqual(configuration.timeoutIntervalForResource, UpdateChecker.timeout)
        XCTAssertFalse(configuration.waitsForConnectivity)
    }

    func testLatestUsesPublicRepositoryEndpointWithoutCredentials() async throws {
        StubURLProtocol.handler = { request in
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://api.github.com/repositories/42/releases/latest"
            )
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Accept"),
                "application/vnd.github+json"
            )
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Pass")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertEqual(request.timeoutInterval, UpdateChecker.timeout, accuracy: 0.1)
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"tag_name":"v1.3.0","html_url":"https://github.com/example/Pass/releases/tag/v1.3.0"}"#.utf8))
        }
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let (tag, page) = try await UpdateChecker.latest(repositoryID: 42, session: session)

        XCTAssertEqual(tag, "v1.3.0")
        XCTAssertEqual(page.host, "github.com")
    }

    func testRejectUnexpectedReleaseURLs() {
        for url in ["https://github.com@evil.example/org/Pass/releases/tag/v1.3.0",
                    "https://github.com/org/Pass/releases/tag/v1.2.0",
                    "https://github.com/org/Pass/releases/tag/v1.3.0?redirect=x",
                    "http://github.com/org/Pass/releases/tag/v1.3.0"] {
            XCTAssertNil(UpdateChecker.releasePage(url, tag: "v1.3.0"))
        }
    }

    func testLatestRejectsInvalidTagsAndHTTPFailures() async {
        for (status, body) in [
            (200, #"{"tag_name":"v1.3.0-beta.1"}"#),
            (200, #"{"tag_name":"release-1.3.0"}"#),
            (200, #"{"tag_name":"v1.03.0"}"#),
            (200, #"{}"#),
            (403, #"{"tag_name":"v1.3.0"}"#),
            (500, #"{"tag_name":"v1.3.0"}"#),
        ] {
            StubURLProtocol.handler = { request in
                let response = HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(body.utf8))
            }
            let session = makeStubSession()
            defer { session.invalidateAndCancel() }

            do {
                _ = try await UpdateChecker.latest(repositoryID: 42, session: session)
                XCTFail("Expected failure for status \(status), body \(body)")
            } catch let error as UpdateChecker.Error {
                switch (status, body) {
                case (200, #"{"tag_name":"v1.3.0-beta.1"}"#):
                    XCTAssertEqual(error, .invalidTag("v1.3.0-beta.1"))
                case (200, #"{"tag_name":"release-1.3.0"}"#):
                    XCTAssertEqual(error, .invalidTag("release-1.3.0"))
                case (200, #"{"tag_name":"v1.03.0"}"#):
                    XCTAssertEqual(error, .invalidTag("v1.03.0"))
                case (200, _):
                    XCTAssertEqual(error, .invalidResponse)
                default:
                    XCTAssertEqual(error, .httpStatus(status))
                }
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testLatestRejectsInvalidRepositoryIdentifierBeforeRequest() async {
        StubURLProtocol.handler = { _ in
            XCTFail("No request should be made")
            throw URLError(.badURL)
        }
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        do {
            _ = try await UpdateChecker.latest(repositoryID: 0, session: session)
            XCTFail("Expected invalid repository identifier failure")
        } catch let error as UpdateChecker.Error {
            XCTAssertEqual(error, .invalidRepositoryID)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLatestPropagatesTransportFailure() async {
        StubURLProtocol.handler = { _ in throw URLError(.timedOut) }
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        do {
            _ = try await UpdateChecker.latest(repositoryID: 42, session: session)
            XCTFail("Expected transport failure")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func makeStubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}
