import Foundation

enum CookieFormat: String, CaseIterable, Sendable {
    case json = "JSON"
    case netscape = "Netscape"
}

enum CookieIssue: LocalizedError {
    case size, empty, format, unsupported, duplicate, rejected

    var errorDescription: String? {
        switch self {
        case .size: return "单次最多导入 2 MiB、2,000 条 Cookie。"
        case .empty: return "没有可用的 Cookie，或它们已全部过期。"
        case .format: return "请检查 Cookie 域名、有效期及 JSON 数组或七列 Netscape 格式。"
        case .unsupported: return "无法安全还原分区或安全属性，请在原网站重新登录。"
        case .duplicate: return "列表中同一域名、路径和名称的 Cookie 重复，请先去重。"
        case .rejected: return "系统未能保留所需 Cookie 属性，本次未写入。"
        }
    }
}

/// A leading dot means the cookie is valid on subdomains. All dates are Unix seconds.
struct CookieRecord: Codable, Equatable, Sendable {
    let domain: String
    let path: String
    let name: String
    let value: String
    let secure: Bool
    let httpOnly: Bool
    let expirationDate: Double?
    let sameSite: String?

    var hostOnly: Bool { !domain.hasPrefix(".") }
    var host: String { hostOnly ? domain : String(domain.dropFirst()) }
    var identity: [String] { [host, path, name] }
    /// Wire convention. A nil date means session, epoch zero means delete.
    var expires: Int64 { expirationDate.map { $0 < 1 ? -1 : Int64($0) } ?? 0 }

    init(domain: String, path: String, name: String, value: String, secure: Bool, httpOnly: Bool,
         expirationDate: Double?, sameSite: String? = nil) throws {
        self.domain = domain.lowercased()
        self.path = path
        self.name = name
        self.value = value
        self.secure = secure
        self.httpOnly = httpOnly
        self.expirationDate = expirationDate
        switch sameSite?.lowercased() {
        case nil, "unspecified", "": self.sameSite = nil
        case "no_restriction", "none":
            guard secure else { throw CookieIssue.unsupported }
            self.sameSite = "None"
        case "strict": self.sameSite = "Strict"
        case "lax": self.sameSite = "Lax"
        default: throw CookieIssue.unsupported
        }
        try validate()
    }

    private func validate() throws {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let ipv6 = hostOnly && host.hasPrefix("[") && host.hasSuffix("]") && !host.contains("%")
            && URL(string: "https://" + host)?.host == host
        let validLabels = labels.allSatisfy { part in
            (1...63).contains(part.utf8.count) && !part.hasPrefix("-") && !part.hasSuffix("-")
                && part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
        let quoted = value.utf8.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"")
        let octets = quoted ? value.dropFirst().dropLast() : value[...]
        guard host.utf8.count <= 253, ipv6 || validLabels,
              hostOnly || (labels.count > 1 && labels.last?.allSatisfy(\.isNumber) == false),
              !name.isEmpty, name.utf8.count + value.utf8.count <= 4096,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "!#$%&'*+-.^_`|~".contains($0)) }),
              octets.utf8.allSatisfy({ (0x21...0x7e).contains($0) && ![34, 44, 59, 92].contains($0) }),
              path.hasPrefix("/"), path.utf8.count <= 4096,
              path.utf8.allSatisfy({ (0x20...0x7e).contains($0) && $0 != 59 }),
              expirationDate.map({ $0.isFinite && (0...253402300799).contains($0) }) ?? true else {
            throw CookieIssue.format
        }
        #if canImport(PocketCoreFFI)
        // The Rust cookie engine checks the public suffix list before import.
        #else
        if !hostOnly && CookieSuffixes.isPublic(host) { throw CookieIssue.format }
        #endif
        let lower = name.lowercased()
        if lower.hasPrefix("__host-") && (!hostOnly || path != "/" || !secure) { throw CookieIssue.unsupported }
        if lower.hasPrefix("__secure-") && !secure { throw CookieIssue.unsupported }
        if (lower.hasPrefix("__http-") || lower.hasPrefix("__host-http-")) && !(secure && httpOnly) {
            throw CookieIssue.unsupported
        }
    }

    private enum CodingKeys: String, CodingKey {
        case domain, hostOnly, includeSubdomains, path, name, value, secure, httpOnly, sameSite
        case expirationDate, expires, session, partitionKey, partitioned
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.partitionKey), try !c.decodeNil(forKey: .partitionKey) { throw CookieIssue.unsupported }
        if try c.decodeIfPresent(Bool.self, forKey: .partitioned) == true { throw CookieIssue.unsupported }
        var domain = try c.decode(String.self, forKey: .domain)
        let hostOnly = try c.decodeIfPresent(Bool.self, forKey: .hostOnly)
        let include = try c.decodeIfPresent(Bool.self, forKey: .includeSubdomains)
        let subdomains = include ?? hostOnly.map { !$0 } ?? domain.hasPrefix(".")
        guard hostOnly != subdomains, subdomains || !domain.hasPrefix(".") else { throw CookieIssue.format }
        if subdomains && !domain.hasPrefix(".") { domain = "." + domain }
        let archiveDate = try c.decodeIfPresent(Double.self, forKey: .expirationDate)
        let engineDate = try c.decodeIfPresent(Double.self, forKey: .expires)
        let session = try c.decodeIfPresent(Bool.self, forKey: .session) == true
        // A negative engine expiry is a deletion. Browser extension archives may
        // instead use expirationDate = -1 to represent a session.
        let expiry: Double?
        if let engineDate, engineDate < 0 { expiry = 0 }
        else if session || archiveDate == -1 || (archiveDate ?? engineDate) == 0 { expiry = nil }
        else { expiry = archiveDate ?? engineDate }
        try self.init(domain: domain, path: c.decodeIfPresent(String.self, forKey: .path) ?? "/",
                      name: c.decode(String.self, forKey: .name), value: c.decode(String.self, forKey: .value),
                      secure: c.decodeIfPresent(Bool.self, forKey: .secure) ?? false,
                      httpOnly: c.decodeIfPresent(Bool.self, forKey: .httpOnly) ?? false,
                      expirationDate: expiry,
                      sameSite: c.decodeIfPresent(String.self, forKey: .sameSite))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(domain, forKey: .domain)
        try c.encode(hostOnly, forKey: .hostOnly)
        try c.encode(path, forKey: .path)
        try c.encode(name, forKey: .name)
        try c.encode(value, forKey: .value)
        try c.encode(secure, forKey: .secure)
        try c.encode(httpOnly, forKey: .httpOnly)
        try c.encode(expirationDate == nil, forKey: .session)
        try c.encodeIfPresent(expirationDate, forKey: .expirationDate)
        try c.encodeIfPresent(sameSite, forKey: .sameSite)
    }
}

enum CookieCodec {
    static let byteLimit = 2 * 1024 * 1024

    static func decode(_ data: Data, now: Date = Date()) throws -> [CookieRecord] {
        guard data.count <= byteLimit else { throw CookieIssue.size }
        guard var text = String(data: data, encoding: .utf8) else { throw CookieIssue.format }
        if text.first == "\u{feff}" { text.removeFirst() }
        var records: [CookieRecord] = []
        if text.first(where: { !$0.isWhitespace }) == "[" {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            do { records = try decoder.decode([CookieRecord].self, from: Data(text.utf8)) }
            catch let issue as CookieIssue { throw issue }
            catch { throw CookieIssue.format }
        } else {
            #if canImport(PocketCoreFFI)
            records = try RustCoreBridge.readNetscape(text)
            #else
            for line in text.split(whereSeparator: \.isNewline) {
                let httpOnly = line.hasPrefix("#HttpOnly_")
                if !httpOnly && line.hasPrefix("#") { continue }
                let fields = line.dropFirst(httpOnly ? 10 : 0)
                    .split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard fields.count == 7, let epoch = Int64(fields[4]), epoch >= 0,
                      ["TRUE", "FALSE"].contains(fields[1]), ["TRUE", "FALSE"].contains(fields[3]) else {
                    throw CookieIssue.format
                }
                guard fields[1] == "TRUE" || !fields[0].hasPrefix(".") else { throw CookieIssue.format }
                let host = fields[0].hasPrefix(".") ? String(fields[0].dropFirst()) : fields[0]
                let domain = fields[1] == "TRUE" ? "." + host : host
                records.append(try CookieRecord(domain: domain, path: fields[2], name: fields[5], value: fields[6],
                                                secure: fields[3] == "TRUE", httpOnly: httpOnly,
                                                expirationDate: epoch == 0 ? nil : Double(epoch)))
                guard records.count <= 2_000 else { throw CookieIssue.size }
            }
            #endif
        }
        guard records.count <= 2_000 else { throw CookieIssue.size }
        records.removeAll { $0.expirationDate.map { $0 <= now.timeIntervalSince1970 } ?? false }
        guard !records.isEmpty else { throw CookieIssue.empty }
        guard Set(records.map(\.identity)).count == records.count else { throw CookieIssue.duplicate }
        return records
    }

    static func encode(_ records: [CookieRecord], as format: CookieFormat) throws -> Data {
        guard !records.isEmpty else { throw CookieIssue.empty }
        guard records.allSatisfy({ $0.expires >= 0 }) else { throw CookieIssue.format }
        if format == .json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            return try encoder.encode(records)
        }
        #if canImport(PocketCoreFFI)
        return try RustCoreBridge.writeNetscape(records)
        #else
        var text = "# Netscape HTTP Cookie File\n"
        for item in records {
            let domain = (item.httpOnly ? "#HttpOnly_" : "") + item.domain
            let expires = String(Int64(item.expirationDate ?? 0))
            text += [domain, item.hostOnly ? "FALSE" : "TRUE", item.path,
                     item.secure ? "TRUE" : "FALSE", expires, item.name, item.value].joined(separator: "\t") + "\n"
        }
        return Data(text.utf8)
        #endif
    }
}
