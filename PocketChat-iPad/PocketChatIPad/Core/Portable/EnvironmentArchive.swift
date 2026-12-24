import Foundation

enum EnvironmentIssue: LocalizedError {
    case size, envelope, invalid, authentication, emptyPassphrase, encryption
    var errorDescription: String? {
        switch self {
        case .size: "环境包过大，内容上限为 16 MiB。"
        case .envelope: "请选择有效的 PCENV.v2 加密环境包。"
        case .invalid: "环境配置不兼容或字段无效。请检查名称、指纹和白名单。"
        case .authentication: "口令错误或环境包已被篡改。"
        case .emptyPassphrase: "请输入加密口令。"
        case .encryption: "无法完成环境加密，请重试。"
        }
    }
}

/// The envelope authenticates an arbitrary JSON object. Keep the portable payload
/// explicit so a remote UUID or Keychain reference can never select a local store.
struct EnvironmentArchive: Codable, Equatable, Sendable {
    static let maxBytes = 16 * 1024 * 1024
    static let maxSealed: Int = 8 + 3 + 22 + 16 + ((maxBytes + 16) * 4 + 2) / 3
    static let identifier = "pocketchat.environment.v2"

    let schema: String
    let name: String
    let region: String
    let fingerprint: FingerprintProfile
    let exceptions: [String]

    init(name: String, region: String, fingerprint: FingerprintProfile, exceptions: Set<String>) {
        self.schema = Self.identifier
        self.name = name
        self.region = region
        self.fingerprint = fingerprint
        self.exceptions = exceptions.sorted()
    }

    private func validate() throws {
        guard schema == Self.identifier,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.count <= 60, region.count <= 40,
              [name, region].allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }),
              // The Rust compiler copies the exception list into each of 62 rules.
              exceptions.count <= 1024,
              exceptions.allSatisfy({ BrowserPolicy.allowedHost($0) == $0 }),
              Set(exceptions).count == exceptions.count else { throw EnvironmentIssue.invalid }
        try fingerprint.validate()
    }

    func json() throws -> String {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    static func parse(_ json: String) throws -> Self {
        guard json.utf8.count <= maxBytes else { throw EnvironmentIssue.size }
        guard let archive = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)) else {
            throw EnvironmentIssue.invalid
        }
        try archive.validate()
        return archive
    }

    #if canImport(CryptoKit)
    func encrypted(passphrase: String) throws -> Data {
        Data(try RustCoreBridge.sealEnvironment(json(), passphrase: passphrase).utf8)
    }

    static func decrypt(_ bytes: Data, passphrase: String) throws -> Self {
        guard bytes.count <= maxSealed else { throw EnvironmentIssue.size }
        guard let text = String(data: bytes, encoding: .utf8) else { throw EnvironmentIssue.envelope }
        return try parse(RustCoreBridge.openEnvironment(text, passphrase: passphrase))
    }
    #endif
}
