import Foundation
#if canImport(PocketCoreFFI)
import PocketCore
#endif

extension RustCoreBridge {
    static func subscriptionURL(in input: String) throws -> String {
        #if canImport(PocketCoreFFI)
        guard let link = PocketCore.extractSingleSubscriptionUrl(raw: input),
              let normalized = try? PocketCore.normalizeSubscriptionUrl(raw: link) else {
            throw NetworkIssue.address
        }
        return normalized
        #else
        return try SubscriptionLink.extractSwift(input)
        #endif
    }

    static func subscriptionName(for url: URL) -> String {
        #if canImport(PocketCoreFFI)
        return PocketCore.defaultSubscriptionName(url: url.absoluteString)
        #else
        if ["yaml", "yml", "conf", "txt"].contains(url.pathExtension.lowercased()) {
            let name = url.deletingPathExtension().lastPathComponent
            if !name.isEmpty { return name }
        }
        return url.host ?? "订阅"
        #endif
    }

    static func parseSubscription(_ data: Data) throws -> [ProxyNode] {
        #if canImport(PocketCoreFFI)
        // Keep the iPad reader's complexity limits. A valid YAML document can
        // still use structures (e.g. aliases) outside its supported subset.
        let rows: [[String: String]]?
        do { rows = try ProxyYAML.readFields(data) }
        catch NetworkIssue.yaml { rows = nil }
        let records: [PocketCore.ProxyNode]
        do { records = try PocketCore.parseClashYaml(yamlBytes: data) }
        catch let error as PocketCore.SubscriptionError { throw networkIssue(error) }
        catch { throw NetworkIssue.yaml }
        guard !records.isEmpty else { throw NetworkIssue.yaml }
        guard records.count <= 10_000 else { throw NetworkIssue.size }

        // UniFFI exposes endpoint identity, not TLS options or credentials.
        // Only attach native options when the same row agrees on all four
        // identity fields. Unrecognized forms remain visible as gateway nodes.
        return records.enumerated().map { index, record in
            if let rows, rows.count == records.count,
               rows[index]["name"] == record.name,
               rows[index]["type"]?.lowercased() == record.proxyType,
               rows[index]["server"] == record.server,
               let port = rows[index]["port"], UInt16(port) == record.port,
               let local = try? ProxyYAML.node(rows[index]),
               (record.iosNativeDirect && !record.requiresMihomoGateway) ||
                   (record.proxyType == "https" && local.endpoint?.kind == .https) {
                return local
            }
            return ProxyNode(id: UUID(), name: record.name, protocolName: record.proxyType.uppercased(),
                             endpoint: nil, username: "", password: "",
                             regionHint: classifyNodeRegion(name: record.name, host: record.server).label)
        }
        #else
        return try ProxyYAML.readFields(data).map(ProxyYAML.node)
        #endif
    }

    #if canImport(PocketCoreFFI)
    /// fetchSubscription is a synchronous FFI function. Keep both the main
    /// actor and Swift's cooperative executor free while Rust waits for I/O.
    static func downloadSubscription(_ url: URL) async throws -> Data {
        try Task.checkCancellation()
        let bytes: Data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let bytes = try PocketCore.fetchSubscription(
                        url: url.absoluteString, timeoutMs: 45_000, maxBytes: UInt64(SubscriptionLink.byteLimit)
                    )
                    continuation.resume(returning: bytes)
                } catch let error as PocketCore.SubscriptionError {
                    continuation.resume(throwing: networkIssue(error))
                } catch {
                    continuation.resume(throwing: NetworkIssue.transport)
                }
            }
        }
        try Task.checkCancellation()
        return bytes
    }

    // Rust's flat errors carry sanitized messages. The generated
    // localizedDescription would also print the Swift enum's debug name.
    private static func networkIssue(_ error: PocketCore.SubscriptionError) -> NetworkIssue {
        switch error {
        case .InvalidUrl: return .address
        case .UnsafeRedirect: return .redirect
        case .TooLarge: return .size
        case .InvalidYaml: return .yaml
        case .InvalidNode(let message): return .subscription(message)
        case .Timeout(let message), .TooManyRedirects(let message), .Forbidden(let message),
             .HttpStatus(let message), .Empty(let message), .Encoding(let message), .Html(let message):
            return .subscription(message)
        default: return .transport
        }
    }
    #endif
}
