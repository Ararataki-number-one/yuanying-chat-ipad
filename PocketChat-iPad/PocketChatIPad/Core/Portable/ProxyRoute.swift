import Foundation

enum ProxyKind: String, Codable, CaseIterable, Sendable {
    case system = "系统", http = "HTTP", https = "HTTPS", socks5 = "SOCKS5"
}

/// Only this reference travels with the profile. Passwords and subscription URLs never do.
struct ProxyRoute: Codable, Equatable, Sendable {
    var kind: ProxyKind = .system
    var host = ""
    var port: UInt16 = 0
    var credentialID: UUID?

    var isSystem: Bool { kind == .system }
    var summary: String {
        guard !isSystem else { return "系统网络 / VPN" }
        let display = host.contains(":") ? "[\(host)]" : host
        return "\(kind.rawValue) · \(display):\(port)"
    }

    /// Keep endpoint details in the editor and out of diagnostics, including DNS names.
    var diagnosticSummary: String {
        guard !isSystem else { return RustCoreBridge.sanitizeDiagnosticText(raw: summary) }
        let region = RustCoreBridge.classifyNodeRegion(name: "", host: host)
        let hint = region.code == "UN" ? "独立代理" : "节点 · \(region.label)"
        return RustCoreBridge.sanitizeDiagnosticText(raw: "\(kind.rawValue) · \(hint)")
    }

    static func endpoint(_ kind: ProxyKind, _ server: String, _ port: String) throws -> ProxyRoute {
        if kind == .system { return ProxyRoute() }
        var host = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        let allowed = CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-.:_")
        guard !host.isEmpty, host.utf8.count <= 253,
              host.rangeOfCharacter(from: allowed.inverted) == nil,
              let number = UInt16(port), number > 0 else { throw NetworkIssue.endpoint }
        if host.contains(":") {
            guard host.filter({ $0 == ":" }).count >= 2,
                  host.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) else {
                throw NetworkIssue.endpoint
            }
        } else {
            let labels = host.split(separator: ".", omittingEmptySubsequences: false)
            guard labels.allSatisfy({ !$0.isEmpty && $0.count <= 63 }) else { throw NetworkIssue.endpoint }
        }
        return ProxyRoute(kind: kind, host: host, port: number)
    }

    static func gateway(_ address: String) throws -> ProxyRoute {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = text.contains("://") ? text : "socks5://" + text
        guard let url = URLComponents(string: input), let host = url.host,
              let scheme = url.scheme?.lowercased(), url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/" else {
            throw NetworkIssue.endpoint
        }
        let kind: ProxyKind
        switch scheme {
        case "http": kind = .http
        case "https": kind = .https
        case "socks5": kind = .socks5
        default: throw NetworkIssue.endpoint
        }
        return try endpoint(kind, host, String(url.port ?? 7890))
    }
}

struct ProxyNode: Codable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let protocolName: String
    let endpoint: ProxyRoute?
    let username: String
    let password: String
    // Optional for libraries imported before 1.1. Store only the hint for gateway-only hosts.
    var regionHint: String?
    var regionLabel: String {
        regionHint ?? RustCoreBridge.classifyNodeRegion(name: name, host: endpoint?.host ?? "").label
    }
}

enum NetworkIssue: LocalizedError {
    case endpoint, credentials, address, redirect, size, yaml, transport, response(Int), trace, library
    case subscription(String)

    var errorDescription: String? {
        switch self {
        case .endpoint: return "请填写主机名或 IP 地址，以及 1 至 65535 的端口。"
        case .credentials: return "代理凭据不可用，请重新填写用户名和密码。"
        case .address: return "请只粘贴一个有效的 HTTP 或 HTTPS 订阅链接，地址中不能含用户名和密码。"
        case .redirect: return "已阻止 HTTPS 降级或不安全的重定向。"
        case .size: return "订阅超过 16 MiB 或结构过于复杂。"
        case .yaml: return "未找到可读的 proxies 列表，请使用 Clash 或 Mihomo 的 YAML 节点订阅。"
        case .transport: return "网络请求失败，请检查网络、代理端口、认证和服务器证书。"
        case .response(let code): return "服务器返回 HTTP \(code)。"
        case .subscription(let message): return message
        case .trace: return "无法解析出口 IP 和地区，请稍后再次测试。"
        case .library: return "无法读取本机加密节点库，可清空后重新导入。"
        }
    }
}

enum SubscriptionLink {
    static let byteLimit = 16 * 1024 * 1024

    static func clean(_ text: String) throws -> URL {
        guard text.utf8.count <= 65536 else { throw NetworkIssue.address }
        let invisible = CharacterSet(charactersIn: "\u{FEFF}\u{2060}\u{200B}\u{200C}\u{200D}\u{200E}\u{200F}")
        let input = text.components(separatedBy: invisible).joined()
        let candidate = try RustCoreBridge.subscriptionURL(in: input)
        guard let url = URL(string: candidate), valid(url) else { throw NetworkIssue.address }
        return url
    }

    static func extractSwift(_ input: String) throws -> String {
        let pattern = #"(?i)https?://[^\s<>"‘’“”【】（）。，；、！？]+"#
        let expression = try NSRegularExpression(pattern: pattern)
        let matches = expression.matches(in: input, range: NSRange(input.startIndex..., in: input))
        guard matches.count == 1, let match = matches.first, let range = Range(match.range, in: input) else {
            throw NetworkIssue.address
        }
        var candidate = String(input[range])
        while let tail = candidate.last, ".,;'\u{60})}".contains(tail) { candidate.removeLast() }
        if candidate.last == "]", !candidate.contains("://[") { candidate.removeLast() }
        return candidate
    }

    static func valid(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.user == nil, url.password == nil, let host = url.host, !host.isEmpty,
              (1...65535).contains(url.port ?? 443) else { return false }
        return true
    }

    static func permitsRedirect(from: URL, to: URL) -> Bool {
        valid(to) && (from.scheme?.lowercased() != "https" || to.scheme?.lowercased() == "https")
    }
}
