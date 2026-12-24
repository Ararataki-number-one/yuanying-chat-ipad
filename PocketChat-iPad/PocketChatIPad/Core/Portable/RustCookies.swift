import Foundation
#if canImport(PocketCoreFFI)
import PocketCore
#endif

extension RustCoreBridge {
    static func vaultOriginMatches(savedOrigin: String, currentUrl: String) -> Bool {
        #if canImport(PocketCoreFFI)
        return PocketCore.vaultOriginMatches(savedOrigin: savedOrigin, currentUrl: currentUrl)
        #else
        guard let saved = VaultOrigin.networkOrigin(savedOrigin) else { return false }
        return saved == VaultOrigin.networkOrigin(currentUrl)
        #endif
    }

    static func parseSetCookieHeader(header: String, requestUrl: String,
                                     nowEpochSecs: Int64 = Int64(Date().timeIntervalSince1970)) throws -> CookieRecord {
        #if canImport(PocketCoreFFI)
        guard let row = try? PocketCore.parseSetCookieHeader(header: header, requestUrl: requestUrl,
                                                            nowEpochSecs: nowEpochSecs) else { throw CookieIssue.format }
        return try record(row)
        #else
        return try SwiftCookieEngine.parse(header, at: requestUrl, now: nowEpochSecs)
        #endif
    }

    /// Scope matching only. WebKit enforces SameSite and script access in navigation context.
    static func filterCookiesForUrl(cookies: [CookieRecord], targetUrl: String,
                                    nowEpochSecs: Int64 = Int64(Date().timeIntervalSince1970)) throws -> [CookieRecord] {
        #if canImport(PocketCoreFFI)
        guard let rows = try? PocketCore.filterCookiesForUrl(cookiesJson: jar(cookies), targetUrl: targetUrl,
                                                           nowEpochSecs: nowEpochSecs) else { throw CookieIssue.format }
        return try rows.map(record)
        #else
        let target = try SwiftCookieEngine.endpoint(targetUrl, now: nowEpochSecs)
        return cookies.filter { row in
            let prefix = row.path.hasSuffix("/") ? row.path : row.path + "/"
            return (row.expires == 0 || row.expires > nowEpochSecs)
                && (!row.secure || target.secure)
                && SwiftCookieEngine.matches(row, host: target.host)
                && (row.path == target.path || target.path.hasPrefix(prefix))
        }.sorted { $0.path.utf8.count > $1.path.utf8.count }
        #endif
    }

    static func mergeCookieSets(existing: [CookieRecord], incoming: [CookieRecord],
                                maxCount: UInt32 = 2_000) throws -> [CookieRecord] {
        #if canImport(PocketCoreFFI)
        guard let rows = try? PocketCore.mergeCookieSets(existingJson: jar(existing), incomingJson: jar(incoming),
                                                        maxCount: maxCount) else { throw CookieIssue.format }
        return try rows.map(record)
        #else
        let now = Int64(Date().timeIntervalSince1970)
        var seen = Set<[String]>()
        var kept: [CookieRecord] = []
        for row in (existing + incoming).reversed() {
            if kept.count == Int(maxCount) { break }
            // An expired replacement must still suppress the previous value.
            if seen.insert(row.identity).inserted && (row.expires == 0 || row.expires > now) {
                kept.append(row)
            }
        }
        return Array(kept.reversed())
        #endif
    }

    #if canImport(PocketCoreFFI)
    // The archive schema also contains session & expirationDate. Only send the
    // fields the cookie engine accepts, including the signed deletion marker.
    private static func jar(_ rows: [CookieRecord]) throws -> String {
        let input = rows.map { row -> [String: Any] in
            var fields: [String: Any] = [
                "domain": row.host, "hostOnly": row.hostOnly, "path": row.path, "expires": row.expires,
                "name": row.name, "value": row.value, "secure": row.secure, "httpOnly": row.httpOnly
            ]
            if let policy = row.sameSite { fields["sameSite"] = policy }
            return fields
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
    }

    private static func record(_ row: PocketCore.BrowserCookie) throws -> CookieRecord {
        try CookieRecord(domain: row.includeSubdomains ? "." + row.domain : row.domain, path: row.path,
                         name: row.name, value: row.value, secure: row.secure, httpOnly: row.httpOnly,
                         expirationDate: row.expires == 0 ? nil : Double(max(row.expires, 0)), sameSite: row.sameSite)
    }
    #endif
}

#if canImport(PocketCoreFFI)
// The linked engine owns validation and normalization.
#else
private enum SwiftCookieEngine {
    private static let maxExpiry: Int64 = 253_402_300_799

    static func endpoint(_ raw: String, now: Int64) throws -> (host: String, path: String, secure: Bool) {
        guard (0...maxExpiry).contains(now), raw.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: raw)?.standardized, let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = url.host?.lowercased(), !host.isEmpty,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw CookieIssue.format }
        let path = parts.percentEncodedPath
        return (host, path.isEmpty ? "/" : path, scheme == "https")
    }

    static func matches(_ row: CookieRecord, host: String) -> Bool {
        host == row.host || (!row.hostOnly && host.hasSuffix("." + row.host))
    }

    static func parse(_ header: String, at request: String, now: Int64) throws -> CookieRecord {
        let target = try endpoint(request, now: now)
        guard header.utf8.count <= 16_384, !header.unicodeScalars.contains(where: {
            $0.value != 9 && CharacterSet.controlCharacters.contains($0)
        }) else { throw CookieIssue.format }
        var line = header.trimmingCharacters(in: .whitespaces)
        if line.prefix(11).lowercased() == "set-cookie:" { line.removeFirst(11) }
        let parts = line.components(separatedBy: ";")
        guard let pair = parts.first, let split = pair.firstIndex(of: "=") else { throw CookieIssue.format }
        let name = pair[..<split].trimmingCharacters(in: .whitespaces)
        let value = pair[pair.index(after: split)...].trimmingCharacters(in: .whitespaces)
        var domain: String?
        var path: String?
        var sameSite: String?
        var secure = false
        var httpOnly = false
        var expires: Int64?
        var maxAge: Int64?
        for part in parts.dropFirst() {
            let fields = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = fields.first else { continue }
            let attr = fields.count == 2 ? fields[1].trimmingCharacters(in: .whitespaces) : ""
            switch key.trimmingCharacters(in: .whitespaces).lowercased() {
            case "domain":
                let host = attr.hasPrefix(".") ? String(attr.dropFirst()) : attr
                guard !host.isEmpty, !host.hasPrefix("."), !host.contains("%"),
                      host.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\?#@:")) == nil,
                      let ascii = URL(string: "https://" + host)?.host else { throw CookieIssue.format }
                domain = "." + ascii
            case "path": path = attr
            case "secure": secure = true
            case "httponly": httpOnly = true
            case "samesite":
                guard ["lax", "strict", "none"].contains(attr.lowercased()) else { throw CookieIssue.format }
                sameSite = attr
            case "partitioned": throw CookieIssue.unsupported
            case "expires": expires = cookieDate(attr) ?? expires
            case "max-age":
                let digits = attr.dropFirst(attr.hasPrefix("-") ? 1 : 0)
                guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { continue }
                let age = Int64(digits) ?? maxExpiry
                maxAge = attr.hasPrefix("-") || age == 0 ? 0 : min(maxExpiry - now, age) + now
            default: continue
            }
        }
        guard !secure || target.secure, !name.lowercased().hasPrefix("__host-") || path == "/" else {
            throw CookieIssue.unsupported
        }
        let parent = target.path.lastIndex(of: "/").map { String(target.path[..<$0]) } ?? ""
        let scope = path.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? (parent.isEmpty ? "/" : parent)
        let row = try CookieRecord(domain: domain ?? target.host, path: scope, name: name, value: value,
                                   secure: secure, httpOnly: httpOnly, expirationDate: (maxAge ?? expires).map { Double($0) },
                                   sameSite: sameSite)
        guard matches(row, host: target.host) else { throw CookieIssue.format }
        return row
    }

    /// RFC 6265 §5.1.1 accepts legacy separators and two-digit years.
    private static func cookieDate(_ value: String) -> Int64? {
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        var fields = DateComponents()
        for token in value.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != ":" }) {
            if fields.hour == nil, token.contains(":") {
                let pieces = token.split(separator: ":", omittingEmptySubsequences: false)
                guard pieces.count == 3, pieces.allSatisfy({ (1...2).contains($0.count) }),
                      let h = Int(pieces[0]), let m = Int(pieces[1]), let s = Int(pieces[2]) else { continue }
                fields.hour = h
                fields.minute = m
                fields.second = s
            } else if let number = Int(token.prefix(while: \.isNumber)) {
                if fields.day == nil && token.count <= 2 { fields.day = number }
                else if fields.year == nil && (2...4).contains(token.count) {
                    fields.year = number < 70 ? number + 2000 : (number < 100 ? number + 1900 : number)
                }
            } else if fields.month == nil, let index = months.firstIndex(of: token.prefix(3).lowercased()) {
                fields.month = index + 1
            }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        guard let year = fields.year, (1601...9999).contains(year), fields.day != nil, fields.month != nil,
              fields.hour != nil, fields.isValidDate(in: calendar), let date = calendar.date(from: fields) else { return nil }
        return max(0, Int64(date.timeIntervalSince1970))
    }
}
#endif
