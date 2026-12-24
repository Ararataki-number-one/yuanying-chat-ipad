import SwiftUI

struct NetworkPanel: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        NetworkEditor(environmentID: workspace.current.id)
            .id(workspace.current.id)
    }
}

private enum NetworkMode: String, CaseIterable {
    case system = "系统", manual = "独立代理", library = "订阅库"
}

private enum NetworkAction {
    case route(ProxyRoute, String, String)
    case fetch(URL)
    case clear

    var title: String {
        switch self {
        case .route: return "切换当前环境的网络？"
        case .fetch: return "导入此订阅并替换节点库？"
        case .clear: return "清空此环境的节点库？"
        }
    }

    var message: String {
        switch self {
        case .route(let route, let user, _):
            let insecure = !user.isEmpty && [.http, .socks5].contains(route.kind)
            let warning = insecure ? "\n该代理的认证信息可能以明文传输，请仅在可信网络中使用。" : ""
            return "\(route.summary)\n将关闭当前环境的标签页，登录数据会保留。\(warning)"
        case .fetch(let url):
            let warning = url.scheme?.lowercased() == "http" ? "\n明文 HTTP 会暴露订阅令牌和节点内容。" : ""
            return "连接 \(url.host ?? "")，成功后替换此环境的节点库。已挂载线路保持不变。\(warning)"
        case .clear:
            return "本地保存的订阅节点和凭据副本将被移除，已挂载线路保持不变。"
        }
    }
}

private struct NetworkEditor: View {
    let environmentID: UUID
    @Environment(Workspace.self) private var workspace
    @Environment(\.palette) private var palette
    @State private var mode = NetworkMode.system
    @State private var kind = ProxyKind.socks5
    @State private var host = ""
    @State private var port = ""
    @State private var user = ""
    @State private var secret = ""
    @State private var link = ""
    @State private var filter = ""
    @State private var nodes = [ProxyNode]()
    @State private var pending: NetworkAction?
    @State private var importing: URL?
    @State private var libraryError = false

    private var visibleNodes: [ProxyNode] {
        guard !filter.isEmpty else { return nodes }
        return nodes.filter {
            $0.name.localizedCaseInsensitiveContains(filter) || $0.protocolName.localizedCaseInsensitiveContains(filter)
                || $0.regionLabel.localizedCaseInsensitiveContains(filter)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                connection
                Picker("配置方式", selection: $mode) {
                    ForEach(NetworkMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                switch mode {
                case .system: systemSettings
                case .manual: manualSettings
                case .library: librarySettings
                }
            }
            .textFieldStyle(.roundedBorder)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(16)
        }
        .onAppear(perform: prepare)
        .task(id: importing) {
            if let url = importing { await replaceLibrary(from: url) }
        }
        .alert(pending?.title ?? "", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { action in
            Button("确认", role: .destructive) { perform(action) }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(RustCoreBridge.sanitizeDiagnosticText(raw: action.message))
        }
    }

    private var connection: some View {
        Bento {
            Label("当前线路", systemImage: "point.3.connected.trianglepath.dotted").font(.headline)
            Text(workspace.current.route.diagnosticSummary).font(.subheadline.monospacedDigit())
                .foregroundStyle(palette.sub)
            Divider()
            if let result = workspace.reading {
                Text(result.diagnosticSummary)
                    .font(.subheadline.monospacedDigit()).foregroundStyle(palette.accent)
                dnsDiagnostics(result)
            } else if let error = workspace.session.failure {
                Text(RustCoreBridge.sanitizeDiagnosticText(raw: error)).font(.subheadline).foregroundStyle(palette.bad)
            }
            Button {
                workspace.measure()
            } label: {
                Label(workspace.measuring ? "正在检测…" : "检测出口与延迟", systemImage: "gauge.with.needle")
            }
            .buttonStyle(.bordered).disabled(workspace.measuring)
            Text("通过当前线路访问 Cloudflare，测量完整 HTTPS 请求耗时。仅显示出口地区，不保留出口 IP。")
                .font(.caption).foregroundStyle(palette.sub)
        }
    }

    @ViewBuilder private func dnsDiagnostics(_ result: ExitReading) -> some View {
        // Cloudflare trace does not report DNS transport or resolver location. Keep
        // both unknown and do not infer DNS protection from a successful HTTPS probe.
        let route = workspace.current.route
        let risk = RustCoreBridge.evaluateDnsLeakRisk(dnsServers: [], proxyActive: !route.isSystem,
                                                       dohEnabled: false, observedExitCountry: result.countryCode)
        let message = RustCoreBridge.sanitizeDiagnosticText(raw: risk.explanation)
        Text(message).font(.caption).foregroundStyle(palette.sub)
        let report = [route.diagnosticSummary, result.diagnosticSummary, message].joined(separator: "\n")
        ShareLink(item: RustCoreBridge.sanitizeDiagnosticText(raw: report)) {
            Label("分享脱敏诊断", systemImage: "square.and.arrow.up")
        }
        .font(.subheadline)
    }

    private var systemSettings: some View {
        Bento {
            Label("跟随系统网络", systemImage: "wifi").font(.headline)
            Text("使用系统当前的网络、代理或 VPN。切换回系统网络会移除此环境的独立代理凭据。")
                .font(.subheadline).foregroundStyle(palette.sub)
            Button("使用系统网络") { pending = .route(ProxyRoute(), "", "") }
                .buttonStyle(.borderedProminent).disabled(workspace.current.route.isSystem)
        }
    }

    private var manualSettings: some View {
        Bento {
            Label("独立代理", systemImage: "network").font(.headline)
            Picker("协议", selection: $kind) {
                Text("HTTP").tag(ProxyKind.http)
                Text("HTTPS").tag(ProxyKind.https)
                Text("SOCKS5").tag(ProxyKind.socks5)
            }.pickerStyle(.segmented)
            TextField("IP 或主机名", text: $host).keyboardType(.URL)
            TextField("端口", text: $port).keyboardType(.numberPad)
            TextField("用户名（可选）", text: $user)
            SecureField("密码（可选）", text: $secret)
            Text("认证信息保存在本机钥匙串。重新应用时需重新输入，留空将移除之前的认证。")
                .font(.caption).foregroundStyle(palette.sub)
            Button("应用到当前环境") {
                do { pending = .route(try ProxyRoute.endpoint(kind, host, port), user, secret) }
                catch { workspace.notice = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
            }
            .buttonStyle(.borderedProminent)
            Divider()
            gateway
        }
    }

    private var gateway: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Mihomo 网关").font(.subheadline.weight(.semibold))
            Text("VLESS、Hysteria2 等需经本机或局域网 Mihomo 代理端口或 PacketTunnel 扩展转发。先在网关选择节点，再填写其开放的 SOCKS5 或 HTTP 端口。")
                .font(.caption).foregroundStyle(palette.sub)
            gatewayActions
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder private var gatewayActions: some View {
        Button("填入本机代理端口") { useGateway("127.0.0.1:7890") }
        HStack {
            Text("局域网地址与端口").font(.caption)
            PasteButton(payloadType: String.self) { values in
                if let value = values.first { useGateway(value) }
            }
            .controlSize(.small)
            .accessibilityLabel("粘贴局域网代理地址与端口")
        }
    }

    @ViewBuilder private var librarySettings: some View {
        Bento {
            Label("Clash / Mihomo", systemImage: "tray.and.arrow.down").font(.headline)
            SecureField("粘贴 HTTP(S) 订阅链接", text: $link).keyboardType(.URL)
            if importing != nil {
                ProgressView("正在读取节点…")
                Button("取消导入") { importing = nil }
            } else {
                Button("导入订阅") {
                    do { pending = .fetch(try SubscriptionLink.clean(link)) }
                    catch { workspace.notice = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
                }.buttonStyle(.borderedProminent).disabled(link.isEmpty)
            }
            #if canImport(PocketCoreFFI)
            Text("Rust 直接下载 YAML，不使用环境代理或系统 HTTP 代理。取消后会丢弃结果，已发出的请求可能继续至超时。")
                .foregroundStyle(palette.sub).font(.caption)
            #else
            Text("通过系统网络下载 YAML，不使用当前环境的独立代理。")
                .foregroundStyle(palette.sub).font(.caption)
            #endif
            Text("最多 16 MiB。节点库按环境加密保存，不保留原始链接。")
                .foregroundStyle(palette.sub).font(.caption)
            if !nodes.isEmpty || libraryError {
                Button("清空节点库", role: .destructive) { pending = .clear }
                    .disabled(importing != nil)
            }
            Divider()
            gateway
        }
        if !nodes.isEmpty {
            TextField("按名称、协议或地区搜索 \(nodes.count) 个节点", text: $filter)
            Text("地区根据节点名称和主机名推测，以实际检测的出口为准。")
                .font(.caption).foregroundStyle(palette.sub)
            ForEach(visibleNodes) { node in
                nodeRow(node)
            }
            if !filter.isEmpty && visibleNodes.isEmpty {
                Text("没有匹配的节点").foregroundStyle(palette.sub)
            }
        }
    }

    private func nodeRow(_ node: ProxyNode) -> some View {
        Bento {
            HStack {
                Text(RustCoreBridge.sanitizeDiagnosticText(raw: node.name)).font(.headline).lineLimit(2)
                Spacer()
                StatusPill(node.regionLabel, node.regionLabel == "未知" ? palette.sub : palette.accent)
            }
            if let route = node.endpoint {
                Text(RustCoreBridge.sanitizeDiagnosticText(raw: route.summary))
                    .font(.caption.monospacedDigit()).foregroundStyle(palette.sub)
                Button("挂载此节点") { pending = .route(route, node.username, node.password) }
                    .buttonStyle(.bordered)
            } else {
                Text(RustCoreBridge.sanitizeDiagnosticText(raw: "\(node.protocolName) · 需网关转发"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.sub)
                gatewayActions
            }
        }
    }

    private func prepare() {
        let route = workspace.current.route
        mode = route.isSystem ? .system : .manual
        if !route.isSystem {
            kind = route.kind
            host = route.host
            port = String(route.port)
        }
        do { nodes = try NetworkLibrary.load(environmentID) }
        catch {
            libraryError = true
            workspace.notice = NetworkIssue.library.localizedDescription
        }
    }

    private func useGateway(_ address: String) {
        guard let route = try? ProxyRoute.gateway(address) else {
            workspace.notice = "请粘贴主机名或 IP 与端口。支持 HTTP、HTTPS 或 SOCKS5 地址，不含账号和密码。"
            return
        }
        user = ""
        secret = ""
        host = route.host
        port = String(route.port)
        kind = route.kind
        mode = .manual
    }

    private func perform(_ action: NetworkAction) {
        guard workspace.current.id == environmentID else { return }
        do {
            switch action {
            case .route(let route, let username, let password):
                try NetworkBridge.install(route, username: username, password: password, in: workspace)
                user = ""
                secret = ""
                if !route.isSystem {
                    host = route.host
                    port = String(route.port)
                    kind = route.kind
                }
            case .fetch(let url):
                link = ""
                importing = url
            case .clear:
                try NetworkLibrary.clear(environmentID)
                libraryError = false
                nodes.removeAll()
            }
        } catch { workspace.notice = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
    }

    private func replaceLibrary(from url: URL) async {
        do {
            let result = try await NetworkTransfer.subscription(url)
            guard !Task.isCancelled, workspace.current.id == environmentID, importing == url else { return }
            try NetworkLibrary.save(result, for: environmentID)
            filter = ""
            libraryError = false
            nodes = result
        } catch {
            guard !Task.isCancelled, workspace.current.id == environmentID, importing == url else { return }
            workspace.notice = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription)
        }
        importing = nil
    }
}
