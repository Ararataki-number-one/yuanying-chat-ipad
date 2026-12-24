import XCTest
import Foundation
#if SWIFT_PACKAGE
@testable import PocketBrowserCore
#else
@testable import PocketChatIPad
#endif

final class OTPTests: XCTestCase {
    func testTimeStepAndDecoding() throws {
        let otp = try OTP(base32: "mZxW-6 ytB oi======")
        XCTAssertEqual(otp.key, Data("foobar".utf8))
        XCTAssertEqual(otp.base32, "MZXW6YTBOI")
        for sample in ["AA", "AAAA", "AAAQG", "MZXW6YQ", "MZXW6YTB"] {
            XCTAssertEqual(try OTP(base32: sample).base32, sample)
        }
        XCTAssertEqual(otp.remaining(at: Date(timeIntervalSince1970: 59.9)), 1)
        XCTAssertEqual(otp.remaining(at: Date(timeIntervalSince1970: 60)), 30)
        for invalid in ["", "A", "AB", "AA==B", "00", "AA==", "ªa"] {
            XCTAssertThrowsError(try OTP(base32: invalid))
        }
        XCTAssertThrowsError(try OTP(base32: "AA", period: 0))
        XCTAssertThrowsError(try OTP(base32: "AA", digits: 10))
    }

    #if canImport(CryptoKit)
    func testStandardToken() throws {
        let otp = try OTP(base32: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")
        let cases = [(59, "287082"), (1111111109, "081804"), (1111111111, "050471"),
                     (1234567890, "005924"), (2000000000, "279037"), (20000000000, "353130")]
        for (seconds, code) in cases {
            let token = try RustCoreBridge.totp(otp, at: Date(timeIntervalSince1970: Double(seconds)))
            XCTAssertEqual(token.code, code)
            XCTAssertEqual(token.remaining, 30 - seconds % 30)
        }
        XCTAssertThrowsError(try otp.code(at: Date(timeIntervalSince1970: -1)))
    }

    func testRFC6238AppendixB() throws {
        // Public interoperability vectors, not user credentials.
        let cases: [(OTP.Algorithm, String, String, String)] = [
            (.sha1, "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", "94287082", "65353130"),
            (.sha256, "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZA", "46119246", "77737706"),
            (.sha512, "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNA", "90693936", "47863826")
        ]
        for (mode, seed, first, last) in cases {
            let otp = try OTP(base32: seed, algorithm: mode, digits: 8)
            XCTAssertEqual(try otp.code(at: Date(timeIntervalSince1970: 59)), first)
            XCTAssertEqual(try otp.code(at: Date(timeIntervalSince1970: 20_000_000_000)), last)
            let short = try OTP(base32: seed, algorithm: mode)
            XCTAssertEqual(try short.code(at: Date(timeIntervalSince1970: 59)), String(first.suffix(6)))
        }
    }
    #endif

    func testOriginPolicy() {
        XCTAssertEqual(VaultOrigin.parse("https://EXAMPLE.ORG:443/a?q=1"), "https://example.org")
        XCTAssertEqual(VaultOrigin.parse("https://example.org:8443/a"), "https://example.org:8443")
        XCTAssertNil(VaultOrigin.parse("http://example.org"))
        XCTAssertNil(VaultOrigin.parse("https://user@example.org"))
        XCTAssertNil(VaultOrigin.parse("https://example.org\\@other.test"))
    }
}
