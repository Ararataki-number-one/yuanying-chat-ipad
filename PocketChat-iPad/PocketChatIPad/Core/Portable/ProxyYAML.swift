import Foundation

enum ProxyYAML {
    static func parse(_ data: Data) throws -> [ProxyNode] {
        guard data.count <= SubscriptionLink.byteLimit else { throw NetworkIssue.size }
        return try RustCoreBridge.parseSubscription(data)
    }

    /// The Swift fallback and the native TLS/credential projection share a
    /// bounded scalar reader. It never resolves aliases or executes YAML tags.
    static func readFields(_ data: Data) throws -> [[String: String]] {
        guard var text = String(data: data, encoding: .utf8) else { throw NetworkIssue.yaml }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        let rows = text.split(maxSplits: 200_000, whereSeparator: { $0.isNewline })
        guard rows.count <= 200_000 else { throw NetworkIssue.size }
        var nodes = [[String: String]]()
        var fields = [String: String]()
        var documentIndent: Int?
        var root: Int?
        var itemIndent: Int?
        var keyIndent: Int?

        func finish() throws {
            guard !fields.isEmpty else { return }
            guard nodes.count < 10_000 else { throw NetworkIssue.size }
            nodes.append(fields)
            fields = [:]
        }

        for row in rows {
            guard row.utf8.count <= 262144 else { throw NetworkIssue.size }
            let indent = row.prefix(while: { $0 == " " }).count
            let raw = row.dropFirst(indent)
            if raw.isEmpty || raw.first == "#" { continue }
            if root == nil {
                if documentIndent == nil { documentIndent = indent }
                guard indent == documentIndent, raw.hasPrefix("proxies:") else { continue }
                root = indent
                let tail = try portions(String(raw.dropFirst(8)), split: false)[0]
                if tail.isEmpty { continue }
                guard tail.first == "[", tail.last == "]" else { throw NetworkIssue.yaml }
                for item in try portions(String(tail.dropFirst().dropLast()), split: true) where !item.isEmpty {
                    try flow(item, into: &fields)
                    try finish()
                }
                break
            }
            let isList = raw.hasPrefix("- ") || raw == "-"
            if let root, indent < root || (indent == root && !isList) { break }
            if let itemIndent, indent < itemIndent { break }
            if isList && (itemIndent == nil || indent == itemIndent) {
                try finish()
                itemIndent = indent
                let spaces = raw.dropFirst().prefix(while: { $0 == " " }).count
                let body = try portions(String(raw.dropFirst()), split: false)[0]
                keyIndent = body.isEmpty ? nil : indent + 1 + spaces
                if body.first == "{" {
                    try flow(body, into: &fields)
                } else if !body.isEmpty {
                    try pair(body, into: &fields)
                }
            } else if let itemIndent, indent > itemIndent {
                if keyIndent == nil { keyIndent = indent }
                // Deeper lines belong to transport options such as ws-opts.headers.
                if indent == keyIndent {
                    try pair(try portions(String(raw), split: false)[0], into: &fields)
                }
            }
        }
        try finish()
        guard !nodes.isEmpty else { throw NetworkIssue.yaml }
        return nodes
    }

    private static func flow(_ body: String, into fields: inout [String: String]) throws {
        guard body.first == "{", body.last == "}" else { throw NetworkIssue.yaml }
        for field in try portions(String(body.dropFirst().dropLast()), split: true) where !field.isEmpty {
            try pair(field, into: &fields)
        }
    }

    private static func pair(_ body: String, into fields: inout [String: String]) throws {
        guard let separator = body.firstIndex(of: ":") else { throw NetworkIssue.yaml }
        let key = try scalar(String(body[..<separator]))
        let relevant = ["name", "server", "type", "port", "username", "password", "tls",
                        "sni", "headers", "dialer-proxy", "client-certificate", "client-key"]
        guard key != "<<" else { throw NetworkIssue.yaml }
        guard relevant.contains(key) else { return }
        guard fields[key] == nil else { throw NetworkIssue.yaml }
        fields[key] = try scalar(String(body[body.index(after: separator)...]))
    }

    private static func scalar(_ value: String) throws -> String {
        let text = value.trimmingCharacters(in: .whitespaces)
        if text.first == "\"" {
            guard let decoded = try? JSONDecoder().decode(String.self, from: Data(text.utf8)) else {
                throw NetworkIssue.yaml
            }
            return decoded
        }
        if text.first == "'" {
            guard text.count > 1, text.last == "'" else { throw NetworkIssue.yaml }
            return String(text.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        if let first = text.first, "*&!|>".contains(first) { throw NetworkIssue.yaml }
        return text
    }

    /// Keep commas and # inside quoted strings and nested mappings.
    private static func portions(_ text: String, split: Bool) throws -> [String] {
        var result = [String]()
        var part = ""
        var quote: Character?
        var escaped = false
        var depth = 0
        for char in text {
            if let current = quote {
                if escaped { escaped = false }
                else if char == "\\" && current == "\"" { escaped = true }
                else if char == current { quote = nil }
            } else if char == "#" && (part.isEmpty || part.last?.isWhitespace == true) {
                break
            } else if char == "'" || char == "\"" {
                if part.last.map({ $0.isWhitespace || ":,([{'".contains($0) }) ?? true { quote = char }
            } else if char == "{" || char == "[" {
                depth += 1
            } else if char == "}" || char == "]" {
                depth -= 1
            } else if split && char == "," && depth == 0 {
                result.append(part.trimmingCharacters(in: .whitespaces))
                part = ""
                continue
            }
            part.append(char)
        }
        guard quote == nil, depth == 0 else { throw NetworkIssue.yaml }
        result.append(part.trimmingCharacters(in: .whitespaces))
        return result
    }

    static func node(_ fields: [String: String]) throws -> ProxyNode {
        guard let type = fields["type"]?.lowercased(), !type.isEmpty else { throw NetworkIssue.yaml }
        let tls = fields["tls"]?.lowercased() ?? "false"
        var native: ProxyKind?
        switch (type, tls) {
        case ("http", "false"): native = .http
        case ("http", "true"), ("https", _): native = .https
        case ("socks5", "false"): native = .socks5
        default: native = nil
        }
        if ["sni", "headers", "dialer-proxy", "client-certificate", "client-key"].contains(where: { fields[$0] != nil }) {
            native = nil
        }
        let server = fields["server"] ?? ""
        let route = try native.map { try ProxyRoute.endpoint($0, server, fields["port"] ?? "") }
        let name = fields["name"] ?? server
        let proto = native?.rawValue ?? (type == "socks5" && tls == "true" ? "SOCKS5 + TLS" : type.uppercased())
        return ProxyNode(id: UUID(), name: name.isEmpty ? proto : name, protocolName: proto,
                         endpoint: route, username: route == nil ? "" : fields["username"] ?? "",
                         password: route == nil ? "" : fields["password"] ?? "",
                         regionHint: RustCoreBridge.classifyNodeRegion(name: name, host: server).label)
    }
}
