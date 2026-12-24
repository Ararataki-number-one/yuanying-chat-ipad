import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import PocketBrowserCore
#else
@testable import PocketChatIPad
#endif

final class EnvironmentArchiveTests: XCTestCase {
    private var archive: EnvironmentArchive {
        EnvironmentArchive(name: "个人空间", region: "HK", fingerprint: FingerprintProfile(os: .android, seed: .max),
                           exceptions: ["example.org", "example.com"])
    }

    func testPayloadOnlyCarriesPortableSettings() throws {
        let original = archive
        let json = try original.json()
        XCTAssertEqual(try EnvironmentArchive.parse(json), original)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["schema", "name", "region", "fingerprint", "exceptions"])
        XCTAssertThrowsError(try EnvironmentArchive.parse("{}"))
        XCTAssertThrowsError(try EnvironmentArchive.parse(json.replacingOccurrences(of: "example.org", with: "*.org")))
        XCTAssertThrowsError(try EnvironmentArchive.parse(json.replacingOccurrences(of: "example.org", with: "example.com")))
        XCTAssertThrowsError(try EnvironmentArchive.parse(json.replacingOccurrences(of: "个人空间", with: "  ")))
        XCTAssertThrowsError(try EnvironmentArchive.parse(json.replacingOccurrences(of: EnvironmentArchive.identifier, with: "v1")))
        var invalid = original.fingerprint
        invalid.width = -1
        XCTAssertThrowsError(try EnvironmentArchive(name: "A", region: "", fingerprint: invalid, exceptions: []).json())
    }

    #if canImport(CryptoKit)
    // Produced by the generated Android Kotlin/JNA binding on a desktop JVM,
    // using scripts/fixtures/environment-v2.json and the synthetic password below.
    private let kotlinFixture = "PCENV.v2.bDDQ3qXjKA2MdM0cWjLgDA.pZp2q5zLk-VHqUhx.Zhw1zQ6UaKRI2kN3X8sFE0uFO3Rl2ddU_F77J4R0blpPr69dkAE5VXgWnXfjdqcnBmKcEB-R8ndZwLodQSfp9UBkUuHOEBVzdsSUmCGtm2cZXnAX8H_O8UaTBVBOc7vrMSlgivMpPK1h-IX5AAtBXrNW7Hrra5atW6-1tayJ-5S69986zjfi5XGsUEw4S8j9V5Fsx9ztog00xDE6heYYSw5KM_Tt2fKR5KMC2m8e9bnVrlw5_1qIRwBX4O4mKcw4mfGN8qKJRlx-eSo9xC1LJCRridB-Tc3bLqbDEtZAaLETvVpbz8wwv3svvS98t9qIRIUQO3VC5s9ndWpiDnM_mCd9kIfKQ1Yj7flBJIz_Y5YJ97Ow9lJ8xsujlCK2kZDazBfPmcIKRFC1avR1iBmhQecyKP4w34yAkfDYYPE6D_lGXw1MCjXFt0FCryqrqWVhTCjhKvUfjKJMmP6LTb9efj9CqRfTViA0WdEWFqIgyPyJFsIIZIuagf54PIS_eBjPFLoGjEtkk8HtxVB1_k-ROKkourbLt3h2kTNxWn3C6p0v5VbqXCA75SjLHaBytT-ACxT5N35aY21fbR-jG3nD0kX2Ke-uHY_XSoYAUxWt3pUjD83bzNuxUpgyDpA6rrEbh9gVotOuPDzm2Ho7N_0BUIvdLxM-vVCspnb6N6Wdgo4nFGSWUcAwP80FDi9ndh0w_o3g8_oEfxZR2jojv0WesRCr14k7U7oox0emcCyOQpEpO1rAizU5pS0D3JMX-kSbw33snzS0WSWImC-enYK8gokDpcuadvfHJpgKRe6JU6OBWweVCgi_2R9asOUeaxooj3cKaFkH6T1WSI1_TirKapFnZ3Elf3etz75qDQexiLl22PN7-Qc1b9N9dQHTqEsOMCvC-jWae6spwMWx-hLkarTWk5jVDsO-uGKilqGcBWdvJxXG50lP7Z_B4MZHdluJj0YU7b_7aE47ZdpfhjIuSZS50a3chhv7nY6XzMzSlBlTlpoje0Jxm--KqBWBYplt0bBxIrNb-lz9"

    func testKotlinFixtureAndBothDecoders() throws {
        let decoded = try EnvironmentArchive.decrypt(Data(kotlinFixture.utf8), passphrase: "demo-短语")
        XCTAssertEqual(decoded.name, "跨端示例")
        XCTAssertEqual(decoded.fingerprint.seed, 42)
        XCTAssertEqual(decoded.fingerprint.os, .android)
        XCTAssertEqual(decoded.exceptions, ["example.org"])
        let swift = try SwiftEnvelope.open(kotlinFixture, passphrase: "demo-短语")
        XCTAssertEqual(try EnvironmentArchive.parse(swift), decoded)
        let swiftFile = try SwiftEnvelope.seal(swift, passphrase: " 口令 ")
        XCTAssertEqual(try RustCoreBridge.openEnvironment(swiftFile, passphrase: " 口令 "), swift)
    }

    func testEncryptionAndFailurePaths() throws {
        let original = archive
        let password = " 口令 "
        let bytes = try original.encrypted(passphrase: password)
        XCTAssertTrue(bytes.starts(with: "PCENV.v2.".utf8))
        XCTAssertEqual(try EnvironmentArchive.decrypt(bytes, passphrase: password), original)
        XCTAssertEqual(try SwiftEnvelope.open(String(decoding: bytes, as: UTF8.self), passphrase: password), try original.json())
        XCTAssertNotEqual(try original.encrypted(passphrase: password), bytes)
        XCTAssertThrowsError(try EnvironmentArchive.decrypt(bytes, passphrase: "口令"))
        XCTAssertThrowsError(try original.encrypted(passphrase: ""))
        XCTAssertThrowsError(try RustCoreBridge.sealEnvironment("[]", passphrase: password))
        var altered = bytes
        altered[49] = altered[49] == 65 ? 66 : 65
        XCTAssertThrowsError(try EnvironmentArchive.decrypt(altered, passphrase: password))
        for invalid in ["{}", "PCENV.v1.a.b.c", "PCENV.v2...", kotlinFixture + "=", kotlinFixture + "."] {
            XCTAssertThrowsError(try EnvironmentArchive.decrypt(Data(invalid.utf8), passphrase: "demo-短语"))
        }
        XCTAssertThrowsError(try EnvironmentArchive.decrypt(Data(count: EnvironmentArchive.maxSealed + 1), passphrase: password))
    }
    #endif
}
