import Foundation
#if canImport(PocketCoreFFI)
import PocketCore
#endif

#if POCKET_EXPECT_RUST && !canImport(PocketCoreFFI)
#error("Expected the linked PocketCoreFFI module")
#elseif POCKET_EXPECT_SWIFT && canImport(PocketCoreFFI)
#error("Unexpected PocketCoreFFI module in Swift build")
#endif

/// Compile-time selection. An error from the selected engine never triggers a retry
/// with a different parser or cipher. Network and fingerprint adapters live in extensions.
enum RustCoreBridge {
    #if canImport(PocketCoreFFI)
    static let usesRust = true
    #else
    static let usesRust = false
    #endif
    static let coreVersion: (version: String, modules: [String]) = {
        #if canImport(PocketCoreFFI)
        let core = PocketCore.coreVersion()
        return (core.version, core.modules)
        #else
        return ("Swift Fallback", [])
        #endif
    }()

    static var engineName: String { usesRust ? "Rust Core \(coreVersion.version) (UniFFI)" : "Swift Fallback" }
    static var engineStatus: String {
        guard usesRust else { return engineName }
        return "\(engineName) · \(coreVersion.modules.count) 模块 (SQLite FTS5 / 路由 / Cookie / 保险库)"
    }

    static func contentRules(allowing hosts: [String]) throws -> String {
        #if canImport(PocketCoreFFI)
        return PocketCore.compileWebkitContentRules(whitelistHosts: hosts)
        #else
        return try BrowserPolicy.swiftContentRules(allowing: hosts)
        #endif
    }

    #if canImport(PocketCoreFFI)
    // Transfer planning is optional. WebKit remains responsible for live downloads.
    static func planDownloadRanges(totalBytes: UInt64, chunkBytes: UInt64,
                                   completedRangesJson: String) throws -> [PocketCore.DownloadRange] {
        try PocketCore.planDownloadRanges(totalBytes: totalBytes, chunkBytes: chunkBytes,
                                          completedRangesJson: completedRangesJson)
    }

    static func planZipReuse(baselineZipPath: String, targetManifestEntriesJson: String) throws -> PocketCore.ZipReusePlan {
        try PocketCore.planZipReuse(baselineZipPath: baselineZipPath, targetManifestEntriesJson: targetManifestEntriesJson)
    }

    static func sha256FileHex(path: String) throws -> String {
        try PocketCore.sha256FileHex(path: path)
    }

    // Android uses this matcher for individual requests. iPadOS delegates
    // interception to WebKit and checks matcher parity in the hosted tests.
    static func shouldBlockRequest(requestUrl: String, pageHost: String, whitelistHosts: [String]) -> Bool {
        PocketCore.shouldBlockRequest(requestUrl: requestUrl, pageHost: pageHost, whitelistHosts: whitelistHosts)
    }

    /// Transfer only the fields representable by Netscape TSV. The browser's
    /// regular JSON export retains SameSite and native host-only semantics.
    private struct WireCookie: Codable {
        let domain: String
        let includeSubdomains: Bool
        let path: String
        let secure: Bool
        let expires: UInt64
        let name: String
        let value: String
        let httpOnly: Bool

        init(_ record: CookieRecord) {
            domain = record.domain
            includeSubdomains = !record.hostOnly
            path = record.path
            secure = record.secure
            expires = UInt64(record.expirationDate ?? 0)
            name = record.name
            value = record.value
            httpOnly = record.httpOnly
        }

        func record() throws -> CookieRecord {
            let scope = includeSubdomains && !domain.hasPrefix(".") ? "." + domain : domain
            return try CookieRecord(domain: scope, path: path, name: name, value: value, secure: secure,
                                    httpOnly: httpOnly, expirationDate: expires == 0 ? nil : Double(expires))
        }
    }

    static func readNetscape(_ text: String) throws -> [CookieRecord] {
        guard let json = try? PocketCore.cookiesNetscapeToJson(netscape: text) else { throw CookieIssue.format }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let rows = try decoder.decode([WireCookie].self, from: Data(json.utf8))
        guard rows.count <= 2_000 else { throw CookieIssue.size }
        return try rows.map { try $0.record() }
    }

    static func writeNetscape(_ records: [CookieRecord]) throws -> Data {
        let bytes = try JSONEncoder().encode(records.map(WireCookie.init))
        guard let text = try? PocketCore.cookiesJsonToNetscape(cookiesJson: String(decoding: bytes, as: UTF8.self)) else {
            throw CookieIssue.format
        }
        return Data(text.utf8)
    }
    #endif

    #if canImport(CryptoKit)
    static func totp(_ otp: OTP, at date: Date) throws -> (code: String, remaining: Int) {
        guard [6, 8].contains(otp.digits), (1...3600).contains(otp.period), !otp.key.isEmpty,
              (0...253402300799).contains(date.timeIntervalSince1970) else { throw OTP.Failure.invalid }
        #if canImport(PocketCoreFFI)
        if otp.algorithm == .sha1 && otp.digits == 6 && otp.period == 30 {
            let token = try PocketCore.generateTotp(secretBase32: otp.base32,
                                                    unixSeconds: UInt64(date.timeIntervalSince1970))
            return (token.code, Int(token.remainingSeconds))
        }
        #endif
        // Preserve existing SHA-256/512, eight-digit and non-standard period entries.
        return (try otp.swiftCode(at: date), otp.remaining(at: date))
    }

    static func sealEnvironment(_ json: String, passphrase: String) throws -> String {
        guard !passphrase.isEmpty else { throw EnvironmentIssue.emptyPassphrase }
        guard json.utf8.count <= EnvironmentArchive.maxBytes else { throw EnvironmentIssue.size }
        #if canImport(PocketCoreFFI)
        do { return try PocketCore.sealEnvironmentBundle(bundleJson: json, passphrase: passphrase) }
        catch PocketCore.VaultError.InvalidEnvironment { throw EnvironmentIssue.invalid }
        catch { throw EnvironmentIssue.encryption }
        #else
        return try SwiftEnvelope.seal(json, passphrase: passphrase)
        #endif
    }

    static func openEnvironment(_ text: String, passphrase: String) throws -> String {
        guard !passphrase.isEmpty else { throw EnvironmentIssue.emptyPassphrase }
        guard text.utf8.count <= EnvironmentArchive.maxSealed else { throw EnvironmentIssue.size }
        guard text.hasPrefix("PCENV.v2.") else { throw EnvironmentIssue.envelope }
        #if canImport(PocketCoreFFI)
        do { return try PocketCore.openEnvironmentBundle(sealedText: text, passphrase: passphrase) }
        catch PocketCore.VaultError.Authentication { throw EnvironmentIssue.authentication }
        catch PocketCore.VaultError.InvalidEnvironment { throw EnvironmentIssue.invalid }
        catch { throw EnvironmentIssue.envelope }
        #else
        return try SwiftEnvelope.open(text, passphrase: passphrase)
        #endif
    }
    #endif
}
