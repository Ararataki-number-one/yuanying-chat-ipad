import SwiftUI
import WebKit

private struct DownloadItem: Identifiable, Codable {
    enum Status: String, Codable {
        case running = "下载中"
        case complete = "已完成"
        case failed = "下载失败"
        case cancelled = "已取消"
        case interrupted = "上次下载中断"
        case missing = "文件已丢失"
    }

    let id: UUID
    let profile: UUID
    let filename: String
    let created: Date
    var bytes: Int64
    var status: Status = .running
    var size: String {
        bytes < 0 ? "大小未知" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // UUID directories keep equal filenames independent. Reject path separators, control
    // characters, bidirectional overrides and leading dots before accepting a server name.
    static func safeName(_ suggested: String) -> String {
        var result = ""
        for scalar in suggested.unicodeScalars {
            let allowed = CharacterSet.alphanumerics.contains(scalar) || " _-.()".unicodeScalars.contains(scalar)
            let token = allowed ? String(scalar) : "_"
            if result.utf8.count + token.utf8.count > 180 { break }
            result += token
        }
        let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return trimmed.isEmpty ? "Download" : trimmed
    }
}

@MainActor @Observable
final class DownloadShelf: NSObject, WKDownloadDelegate {
    private let root = URL.applicationSupportDirectory.appending(path: "Downloads-v1", directoryHint: .isDirectory)
    private let files = FileManager.default
    private var owners: [UUID: UUID] = [:]
    private var transfers: [UUID: WKDownload] = [:]
    private var approvals: [UUID: Bool] = [:]
    fileprivate private(set) var pending: [DownloadItem] = []
    fileprivate private(set) var records: [UUID: [DownloadItem]] = [:]
    fileprivate private(set) var errors: [UUID: String] = [:]

    private func directory(_ profile: UUID) -> URL {
        root.appending(path: profile.uuidString, directoryHint: .isDirectory)
    }

    private func index(_ profile: UUID) -> URL {
        directory(profile).appending(path: "records.json")
    }

    private func folder(_ item: DownloadItem) -> URL {
        directory(item.profile).appending(path: item.id.uuidString, directoryHint: .isDirectory)
    }

    fileprivate func file(_ item: DownloadItem) -> URL {
        folder(item).appending(component: DownloadItem.safeName(item.filename), directoryHint: .notDirectory)
    }

    func hasActive(_ id: UUID) -> Bool { owners.values.contains(id) }

    fileprivate func load(_ id: UUID) {
        guard records[id] == nil else { return }
        do {
            let path = index(id)
            guard files.fileExists(atPath: path.path) else { records[id] = []; return }
            var rows = try JSONDecoder().decode([DownloadItem].self, from: Data(contentsOf: path))
            guard Set(rows.map(\.id)).count == rows.count, rows.allSatisfy({
                $0.profile == id && DownloadItem.safeName($0.filename) == $0.filename
            }) else { throw WorkspaceIssue.invalidData }
            for row in rows.indices {
                let item = rows[row]
                if item.status == .running {
                    rows[row].status = .interrupted
                } else if item.status == .complete && !files.fileExists(atPath: file(item).path) {
                    rows[row].status = .missing
                }
            }
            records[id] = rows
            errors[id] = nil
        } catch {
            errors[id] = "无法读取下载记录，已暂停写入，原文件保留。"
        }
    }

    private func write(_ id: UUID) throws {
        guard let rows = records[id] else { throw WorkspaceIssue.invalidData }
        try JSONEncoder().encode(rows).write(to: index(id), options: [.atomic, .completeFileProtection])
    }

    func erase(_ id: UUID) throws {
        guard !hasActive(id) else { throw WorkspaceIssue.inUse }
        let path = directory(id)
        if files.fileExists(atPath: path.path) { try files.removeItem(at: path) }
        records[id] = nil
        errors[id] = nil
    }

    fileprivate func remove(_ item: DownloadItem) throws {
        guard owners[item.id] == nil else { throw WorkspaceIssue.inUse }
        let path = folder(item)
        if files.fileExists(atPath: path.path) { try files.removeItem(at: path) }
        records[item.profile]?.removeAll { $0.id == item.id }
        try write(item.profile)
    }

    func accept(_ download: WKDownload, in environment: UUID) {
        load(environment)
        guard records[environment] != nil, owners.values.filter({ $0 == environment }).count < 4 else {
            if records[environment] != nil { errors[environment] = "已有 4 个下载请求，请稍后再试。" }
            download.cancel(nil)
            return
        }
        let id = UUID()
        owners[id] = environment
        transfers[id] = download
        download.delegate = self
    }

    fileprivate func decide(_ item: DownloadItem, allow: Bool) {
        guard pending.contains(where: { $0.id == item.id }) else { return }
        approvals[item.id] = allow
        pending.removeAll { $0.id == item.id }
    }

    private func release(_ id: UUID) {
        pending.removeAll { $0.id == id }
        owners[id] = nil
        transfers[id] = nil
        approvals[id] = nil
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        guard let id = transfers.first(where: { $0.value === download })?.key,
              let profile = owners[id] else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            errors[profile] = "下载请求返回 HTTP \(http.statusCode)。"
            release(id)
            return nil
        }
        let item = DownloadItem(id: id, profile: profile, filename: DownloadItem.safeName(suggestedFilename),
                                created: Date(), bytes: response.expectedContentLength)
        pending.append(item)
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: .seconds(60))
        while owners[id] != nil, approvals[id] == nil, clock.now < limit {
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch { release(id); return nil }
        }
        guard approvals[id] == true else { release(id); return nil }
        do {
            try files.createDirectory(at: folder(item), withIntermediateDirectories: true,
                                      attributes: [.protectionKey: FileProtectionType.complete])
            records[profile]?.insert(item, at: 0)
            try write(profile)
            errors[profile] = nil
            return file(item)
        } catch {
            records[profile]?.removeAll { $0.id == id }
            errors[profile] = "无法创建下载文件，请检查储存空间。"
            release(id)
            return nil
        }
    }

    func download(_ download: WKDownload, decidedPolicyForHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest) async -> WKDownload.RedirectPolicy {
        let next = request.url?.scheme?.lowercased()
        if next == "https" || (next == "http" && response.url?.scheme?.lowercased() == "http") { return .allow }
        finish(download, as: .failed)
        return .cancel
    }

    func downloadDidFinish(_ download: WKDownload) { finish(download, as: .complete) }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        finish(download, as: (error as NSError).code == NSURLErrorCancelled ? .cancelled : .failed)
    }

    fileprivate func cancel(_ item: DownloadItem) {
        guard let transfer = transfers[item.id] else { return }
        transfer.cancel { [weak self, weak transfer] _ in
            if let transfer { self?.finish(transfer, as: .cancelled) }
        }
    }

    fileprivate func progress(_ item: DownloadItem) -> Progress? { transfers[item.id]?.progress }

    private func finish(_ transfer: WKDownload, as result: DownloadItem.Status) {
        guard let id = transfers.first(where: { $0.value === transfer })?.key, let profile = owners[id] else { return }
        defer { release(id) }
        guard let i = records[profile]?.firstIndex(where: { $0.id == id }),
              var item = records[profile]?[i] else {
            if result == .failed { errors[profile] = "下载未开始，请检查网络与重定向。" }
            return
        }
        item.status = result
        if result == .complete {
            do {
                let path = file(item).path
                try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: path)
                let attributes = try files.attributesOfItem(atPath: path)
                item.bytes = (attributes[.size] as? NSNumber)?.int64Value ?? item.bytes
            } catch { item.status = .failed }
        }
        records[profile]?[i] = item
        do { try write(profile) }
        catch { errors[profile] = "无法保存下载状态，请检查储存空间。" }
    }
}

struct DownloadConfirmation: ViewModifier {
    @Environment(Workspace.self) private var workspace

    func body(content: Content) -> some View {
        let shelf = workspace.downloads
        let request = shelf.pending.first { $0.profile == workspace.current.id }
        content.alert("下载到当前环境？", isPresented: Binding(
            get: { request != nil }, set: { _ in }
        ), presenting: request) { item in
            Button("取消", role: .cancel) { shelf.decide(item, allow: false) }
            Button("下载") { shelf.decide(item, allow: workspace.current.id == item.profile) }
        } message: { item in
            Text("\(item.filename)\n\(item.size) · 可在「凭据与下载」中查看。")
        }
    }
}

struct DownloadSection: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.palette) private var palette
    @State private var deletion: DownloadItem?

    var body: some View {
        let profile = workspace.current.id
        let shelf = workspace.downloads
        let rows = shelf.records[profile] ?? []
        Bento {
            HStack {
                Label("下载记录", systemImage: "arrow.down.circle").font(.headline)
                Spacer()
                Text("\(rows.count)").monospacedDigit().foregroundStyle(palette.sub)
            }
            if let warning = shelf.errors[profile] {
                Text(warning).font(.footnote).foregroundStyle(palette.bad)
            } else if rows.isEmpty {
                Text("当前环境还没有下载。网页中的附件经确认后会保存在此处。")
                    .font(.subheadline).foregroundStyle(palette.sub)
            }
            ForEach(rows) { item in
                Divider()
                row(item, shelf: shelf)
            }
        }
        .task(id: profile) { shelf.load(profile) }
        .alert("删除文件和记录？", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { item in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                guard workspace.current.id == item.profile else { return }
                do { try shelf.remove(item) }
                catch { workspace.notice = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
            }
        } message: { item in Text(item.filename) }
    }

    private func row(_ item: DownloadItem, shelf: DownloadShelf) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.filename).font(.subheadline.weight(.semibold)).lineLimit(2).truncationMode(.middle)
            HStack {
                Text(item.created, style: .date)
                Text(item.status.rawValue)
                Text(item.size)
            }.font(.caption.monospacedDigit()).foregroundStyle(palette.sub)
            if item.status == .running {
                HStack {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        if let progress = shelf.progress(item), progress.totalUnitCount > 0 {
                            ProgressView(value: min(1, max(0, progress.fractionCompleted)))
                        } else { ProgressView().controlSize(.small) }
                    }
                    Button("取消") { shelf.cancel(item) }
                }
            } else {
                HStack {
                    if item.status == .complete {
                        ShareLink(item: shelf.file(item)) { Label("分享", systemImage: "square.and.arrow.up") }
                    }
                    Button(role: .destructive) { deletion = item } label: {
                        Label("删除", systemImage: "trash")
                    }
                }.font(.subheadline)
            }
        }
    }
}
