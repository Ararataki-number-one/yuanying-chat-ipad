import XCTest
import Foundation
#if SWIFT_PACKAGE
@testable import PocketBrowserCore
#else
@testable import PocketChatIPad
#endif

final class CookieTests: XCTestCase {
    func testTransferFormats() throws {
        let text = "# Netscape HTTP Cookie File\r\n#HttpOnly_.example.org\tTRUE\t/\tTRUE\t0\tpref\t\r\n"
            + "example.org\tFALSE\t/account\tFALSE\t2100000000\ttheme\tblue=dark\n"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = try CookieCodec.decode(Data(text.utf8), now: now)
        XCTAssertEqual(rows.count, 2)
        let first = try XCTUnwrap(rows.first)
        XCTAssertTrue(first.httpOnly)
        XCTAssertTrue(first.secure)
        XCTAssertFalse(first.hostOnly)
        XCTAssertEqual(first.value, "")
        XCTAssertEqual(rows.last?.value, "blue=dark")
        for format in CookieFormat.allCases {
            let data = try CookieCodec.encode(rows, as: format)
            XCTAssertEqual(try CookieCodec.decode(data, now: now), rows)
        }
    }

    func testJSONNormalizesScopeAndFiltersExpiry() throws {
        let data = Data("""
        [
          {"domain":"example.org","hostOnly":false,"secure":true,"sameSite":"strict","name":"theme","value":"dark"},
          {"domain":"example.org","name":"expired","value":"1","expirationDate":59}
        ]
        """.utf8)
        let rows = try CookieCodec.decode(data, now: Date(timeIntervalSince1970: 60))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.domain, ".example.org")
        XCTAssertEqual(rows.first?.sameSite, "Strict")
    }

    func testMalformedOrAmbiguousDataRejected() {
        for invalid in [
            "bad line\n", "example.org\tFALSE\t/\tTRUE\t0\tpref\tbad; Path=/\n",
            ".example.org\tTRUE\t/\tTRUE\t0\t__Host-test\tv\n",
            ".org\tTRUE\t/\tTRUE\t0\ttest\tv\n",
            "a.test\tFALSE\t/\tTRUE\t0\tt\t1\na.test\tFALSE\t/\tTRUE\t0\tt\t2\n",
            "[{\"domain\":\"a.test\",\"name\":\"x\",\"value\":\"1\",\"partitioned\":true}]"
        ] {
            XCTAssertThrowsError(try CookieCodec.decode(Data(invalid.utf8)))
        }
        XCTAssertThrowsError(try CookieCodec.decode(Data(repeating: 0, count: CookieCodec.byteLimit + 1)))
    }
}
