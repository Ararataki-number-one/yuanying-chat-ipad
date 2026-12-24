import Foundation
import Security
import WebKit
import LocalAuthentication

enum KeyVault {
    private struct KeychainFailure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "钥匙串操作失败（\(status)）。请解锁设备后重试。" }
    }

    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "PocketChatIPad") + ".local",
         kSecAttrAccount as String: key,
         kSecAttrSynchronizable as String: false]
    }

    static func read(_ key: String) throws -> Data? {
        var request = query(key)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainFailure(status: status) }
        return data
    }

    static func write(_ data: Data?, for key: String) throws {
        let request = query(key)
        guard let data else {
            let status = SecItemDelete(request as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainFailure(status: status) }
            return
        }
        let fields: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data
        ]
        var status = SecItemUpdate(request as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            let item = request.merging(fields) { _, value in value }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainFailure(status: status) }
    }

    static func eraseVault(for environment: UUID) throws {
        try write(nil, for: vaultKey(environment))
    }

    private static func vaultKey(_ id: UUID) -> String { "login.v1." + id.uuidString }

    static func logins(for id: UUID) throws -> [SavedLogin] {
        guard let data = try read(vaultKey(id)) else { return [] }
        return try JSONDecoder().decode([SavedLogin].self, from: data)
    }

    static func save(_ items: [SavedLogin], for id: UUID) throws {
        if items.isEmpty { try eraseVault(for: id) }
        else { try write(JSONEncoder().encode(items), for: vaultKey(id)) }
    }

    @MainActor
    static func authenticate(_ reason: String) async throws {
        let context = LAContext()
        var error: NSError?
        if !context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            if let error { throw error }
            throw LoginIssue.locked
        }
        guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
            throw LoginIssue.locked
        }
    }
}

enum LoginIssue: LocalizedError {
    case locked, invalid, origin, form, missing

    var errorDescription: String? {
        switch self {
        case .locked: return "请先设置设备密码并通过身份验证。"
        case .invalid: return "请输入 HTTPS 站点、账号，以及密码或动态口令密钥。"
        case .origin: return "仅可填充相同 HTTPS 来源的安全页面。请核对站点及端口，等待加载完成。"
        case .form: return "未找到唯一可见的同源登录表单，请手动登录。"
        case .missing: return "本环境尚未保存此站点的密码，请先在「凭据与下载」中添加。"
        }
    }
}

struct SavedLogin: Identifiable, Codable, Sendable {
    var id = UUID()
    var origin: String
    var user: String
    var password: String
    var otp: OTP?

    @MainActor
    func fill(_ web: WKWebView?) async throws {
        guard let web, !password.isEmpty, !web.isLoading, web.hasOnlySecureContent,
              let url = web.url, VaultOrigin.parse(url.absoluteString) == origin,
              RustCoreBridge.vaultOriginMatches(savedOrigin: origin, currentUrl: url.absoluteString)
        else { throw LoginIssue.origin }
        // Never interpolate secrets or install a persistent script. Check the live document again
        // after the native URL check, in an isolated world on the main frame only.
        let script = """
        if (window.origin !== expected || location.origin !== expected || !isSecureContext) return false;
        const visible = field => {
          const style = getComputedStyle(field);
          return field.isConnected && !field.disabled && !field.readOnly &&
            field.getClientRects().length > 0 && style.visibility === 'visible' && style.opacity !== '0';
        };
        const fields = Array.from(document.querySelectorAll('input')).filter(visible);
        const passwords = fields.filter(e => e.type === 'password' && !e.autocomplete.includes('new-password'));
        if (passwords.length !== 1) return false;
        const pass = passwords[0], form = pass.form;
        if (!form || new URL(form.getAttribute('action') || location.href, document.baseURI).origin !== expected) return false;
        const users = fields.filter(e => e.form === form && ['email','text','tel'].includes(e.type)
          && !e.autocomplete.includes('one-time-code'));
        const login = users.find(e => e.autocomplete.includes('username')) || (users.length === 1 ? users[0] : null);
        if (users.length && !login) return false;
        const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
        if (login) set.call(login, account);
        set.call(pass, secret);
        for (const e of [login, pass].filter(Boolean)) {
          e.dispatchEvent(new Event('input', { bubbles: true }));
          e.dispatchEvent(new Event('change', { bubbles: true }));
        }
        return true;
        """
        let arguments: [String: Any] = ["expected": origin, "account": user, "secret": password]
        let result = try await web.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .defaultClient)
        guard result as? Bool == true else { throw LoginIssue.form }
    }
}
