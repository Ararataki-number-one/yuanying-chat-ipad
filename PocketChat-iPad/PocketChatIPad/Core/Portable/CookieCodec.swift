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
        guard host.utf8.count <= 253, hostOnly || labels.count > 1,
              labels.allSatisfy({ part in
                  (1...63).contains(part.utf8.count) && !part.hasPrefix("-") && !part.hasSuffix("-")
                    && part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }),
              !name.isEmpty, name.utf8.count + value.utf8.count <= 4096,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "!#$%&'*+-.^_`|~".contains($0)) }),
              !value.contains(";"), path.hasPrefix("/"), !path.contains(";"), path.utf8.count <= 4096,
              [path, value].allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }),
              expirationDate.map({ $0.isFinite && (0...253402300799).contains($0) }) ?? true else {
            throw CookieIssue.format
        }
        let lower = name.lowercased()
        if lower.hasPrefix("__host-") && (!hostOnly || path != "/" || !secure) { throw CookieIssue.unsupported }
        if lower.hasPrefix("__secure-") && !secure { throw CookieIssue.unsupported }
        if (lower.hasPrefix("__http-") || lower.hasPrefix("__host-http-")) && !(secure && httpOnly) {
            throw CookieIssue.unsupported
        }
    }

    private enum CodingKeys: String, CodingKey {
        case domain, hostOnly, path, name, value, secure, httpOnly, sameSite
        case expirationDate, expires, session, partitionKey, partitioned
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.partitionKey), try !c.decodeNil(forKey: .partitionKey) { throw CookieIssue.unsupported }
        if try c.decodeIfPresent(Bool.self, forKey: .partitioned) == true { throw CookieIssue.unsupported }
        var domain = try c.decode(String.self, forKey: .domain)
        if let hostOnly = try c.decodeIfPresent(Bool.self, forKey: .hostOnly) {
            if hostOnly && domain.hasPrefix(".") { domain.removeFirst() }
            if !hostOnly && !domain.hasPrefix(".") { domain = "." + domain }
        }
        let expires = try c.decodeIfPresent(Double.self, forKey: .expirationDate)
            ?? c.decodeIfPresent(Double.self, forKey: .expires)
        let session = try c.decodeIfPresent(Bool.self, forKey: .session) == true
        try self.init(domain: domain, path: c.decodeIfPresent(String.self, forKey: .path) ?? "/",
                      name: c.decode(String.self, forKey: .name), value: c.decode(String.self, forKey: .value),
                      secure: c.decodeIfPresent(Bool.self, forKey: .secure) ?? false,
                      httpOnly: c.decodeIfPresent(Bool.self, forKey: .httpOnly) ?? false,
                      expirationDate: session || expires == -1 || expires == 0 ? nil : expires,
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
            do { records = try JSONDecoder().decode([CookieRecord].self, from: Data(text.utf8)) }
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
