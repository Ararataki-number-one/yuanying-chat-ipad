#if !SWIFT_PACKAGE
import Network
import WebKit
import XCTest
@testable import PocketChatIPad

final class WebKitIntegrationTests: XCTestCase {
    @MainActor func testPersistentStoresDoNotShareCookies() async throws {
        let a = WKWebsiteDataStore(forIdentifier: UUID())
        let b = WKWebsiteDataStore(forIdentifier: UUID())
        let row = try CookieRecord(domain: "example.org", path: "/", name: "scope",
                                   value: UUID().uuidString, secure: true, httpOnly: true, expirationDate: nil)
        let written = try await CookieBridge.restore([row], to: a.httpCookieStore)
        let other = await b.httpCookieStore.allCookies()
        let data = try await CookieBridge.export(from: a.httpCookieStore, format: .netscape)
        let decoded = try CookieCodec.decode(data)
        XCTAssertEqual(written, 1)
        XCTAssertEqual(decoded.first?.value, row.value)
        XCTAssertTrue(other.isEmpty)
        await a.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        let cleared = await a.httpCookieStore.allCookies()
        XCTAssertTrue(cleared.isEmpty)
    }

    @MainActor func testProxyConfigurationIsolation() throws {
        let a = WKWebsiteDataStore(forIdentifier: UUID())
        let b = WKWebsiteDataStore(forIdentifier: UUID())
        for kind in [ProxyKind.socks5, .http, .https] {
            let endpoint = try ProxyRoute.endpoint(kind, "127.0.0.1", "8080")
            try NetworkBridge.apply(endpoint, to: a)
            XCTAssertEqual(a.proxyConfigurations.count, 1)
            XCTAssertTrue(b.proxyConfigurations.isEmpty)
        }
        try NetworkBridge.apply(ProxyRoute(), to: a)
        XCTAssertTrue(a.proxyConfigurations.isEmpty)
    }

    @MainActor func testNativeRuleCompilerAndDocumentStart() async throws {
        let profile = BrowserProfile(name: "WKWebView XCTest")
        let tab = try BrowserTab(profile: profile, store: .nonPersistent(), shelf: DownloadShelf())
        defer { tab.invalidate() }
        tab.prepare(["example.org"], request: nil)
        for _ in 0..<200 {
            if tab.ready || tab.error != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard tab.ready else { return XCTFail(tab.error ?? "Local document timed out") }
        let rows = try await FingerprintEngine.inspect(tab.webView, profile: profile.fingerprint)
        XCTAssertEqual(rows.count, FingerprintEngine.probeCount)
        let actual = try await tab.webView.evaluateJavaScript("navigator.platform")
        XCTAssertEqual(actual as? String, profile.fingerprint.platform)
    }
}
#endif
