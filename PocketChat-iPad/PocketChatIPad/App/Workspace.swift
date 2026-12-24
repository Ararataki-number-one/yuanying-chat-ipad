import SwiftUI
import WebKit

struct BrowserProfile: Identifiable, Codable {
    var id = UUID()
    var name: String
    var region = ""
    var fingerprint = FingerprintProfile()
    var route = ProxyRoute()
    var exceptions = Set<String>()
    var lastUsed = Date()
}

enum Destination: String, CaseIterable, Identifiable {
    case overview = "总览", browser = "浏览器", network = "网络与订阅库"
    case lab = "指纹实验室", vault = "凭据与下载", settings = "外观与设置"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .browser: "safari"
        case .network: "network"
        case .lab: "touchid"
        case .vault: "key.horizontal"
        case .settings: "slider.horizontal.3"
        }
    }
}

enum WorkspaceIssue: LocalizedError {
    case unavailable, invalidData, inUse
    var errorDescription: String? {
        switch self {
        case .unavailable: "环境已改变，请重新打开。"
        case .invalidData: "环境文件格式异常或标识重复。"
        case .inUse: "此环境仍有数据操作或下载，请稍后再试。"
        }
    }
}

@MainActor @Observable
final class BrowserSession {
    let store: WKWebsiteDataStore
    var tabs: [BrowserTab] = []
    var selected: UUID?
    var active: BrowserTab? { tabs.first { $0.id == selected } ?? tabs.first }
    var reading: ExitReading?
    var measuredAt: Date?
    var failure: String?
    var measuring = false
    var probes: [ProbeResult] = []
    var inspecting = false
    var inspectionError: String?
    var probePage: UUID?
    var generation = UUID()

    init(id: UUID) { store = WKWebsiteDataStore(forIdentifier: id) }

    func select(_ tab: BrowserTab?) {
        if selected != tab?.id { clearProbes() }
        selected = tab?.id
    }
    func clearProbes() {
        probes = []
        inspectionError = nil
        probePage = nil
        inspecting = false
    }
    func close(_ ids: Set<UUID>) {
        let closing = tabs.filter { ids.contains($0.id) }
        for tab in closing { tab.invalidate() }
        tabs.removeAll { ids.contains($0.id) }
        if let selected, ids.contains(selected) { select(tabs.last) }
    }
    func stop() {
        generation = UUID()
        close(Set(tabs.map(\.id)))
        clearProbes()
        measuring = false
        reading = nil
        measuredAt = nil
        failure = nil
    }
}

@MainActor @Observable
final class UpdateCoordinator {
    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
    let currentBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
    private let lastCheckKey = "updates.lastAttempt"
    private let cacheKey = "updates.latestRelease"
    private(set) var latest: AppUpdater.Release?
    private(set) var isChecking = false
    private var failure: String?

    var hasUpdate: Bool {
        guard let latest else { return false }
        return AppUpdater.isNewer(remoteVersion: latest.version, remoteBuild: latest.buildVersion,
                                  currentVersion: currentVersion, currentBuild: currentBuild)
    }

    var status: String {
        if isChecking { return "检查中…" }
        if let failure { return failure }
        guard let latest else { return "尚未检查更新" }
        return hasUpdate ? "发现新版本 v\(latest.version)" : "已是最新版本"
    }

    func check(automatically: Bool = false) async {
        guard !isChecking else { return }
        let defaults = UserDefaults.standard
        let now = Date()
        if automatically {
            if latest == nil, let data = defaults.data(forKey: cacheKey) {
                latest = try? JSONDecoder().decode(AppUpdater.Release.self, from: data).validated()
            }
            if let last = defaults.object(forKey: lastCheckKey) as? Date,
               now.timeIntervalSince(last) < 12 * 60 * 60 { return }
        }

        // Record the attempt before suspension so offline launches are throttled too.
        defaults.set(now, forKey: lastCheckKey)
        isChecking = true
        defer { isChecking = false }
        do {
            let release = try await AppUpdater.fetchLatest()
            latest = release
            failure = nil
            defaults.set(try? JSONEncoder().encode(release), forKey: cacheKey)
        } catch {
            if !automatically && !Task.isCancelled {
                failure = (error as? AppUpdater.Failure)?.errorDescription ?? "检查更新失败，请稍后重试。"
            }
        }
    }
}

@MainActor @Observable
final class Workspace {
    private let file = URL.applicationSupportDirectory.appending(path: "environments-v1.json")
    private(set) var profiles: [BrowserProfile] = []
    private var sessions: [UUID: BrowserSession] = [:]
    private var index = 0
    private(set) var loadFailure: String?
    var current: BrowserProfile { profiles[index] }
    var session: BrowserSession { session(for: current.id) }
    var webView: WKWebView? { session.active?.webView }
    var dataStore: WKWebsiteDataStore { session.store }
    var reading: ExitReading? { session.reading }
    var measuring: Bool { session.measuring }
    var probes: [ProbeResult] { session.probes }
    var inspecting: Bool { session.inspecting }
    var notice: String?
    var destination = Destination.overview
    var busy: Set<UUID> = []
    var cookieUpdates: Set<UUID> = []
    let downloads = DownloadShelf()
    let updates = UpdateCoordinator()
    let memory = WorkspaceMemory()

    func checkForUpdates() async { await updates.check() }

    var activeCount: Int { sessions.values.filter { !$0.tabs.isEmpty }.count }
    var verifiedCount: Int { profiles.filter { !$0.route.isSystem && sessions[$0.id]?.reading != nil }.count }

    init() {
        do {
            if FileManager.default.fileExists(atPath: file.path) {
                let saved = try JSONDecoder().decode([BrowserProfile].self, from: Data(contentsOf: file))
                guard !saved.isEmpty, Set(saved.map(\.id)).count == saved.count else { throw WorkspaceIssue.invalidData }
                profiles = saved.sorted { $0.lastUsed > $1.lastUsed }
                memory.synchronize(profiles)
            } else {
                try persist([BrowserProfile(name: "个人空间")])
            }
            sessions[current.id] = BrowserSession(id: current.id)
        } catch {
            loadFailure = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription)
        }
    }

    private func persist(_ updated: [BrowserProfile]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(updated).write(to: file, options: [.atomic, .completeFileProtection])
        profiles = updated
        memory.synchronize(updated)
    }

    func session(for id: UUID) -> BrowserSession {
        if let existing = sessions[id] { return existing }
        let fresh = BrowserSession(id: id)
        sessions[id] = fresh
        return fresh
    }

    func tabCount(_ id: UUID) -> Int { sessions[id]?.tabs.count ?? 0 }
    func region(_ profile: BrowserProfile) -> String {
        if let name = sessions[profile.id]?.reading?.region, !name.isEmpty { return name }
        return profile.region.isEmpty ? "未指定地区" : profile.region
    }

    func choose(_ profile: BrowserProfile, launch: Bool = false) {
        guard let i = profiles.firstIndex(where: { $0.id == profile.id }), !busy.contains(profile.id) else { return }
        index = i
        _ = session
        var updated = profiles
        updated[i].lastUsed = Date()
        do { try persist(updated) } catch { notice = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
        if launch { show(.browser) }
    }

    func add(_ profile: BrowserProfile) throws {
        guard !profiles.contains(where: { $0.id == profile.id }) else { throw WorkspaceIssue.invalidData }
        try persist(profiles + [profile])
        choose(profile)
    }

    func show(_ target: Destination) {
        destination = target
        if target == .browser && session.active == nil { open() }
    }

    private func update(restart: Bool, _ change: (inout BrowserProfile) -> Void) throws {
        guard !busy.contains(current.id) else { throw WorkspaceIssue.inUse }
        if restart && downloads.hasActive(current.id) { throw WorkspaceIssue.inUse }
        var updated = profiles
        change(&updated[index])
        try persist(updated)
        if restart { session.stop() }
    }

    func rename(_ name: String, region: String) throws {
        try update(restart: false) { $0.name = name; $0.region = region }
    }

    func setRoute(_ route: ProxyRoute) throws {
        try update(restart: true) { $0.route = route }
    }

    func setFingerprint(_ profile: FingerprintProfile) throws {
        try update(restart: true) { $0.fingerprint = profile }
    }

    func toggleException(_ host: String) {
        guard let host = BrowserPolicy.allowedHost(host) else { return }
        do {
            try update(restart: false) {
                if !$0.exceptions.insert(host).inserted { $0.exceptions.remove(host) }
            }
            for tab in session.tabs { tab.replaceRules(current.exceptions) }
        } catch { notice = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
    }

    func open(_ request: URLRequest? = nil) {
        let profile = current
        guard !busy.contains(profile.id) else { return }
        let owner = session
        do {
            if owner.tabs.isEmpty { try NetworkBridge.apply(profile.route, to: owner.store) }
            let tab = try BrowserTab(profile: profile, store: owner.store, shelf: downloads)
            tab.onNewTab = { [weak self] request in
                guard let self, self.current.id == profile.id, self.destination == .browser else { return }
                self.open(request)
            }
            tab.onNavigation = { [weak owner, weak tab] in
                if let owner, owner.active === tab { owner.clearProbes() }
            }
            let environment = profile.id
            tab.onVisit = { [weak self] url, title in
                guard let self, self.memory.recordHistory, !self.busy.contains(environment),
                      let visit = MemoryEntry.page(url, title: title, environment: environment, bookmark: false)
                else { return }
                self.memory.save(visit)
            }
            owner.tabs.append(tab)
            owner.select(tab)
            tab.prepare(profile.exceptions, request: request)
        } catch { notice = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
    }

    func reset(delete: Bool) {
        let profile = current
        let id = profile.id
        guard !busy.contains(id), !cookieUpdates.contains(id), !downloads.hasActive(id) else {
            notice = WorkspaceIssue.inUse.localizedDescription
            return
        }
        guard !delete || profiles.count > busy.count + 1 else { return }
        busy.insert(id)
        let owner = session
        owner.stop()
        Task {
            defer { busy.remove(id) }
            await owner.store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            do {
                guard await memory.clear(id, historyOnly: !delete).value else {
                    notice = "未能清理本地记忆，请解锁设备后重试。"
                    return
                }
                if delete {
                    try KeyVault.eraseVault(for: id)
                    try NetworkBridge.eraseSecrets(for: profile.route, environment: id)
                    try downloads.erase(id)
                    let remaining = profiles.filter { $0.id != id }
                    let next = remaining.firstIndex { $0.id == current.id } ?? 0
                    try persist(remaining)
                    index = next
                    sessions[id] = nil
                    _ = session
                }
                notice = delete ? "环境及本地记录已删除。" : "已清空网页数据和历史，保留书签、笔记、配置、密码本及下载。"
            } catch { notice = "未完成全部清理，请重试。" }
        }
    }

    func measure() {
        let owner = session
        guard !owner.measuring, !busy.contains(current.id) else { return }
        let token = owner.generation
        let route = current.route
        owner.measuring = true
        owner.failure = nil
        owner.reading = nil
        Task {
            defer { if token == owner.generation { owner.measuring = false } }
            do {
                let result = try await NetworkBridge.measure(route)
                guard token == owner.generation else { return }
                owner.reading = result
                owner.measuredAt = Date()
            } catch {
                if token == owner.generation { owner.failure = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
            }
        }
    }

    func inspect() {
        let owner = session
        guard !owner.inspecting, !busy.contains(current.id) else { return }
        if owner.active == nil { open() }
        guard let tab = owner.active else { return }
        let profile = current.fingerprint
        let token = UUID()
        owner.probePage = token
        owner.inspecting = true
        owner.inspectionError = nil
        owner.probes = []
        Task {
            defer { if owner.probePage == token { owner.inspecting = false } }
            do {
                for _ in 0..<150 {
                    if owner.probePage != token { return }
                    if tab.ready || tab.error != nil { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard owner.probePage == token else { return }
                guard tab.ready else { throw URLError(.timedOut) }
                let report = try await FingerprintEngine.inspect(tab.webView, profile: profile)
                if owner.probePage == token { owner.probes = report }
            } catch {
                if owner.probePage == token {
                    owner.inspectionError = RustCoreBridge.sanitizeDiagnosticText(raw: tab.error ?? error.localizedDescription)
                }
            }
        }
    }
}

/// Keep navigation, edits and deletion in submission order, including rapid environment switches.
@MainActor @Observable
final class WorkspaceMemory {
    private let library = MemoryLibrary(directory: .applicationSupportDirectory)
    var recordHistory = !UserDefaults.standard.bool(forKey: "memory.disableHistory") {
        didSet { UserDefaults.standard.set(!recordHistory, forKey: "memory.disableHistory") }
    }
    private(set) var revision = 0
    private(set) var failed = false
    @ObservationIgnored private var pending: Task<Bool, Never>?

    private func enqueue(_ change: @escaping @Sendable (MemoryLibrary) async throws -> Void) -> Task<Bool, Never> {
        let previous = pending
        let task = Task {
            _ = await previous?.value
            defer { revision += 1 }
            do {
                try await change(library)
                failed = false
                return true
            } catch {
                failed = true
                return false
            }
        }
        pending = task
        return task
    }

    func synchronize(_ profiles: [BrowserProfile]) {
        let environments = profiles.map { profile in
            let id = profile.id.uuidString
            return MemoryEntry(id: "env:" + id, envId: id, kind: "env", title: profile.name,
                               tags: profile.region + " " + profile.fingerprint.os.rawValue,
                               updatedAt: Int64(profile.lastUsed.timeIntervalSince1970))
        }
        _ = enqueue { try await $0.synchronize(environments) }
    }

    @discardableResult
    func save(_ entry: MemoryEntry) -> Task<Bool, Never> {
        enqueue { try await $0.save(entry) }
    }

    func remove(_ entry: MemoryEntry) {
        _ = enqueue { try await $0.remove(id: entry.id) }
    }

    func clear(_ id: UUID, historyOnly: Bool) -> Task<Bool, Never> {
        enqueue { try await $0.clear(environment: id.uuidString, historyOnly: historyOnly) }
    }

    func search(query: String, kind: String?, limit: UInt32) async throws -> [MemoryEntry] {
        _ = await pending?.value
        try Task.checkCancellation()
        return try await library.search(query: query, kind: kind, limit: limit)
    }
}
