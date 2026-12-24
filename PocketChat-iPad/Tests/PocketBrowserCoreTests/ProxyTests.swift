import XCTest
import Foundation
#if SWIFT_PACKAGE
@testable import PocketBrowserCore
#else
@testable import PocketChatIPad
#endif

final class ProxyTests: XCTestCase {
    func testLinkCleanupAndDowngradeProtection() throws {
        let secure = try SubscriptionLink.clean("订阅（ht\u{200B}tps://example.org/feed?a=1&b=2）\n复制到客户端")
        XCTAssertEqual(secure.absoluteString, "https://example.org/feed?a=1&b=2")
        let local = try SubscriptionLink.clean("http://192.0.2.1:7890/test。")
        XCTAssertEqual(local.port, 7890)
        XCTAssertFalse(SubscriptionLink.permitsRedirect(from: secure, to: local))
        XCTAssertTrue(SubscriptionLink.permitsRedirect(from: local, to: secure))
        XCTAssertThrowsError(try SubscriptionLink.clean("file:///tmp/x"))
        XCTAssertThrowsError(try SubscriptionLink.clean("https://example.org http://example.com"))
        XCTAssertThrowsError(try SubscriptionLink.clean("https://user@example.net/file"))
        XCTAssertThrowsError(try SubscriptionLink.clean("http://localhost:0/sub"))
    }

    func testEndpointValidation() throws {
        XCTAssertTrue(ProxyRoute().isSystem)
        XCTAssertThrowsError(try ProxyRoute.endpoint(.http, "example.org", "65536"))
        XCTAssertThrowsError(try ProxyRoute.endpoint(.socks5, "https://example.org", "8080"))
        XCTAssertThrowsError(try ProxyRoute.endpoint(.https, "bad:1234", "8080"))
        XCTAssertEqual(try ProxyRoute.gateway("192.0.2.1:7890").kind, .socks5)
        XCTAssertEqual(try ProxyRoute.gateway("http://example.org:3128/").kind, .http)
        XCTAssertThrowsError(try ProxyRoute.gateway("http://example.org/feed"))
        XCTAssertThrowsError(try ProxyRoute.gateway("https://user@example.org"))
        let route = try ProxyRoute.endpoint(.socks5, "[2001:db8::1]", "65535")
        XCTAssertEqual(route.summary, "SOCKS5 · [2001:db8::1]:65535")
    }

    func testSubscriptionNameDoesNotIncludeQueryOrFragment() throws {
        let named = try SubscriptionLink.clean("订阅：<HTTPS://example.org/Office.YML?Token=A%2fb+#copy>")
        XCTAssertEqual(RustCoreBridge.subscriptionName(for: named), "Office")
        XCTAssertEqual(named.query, "Token=A%2fb+")
        let opaque = try SubscriptionLink.clean("https://example.org/opaque?group=Main.yaml")
        XCTAssertEqual(RustCoreBridge.subscriptionName(for: opaque), "example.org")
        XCTAssertThrowsError(try SubscriptionLink.clean(String(repeating: " ", count: 65536) + named.absoluteString))
    }

    func testBlockAndFlow() throws {
        let document = """
        port: 7890
        proxies:
          - name: 'Socks, #1'
            type: socks5
            server: example.net
            port: '1080'
            username: 'user''s name'
            password: 'a,b:c # d' # inside quotes only
          - { name: T, type: http, server: 192.0.2.3, port: 443, tls: true }
          - name: Remote
            type: vless
            server: example.org
            port: 443
            ws-opts:
              headers:
                Host: example.org
          - { name: Test, type: hysteria2, server: example.com, password: ignored, 'port': 443 }
        proxy-groups:
          - name: Other
            type: select
        """
        let nodes = try ProxyYAML.parse(Data(document.utf8))
        XCTAssertEqual(nodes.count, 4)
        XCTAssertEqual(nodes.first?.endpoint?.kind, .socks5)
        XCTAssertEqual(nodes.first?.name, "Socks, #1")
        XCTAssertEqual(nodes.first?.username, "user's name")
        XCTAssertEqual(nodes.first?.password, "a,b:c # d")
        XCTAssertEqual(nodes.dropFirst().first?.endpoint?.kind, .https)
        XCTAssertNil(nodes.last?.endpoint)
        XCTAssertEqual(nodes.last?.password, "")
        XCTAssertEqual(nodes.compactMap(\.endpoint).count, 2)
    }

    func testInlineAndTransportSafety() throws {
        let inline = """
        proxies: [{ name: A, type: http, server: example.org, port: 8888 }, { name: B, type: socks5, server: example.net, port: 1080, tls: true }]
        """
        let nodes = try ProxyYAML.parse(Data(inline.utf8))
        XCTAssertEqual(nodes.first?.endpoint?.kind, .http)
        XCTAssertNil(nodes.last?.endpoint)
        XCTAssertThrowsError(try ProxyYAML.parse(Data("proxies:\n- { type: http, port: 0 }".utf8)))
        XCTAssertThrowsError(try ProxyYAML.parse(Data("proxies:\n- { type: http, type: vless }".utf8)))
        XCTAssertThrowsError(try ProxyYAML.parse(Data("providers: []".utf8)))
        XCTAssertThrowsError(try ProxyYAML.parse(Data(repeating: 0, count: SubscriptionLink.byteLimit + 1)))
    }

    func testNativeOptionsAndCredentialsAreMatchedByRow() throws {
        let document = """
        proxies:
          - { name: Same, type: http, server: example.org, port: 80, username: one, password: abc }
          - { name: Same, type: http, server: example.org, port: 80, tls: true, username: two, password: def }
          - { name: SNI, type: http, server: example.org, port: 443, sni: other.org, username: three, password: ghi }
          - { name: Secure, type: https, server: example.org, port: 443 }
        """
        let nodes = try ProxyYAML.parse(Data(document.utf8))
        XCTAssertEqual(nodes.map(\.username), ["one", "two", "", ""])
        XCTAssertEqual(nodes.map(\.password), ["abc", "def", "", ""])
        XCTAssertEqual(nodes.map { $0.endpoint?.kind }, [.http, .https, nil, .https])
        XCTAssertThrowsError(try ProxyYAML.parse(Data("proxies: []".utf8)))
    }

    func testEngineSpecificYAML() throws {
        #if canImport(PocketCoreFFI)
        // The FFI accepts YAML merges, but the scalar reader cannot confirm
        // inherited transport settings. Never downgrade this to plaintext.
        let document = """
        defaults: &server
          server: 192.0.2.1
          port: 443
          tls: true
        proxies:
          - { <<: *server, name: Inherited, type: http }
        """
        let nodes = try ProxyYAML.parse(Data(document.utf8))
        XCTAssertEqual(nodes.first?.name, "Inherited")
        XCTAssertNil(nodes.first?.endpoint)
        XCTAssertThrowsError(try ProxyYAML.parse(Data("proxies: [{ name: B, type: socks5, tls: true }]".utf8)))
        XCTAssertThrowsError(try SubscriptionLink.clean(#"{"url":"https://example.org/feed"}"#))
        #else
        // The legacy reader allows gateway-only placeholders without a server.
        let document = "proxies: [{ name: T, type: hysteria2, port: 443 }, { name: B, type: socks5, tls: true }]"
        let nodes = try ProxyYAML.parse(Data(document.utf8))
        XCTAssertEqual(nodes.count, 2)
        XCTAssertTrue(nodes.compactMap(\.endpoint).isEmpty)
        #endif
    }
}
