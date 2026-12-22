import CryptoKit
import Foundation
import os
import XCTest
@testable import JarvisCore

/// Stands in for openrouter.ai's `POST /api/v1/auth/keys`.
final class MockOpenRouterKeyServer: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data) -> (status: Int, body: Data)
    private static let handler = OSAllocatedUnfairLock<Handler?>(initialState: nil)

    static func install(_ newHandler: @escaping Handler) {
        handler.withLock { $0 = newHandler }
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockOpenRouterKeyServer.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handle = Self.handler.withLock({ $0 }), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, body) = handle(request, Self.body(of: request))
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

final class OpenRouterOAuthTests: XCTestCase {
    // MARK: - PKCE

    func testChallengeMatchesTheRFC7636Example() {
        XCTAssertEqual(
            OpenRouterOAuth.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        )
    }

    func testEachSignInGetsAFreshVerifierAndState() {
        let a = OpenRouterOAuth.makePKCE()
        let b = OpenRouterOAuth.makePKCE()
        XCTAssertNotEqual(a.verifier, b.verifier)
        XCTAssertNotEqual(a.state, b.state)
        XCTAssertEqual(a.verifier.count, 43, "32 random bytes, within PKCE's 43 to 128 characters")
        let urlSafe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        XCTAssertTrue(a.verifier.unicodeScalars.allSatisfy(urlSafe.contains))
        XCTAssertTrue(a.state.unicodeScalars.allSatisfy(urlSafe.contains))
        XCTAssertEqual(a.challenge, OpenRouterOAuth.codeChallenge(for: a.verifier))
    }

    func testAuthorizationURL() throws {
        let pkce = OpenRouterOAuth.PKCE(verifier: "v", challenge: "chal-lenge_1", state: "st4te")
        let url = OpenRouterOAuth.authorizationURL(callbackURL: OpenRouterOAuth.callbackURL(port: 51423), pkce: pkce)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "openrouter.ai")
        XCTAssertEqual(components.path, "/auth")
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query, [
            "callback_url": "http://localhost:51423/callback",
            "code_challenge": "chal-lenge_1",
            "code_challenge_method": "S256",
            "state": "st4te",
            "key_label": "Benson"
        ])
        XCTAssertTrue(url.absoluteString.contains("callback_url=http%3A%2F%2Flocalhost%3A51423%2Fcallback"), url.absoluteString)
        XCTAssertFalse(url.absoluteString.contains("code_verifier"), "The verifier never goes in a URL")
    }

    // MARK: - Callback

    func testCallbackOutcomes() {
        func outcome(_ target: String) -> OpenRouterOAuth.CallbackOutcome {
            OpenRouterOAuth.callbackOutcome(requestTarget: target, expectedState: "good")
        }
        XCTAssertEqual(outcome("/callback?code=abc123&state=good"), .code("abc123"))
        XCTAssertEqual(outcome("/callback?state=good&code=abc123"), .code("abc123"))
        XCTAssertEqual(outcome("/callback?code=abc123&state=evil"), .foreign)
        XCTAssertEqual(outcome("/callback?code=abc123"), .foreign)
        XCTAssertEqual(outcome("/callback?error=access_denied"), .denied)
        XCTAssertEqual(outcome("/favicon.ico"), .notFound)
        XCTAssertEqual(outcome("/callback"), .notFound)
        XCTAssertEqual(outcome("/elsewhere?code=abc123&state=good"), .notFound)
    }

    func testRequestLineParsing() {
        XCTAssertEqual(
            OpenRouterOAuth.requestTarget(fromRequestHead: Data("GET /callback?code=a&state=b HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)),
            "/callback?code=a&state=b"
        )
        XCTAssertNil(OpenRouterOAuth.requestTarget(fromRequestHead: Data("GET /callback?code=a".utf8)), "Request line not finished")
        XCTAssertNil(OpenRouterOAuth.requestTarget(fromRequestHead: Data("POST /callback HTTP/1.1\r\n".utf8)))
        XCTAssertNil(OpenRouterOAuth.requestTarget(fromRequestHead: Data("GET http://evil/ HTTP/1.1\r\n".utf8)))
    }

    // MARK: - Exchange

    func testExchangeRequestShape() throws {
        let req = OpenRouterOAuth.exchangeRequest(code: "the-code", verifier: "the-verifier")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString, "https://openrouter.ai/api/v1/auth/keys")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"), "No key exists yet")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.httpBody)) as? [String: String])
        XCTAssertEqual(body, ["code": "the-code", "code_verifier": "the-verifier", "code_challenge_method": "S256"])
    }

    func testExchangeReplies() throws {
        XCTAssertEqual(
            try OpenRouterOAuth.parseExchangeResponse(status: 200, data: Data(#"{"key":"sk-or-v1-abc","user_id":"user_1"}"#.utf8)),
            "sk-or-v1-abc"
        )
        XCTAssertThrowsError(try OpenRouterOAuth.parseExchangeResponse(status: 200, data: Data(#"{"user_id":"user_1"}"#.utf8))) {
            XCTAssertEqual($0 as? OpenRouterOAuth.SignInError, .invalidResponse)
        }
        XCTAssertThrowsError(try OpenRouterOAuth.parseExchangeResponse(
            status: 403,
            data: Data(#"{"error":{"code":403,"message":"Invalid code or code_verifier"}}"#.utf8)
        )) {
            XCTAssertEqual($0 as? OpenRouterOAuth.SignInError, .exchangeFailed(status: 403, message: "Invalid code or code_verifier"))
        }
        let errors: [OpenRouterOAuth.SignInError] = [
            .denied, .timedOut, .cancelled, .browserUnavailable, .listenerFailed,
            .exchangeFailed(status: 403, message: ""), .exchangeFailed(status: 500, message: ""), .invalidResponse
        ]
        for error in errors {
            let text = try XCTUnwrap(error.errorDescription)
            XCTAssertFalse(text.contains("\u{2014}"), "No em dashes in UI text")
        }
    }

    func testExchangeAgainstMockedServer() async throws {
        MockOpenRouterKeyServer.install { request, body in
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: String]) ?? [:]
            guard request.url?.path == "/api/v1/auth/keys", request.httpMethod == "POST",
                  json["code"] == "c0de", json["code_verifier"] == "v3rifier" else {
                return (403, Data(#"{"error":{"code":403,"message":"Invalid code or code_verifier"}}"#.utf8))
            }
            return (200, Data(#"{"key":"sk-or-v1-mocked","user_id":"user_1"}"#.utf8))
        }
        let session = MockOpenRouterKeyServer.session()
        let key = try await OpenRouterOAuth.exchange(code: "c0de", verifier: "v3rifier", session: session)
        XCTAssertEqual(key, "sk-or-v1-mocked")
        do {
            _ = try await OpenRouterOAuth.exchange(code: "c0de", verifier: "wrong", session: session)
            XCTFail("A wrong verifier must not get a key")
        } catch {
            XCTAssertEqual(error as? OpenRouterOAuth.SignInError, .exchangeFailed(status: 403, message: "Invalid code or code_verifier"))
        }
    }

    // MARK: - Whole flow

    /// Plays the browser: reads the authorization URL and visits the callback the way OpenRouter redirects.
    private func browser(visiting paths: @escaping @Sendable (_ state: String) -> [String]) -> @Sendable (URL) async -> Bool {
        { url in
            guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let callback = items.first(where: { $0.name == "callback_url" })?.value,
                  let state = items.first(where: { $0.name == "state" })?.value,
                  let base = URL(string: callback) else { return false }
            let session = URLSession(configuration: .ephemeral)
            for path in paths(state) {
                let target = URL(string: path, relativeTo: base)!
                _ = try? await session.data(from: target)
            }
            return true
        }
    }

    func testSignInWithAMockedOpenRouter() async throws {
        let challenge = OSAllocatedUnfairLock<String?>(initialState: nil)
        MockOpenRouterKeyServer.install { _, body in
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: String]) ?? [:]
            let verifier = json["code_verifier"] ?? ""
            let matches = challenge.withLock { $0 } == OpenRouterOAuth.codeChallenge(for: verifier)
            guard json["code"] == "real-code", json["code_challenge_method"] == "S256", matches else {
                return (403, Data(#"{"error":{"code":403,"message":"Invalid code or code_verifier"}}"#.utf8))
            }
            return (200, Data(#"{"key":"sk-or-v1-signed-in","user_id":"user_1"}"#.utf8))
        }
        let openBrowser = browser { state in
            // A favicon request and a link that did not come from this sign-in are ignored.
            ["/favicon.ico", "/callback?code=forged&state=wrong", "/callback?code=real-code&state=\(state)"]
        }
        let key = try await OpenRouterOAuth.signIn(session: MockOpenRouterKeyServer.session(), timeout: 20) { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            challenge.withLock { $0 = items.first { $0.name == "code_challenge" }?.value }
            XCTAssertEqual(items.first { $0.name == "code_challenge_method" }?.value, "S256")
            XCTAssertTrue(items.first { $0.name == "callback_url" }?.value?.hasPrefix("http://localhost:") ?? false)
            return await openBrowser(url)
        }
        XCTAssertEqual(key, "sk-or-v1-signed-in")
    }

    func testDenyingInTheBrowserEndsSignIn() async {
        MockOpenRouterKeyServer.install { _, _ in (500, Data()) }
        do {
            _ = try await OpenRouterOAuth.signIn(
                session: MockOpenRouterKeyServer.session(),
                timeout: 20,
                openURL: browser { _ in ["/callback?error=access_denied"] }
            )
            XCTFail("Expected denial")
        } catch {
            XCTAssertEqual(error as? OpenRouterOAuth.SignInError, .denied)
        }
    }

    func testSignInTimesOutAndReportsAMissingBrowser() async {
        do {
            _ = try await OpenRouterOAuth.signIn(session: MockOpenRouterKeyServer.session(), timeout: 0.3) { _ in true }
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertEqual(error as? OpenRouterOAuth.SignInError, .timedOut)
        }
        do {
            _ = try await OpenRouterOAuth.signIn(session: MockOpenRouterKeyServer.session(), timeout: 5) { _ in false }
            XCTFail("Expected no browser")
        } catch {
            XCTAssertEqual(error as? OpenRouterOAuth.SignInError, .browserUnavailable)
        }
    }

    func testCancellingStopsTheWait() async {
        let task = Task {
            try await OpenRouterOAuth.signIn(session: MockOpenRouterKeyServer.session(), timeout: 30) { _ in true }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual(error as? OpenRouterOAuth.SignInError, .cancelled)
        }
    }
}
