import SwiftUI
import WebKit

struct VaultPanel: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VaultBook(id: workspace.current.id)
                Bento {
                    Label("登录 Cookie", systemImage: "externaldrive").font(.headline)
                    Text("可导入 JSON 或 Netscape 文件。账号数据仅写入当前环境，导入后请刷新网页。")
                        .font(.subheadline).foregroundStyle(palette.sub)
                    VaultCookies(id: workspace.current.id)
                }
                DownloadSection()
            }
            .padding(16)
        }
    }
}

struct VaultQuickActions: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("登录 Cookie", systemImage: "externaldrive").font(.headline)
            VaultCookies(id: workspace.current.id)
            Divider()
            VaultFill(id: workspace.current.id)
        }
        .id(workspace.current.id)
    }
}

private struct VaultFill: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.scenePhase) private var phase
    @State private var choices: [SavedLogin] = []
    @State private var choosing = false
    @State private var working = false
    @State private var message: String?
    let id: UUID

    var body: some View {
        Button {
            guard let web = workspace.webView, let url = web.url, let origin = VaultOrigin.parse(url.absoluteString)
            else { message = LoginIssue.origin.errorDescription; return }
            working = true
            message = nil
            Task {
                defer { working = false }
                do {
                    try await KeyVault.authenticate("将已保存的密码填入 \(origin)")
                    guard workspace.current.id == id, web === workspace.webView,
                          !workspace.busy.contains(id), phase != .background else { return }
                    guard let current = web.url,
                          RustCoreBridge.vaultOriginMatches(savedOrigin: origin, currentUrl: current.absoluteString)
                    else { throw LoginIssue.origin }
                    let candidates = try KeyVault.logins(for: id).filter {
                        !$0.password.isEmpty && RustCoreBridge.vaultOriginMatches(savedOrigin: $0.origin, currentUrl: origin)
                    }
                    if candidates.count == 1 {
                        try await candidates[0].fill(web)
                        message = "已填写，请核对后提交。"
                    } else if candidates.isEmpty {
                        throw LoginIssue.missing
                    } else {
                        choices = candidates
                        choosing = true
                    }
                } catch { message = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
            }
        } label: {
            Label("密码本填充", systemImage: "key.fill")
        }
        .disabled(working || workspace.busy.contains(id))
        .confirmationDialog("选择要填入的账号", isPresented: $choosing, titleVisibility: .visible) {
            ForEach(choices) { login in
                Button(login.user) {
                    guard workspace.current.id == id, !workspace.busy.contains(id) else { return }
                    Task {
                        do {
                            try await login.fill(workspace.webView)
                            message = "已填写，请核对后提交。"
                        } catch { message = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
                    }
                }
            }
        }
        .onChange(of: choosing) { _, showing in if !showing { choices = [] } }
        .onChange(of: phase) { _, value in if value == .background { choosing = false; choices = [] } }
        if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
    }
}

private struct VaultBook: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.palette) private var palette
    @Environment(\.scenePhase) private var phase
    @State private var entries: [SavedLogin]?
    @State private var draft: SavedLogin?
    @State private var deletion: SavedLogin?
    @State private var authenticating = false
    @State private var message: String?
    @State private var session = UUID()
    let id: UUID

    var body: some View {
        Bento {
            HStack {
                Label("密码本", systemImage: "key").font(.headline)
                Spacer()
                if entries != nil {
                    Button("锁定") { lock() }
                }
            }
            if let entries {
                ForEach(entries) { login in
                    Divider()
                    row(login)
                }
                Button {
                    let origin = workspace.webView?.url.flatMap { VaultOrigin.parse($0.absoluteString) } ?? ""
                    draft = SavedLogin(origin: origin, user: "", password: "", otp: nil)
                } label: {
                    Label("添加凭据", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                Text("仅填充当前标签中同一 HTTPS 来源的登录表单。页面可读取已填入的内容。")
                    .font(.footnote).foregroundStyle(palette.sub)
            } else {
                Text("账号、密码和动态口令密钥保存在此设备的钥匙串中。切换环境或进入后台后自动锁定。")
                    .font(.subheadline).foregroundStyle(palette.sub)
                Button("验证并解锁") { unlock() }
                    .buttonStyle(.borderedProminent).disabled(authenticating)
            }
            if let message { Text(message).font(.footnote).foregroundStyle(palette.sub) }
        }
        .disabled(workspace.busy.contains(id))
        .sheet(item: $draft) { item in
            VaultEditor(item: item) { updated in
                var next = entries ?? []
                next.removeAll { $0.id == updated.id }
                next.append(updated)
                try save(next)
            }
        }
        .alert("删除这条凭据？", isPresented: Binding(
            get: { deletion != nil },
            set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { item in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                do { try save((entries ?? []).filter { $0.id != item.id }) }
                catch { message = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
            }
        } message: { item in
            Text("将同时移除 \(item.user) 的本地密码与动态口令密钥。")
        }
        .onChange(of: phase) { _, value in if value == .background { lock() } }
        .onDisappear { lock() }
        .privacySensitive()
    }

    private func row(_ login: SavedLogin) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(login.user).font(.headline)
                Spacer()
                Menu {
                    Button("编辑") { draft = login }
                    Button("删除", role: .destructive) { deletion = login }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                }.accessibilityLabel("管理凭据")
            }
            Text(login.origin).font(.subheadline).foregroundStyle(palette.sub)
            if let otp = login.otp {
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    HStack {
                        let token = try? RustCoreBridge.totp(otp, at: tick.date)
                        Text(token?.code ?? "密钥不可用")
                            .font(.title3.bold().monospacedDigit()).foregroundStyle(palette.accent)
                        Text("\(token?.remaining ?? 0) 秒")
                            .font(.footnote.monospacedDigit()).foregroundStyle(palette.sub)
                    }
                }
            }
            if !login.password.isEmpty {
                Button("填入当前标签") {
                    Task {
                        guard entries != nil, workspace.current.id == id else { return }
                        do {
                            try await login.fill(workspace.webView)
                            message = "已填写，请核对后提交。"
                        } catch { message = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
                    }
                }
            }
        }
    }

    private func unlock() {
        authenticating = true
        let token = session
        Task {
            defer { authenticating = false }
            do {
                try await KeyVault.authenticate("查看此环境的账号与动态验证码")
                guard session == token, workspace.current.id == id, !workspace.busy.contains(id) else { return }
                entries = try KeyVault.logins(for: id)
                message = nil
            } catch { message = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
        }
    }

    private func save(_ values: [SavedLogin]) throws {
        guard entries != nil, workspace.current.id == id, !workspace.busy.contains(id) else { throw LoginIssue.locked }
        try KeyVault.save(values, for: id)
        entries = values
    }

    private func lock() {
        session = UUID()
        entries = nil
        draft = nil
        deletion = nil
        message = nil
    }
}

private struct VaultEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var item: SavedLogin
    let save: (SavedLogin) throws -> Void
    @State private var base32 = ""
    @State private var digits = 6
    @State private var period = 30
    @State private var algorithm = OTP.Algorithm.sha1
    @State private var removeOTP = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("登录信息") {
                    TextField("https:// 站点", text: $item.origin).keyboardType(.URL)
                    TextField("账号", text: $item.user)
                    SecureField("密码", text: $item.password)
                }
                Section("动态口令 · RFC 6238") {
                    if item.otp != nil {
                        Toggle("移除现有密钥", isOn: $removeOTP)
                    }
                    if !removeOTP {
                        SecureField(item.otp == nil ? "Base32 密钥（可选）" : "留空保留原密钥及参数", text: $base32)
                        if !base32.isEmpty {
                            Picker("算法", selection: $algorithm) {
                                ForEach(OTP.Algorithm.allCases, id: \.self) { value in Text(value.rawValue).tag(value) }
                            }
                            Picker("位数", selection: $digits) {
                                Text("6").tag(6)
                                Text("8").tag(8)
                            }
                            Stepper("周期 \(period) 秒", value: $period, in: 5...120, step: 5)
                        }
                    }
                }
                if let errorText { Text(errorText).foregroundStyle(.red) }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("登录凭据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { commit() } }
            }
        }
    }

    private func commit() {
        do {
            var next = item
            if removeOTP { next.otp = nil }
            else if !base32.isEmpty {
                next.otp = try OTP(base32: base32, algorithm: algorithm, digits: digits, period: period)
            }
            guard let origin = VaultOrigin.parse(next.origin), !next.user.isEmpty,
                  next.otp != nil || !next.password.isEmpty else { throw LoginIssue.invalid }
            next.origin = origin
            try save(next)
            dismiss()
        } catch { errorText = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
    }
}
