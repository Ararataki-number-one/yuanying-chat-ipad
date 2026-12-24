import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// RFC 6238. The HMAC implementation is supplied by the system on Apple platforms.
struct OTP: Codable, Equatable, Sendable {
    enum Algorithm: String, Codable, CaseIterable, Sendable {
        case sha1 = "SHA1"
        case sha256 = "SHA256"
        case sha512 = "SHA512"
    }

    let key: Data
    let algorithm: Algorithm
    let digits: Int
    let period: Int

    enum Failure: LocalizedError {
        case invalid
        var errorDescription: String? { "请使用有效的 Base32 密钥、6 或 8 位验证码和正数周期。" }
    }

    init(base32: String, algorithm: Algorithm = .sha1, digits: Int = 6, period: Int = 30) throws {
        guard [6, 8].contains(digits), (1...3600).contains(period) else { throw Failure.invalid }
        self.key = try Self.decodeBase32(base32)
        self.algorithm = algorithm
        self.digits = digits
        self.period = period
    }

    private static func decodeBase32(_ text: String) throws -> Data {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        let normalized = text.filter { !$0.isWhitespace && $0 != "-" }
        guard normalized.utf8.count <= 1024, normalized.allSatisfy(\.isASCII) else { throw Failure.invalid }
        let input = normalized.uppercased().utf8
        let letters = input.prefix { $0 != 61 }
        let padding = input.dropFirst(letters.count)
        guard [0, 2, 4, 5, 7].contains(letters.count % 8),
              padding.isEmpty || (input.count % 8 == 0 && padding.count < 8 && padding.allSatisfy { $0 == 61 })
        else { throw Failure.invalid }
        var bytes = Data()
        var bits = 0
        var buffer: UInt16 = 0
        for character in letters {
            guard let value = alphabet.firstIndex(of: character) else { throw Failure.invalid }
            buffer = (buffer << 5) | UInt16(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8(buffer >> bits))
                buffer &= (1 << bits) - 1
            }
        }
        guard buffer == 0, !bytes.isEmpty else { throw Failure.invalid }
        return bytes
    }

    /// Existing Keychain entries store decoded bytes. Re-encode without padding
    /// only when sending a standard token to UniFFI.
    var base32: String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var result = [UInt8]()
        var buffer: UInt16 = 0
        var bits = 0
        for byte in key {
            buffer = (buffer << 8) | UInt16(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                result.append(alphabet[Int((buffer >> bits) & 31)])
            }
        }
        if bits > 0 { result.append(alphabet[Int((buffer << (5 - bits)) & 31)]) }
        return String(decoding: result, as: UTF8.self)
    }

    func remaining(at date: Date) -> Int {
        let cycle = max(period, 1)
        return cycle - Int(max(0, date.timeIntervalSince1970).rounded(.down)
            .truncatingRemainder(dividingBy: Double(cycle)))
    }

    #if canImport(CryptoKit)
    func code(at date: Date) throws -> String {
        try RustCoreBridge.totp(self, at: date).code
    }

    func swiftCode(at date: Date) throws -> String {
        var counter = UInt64(date.timeIntervalSince1970 / Double(period)).bigEndian
        let message = withUnsafeBytes(of: &counter) { Data($0) }
        let secret = SymmetricKey(data: key)
        let digest: [UInt8]
        switch algorithm {
        case .sha1: digest = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: secret))
        case .sha256: digest = Array(HMAC<SHA256>.authenticationCode(for: message, using: secret))
        case .sha512: digest = Array(HMAC<SHA512>.authenticationCode(for: message, using: secret))
        }
        let offset = Int(digest[digest.count - 1] & 15)
        let truncated = digest[offset..<(offset + 4)].reduce(UInt32.zero) { ($0 << 8) | UInt32($1) } & 0x7fffffff
        let number = String(truncated % (digits == 6 ? 1_000_000 : 100_000_000))
        return String(repeating: "0", count: digits - number.count) + number
    }
    #endif
}

/// Network origins use effective ports. Only HTTPS origins can be saved in the vault.
enum VaultOrigin {
    static func parse(_ value: String) -> String? {
        guard let origin = networkOrigin(value.trimmingCharacters(in: .whitespacesAndNewlines)),
              origin.hasPrefix("https://") else { return nil }
        return origin
    }

    static func networkOrigin(_ raw: String) -> String? {
        guard !raw.contains("\\"), !raw.contains(where: \.isWhitespace),
              raw.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme), raw.lowercased().hasPrefix(scheme + "://"),
              !raw.dropFirst(scheme.count + 3).hasPrefix("/"),
              url.user == nil, url.password == nil, let host = url.host?.lowercased(),
              !host.isEmpty, !host.contains("%"), host.allSatisfy(\.isASCII) else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = url.port ?? defaultPort
        guard (1...65535).contains(port) else { return nil }
        return scheme + "://" + host + (port == defaultPort ? "" : ":\(port)")
    }
}
