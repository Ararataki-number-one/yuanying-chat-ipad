import Foundation

/// Only the browser presentation is changed. There is no change to the kernel or network stack.
public struct FingerprintProfile: Codable, Equatable, Sendable {
    public enum OS: String, CaseIterable, Codable, Sendable {
        case iPad = "iPadOS", mac = "macOS", windows = "Windows 11", android = "Android"

        var agent: String {
            let safari = "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0"
            let chrome = "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0"
            switch self {
            case .iPad:
                return "Mozilla/5.0 (iPad; CPU OS 18_0 like Mac OS X) \(safari) Mobile/15E148 Safari/604.1"
            case .mac:
                return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) \(safari) Safari/605.1.15"
            case .windows:
                return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) \(chrome) Safari/537.36"
            case .android:
                return "Mozilla/5.0 (Linux; Android 14; K) \(chrome) Mobile Safari/537.36"
            }
        }
    }

    public enum RTC: String, Codable, CaseIterable, Sendable {
        case disabled, relay
    }

    public private(set) var os: OS = .iPad
    public var customAgent = ""
    // Persist the generated UA across engine changes.
    // Profiles saved before UniFFI have no such field and retain their original OS agent.
    var presetAgent: String?
    public var platform = "iPad"
    public var cpu = 8
    public var memory = 8
    public var width = 1024
    public var height = 1366
    public var dpr = 2.0
    public var languages = ["zh-CN", "zh", "en"]
    public var timeZone = "Asia/Shanghai"
    public var vendor = "Apple Inc."
    public var renderer = "Apple GPU"
    public var seed: UInt64
    public var canvas = true
    public var webGL = true
    public var audio = true
    public var rects = true
    public var media = true
    public var fonts = true
    public var dnt = true
    public var rtc: RTC = .disabled

    public init(os: OS = .iPad, seed: UInt64 = UInt64.random(in: 1...UInt64(UInt32.max))) {
        self.seed = seed
        configure(os, initialize: true)
    }

    public var userAgent: String { customAgent.isEmpty ? (presetAgent ?? os.agent) : customAgent }

    /// Configuration coverage, not a claim of protection or a measured security score.
    public var coverage: Int {
        let flags = [canvas, webGL, audio, rects, media, fonts, dnt, true] // Both RTC modes restrict ICE.
        return Int((100 * Double(flags.filter { $0 }.count) / Double(flags.count)).rounded())
    }

    public mutating func renewSeed() {
        let previous = seed
        repeat { seed = UInt64.random(in: 1...UInt64(UInt32.max)) } while previous == seed
    }

    public mutating func applyPreset(_ value: OS) {
        configure(value, initialize: false)
    }

    private mutating func configure(_ value: OS, initialize: Bool) {
        os = value
        customAgent = ""
        #if canImport(PocketCoreFFI)
        RustCoreBridge.applyFingerprintPreset(to: &self, initialize: initialize)
        #else
        presetAgent = nil
        cpu = 8
        memory = 8
        switch value {
        case .iPad:
            (platform, width, height, dpr) = ("iPad", 1024, 1366, 2)
            (vendor, renderer) = ("Apple Inc.", "Apple GPU")
        case .mac:
            (platform, width, height, dpr) = ("MacIntel", 1512, 982, 2)
            (vendor, renderer) = ("Apple Inc.", "Apple M2")
        case .windows:
            (platform, width, height, dpr) = ("Win32", 1920, 1080, 1)
            (vendor, renderer) = ("Google Inc. (Intel)", "ANGLE (Intel, Intel(R) UHD Graphics, D3D11)")
        case .android:
            (platform, width, height, dpr) = ("Linux armv8l", 412, 915, 2.625)
            (vendor, renderer) = ("Qualcomm", "Adreno (TM) 740")
        }
        #endif
    }

    public struct InvalidSetting: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public func validate() throws {
        // A supplied seed of zero is valid in pocket-core. New random seeds stay nonzero.
        guard (1...128).contains(cpu), (1...128).contains(memory),
              (240...16384).contains(width), (240...16384).contains(height),
              (0.5...8).contains(dpr) else {
            throw InvalidSetting(message: "请检查 CPU、内存、分辨率（240–16384）和 DPR（0.5–8）。")
        }
        guard [userAgent, presetAgent ?? os.agent].allSatisfy({ agent in
                  agent.utf8.count <= 1024 && !agent.trimmingCharacters(in: .whitespaces).isEmpty &&
                      agent.utf8.allSatisfy({ (32...126).contains($0) })
              }),
              [userAgent, platform, vendor, renderer].allSatisfy({
                  !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 1024 &&
                      $0.rangeOfCharacter(from: .controlCharacters) == nil
              }) else {
            throw InvalidSetting(message: "请填写平台和显卡参数。User-Agent 仅可包含可显示的 ASCII 字符。")
        }
        let tag = "^[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8})*$"
        guard (1...16).contains(languages.count),
              languages.allSatisfy({ $0.utf8.count <= 64 && $0.range(of: tag, options: .regularExpression) != nil &&
                  $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
            throw InvalidSetting(message: "语言请用逗号分隔，示例为 zh-CN, zh, en-US。")
        }
        guard timeZone == "UTC" || TimeZone.knownTimeZoneIdentifiers.contains(timeZone) else {
            throw InvalidSetting(message: "请使用有效的 IANA 时区，例如 Asia/Shanghai。")
        }
    }
}
