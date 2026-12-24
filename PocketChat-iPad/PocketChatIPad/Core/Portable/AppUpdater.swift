import Foundation

enum AppUpdater {
    static let sourceURL = URL(string: "https://raw.githubusercontent.com/Ararataki-number-one/yuanying-chat-ipad/main/apps.json")!
    static let releasesURL = URL(string: "https://github.com/Ararataki-number-one/yuanying-chat-ipad/releases/latest")!
    private static let bundleID = "app.pocketchat.PocketChatIPad"
    private static let trustedHosts = ["github.com", "objects.githubusercontent.com", "raw.githubusercontent.com"]

    enum Failure: LocalizedError {
        case network, invalidSource, wrongApp, untrustedDownload

        var errorDescription: String? {
            switch self {
            case .network: "无法连接更新源，请检查网络后重试。"
            case .invalidSource: "更新源中的版本信息无效，请稍后重试。"
            case .wrongApp: "更新源中未找到 PocketChat iPad。"
            case .untrustedDownload: "下载链接不受信任，已停止更新。"
            }
        }
    }

    struct Release: Codable, Equatable, Sendable {
        let version: String
        let buildVersion: String?
        let date: String
        let localizedDescription: String
        let downloadURL: URL
        let size: Int64
        let sha256: String?
        let minOSVersion: String?

        private enum LegacyKeys: String, CodingKey { case versionDate, versionDescription }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            version = try fields.decode(String.self, forKey: .version)
            if let number = try? fields.decode(UInt.self, forKey: .buildVersion) {
                buildVersion = String(number)
            } else {
                buildVersion = try fields.decodeIfPresent(String.self, forKey: .buildVersion)
            }
            date = try fields.decodeIfPresent(String.self, forKey: .date)
                ?? legacy.decodeIfPresent(String.self, forKey: .versionDate) ?? ""
            // On the legacy app object, localizedDescription describes the app itself.
            localizedDescription = try legacy.decodeIfPresent(String.self, forKey: .versionDescription)
                ?? fields.decodeIfPresent(String.self, forKey: .localizedDescription) ?? ""
            downloadURL = try fields.decode(URL.self, forKey: .downloadURL)
            size = try fields.decode(Int64.self, forKey: .size)
            sha256 = try fields.decodeIfPresent(String.self, forKey: .sha256)
            minOSVersion = try fields.decodeIfPresent(String.self, forKey: .minOSVersion)
        }

        func validated() throws -> Self {
            guard downloadURL.scheme?.lowercased() == "https",
                  let host = downloadURL.host?.lowercased(), trustedHosts.contains(host),
                  downloadURL.user == nil, downloadURL.password == nil else { throw Failure.untrustedDownload }
            guard size > 0, components(version) != nil, components(buildVersion ?? "0", minimum: 1) != nil
            else { throw Failure.invalidSource }
            if let sha256, sha256.utf8.count != 64 || !sha256.allSatisfy(\.isHexDigit) { throw Failure.invalidSource }
            return self
        }
    }

    private struct Source: Decodable {
        let apps: [Entry]

        struct Entry: Decodable {
            let latest: Release?
            private enum Keys: String, CodingKey { case bundleIdentifier, versions }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Keys.self)
                guard try fields.decode(String.self, forKey: .bundleIdentifier) == bundleID else {
                    latest = nil
                    return
                }
                // A malformed newest release must never silently fall back to a legacy URL.
                if fields.contains(.versions) {
                    var versions = try fields.nestedUnkeyedContainer(forKey: .versions)
                    if !versions.isAtEnd {
                        latest = try versions.decode(Release.self)
                        return
                    }
                }
                latest = try Release(from: decoder)
            }
        }
    }

    static func parse(_ data: Data) throws -> Release {
        guard let source = try? JSONDecoder().decode(Source.self, from: data) else { throw Failure.invalidSource }
        guard let release = source.apps.compactMap(\.latest).first else { throw Failure.wrongApp }
        return try release.validated()
    }

    static func fetchLatest() async throws -> Release {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(from: sourceURL),
              let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == sourceURL
        else { throw Failure.network }
        return try parse(data)
    }

    // The original app used "1.0". Pad missing components before comparing numerically.
    private static func components(_ text: String, minimum: Int = 2) -> [UInt]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (minimum...3).contains(parts.count) else { return nil }
        var result = [UInt](repeating: 0, count: 3)
        for (index, part) in parts.enumerated() {
            guard part.allSatisfy({ $0.isASCII && $0.isNumber }), let value = UInt(part) else { return nil }
            result[index] = value
        }
        return result
    }

    static func isNewer(remoteVersion: String, remoteBuild: String?, currentVersion: String, currentBuild: String) -> Bool {
        guard let remote = components(remoteVersion), let current = components(currentVersion),
              let remoteNumber = components(remoteBuild ?? "0", minimum: 1),
              let localNumber = components(currentBuild, minimum: 1) else { return false }
        if remote != current { return current.lexicographicallyPrecedes(remote) }
        return localNumber.lexicographicallyPrecedes(remoteNumber)
    }

    private static func deepLink(_ action: String, url: URL) -> URL {
        // Encode the complete nested URL, including any existing percent escapes and '+'.
        let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encoded = url.absoluteString.addingPercentEncoding(withAllowedCharacters: unreserved)!
        return URL(string: "\(action)?url=\(encoded)")!
    }

    static func sidestoreInstallURL(ipaURL: URL) -> URL { deepLink("sidestore://install", url: ipaURL) }
    static func sidestoreAddSourceURL(sourceURL: URL) -> URL { deepLink("sidestore://source", url: sourceURL) }
    static func altstoreAddSourceURL(sourceURL: URL) -> URL { deepLink("altstore://source", url: sourceURL) }
}
