import CryptoKit
import Foundation
import Network
import WebKit

struct ExitReading: Sendable {
    let countryCode: String
    let region: String
    let milliseconds: Int

    var diagnosticSummary: String {
        RustCoreBridge.sanitizeDiagnosticText(raw: "出口 · \(region) · \(milliseconds) ms")
    }
}

private struct ProxyLogin: Codable {
    let endpoint: ProxyRoute
    let username: String
    let password: String
}

@MainActor
enum NetworkBridge {
    static func apply(_ route: ProxyRoute, to store: WKWebsiteDataStore) throws {
        store.proxyConfigurations = try configurations(for: route)
    }

    private static func configurations(for route: ProxyRoute) throws -> [ProxyConfiguration] {
        guard !route.isSystem else { return [] }
        let verified = try ProxyRoute.endpoint(route.kind, route.host, String(route.port))
        guard let port = NWEndpoint.Port(rawValue: route.port) else { throw NetworkIssue.endpoint }
        let host = NWEndpoint.Host(verified.host)
        if verified.host.contains(":"), IPv6Address(verified.host) == nil { throw NetworkIssue.endpoint }
        let endpoint = NWEndpoint.hostPort(host: host, port: port)
        var proxy: ProxyConfiguration
        switch route.kind {
        case .http: proxy = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        case .https: proxy = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: NWProtocolTLS.Options())
        case .socks5: proxy = ProxyConfiguration(socksv5Proxy: endpoint)
        case .system: return []
        }
        proxy.allowFailover = false
        if let id = route.credentialID {
            guard let data = try KeyVault.read("proxy.\(id)"),
                  let login = try? JSONDecoder().decode(ProxyLogin.self, from: data),
                  login.endpoint == verified else { throw NetworkIssue.credentials }
            proxy.applyCredential(username: login.username, password: login.password)
        }
        return [proxy]
    }

    /// Rotate via a fresh item so a failed profile save never strands the active route.
    static func install(_ endpoint: ProxyRoute, username: String, password: String, in workspace: Workspace) throws {
        var route = endpoint
        route.credentialID = nil
        let previous = workspace.current.route
        if !route.isSystem && (!username.isEmpty || !password.isEmpty) {
            guard !username.isEmpty, !password.isEmpty,
                  !username.contains("\0"), !password.contains("\0"),
                  username.utf8.count <= 255, password.utf8.count <= 255 else { throw NetworkIssue.credentials }
            let login = ProxyLogin(endpoint: route, username: username, password: password)
            let id = UUID()
            try KeyVault.write(try JSONEncoder().encode(login), for: "proxy.\(id)")
            route.credentialID = id
        }
        do {
            _ = try configurations(for: route)
            try workspace.setRoute(route)
        } catch {
            try? forgetLogin(route)
            throw error
        }
        try forgetLogin(previous)
    }

    private static func forgetLogin(_ route: ProxyRoute) throws {
        if let id = route.credentialID { try KeyVault.write(nil, for: "proxy.\(id)") }
    }

    static func eraseSecrets(for route: ProxyRoute, environment: UUID) throws {
        try forgetLogin(route)
        try NetworkLibrary.clear(environment)
    }

    static func measure(_ route: ProxyRoute) async throws -> ExitReading {
        guard let url = URL(string: "https://www.cloudflare.com/cdn-cgi/trace") else { throw NetworkIssue.trace }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = try configurations(for: route)
        let clock = ContinuousClock()
        let start = clock.now
        let data = try await NetworkTransfer.fetch(url, configuration: configuration, limit: 64 * 1024)
        let elapsed = start.duration(to: clock.now).components
        let ms = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: { $0.isNewline })
        guard let address = lines.first(where: { $0.hasPrefix("ip=") }),
              let location = lines.first(where: { $0.hasPrefix("loc=") }) else { throw NetworkIssue.trace }
        let ip = String(address.dropFirst(3))
        let code = String(location.dropFirst(4))
        guard IPv4Address(ip) != nil || IPv6Address(ip) != nil,
              code.utf8.count == 2, code.utf8.allSatisfy({ (65...90).contains($0) }) else {
            throw NetworkIssue.trace
        }
        // Validate the trace, then discard the address. The country is measured independently
        // from the subscription tag, which is only a hint from the node's name and host.
        let locationHint = RustCoreBridge.classifyNodeRegion(name: code, host: "")
        let region = locationHint.code == "UN" ? (Locale(identifier: "zh_CN").localizedString(forRegionCode: code) ?? code) : locationHint.label
        return ExitReading(countryCode: code, region: region, milliseconds: ms)
    }
}

private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let from = response.url, let to = request.url, SubscriptionLink.permitsRedirect(from: from, to: to) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

enum NetworkTransfer {
    static func subscription(_ url: URL) async throws -> [ProxyNode] {
        guard SubscriptionLink.valid(url) else { throw NetworkIssue.address }
        #if canImport(PocketCoreFFI)
        let data = try await RustCoreBridge.downloadSubscription(url)
        #else
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = ["User-Agent": "Clash.Meta/PocketChat"]
        let data = try await fetch(url, configuration: config, limit: SubscriptionLink.byteLimit)
        #endif
        return try ProxyYAML.parse(data)
    }

    static func fetch(_ url: URL, configuration: URLSessionConfiguration, limit: Int) async throws -> Data {
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 45
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: RedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(from: url)
            guard let http = response as? HTTPURLResponse else { throw NetworkIssue.transport }
            guard !(300...399).contains(http.statusCode) else { throw NetworkIssue.redirect }
            guard (200...299).contains(http.statusCode) else { throw NetworkIssue.response(http.statusCode) }
            guard response.expectedContentLength <= Int64(limit) else { throw NetworkIssue.size }
            var buffer = Data()
            for try await byte in bytes {
                guard buffer.count < limit else { throw NetworkIssue.size }
                if buffer.count.isMultiple(of: 16384) { try Task.checkCancellation() }
                buffer.append(byte)
            }
            try Task.checkCancellation()
            return buffer
        } catch let issue as NetworkIssue { throw issue }
        catch {
            // URL errors can contain tokens. Never forward their description.
            try Task.checkCancellation()
            throw NetworkIssue.transport
        }
    }
}

/// Large lists stay in a protected encrypted file. Only a per-environment key
/// and the active endpoint's credentials occupy individual keychain items.
enum NetworkLibrary {
    private static func file(_ id: UUID) throws -> URL {
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
        return directory.appendingPathComponent("Nodes-\(id).bin")
    }

    static func load(_ id: UUID) throws -> [ProxyNode] {
        let url = try file(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let key = try KeyVault.read("nodes.\(id)"), key.count == 32 else { throw NetworkIssue.library }
        do {
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
            let data = try AES.GCM.open(box, using: SymmetricKey(data: key))
            return try JSONDecoder().decode([ProxyNode].self, from: data)
        } catch { throw NetworkIssue.library }
    }

    static func save(_ nodes: [ProxyNode], for id: UUID) throws {
        let key: SymmetricKey
        if let data = try KeyVault.read("nodes.\(id)") {
            guard data.count == 32 else { throw NetworkIssue.library }
            key = SymmetricKey(data: data)
        } else {
            key = SymmetricKey(size: .bits256)
            try KeyVault.write(key.withUnsafeBytes { Data($0) }, for: "nodes.\(id)")
        }
        let encoded = try JSONEncoder().encode(nodes)
        guard let sealed = try AES.GCM.seal(encoded, using: key).combined else { throw NetworkIssue.library }
        try sealed.write(to: file(id), options: [.atomic, .completeFileProtection])
    }

    static func clear(_ id: UUID) throws {
        let url = try file(id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try KeyVault.write(nil, for: "nodes.\(id)")
    }
}
