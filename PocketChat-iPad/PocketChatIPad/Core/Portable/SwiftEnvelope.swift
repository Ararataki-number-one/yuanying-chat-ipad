#if canImport(CryptoKit)
import Foundation
import CryptoKit
import CArgon2

/// Wire-compatible with pocket-core/src/vault.rs. No attacker-controlled KDF parameters.
enum SwiftEnvelope {
    private static let version = "PCENV.v2"
    private static let aad = Data(version.utf8)

    private static func key(_ passphrase: String, salt: Data) throws -> SymmetricKey {
        guard !passphrase.isEmpty else { throw EnvironmentIssue.emptyPassphrase }
        var password = Data(passphrase.utf8)
        var output = Data(count: 32)
        defer {
            password.resetBytes(in: 0..<password.count)
            output.resetBytes(in: 0..<output.count)
        }
        let status = output.withUnsafeMutableBytes { (keyBytes: UnsafeMutableRawBufferPointer) in
            password.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                salt.withUnsafeBytes { (saltBytes: UnsafeRawBufferPointer) in
                    argon2id_hash_raw(2, 19_456, 1, input.baseAddress, input.count,
                                      saltBytes.baseAddress, saltBytes.count, keyBytes.baseAddress, keyBytes.count)
                }
            }
        }
        guard status == 0 else { throw EnvironmentIssue.encryption }
        return SymmetricKey(data: output)
    }

    private static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func decode(_ field: Substring) throws -> Data {
        let base64 = field.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = base64 + String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: padded), encode(bytes) == field else { throw EnvironmentIssue.envelope }
        return bytes
    }

    private static func validate(_ bytes: Data) throws {
        guard bytes.count <= EnvironmentArchive.maxBytes else { throw EnvironmentIssue.size }
        guard (try? JSONSerialization.jsonObject(with: bytes)) is [String: Any] else { throw EnvironmentIssue.invalid }
    }

    static func seal(_ json: String, passphrase: String) throws -> String {
        let bytes = Data(json.utf8)
        try validate(bytes)
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let box = try AES.GCM.seal(bytes, using: key(passphrase, salt: salt), authenticating: aad)
        let nonce = box.nonce.withUnsafeBytes { Data($0) }
        return [version, encode(salt), encode(nonce), encode(box.ciphertext + box.tag)].joined(separator: ".")
    }

    static func open(_ text: String, passphrase: String) throws -> String {
        guard text.utf8.count <= EnvironmentArchive.maxSealed else { throw EnvironmentIssue.size }
        let parts = text.split(separator: ".", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0] == "PCENV", parts[1] == "v2",
              parts[2].utf8.count == 22, parts[3].utf8.count == 16 else { throw EnvironmentIssue.envelope }
        let salt = try decode(parts[2])
        let nonce = try decode(parts[3])
        let sealed = try decode(parts[4])
        guard salt.count == 16, nonce.count == 12, sealed.count >= 16 else { throw EnvironmentIssue.envelope }
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                                        ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
        let secret = try key(passphrase, salt: salt)
        guard let bytes = try? AES.GCM.open(box, using: secret, authenticating: aad) else {
            throw EnvironmentIssue.authentication
        }
        try validate(bytes)
        guard let json = String(data: bytes, encoding: .utf8) else { throw EnvironmentIssue.invalid }
        return json
    }
}
#endif
