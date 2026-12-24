import XCTest
#if SWIFT_PACKAGE
@testable import PocketBrowserCore
#else
@testable import PocketChatIPad
#endif

final class BrowserPolicyTests: XCTestCase {
    func testNavigation() {
        XCTAssertEqual(BrowserPolicy.address("localhost:8080")?.port, 8080)
        XCTAssertEqual(BrowserPolicy.address(" example.org ")?.scheme, "https")
        XCTAssertEqual(BrowserPolicy.address("http://127.0.0.1")?.scheme, "http")
        XCTAssertNil(BrowserPolicy.address("file:///etc/hosts"))
        XCTAssertNil(BrowserPolicy.address("javascript:alert(1)"))
        XCTAssertNil(BrowserPolicy.address("https://foo@example.org/"))
        let url = BrowserPolicy.address("浏览 & SwiftUI")
        XCTAssertEqual(url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?.first?.value, "浏览 & SwiftUI")
    }

    #if canImport(PocketCoreFFI)
    func testNativeMatcherAgreesWithRuleScope() {
        let request = "https://ads.example.com/banner"
        XCTAssertTrue(RustCoreBridge.shouldBlockRequest(requestUrl: request, pageHost: "example.com", whitelistHosts: []))
        XCTAssertFalse(RustCoreBridge.shouldBlockRequest(requestUrl: request, pageHost: "news.example.org",
                                                      whitelistHosts: ["example.org"]))
    }
    #endif

    func testExceptions() throws {
        XCTAssertNil(BrowserPolicy.allowedHost("*.example.org"))
        XCTAssertNil(BrowserPolicy.allowedHost(".."))
        XCTAssertNil(BrowserPolicy.allowedHost("host/path"))
        let rules = try BrowserPolicy.contentRules(allowing: ["Example.org", "a.*"])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rules.utf8)) as? [[String: Any]])
        let trigger = try XCTUnwrap(json.last?["trigger"] as? [String: Any])
        if RustCoreBridge.usesRust {
            XCTAssertEqual(json.count, 62)
            for rule in json {
                let filter = try XCTUnwrap(rule["trigger"] as? [String: Any])
                XCTAssertEqual(filter["unless-domain"] as? [String], ["*example.org"])
            }
        } else {
            XCTAssertEqual(json.count, 20)
            XCTAssertEqual(trigger["if-top-url"] as? [String], ["^https?://example\\.org[:/]"])
        }
    }
}
