import Foundation
import WebKit

@main
struct WebKitSmoke {
    @MainActor
    static func main() async throws {
        let profile = generateRandomProfile(osPreset: .ipadOs, seed: .max)
        let source = try compileInjectionScript(profile: profile)
        precondition(source.contains("getImageData"))
        let url = try normalizeSubscriptionUrl(raw: "<HTTPS://sub.example.com/Test.yml>")
        precondition(url == "https://sub.example.com/Test.yml")
        let sealed = try sealEnvironmentBundle(bundleJson: "{}", passphrase: "demo")
        let opened = try openEnvironmentBundle(sealedText: sealed, passphrase: "demo")
        precondition(opened == "{}")
        let store: WKContentRuleListStore = .default()
        let cases: [[String]] = [[], ["page.example.com"]]
        for exceptions in cases {
            let id = "pocket-test-" + UUID().uuidString
            let json = compileWebkitContentRules(whitelistHosts: exceptions)
            let list = try await store.compileContentRuleList(
                forIdentifier: id, encodedContentRuleList: json)
            precondition(list != nil)
            try await store.removeContentRuleList(forIdentifier: id)
        }
        print("Swift/UniFFI and WebKit rule compilation passed")
    }
}
