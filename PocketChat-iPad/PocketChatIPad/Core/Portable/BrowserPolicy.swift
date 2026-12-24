import Foundation

public enum BrowserPolicy {
    public static func address(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let explicit = text.contains("://")
        if !text.contains(where: { $0.isWhitespace }),
           let url = URL(string: explicit ? text : "https://" + text),
           let host = url.host, !host.isEmpty,
           explicit || host.contains(".") || host.contains(":") || host == "localhost" {
            guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.user == nil, url.password == nil else { return nil }
            return url
        }
        guard !explicit, !["javascript:", "data:", "file:", "blob:"].contains(where: text.lowercased().hasPrefix) else { return nil }
        var query = URLComponents()
        query.scheme = "https"
        query.host = "duckduckgo.com"
        query.path = "/"
        query.queryItems = [URLQueryItem(name: "q", value: text)]
        return query.url
    }

    public static func allowedHost(_ raw: String) -> String? {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty, host.utf8.count <= 253 else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }) else { return nil }
        return host
    }

    public static func contentRules(allowing hosts: Set<String>) throws -> String {
        try RustCoreBridge.contentRules(allowing: hosts.compactMap(allowedHost).sorted())
    }

    /// The original WebKit policy limits each exception to the exact top-level host.
    static func swiftContentRules(allowing hosts: [String]) throws -> String {
        let trackers = [
            "doubleclick.net", "googlesyndication.com", "google-analytics.com",
            "googletagmanager.com", "adservice.google.com", "adsrvr.org",
            "connect.facebook.net", "hotjar.com", "clarity.ms", "scorecardresearch.com",
            "adnxs.com", "amazon-adsystem.com", "taboola.com", "outbrain.com",
            "criteo.com", "hm.baidu.com", "cnzz.com", "tanx.com", "umeng.com"
        ]
        var rules: [[String: Any]] = trackers.map { host in
            let escaped = host.replacingOccurrences(of: ".", with: "\\.")
            return [
                "trigger": ["url-filter": "^https?://([^/]+\\.)?" + escaped + "[:/]", "load-type": ["third-party"]] as [String: Any],
                "action": ["type": "block"]
            ]
        }
        let urls = hosts.map {
            "^https?://" + $0.replacingOccurrences(of: ".", with: "\\.") + "[:/]"
        }
        if !urls.isEmpty {
            rules.append([
                "trigger": ["url-filter": ".*", "if-top-url": urls] as [String: Any],
                "action": ["type": "ignore-previous-rules"]
            ])
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: rules, options: .sortedKeys), as: UTF8.self)
    }
}
