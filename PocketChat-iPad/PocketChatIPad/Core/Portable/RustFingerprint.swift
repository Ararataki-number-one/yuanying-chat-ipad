#if canImport(PocketCoreFFI)
import PocketCore

extension RustCoreBridge {
    static func applyFingerprintPreset(to profile: inout FingerprintProfile, initialize: Bool) {
        let preset: PocketCore.OsPreset
        switch profile.os {
        case .iPad: preset = .ipadOs
        case .mac: preset = .macOs
        case .windows: preset = .windows11
        case .android: preset = .android
        }
        let generated = PocketCore.generateRandomProfile(osPreset: preset, seed: profile.seed)
        profile.presetAgent = generated.userAgent
        profile.platform = generated.platform
        profile.cpu = Int(generated.hardwareConcurrency)
        profile.memory = Int(generated.deviceMemoryGb)
        profile.width = Int(generated.screenWidth)
        profile.height = Int(generated.screenHeight)
        profile.dpr = generated.devicePixelRatio
        profile.vendor = generated.webglVendor
        profile.renderer = generated.webglRenderer

        // Changing the device of an existing profile preserves locale and privacy choices.
        guard initialize else { return }
        profile.languages = generated.languages
        profile.timeZone = generated.timezone
        profile.rtc = generated.webrtcMode == .relayOnly ? .relay : .disabled
        profile.canvas = generated.canvasNoise
        profile.webGL = generated.webglNoise
        profile.audio = generated.audioNoise
        profile.rects = generated.clientRectsNoise
        profile.dnt = generated.doNotTrack
    }

    private static func coreProfile(_ p: FingerprintProfile) throws -> PocketCore.FingerprintProfile {
        // Validate persisted and imported values before narrowing them to UniFFI integers.
        try p.validate()
        return PocketCore.FingerprintProfile(
            userAgent: p.userAgent, platform: p.platform,
            hardwareConcurrency: UInt32(p.cpu), deviceMemoryGb: Double(p.memory),
            screenWidth: UInt32(p.width), screenHeight: UInt32(p.height), devicePixelRatio: p.dpr,
            languages: p.languages, timezone: p.timeZone,
            webrtcMode: p.rtc == .relay ? .relayOnly : .disabled,
            canvasNoise: p.canvas, webglNoise: p.webGL, webglVendor: p.vendor,
            webglRenderer: p.renderer, audioNoise: p.audio, clientRectsNoise: p.rects,
            doNotTrack: p.dnt, seed: p.seed
        )
    }

    static func injection(for profile: FingerprintProfile) throws -> String {
        try PocketCore.compileInjectionScript(profile: coreProfile(profile))
    }

    static func evaluate(_ json: String, for profile: FingerprintProfile) throws -> [PocketCore.SelfCheckItem] {
        try PocketCore.evaluateSelfCheck(profile: coreProfile(profile), observedJson: json)
    }
}
#endif
