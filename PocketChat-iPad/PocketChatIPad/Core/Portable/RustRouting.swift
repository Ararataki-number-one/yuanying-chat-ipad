import Foundation
#if canImport(PocketCoreFFI)
import PocketCore
#endif

extension RustCoreBridge {
    /// Pass only the inputs used for scoring. Never serialize an entire proxy with its credentials.
    struct ProxyCandidate: Encodable, Sendable {
        var id = ""
        var name = ""
        var host = ""
        var region: String?
        var proxyType = ""
        var verified = false
        var reachable: Bool?
        var ewmaMs: Double?
        var rttMs: Double?
        var failureStreak: UInt32 = 0
        var congested = false
        var cooldownMs: UInt64 = 0
    }

    #if canImport(PocketCoreFFI)
    typealias NodeRegion = PocketCore.NodeRegion
    typealias RankedProxy = PocketCore.RankedProxy
    typealias DnsLeakVerdict = PocketCore.DnsLeakVerdict

    static func classifyNodeRegion(name: String, host: String) -> NodeRegion {
        PocketCore.classifyNodeRegion(name: name, host: host)
    }

    static func rankProxyCandidates(_ candidates: [ProxyCandidate], preferredRegion: String? = nil) throws -> [RankedProxy] {
        let data = try JSONEncoder().encode(candidates)
        return try PocketCore.rankProxyCandidates(candidatesJson: String(decoding: data, as: UTF8.self),
                                                  preferredRegionOpt: preferredRegion)
    }

    static func evaluateDnsLeakRisk(dnsServers: [String], proxyActive: Bool, dohEnabled: Bool,
                                    observedExitCountry: String? = nil, dnsResolverCountry: String? = nil) -> DnsLeakVerdict {
        PocketCore.evaluateDnsLeakRisk(dnsServers: dnsServers, proxyActive: proxyActive, dohEnabled: dohEnabled,
                                       observedExitCountry: observedExitCountry, dnsResolverCountry: dnsResolverCountry)
    }

    static func sanitizeDiagnosticText(raw: String) -> String {
        PocketCore.sanitizeDiagnosticText(raw: raw)
    }
    #else
    struct NodeRegion: Sendable {
        let code, label: String
    }

    struct RankedProxy: Sendable {
        let index: UInt32
        let id, name, region, `protocol`: String
        let score: Int32
        let reasons: [String]
    }

    struct DnsLeakVerdict: Sendable {
        let verdict, explanation: String
    }

    // The order and ASCII word boundaries match routing.rs (e.g. 中国香港 and US02).
    private static let regions: [(code: String, label: String, flag: String, hints: [String])] = [
        ("JP", "日本", "🇯🇵", ["JAPAN", "TOKYO", "OSAKA", "东京", "東京", "大阪"]),
        ("US", "美国", "🇺🇸", ["USA", "UNITED STATES", "LOS ANGELES", "NEW YORK", "美國", "洛杉矶", "纽约"]),
        ("SG", "新加坡", "🇸🇬", ["SINGAPORE", "狮城", "獅城"]),
        ("HK", "香港", "🇭🇰", ["HONG KONG", "HONGKONG"]),
        ("TW", "台湾", "🇹🇼", ["TAIWAN", "TAIPEI", "台灣", "臺灣", "台北", "臺北"]),
        ("KR", "韩国", "🇰🇷", ["KOREA", "SEOUL", "韓國", "首尔", "首爾", "서울"]),
        ("GB", "英国", "🇬🇧", ["UK", "UNITED KINGDOM", "BRITAIN", "LONDON", "英國", "伦敦", "倫敦"]),
        ("DE", "德国", "🇩🇪", ["GERMANY", "FRANKFURT", "德國", "法兰克福"]),
        ("NL", "荷兰", "🇳🇱", ["NETHERLANDS", "AMSTERDAM", "荷蘭", "阿姆斯特丹"]),
        ("FR", "法国", "🇫🇷", ["FRANCE", "PARIS", "法國", "巴黎"]),
        ("CA", "加拿大", "🇨🇦", ["CANADA", "TORONTO", "VANCOUVER", "多伦多", "温哥华"]),
        ("AU", "澳大利亚", "🇦🇺", ["AUSTRALIA", "SYDNEY", "澳大利亞", "澳洲", "悉尼"]),
        ("CN", "中国", "🇨🇳", ["CHINA", "BEIJING", "SHANGHAI", "中國", "北京", "上海"])
    ]

    private static func regionHint(_ value: String) -> NodeRegion? {
        guard !value.isEmpty else { return nil }
        if let flag = regions.first(where: { value.contains($0.flag) }) {
            return NodeRegion(code: flag.code, label: flag.label)
        }
        let upper = value.uppercased()
        let words = Set(upper.split(whereSeparator: { !$0.isASCII || !$0.isLetter }))
        func matches(_ hint: String) -> Bool {
            guard hint.first?.isASCII == true else { return value.contains(hint) }
            guard hint.contains(" ") else { return words.contains(hint[...]) }
            guard upper.contains(hint) else { return false }
            return upper.range(of: "(?<![A-Z])" + hint + "(?![A-Z])", options: .regularExpression) != nil
        }
        for region in regions where value.contains(region.label) || matches(region.code) || region.hints.contains(where: matches) {
            return NodeRegion(code: region.code, label: region.label)
        }
        return nil
    }

    static func classifyNodeRegion(name: String, host: String) -> NodeRegion {
        regionHint(name) ?? regionHint(host) ?? NodeRegion(code: "UN", label: "未知")
    }

    private enum RoutingIssue: Error { case invalidCandidate }

    static func rankProxyCandidates(_ candidates: [ProxyCandidate], preferredRegion: String? = nil) throws -> [RankedProxy] {
        let preferred = preferredRegion.flatMap(regionHint)?.code
        let protocols: [String: Int32] = ["hysteria2": 60, "vless": 50, "trojan": 40, "ss": 30,
                                          "vmess": 20, "socks5": 10, "http": 0]
        return try candidates.enumerated().map { index, node -> RankedProxy in
            guard [node.id, node.name, node.host].contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  [node.ewmaMs, node.rttMs].compactMap({ $0 }).allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                throw RoutingIssue.invalidCandidate
            }
            let region = node.region.flatMap(regionHint) ?? classifyNodeRegion(name: node.name, host: node.host)
            var score: Int32 = 0
            var reasons = [String]()
            if node.reachable == false { score = -2000; reasons.append("unreachable") }
            else if node.verified { score = 1000; reasons.append("verified") }
            else if node.reachable == true { score = 500; reasons.append("reachable") }
            else { reasons.append("unverified") }
            if node.ewmaMs != nil { reasons.append("ewma") }
            if let ms = node.ewmaMs ?? node.rttMs {
                switch ms {
                case ...80: score += 120; reasons.append("rtt_fast")
                case ...180: score += 80; reasons.append("rtt_normal")
                case ...350: score += 20; reasons.append("rtt_slow")
                default: score -= 80; reasons.append("rtt_high")
                }
            } else { reasons.append("rtt_unknown") }
            var proto = node.proxyType.lowercased()
            if proto == "hy2" { proto = "hysteria2" }
            if proto == "shadowsocks" { proto = "ss" }
            if protocols[proto] == nil { proto = "unknown" }
            score += protocols[proto] ?? -10
            reasons.append("protocol_" + proto)
            if region.code == preferred { score += 100; reasons.append("preferred_region") }
            if node.failureStreak > 0 {
                score -= 50 * Int32(min(node.failureStreak, 8))
                reasons.append("failure_streak")
            }
            if node.congested { score -= 250; reasons.append("congested") }
            if node.cooldownMs > 0 { score -= 1500; reasons.append("cooldown") }
            return RankedProxy(index: UInt32(index), id: node.id, name: node.name, region: region.code,
                               protocol: proto, score: score, reasons: reasons)
        }.sorted { $0.score > $1.score }
    }

    private static func loopback(_ address: String) -> Bool {
        let server = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if server == "localhost" { return true }
        var host = server
        if server.hasPrefix("[") || server.filter({ $0 == ":" }).count == 1 {
            guard let colon = server.lastIndex(of: ":"), UInt16(server[server.index(after: colon)...]) != nil else { return false }
            host = String(server[..<colon])
            if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        }
        if host.contains(":") {
            return host == "::1" || host == "0:0:0:0:0:0:0:1"
        }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.first == "127" && octets.allSatisfy {
            guard let number = UInt8($0) else { return false }
            return String(number) == $0
        }
    }

    static func evaluateDnsLeakRisk(dnsServers: [String], proxyActive: Bool, dohEnabled: Bool,
                                    observedExitCountry: String? = nil, dnsResolverCountry: String? = nil) -> DnsLeakVerdict {
        func country(_ input: String?) -> String? {
            guard let value = input?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                  !["", "UN", "UNKNOWN", "未知"].contains(value) else { return nil }
            return regionHint(value)?.code ?? value
        }
        if proxyActive, let exit = country(observedExitCountry), let resolver = country(dnsResolverCountry), exit != resolver {
            if dohEnabled {
                return DnsLeakVerdict(verdict: "warning", explanation: "DoH 解析地区与代理出口不一致。请确认加密解析请求也走代理。")
            }
            return DnsLeakVerdict(verdict: "leak", explanation: "代理出口与 DNS 解析地区不一致，存在泄漏风险。请检查 DNS 是否经代理转发并启用 DoH。")
        }
        if dohEnabled || (proxyActive && !dnsServers.isEmpty && dnsServers.allSatisfy(loopback)) {
            return DnsLeakVerdict(verdict: "safe", explanation: "当前未发现明显的 DNS 泄漏迹象。切换网络后请重新检测。")
        }
        return DnsLeakVerdict(verdict: "warning", explanation: "未确认 DNS 受到保护。请启用 DoH 或使用代理提供的本地解析服务。")
    }

    // Mirror the core's header, scalar, userinfo, subscription path and address rules.
    // Keep quoted/escaped values and folded lines together. On regex failure, release nothing.
    private static let credentials: NSRegularExpression? = {
        let key = #"(?:password|pwd|token|secret|uuid|key|auth|authorization|cookie)["']?[ \t]*"#
        let quoted = #""(?:\\.|[^"\\])*"?|'(?:''|\\.|[^'\\])*'?"#
        let pattern = #"(?is)(\b(?:set-cookie|cookie|authorization)[\t ]*:)[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*"#
            + #"|(//)[^\s/?#@"]+(?:@[^\s/?#@"]*)*(@)"#
            + #"|(/sub/)[^\s"'<>]*"#
            + #"|(\b(?:bearer|basic)[ \t]+)[^\s"',;]+"#
            + #"|(\#(key)=[ \t]*)(?:(?:bearer|basic)[ \t]+)?(?:\#(quoted)|[^\s&]+)"#
            + #"|(\#(key):\s*)(?:\#(quoted)|[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*)"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let addresses = try? NSRegularExpression(
        pattern: #"(?i)\[[a-f0-9:.]+(?:%[\w.-]+)?\](?::[0-9]+)?|(?<![a-f0-9:.])[a-f0-9.]*:[a-f0-9.]*:[a-f0-9:.]*|(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?::[0-9]+)?"#
    )

    static func sanitizeDiagnosticText(raw: String) -> String {
        guard let credentials, let addresses else { return "[REDACTED]" }
        let clean = credentials.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw),
                                                         withTemplate: "$1$2$4$5$6$7[REDACTED]$3")
        var result = ""
        var cursor = clean.startIndex
        for match in addresses.matches(in: clean, range: NSRange(clean.startIndex..., in: clean)) {
            guard let range = Range(match.range, in: clean) else { return "[REDACTED]" }
            let address = String(clean[range])
            // A broad IPv6 match may also consume punctuation around an IPv4 endpoint.
            let ipv4 = address.filter { $0 == "." }.count >= 3
            let ipv6 = address.contains("::") || address.filter { $0 == ":" }.count >= 6
            if (ipv4 || ipv6) && !loopback(address) && address != "[::1]" {
                result += clean[cursor..<range.lowerBound]
                result += "[REDACTED]"
                cursor = range.upperBound
            }
        }
        result += clean[cursor...]
        return result
    }
    #endif
}
