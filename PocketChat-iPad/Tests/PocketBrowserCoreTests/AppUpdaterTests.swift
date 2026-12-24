import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import PocketBrowserCore
#else
@testable import PocketChatIPad
#endif

final class AppUpdaterTests: XCTestCase {
    func testVersionAndBuildOrdering() {
        func newer(_ version: String, _ build: String?, than current: String, _ local: String) -> Bool {
            AppUpdater.isNewer(remoteVersion: version, remoteBuild: build, currentVersion: current, currentBuild: local)
        }
        XCTAssertTrue(newer("1.0.1", "2", than: "1.0.0", "1"))
        XCTAssertTrue(newer("1.1.0", "3", than: "1.0.9", "2"))
        XCTAssertTrue(newer("2.0.0", nil, than: "1.10.9", "10"))
        XCTAssertTrue(newer("1.0.10", "1", than: "1.0.9", "9"))
        XCTAssertTrue(newer("1.0.1", "2", than: "1.0.1", "1"))
        XCTAssertTrue(newer("1.0.1", "10", than: "1.0.1", "9"))
        XCTAssertFalse(newer("1.0.0", "1", than: "1.0", "1"))
        XCTAssertFalse(newer("1.0.1", "2", than: "1.0.1", "2"))
        XCTAssertFalse(newer("1.0.1", nil, than: "1.0.1", "1"))
        XCTAssertFalse(newer("1.0.0", "9", than: "1.0.1", "1"))
        for invalid in ["", "latest", "2..1", "2.0.", "2.-1.0", "2.0.1x", "2.0.0.1000"] {
            XCTAssertFalse(newer(invalid, "2", than: "1.0.0", "1"))
            XCTAssertFalse(newer("2.0.0", "2", than: invalid, "1"))
        }
        XCTAssertFalse(newer("1.0.1", "invalid", than: "1.0.1", "1"))
    }

    private var legacy: [String: Any] {
        [
            "bundleIdentifier": "app.pocketchat.PocketChatIPad", "version": "1.0.0",
            "versionDate": "2026-12-24T00:00:00Z", "versionDescription": "首个版本",
            "localizedDescription": "应用介绍", "size": 3318654,
            "downloadURL": "https://github.com/Ararataki-number-one/yuanying-chat-ipad/releases/download/v1.0.0-ipad/PocketChat-iPad-1.0.0-arm64.ipa"
        ]
    }

    private func parse(_ app: [String: Any]) throws -> AppUpdater.Release {
        try AppUpdater.parse(JSONSerialization.data(withJSONObject: ["apps": [app]]))
    }

    func testFirstVersionTakesPriorityAndCanBeCached() throws {
        let latest: [String: Any] = [
            "version": "1.0.1", "buildVersion": 2, "date": "2026-12-24T01:00:00Z",
            "localizedDescription": "新增更新检查", "size": 4000000, "minOSVersion": "17.0",
            "downloadURL": "https://objects.githubusercontent.com/PocketChat.ipa",
            "sha256": String(repeating: "b", count: 64)
        ]
        var app = legacy
        app["versions"] = [latest, legacy]
        let release = try parse(app)
        XCTAssertEqual(release.version, "1.0.1")
        XCTAssertEqual(release.buildVersion, "2")
        XCTAssertEqual(release.date, "2026-12-24T01:00:00Z")
        XCTAssertEqual(release.localizedDescription, "新增更新检查")
        XCTAssertEqual(release.size, 4000000)
        XCTAssertEqual(release.minOSVersion, "17.0")
        XCTAssertEqual(release.downloadURL.host, "objects.githubusercontent.com")
        XCTAssertEqual(release.sha256, String(repeating: "b", count: 64))
        let cached = try JSONEncoder().encode(release)
        XCTAssertEqual(try JSONDecoder().decode(AppUpdater.Release.self, from: cached).validated(), release)
    }

    func testLegacyFallbackWithMissingOptionalFields() throws {
        let release = try parse(legacy)
        XCTAssertEqual(release.version, "1.0.0")
        XCTAssertEqual(release.date, "2026-12-24T00:00:00Z")
        XCTAssertEqual(release.localizedDescription, "首个版本")
        XCTAssertEqual(release.size, 3318654)
        XCTAssertNil(release.buildVersion)
        XCTAssertNil(release.sha256)
        var app = legacy
        app["versions"] = []
        XCTAssertEqual(try parse(app), release)
    }

    #if SWIFT_PACKAGE
    func testRepositorySourceMatchesItsLegacyMirror() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let data = try Data(contentsOf: folder.appendingPathComponent("../../../apps.json").standardizedFileURL)
        let current = try AppUpdater.parse(data)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["sourceURL"] as? String, AppUpdater.sourceURL.absoluteString)
        var app = try XCTUnwrap((root["apps"] as? [[String: Any]])?.first)
        let versions = try XCTUnwrap(app.removeValue(forKey: "versions") as? [[String: Any]])
        XCTAssertFalse(versions.isEmpty)
        XCTAssertEqual(try parse(app), current)
    }
    #endif

    func testInvalidSourcesAndUntrustedDownloadsAreRejected() {
        var app = legacy
        app["bundleIdentifier"] = "app.other"
        XCTAssertThrowsError(try parse(app))
        for size in [0, -1] {
            app = legacy
            app["size"] = size
            XCTAssertThrowsError(try parse(app))
        }
        for url in ["http://github.com/app.ipa", "https://example.org/app.ipa", "https://github.com.example.org/app.ipa"] {
            var bad = legacy
            bad["downloadURL"] = url
            XCTAssertThrowsError(try parse(bad))
            app = legacy
            app["versions"] = [bad, legacy]
            XCTAssertThrowsError(try parse(app))
        }
    }

    func testDeepLinksEscapeTheEntireNestedURL() throws {
        let source = "https%3A%2F%2Fraw.githubusercontent.com%2FArarataki-number-one%2Fyuanying-chat-ipad%2Fmain%2Fapps.json"
        XCTAssertEqual(AppUpdater.sidestoreAddSourceURL(sourceURL: AppUpdater.sourceURL).absoluteString,
                       "sidestore://source?url=" + source)
        XCTAssertEqual(AppUpdater.altstoreAddSourceURL(sourceURL: AppUpdater.sourceURL).absoluteString,
                       "altstore://source?url=" + source)
        let ipa = try XCTUnwrap(URL(string: "https://github.com/app%20file.ipa?a=1+2&b=3#item"))
        let install = AppUpdater.sidestoreInstallURL(ipaURL: ipa)
        XCTAssertEqual(install.absoluteString,
                       "sidestore://install?url=https%3A%2F%2Fgithub.com%2Fapp%2520file.ipa%3Fa%3D1%2B2%26b%3D3%23item")
        XCTAssertEqual(URLComponents(url: install, resolvingAgainstBaseURL: false)?.queryItems?.first?.value,
                       ipa.absoluteString)
    }
}
