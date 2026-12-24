import Foundation
import WebKit

@main
struct WebKitSmoke {
    @MainActor
    static func main() async throws {
        let version = coreVersion()
        precondition(version.version == "0.2.0" && version.modules.count == 8)
        let db = ":memory:"
        let item = MemoryItem(id: "one", envId: "demo", kind: "note", title: "指纹浏览器",
                              url: "", body: "", tags: "", updatedAt: 1, pinned: true)
        let inserted = try memoryUpsertItem(dbPath: db, item: item)
        let matches = try memorySearch(dbPath: db, envIdOpt: "demo", kindOpt: nil,
                                       query: "纹浏览", limit: 1)
        let deleted = try memoryDeleteItem(dbPath: db, id: item.id)
        precondition(inserted && matches == [item] && deleted)
        let cookie = try parseSetCookieHeader(header: "theme=demo; Secure; HttpOnly",
                                               requestUrl: "https://sub.example.com/", nowEpochSecs: 1)
        precondition(cookie.secure && cookie.httpOnly)
        let ranges = try planDownloadRanges(totalBytes: 10, chunkBytes: 4, completedRangesJson: "[[2,5]]")
        precondition(ranges == [DownloadRange(start: 0, end: 1), DownloadRange(start: 6, end: 9)])
        precondition(classifyNodeRegion(name: "东京", host: "sub.example.com").code == "JP")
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
