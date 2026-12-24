import WebKit
import Foundation

enum CookieBridge {
    static func readFile(_ url: URL) throws -> [CookieRecord] {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= CookieCodec.byteLimit,
              let block = try handle.read(upToCount: 64 * 1024), !block.isEmpty {
            data.append(block)
        }
        let rows = try CookieCodec.decode(data)
        // Validate the entire proposed jar before preview. CookieCodec already rejects
        // duplicate identities, and the system store remains the source of live cookies.
        let checked = try RustCoreBridge.mergeCookieSets(existing: [], incoming: rows, maxCount: 2_000)
        guard !checked.isEmpty else { throw CookieIssue.empty }
        return checked
    }

    private static func record(_ cookie: HTTPCookie) throws -> CookieRecord {
        try CookieRecord(domain: cookie.domain, path: cookie.path, name: cookie.name, value: cookie.value,
                         secure: cookie.isSecure, httpOnly: cookie.isHTTPOnly,
                         expirationDate: cookie.isSessionOnly ? nil : cookie.expiresDate?.timeIntervalSince1970,
                         sameSite: cookie.sameSitePolicy?.rawValue)
    }

    /// Use Foundation's Set-Cookie parser so HttpOnly and host-only scope need no private keys.
    private static func cookie(_ value: CookieRecord, dateFormatter: DateFormatter) throws -> HTTPCookie {
        guard let url = URL(string: "https://" + value.host + "/") else { throw CookieIssue.format }
        var fields = ["\(value.name)=\(value.value)", "Path=" + value.path]
        if !value.hostOnly { fields.append("Domain=" + value.domain) }
        if value.secure { fields.append("Secure") }
        if value.httpOnly { fields.append("HttpOnly") }
        if let policy = value.sameSite { fields.append("SameSite=" + policy) }
        if let expiry = value.expirationDate {
            fields.append("Expires=" + dateFormatter.string(from: Date(timeIntervalSince1970: expiry)))
        }
        let line = fields.joined(separator: "; ")
        let checked = try RustCoreBridge.parseSetCookieHeader(header: line, requestUrl: url.absoluteString)
        guard checked.identity == value.identity, checked.hostOnly == value.hostOnly,
              checked.value == value.value, checked.secure == value.secure,
              checked.httpOnly == value.httpOnly, checked.sameSite == value.sameSite,
              checked.expires == value.expires else { throw CookieIssue.rejected }
        let header = ["Set-Cookie": line]
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: header, for: url)
        guard parsed.count == 1, let result = parsed.first, matches(result, value) else { throw CookieIssue.rejected }
        return result
    }

    private static func matches(_ item: HTTPCookie, _ record: CookieRecord) -> Bool {
        guard item.name == record.name, item.value == record.value,
              item.domain.lowercased() == record.domain, item.path == record.path,
              item.isHTTPOnly == record.httpOnly, item.isSecure == record.secure else { return false }
        if let expiry = record.expirationDate {
            guard let date = item.expiresDate, abs(date.timeIntervalSince1970 - expiry) < 1 else { return false }
        } else if item.expiresDate != nil { return false }
        if let policy = record.sameSite, policy != "None" {
            return item.sameSitePolicy?.rawValue.lowercased() == policy.lowercased()
        }
        return true
    }

    @MainActor
    static func export(from store: WKHTTPCookieStore, format: CookieFormat) async throws -> Data {
        let cookies = await store.allCookies()
        let records = try cookies.map(record)
        return try await Task.detached { try CookieCodec.encode(records, as: format) }.value
    }

    @MainActor
    static func restore(_ records: [CookieRecord], to store: WKHTTPCookieStore) async throws -> Int {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let cookies = try records.map { try cookie($0, dateFormatter: formatter) }
        for item in cookies {
            try Task.checkCancellation()
            await store.setCookie(item)
        }
        let saved = await store.allCookies()
        let indexed = Dictionary(grouping: saved, by: { [$0.domain.lowercased(), $0.path, $0.name] })
        return records.filter { row in
            indexed[[row.domain, row.path, row.name]]?.contains { matches($0, row) } == true
        }.count
    }
}
