import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import PocketBrowserCore
#else
@testable import PocketChatIPad
#endif

final class CookieEngineTests: XCTestCase {
    private let page = "https://sub.example.org/docs/index"
    private let now: Int64 = 1_700_000_000

    private func parse(_ header: String) throws -> CookieRecord {
        try RustCoreBridge.parseSetCookieHeader(header: header, requestUrl: page, nowEpochSecs: now)
    }

    func testAutofillChecksBothOriginsAndEffectivePorts() {
        let saved = "HTTPS://SUB.example.org:443"
        XCTAssertTrue(RustCoreBridge.vaultOriginMatches(savedOrigin: saved, currentUrl: page))
        XCTAssertTrue(RustCoreBridge.vaultOriginMatches(savedOrigin: "http://[::1]", currentUrl: "http://[::1]:80/"))
        XCTAssertTrue(RustCoreBridge.vaultOriginMatches(savedOrigin: "https://sub.example.org:8443",
                                                       currentUrl: "https://sub.example.org:8443/a?b=c"))
        for other in [
            "http://sub.example.org", "https://sub.example.org:8443", "https://child.sub.example.org",
            "https://sub.example.org.evil.test", "https://other@sub.example.org", "https://sub.example.org@other.test"
        ] {
            XCTAssertFalse(RustCoreBridge.vaultOriginMatches(savedOrigin: saved, currentUrl: other))
            XCTAssertFalse(RustCoreBridge.vaultOriginMatches(savedOrigin: other, currentUrl: page))
        }
        for invalid in ["", "null", "file:///demo", "https:example.org", "https:///example.org",
                        "data:text/plain,demo", "https://sub.exa\nmple.org", "https://example.org\\demo"] {
            XCTAssertFalse(RustCoreBridge.vaultOriginMatches(savedOrigin: invalid, currentUrl: invalid))
        }
    }

    func testHeaderScopeAndExpiry() throws {
        let row = try parse("Set-Cookie: theme=\"blue=1\"; Domain=.EXAMPLE.org; HttpOnly; Secure; SameSite=lAx; Max-Age=90")
        XCTAssertEqual(row.host, "example.org")
        XCTAssertFalse(row.hostOnly)
        XCTAssertEqual(row.path, "/docs")
        XCTAssertEqual(row.value, "\"blue=1\"")
        XCTAssertTrue(row.httpOnly && row.secure)
        XCTAssertEqual(row.sameSite, "Lax")
        XCTAssertEqual(row.expires, now + 90)
        XCTAssertEqual(try parse("a=; Expires=Sunday, 06-Nov-94 08:49:37 GMT").expires, 784_111_777)
        XCTAssertEqual(try parse("a=; Expires=01 Jan 1970 00:00:00 GMT").expires, -1)
        XCTAssertEqual(try parse("a=; Expires=01 Jan 1970 00:00:00 GMT; Max-Age=1").expires, now + 1)
        XCTAssertEqual(try parse("a=; Max-Age=999999999999999999999999").expires, 253_402_300_799)
        XCTAssertEqual(try parse("a=").expires, 0)
    }

    func testRejectInjectionAndInvalidScope() {
        for invalid in [
            "a=b\r\nX: y", "bad name=1", "a=bad value", "a=x,y", "a=1; Domain=ub.example.org",
            "a=1; Domain=org", "a=1; Domain=..example.org", "a=1; Partitioned; Secure",
            "__Host-a=1; Secure", "__Secure-b=1", "a=1; SameSite=None", "a=1; SameSite=unknown"
        ] {
            XCTAssertThrowsError(try parse(invalid))
        }
        for suffix in ["co.uk", "github.io", "foo.ck"] {
            XCTAssertThrowsError(try RustCoreBridge.parseSetCookieHeader(header: "a=1; Domain=" + suffix,
                                                                        requestUrl: "https://sub." + suffix))
        }
        XCTAssertNoThrow(try RustCoreBridge.parseSetCookieHeader(header: "a=1; Domain=www.ck",
                                                                requestUrl: "https://sub.www.ck"))
        XCTAssertThrowsError(try RustCoreBridge.parseSetCookieHeader(header: "a=1; Secure",
                                                                    requestUrl: "http://example.org"))
    }

    func testURLFilterUsesLabelAndPathBoundaries() throws {
        let rows = try ["a=x; Path=/", "b=1; Domain=example.org", "c=2; Path=/docs/; Secure", "d=3; Max-Age=1"].map(parse)
        func names(_ url: String, _ time: Int64) throws -> [String] {
            try RustCoreBridge.filterCookiesForUrl(cookies: rows, targetUrl: url, nowEpochSecs: time).map(\.name)
        }
        XCTAssertEqual(try names(page, now), ["c", "b", "d", "a"])
        XCTAssertEqual(try names("http://sub.example.org/docs/", now + 1), ["b", "a"])
        XCTAssertEqual(try names("https://sub.example.org/docset", now), ["a"])
        XCTAssertEqual(try names("https://deep.sub.example.org/docs", now), ["b"])
        XCTAssertEqual(try names("https://badexample.org/docs", now), [])
        XCTAssertThrowsError(try names("file:///docs", now))
    }

    func testMergeSuppressesExpiredReplacementsBeforeEviction() throws {
        let existing = try ["a=1", "b=2", "c=3"].map(parse)
        let incoming = try ["a=4", "b=; Max-Age=0", "d=5"].map(parse)
        let merged = try RustCoreBridge.mergeCookieSets(existing: existing, incoming: incoming)
        XCTAssertEqual(merged.map(\.name), ["c", "a", "d"])
        XCTAssertEqual(merged.map(\.value), ["3", "4", "5"])
        let limited = try RustCoreBridge.mergeCookieSets(existing: existing, incoming: incoming, maxCount: 2)
        XCTAssertEqual(limited.map(\.name), ["a", "d"])
        XCTAssertTrue(try RustCoreBridge.mergeCookieSets(existing: existing, incoming: incoming, maxCount: 0).isEmpty)
    }

    func testEngineArchivePreservesSecurityFlagsAndSkipsDeletions() throws {
        let input = """
        [
          {"domain":"example.org","name":"a","value":"b","include_subdomains":true,"http_only":true,"same_site":"Strict"},
          {"domain":"example.org","name":"c","value":"d","expires":-1}
        ]
        """
        let rows = try CookieCodec.decode(Data(input.utf8))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.domain, ".example.org")
        XCTAssertEqual(rows.first?.sameSite, "Strict")
        XCTAssertEqual(rows.first?.httpOnly, true)
        let conflict = #"[{"domain":"example.org","name":"a","value":"b","hostOnly":true,"includeSubdomains":true}]"#
        XCTAssertThrowsError(try CookieCodec.decode(Data(conflict.utf8)))
        XCTAssertThrowsError(try CookieCodec.encode([parse("a=; Max-Age=0")], as: .netscape))
    }
}
