import XCTest
#if SWIFT_PACKAGE
@testable import PocketBrowserCore
#else
@testable import PocketChatIPad
#endif

final class FingerprintTests: XCTestCase {
    func testDeterministicGenerationAndLegacyDecoding() throws {
        XCTAssertNoThrow(try FingerprintProfile(seed: 0).validate())
        for os in FingerprintProfile.OS.allCases {
            let generated = FingerprintProfile(os: os, seed: UInt64.max)
            XCTAssertEqual(generated, FingerprintProfile(os: os, seed: UInt64.max))
            let data = try JSONEncoder().encode(generated)
            let decoded = try JSONDecoder().decode(FingerprintProfile.self, from: data)
            XCTAssertEqual(decoded, generated)
            try decoded.validate()
        }
        var legacy = FingerprintProfile(os: .iPad, seed: 123)
        legacy.presetAgent = nil
        let legacyData = try JSONEncoder().encode(legacy)
        let restored = try JSONDecoder().decode(FingerprintProfile.self, from: legacyData)
        XCTAssertEqual(restored.userAgent, FingerprintProfile.OS.iPad.agent)
        XCTAssertEqual(restored.seed, 123)
    }

    #if canImport(PocketCoreFFI)
    func testRustInjectionAndSelfCheck() throws {
        var profile = FingerprintProfile(os: .android, seed: UInt64.max)
        profile.rtc = .relay
        profile.customAgent = "Agent </script>"
        profile.audio = false
        let script = try RustCoreBridge.injection(for: profile)
        XCTAssertFalse(script.contains("</script>"))
        XCTAssertFalse(script.contains("__POCKET_PROFILE__"))
        XCTAssertEqual(try RustCoreBridge.injection(for: profile), script)
        let observation: [String: Any] = [
            "userAgent": profile.userAgent, "platform": profile.platform, "hardwareConcurrency": profile.cpu,
            "deviceMemory": profile.memory, "screenWidth": profile.width, "screenHeight": profile.height,
            "devicePixelRatio": profile.dpr, "languages": profile.languages, "timeZone": profile.timeZone,
            "webglVendor": profile.vendor, "webglRenderer": profile.renderer, "webrtcMode": "relay_only",
            "doNotTrack": "1", "canvasNoise": true, "webglNoise": true,
            "audioNoise": false, "clientRectsNoise": true
        ]
        let data = try JSONSerialization.data(withJSONObject: observation)
        let rows = try RustCoreBridge.evaluate(String(decoding: data, as: UTF8.self), for: profile)
        XCTAssertEqual(rows.count, 17)
        XCTAssertTrue(rows.allSatisfy { $0.status == "pass" })
        let partial = try RustCoreBridge.evaluate("{\"platform\":\"unexpected\"}", for: profile)
        XCTAssertEqual(partial.filter { $0.status == "warn" }.count, 16)
        XCTAssertEqual(partial.filter { $0.status == "fail" }.map(\.field), ["platform"])
        profile.width = -1
        XCTAssertThrowsError(try RustCoreBridge.injection(for: profile))
    }
    #endif

    func testPresetsRoundTripAndSeedPersistence() throws {
        var profile = FingerprintProfile()
        let seed = profile.seed
        for os in FingerprintProfile.OS.allCases {
            profile.customAgent = "Custom"
            profile.applyPreset(os)
            XCTAssertEqual(profile.os, os)
            XCTAssertTrue(profile.userAgent.hasPrefix("Mozilla/"))
            XCTAssertEqual(profile.seed, seed)
            try profile.validate()
            let data = try JSONEncoder().encode(profile)
            XCTAssertEqual(try JSONDecoder().decode(FingerprintProfile.self, from: data), profile)
        }
        profile.renewSeed()
        XCTAssertNotEqual(profile.seed, seed)
        XCTAssertNotEqual(profile.seed, 0)
    }

    func testConfigurationCoverage() {
        var profile = FingerprintProfile()
        XCTAssertEqual(profile.coverage, 100)
        profile.audio = false
        profile.fonts = false
        profile.rtc = .relay
        XCTAssertEqual(profile.coverage, 75)
    }

    func testInvalidHeaderAndLocale() {
        var profile = FingerprintProfile()
        profile.customAgent = "Agent\r\nX-Test: injected"
        XCTAssertThrowsError(try profile.validate())
        profile.customAgent = "Browser/1.0"
        XCTAssertEqual(profile.userAgent, "Browser/1.0")
        profile.languages = []
        XCTAssertThrowsError(try profile.validate())
        profile.languages = ["zh-Hans-CN", "en-US"]
        XCTAssertNoThrow(try profile.validate())
        profile.timeZone = "Unknown/Zone"
        XCTAssertThrowsError(try profile.validate())
    }

    func testInvalidDimensions() {
        var profile = FingerprintProfile()
        profile.dpr = .nan
        XCTAssertThrowsError(try profile.validate())
        profile.dpr = 1.5
        profile.width = 0
        XCTAssertThrowsError(try profile.validate())
    }
}
