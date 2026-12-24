import SwiftUI
import UniformTypeIdentifiers
import WebKit

private struct CookieDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .plainText] }
    let data: Data

    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CookieIssue.format }
        data = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct VaultCookies: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.palette) private var palette
    @Environment(\.scenePhase) private var phase
    @State private var importing = false
    @State private var exporting = false
    @State private var confirmExport = false
    @State private var confirmImport = false
    @State private var format: CookieFormat = .json
    @State private var document: CookieDocument?
    @State private var records: [CookieRecord] = []
    @State private var working = false
    @State private var message: String?

    let id: UUID

    private var ready: Bool {
        workspace.current.id == id && !workspace.busy.contains(id) && !workspace.cookieUpdates.contains(id)
    }

    var body: some View {
        HStack {
            Button { importing = true } label: { Label("导入", systemImage: "square.and.arrow.down") }
            Menu {
                ForEach(CookieFormat.allCases, id: \.self) { item in
                    Button(item.rawValue) {
                        format = item
                        confirmExport = true
                    }
                }
            } label: { Label("导出", systemImage: "square.and.arrow.up") }
            if working { ProgressView().controlSize(.small) }
        }
        .buttonStyle(.bordered)
        .disabled(working || !ready)
        .alert("导出 \(format.rawValue) 文件？", isPresented: $confirmExport) {
            Button("取消", role: .cancel) {}
            Button("验证并导出") { exportFile() }
        } message: {
            Text("文件含此环境所有站点的明文登录信息。请仅存放在安全位置。Netscape 不保留 SameSite 属性。")
        }
        .fileExporter(isPresented: $exporting, document: document,
                      contentType: format == .json ? .json : .plainText,
                      defaultFilename: "Cookies") { result in
            document = nil
            if case .failure = result { message = "未能导出文件。" }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .plainText, .data]) { result in
            guard case let .success(url) = result else { message = "未能打开文件。"; return }
            readFile(url)
        }
        .sheet(isPresented: $confirmImport, onDismiss: { records = [] }) {
            NavigationStack {
                let domains = Dictionary(grouping: records, by: \.domain)
                List {
                    Section {
                        Text("请只导入你本人持有的登录数据。此操作会覆盖本环境中同名、同域且路径相同的 Cookie。")
                        Text("待写入 \(records.count) 条，已忽略过期条目。").font(.footnote)
                    }
                    Section("涉及的域名") {
                        ForEach(domains.keys.sorted(), id: \.self) { host in
                            LabeledContent(host, value: "\(domains[host]?.count ?? 0)")
                        }
                    }
                }
                .navigationTitle("确认导入")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { confirmImport = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("验证并写入") {
                            let rows = records
                            confirmImport = false
                            restore(rows)
                        }.disabled(!ready || records.isEmpty)
                    }
                }
            }
        }
        .onChange(of: phase) { _, value in
            if value == .background {
                confirmImport = false
                records = []
                document = nil
            }
        }
        if let message {
            Text(message).font(.footnote).foregroundStyle(palette.sub)
        }
    }

    private func readFile(_ url: URL) {
        message = nil
        working = true
        Task {
            defer { working = false }
            do {
                let rows = try await Task.detached { try CookieBridge.readFile(url) }.value
                guard ready, phase != .background else { return }
                records = rows
                confirmImport = true
            } catch { message = (error as? CookieIssue)?.errorDescription ?? "无法读取文件。" }
        }
    }

    private func exportFile() {
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                try await KeyVault.authenticate("导出此环境中的明文 Cookie 文件")
                guard ready, phase != .background else { return }
                let store = workspace.dataStore.httpCookieStore
                let data = try await CookieBridge.export(from: store, format: format)
                guard ready, phase != .background else { return }
                document = CookieDocument(data)
                exporting = true
            } catch { message = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
        }
    }

    private func restore(_ rows: [CookieRecord]) {
        working = true
        Task {
            defer { working = false }
            do {
                try await KeyVault.authenticate("将所选 Cookie 导入此环境")
                guard ready, phase != .background else { return }
                workspace.cookieUpdates.insert(id)
                defer { workspace.cookieUpdates.remove(id) }
                let store = workspace.dataStore.httpCookieStore
                let count = try await CookieBridge.restore(rows, to: store)
                message = "已回读核对 \(count) / \(rows.count) 条。请刷新对应网页。"
            } catch { message = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
        }
    }
}
