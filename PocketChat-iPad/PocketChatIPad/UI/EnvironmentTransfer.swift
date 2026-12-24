import SwiftUI
import UniformTypeIdentifiers

private extension UTType {
    static let pcenv = UTType(exportedAs: "app.pocketchat.pcenv", conformingTo: .data)
}

private struct EncryptedDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.pcenv] }
    let data: Data

    init(_ data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw EnvironmentIssue.envelope }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    static func read(_ url: URL, passphrase: String) throws -> EnvironmentArchive {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var bytes = Data()
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            guard bytes.count + chunk.count <= EnvironmentArchive.maxSealed else { throw EnvironmentIssue.size }
            bytes.append(chunk)
        }
        return try EnvironmentArchive.decrypt(bytes, passphrase: passphrase)
    }
}

struct EnvironmentTransfer: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var isExport = false
    @State private var importing = false
    @State private var exporting = false
    @State private var document: EncryptedDocument?
    @State private var preview: EnvironmentArchive?
    @State private var operation: UUID?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("引擎状态", value: RustCoreBridge.engineName)
                    LabeledContent("当前环境", value: workspace.current.name)
                    Text("PCENV.v2 · Argon2id + AES-256-GCM").font(.footnote.monospaced())
                } footer: {
                    Text("与采用同一配置格式的 Android 端交换名称、地区、指纹和白名单。代理、订阅、凭据、Cookie、下载和网站数据留在本机。")
                }
                if let preview {
                    Section("确认导入") {
                        LabeledContent("名称", value: preview.name)
                        LabeledContent("地区", value: preview.region.isEmpty ? "未指定" : preview.region)
                        LabeledContent("系统预设", value: preview.fingerprint.os.rawValue)
                        LabeledContent("白名单", value: "\(preview.exceptions.count) 个站点")
                        Text("创建独立环境并使用系统网络。浏览前请核对指纹、白名单和代理。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("创建并切换到新环境") { restore(preview) }
                        Button("取消导入", role: .cancel) { self.preview = nil }
                    }
                } else {
                    Picker("操作", selection: $isExport) {
                        Text("导入").tag(false)
                        Text("导出").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: isExport) { _, _ in
                        reset()
                        message = nil
                    }
                    Section {
                        SecureField(isExport ? "设置加密口令" : "输入原口令", text: $passphrase)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        if isExport {
                            SecureField("再次输入口令", text: $confirmation)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button("加密并保存当前环境", systemImage: "square.and.arrow.up") { exportFile() }
                                .disabled(passphrase.isEmpty || confirmation.isEmpty || workspace.busy.contains(workspace.current.id))
                        } else {
                            Button("选择 .pcenv 文件并解密", systemImage: "square.and.arrow.down") {
                                importing = true
                            }.disabled(passphrase.isEmpty)
                        }
                    } footer: {
                        Text(isExport ? "请设置独立的长口令。口令不会保存，遗失后无法恢复。" :
                             "空格也会参与验证。解密后可预览，确认前不会写入。")
                    }
                }
                if operation != nil { ProgressView("正在处理环境包…") }
                if let message { Text(message).font(.callout) }
            }
            .disabled(operation != nil)
            .navigationTitle("环境导入导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.pcenv]) { result in
            guard case let .success(url) = result else { message = "未能打开文件。"; return }
            guard !passphrase.isEmpty else { return }
            importFile(url)
        }
        .fileExporter(isPresented: $exporting, document: document,
                      contentType: .pcenv, defaultFilename: "PocketChat") { result in
            document = nil
            switch result {
            case .success: message = "已导出加密环境包。"
            case .failure: message = "未能保存环境包。"
            }
        }
        .onChange(of: phase) { _, value in
            if value == .background { reset() }
        }
        .onDisappear { if !importing { reset() } }
    }

    private func reset() {
        passphrase = ""
        confirmation = ""
        preview = nil
        operation = nil
    }

    private func exportFile() {
        guard passphrase.utf8.elementsEqual(confirmation.utf8) else {
            message = "两次输入的口令不一致。"
            return
        }
        let current = workspace.current
        let archive = EnvironmentArchive(name: current.name, region: current.region,
                                         fingerprint: current.fingerprint, exceptions: current.exceptions)
        perform { password in
            let bytes = try await Task.detached(priority: .userInitiated) {
                try archive.encrypted(passphrase: password)
            }.value
            return .export(bytes)
        }
    }

    private func importFile(_ url: URL) {
        perform { password in
            let archive = try await Task.detached(priority: .userInitiated) {
                try EncryptedDocument.read(url, passphrase: password)
            }.value
            return .preview(archive)
        }
    }

    private enum TransferResult: Sendable {
        case preview(EnvironmentArchive)
        case export(Data)
    }

    private func perform(_ work: @escaping (String) async throws -> TransferResult) {
        let password = passphrase
        reset()
        let token = UUID()
        operation = token
        message = nil
        Task {
            defer { if operation == token { operation = nil } }
            do {
                let result = try await work(password)
                guard operation == token, phase != .background else { return }
                switch result {
                case .preview(let archive): preview = archive
                case .export(let bytes):
                    document = EncryptedDocument(bytes)
                    exporting = true
                }
            } catch {
                guard operation == token else { return }
                message = (error as? EnvironmentIssue)?.errorDescription ?? "操作失败，请检查文件、口令和环境参数。"
            }
        }
    }

    private func restore(_ archive: EnvironmentArchive) {
        do {
            let profile = BrowserProfile(name: archive.name, region: archive.region, fingerprint: archive.fingerprint,
                                         exceptions: Set(archive.exceptions))
            try workspace.add(profile)
            dismiss()
        } catch { message = "无法保存新环境，请检查本机可用空间。" }
    }
}
