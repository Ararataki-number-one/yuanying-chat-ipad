import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import PocketBrowserCore
#else
@testable import PocketChatIPad
#endif

final class RoutingTests: XCTestCase {
    func testRegionPriorityAndWordBoundaries() {
        let hints = [
            ("🇸🇬 US", "jp.example.org", "SG", "新加坡"),
            ("中国香港", "us.example.org", "HK", "香港"),
            ("東京 02", "", "JP", "日本"),
            ("auto", "us02.example.org", "US", "美国"),
            ("business", "node.example.org", "UN", "未知")
        ]
        for (name, host, code, label) in hints {
            let region = RustCoreBridge.classifyNodeRegion(name: name, host: host)
            XCTAssertEqual(region.code, code)
            XCTAssertEqual(region.label, label)
        }
    }

    func testGatewayRegionSurvivesLibraryRoundTripWithoutSavingServer() throws {
        let document = "proxies: [{ name: Auto, type: vless, server: jp.example.org, port: 443 }]"
        let nodes = try ProxyYAML.parse(Data(document.utf8))
        let data = try JSONEncoder().encode(nodes)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("jp.example.org"))
        let restored = try JSONDecoder().decode([ProxyNode].self, from: data)
        XCTAssertEqual(restored.first?.regionLabel, "日本")
        XCTAssertNil(restored.first?.endpoint)
    }

    func testCandidateRankingUsesEWMAAndStableTies() throws {
        let ranked = try RustCoreBridge.rankProxyCandidates([
            .init(name: "A", verified: true, reachable: false),
            .init(name: "B", region: "JP", proxyType: "hy2", ewmaMs: 400, rttMs: 1),
            .init(name: "C", rttMs: 50),
            .init(name: "D", rttMs: 60),
            .init(name: "E", verified: true)
        ], preferredRegion: "日本")
        XCTAssertEqual(ranked.map(\.index), [4, 2, 3, 1, 0])
        XCTAssertEqual(ranked[3].score, 80)
        XCTAssertTrue(ranked[3].reasons.contains("ewma"))
        XCTAssertThrowsError(try RustCoreBridge.rankProxyCandidates([.init(name: "A", rttMs: -1)]))
    }

    func testDNSVerdictRequiresEvidence() {
        func verdict(_ server: String, _ country: String?, _ encrypted: Bool = false) -> String {
            RustCoreBridge.evaluateDnsLeakRisk(dnsServers: [server], proxyActive: true, dohEnabled: encrypted,
                                               observedExitCountry: "JP", dnsResolverCountry: country).verdict
        }
        XCTAssertEqual(verdict("127.0.0.1:53", "日本"), "safe")
        XCTAssertEqual(verdict("[::1]:53", nil), "safe")
        XCTAssertEqual(verdict("localhost.example.org", nil), "warning")
        XCTAssertEqual(verdict("203.0.113.48", "US"), "leak")
        XCTAssertEqual(verdict("203.0.113.48", "US", true), "warning")
        XCTAssertEqual(verdict("203.0.113.48", "JP", true), "safe")
    }

    func testSanitizerHandlesHeadersURLsScalarsAndAddresses() {
        let raw = [
            "Cookie: session=fixture-a; other=fixture-b\r\n\tfixture-c",
            "Authorization: Bearer fixture-d",
            "https://" + "fixture-e:fixture-f@sub.example.org/sub/fixture-g",
            "?access_token=fixture-h&next=1",
            #"{"apiKey":"fixture \"escaped\" phrase","pwd":"fixture-i"}"#,
            "secret: |\n  fixture-j\n  fixture-k",
            "出口 203.0.113.48:443 [2001:db8::8]:80 ::ffff:192.0.2.10",
            "代理 127.0.0.1 ::1 http://[::1] 12:34:56"
        ].joined(separator: "\n")
        let redacted = RustCoreBridge.sanitizeDiagnosticText(raw: raw)
        for piece in ["fixture", "escaped", "phrase", "203.0.", "db8", "ffff", "192.0."] {
            XCTAssertFalse(redacted.contains(piece))
        }
        XCTAssertTrue(redacted.contains("Cookie:[REDACTED]"))
        XCTAssertTrue(redacted.contains("&next=1"))
        XCTAssertTrue(redacted.hasSuffix("代理 127.0.0.1 ::1 http://[::1] 12:34:56"))
    }

    func testDiagnosticSummaryOmitsEndpointAndCredentialID() throws {
        var route = try ProxyRoute.endpoint(.socks5, "sg.example.org", "7890")
        route.credentialID = UUID()
        XCTAssertEqual(route.diagnosticSummary, "SOCKS5 · 节点 · 新加坡")
    }
}
