import SwiftUI

struct Overview: View {
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    let create: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                let profile = w.current
                MemorySearchPanel()
                Bento {
                    HStack(spacing: 14) {
                        ZStack {
                            ForEach(0..<3) { index in
                                Circle().stroke(p.accent.opacity(0.32 - Double(index) * 0.09), lineWidth: 0.8)
                                    .padding(CGFloat(index * 7))
                            }
                            Image(systemName: "touchid").font(.system(size: 39, weight: .light))
                                .foregroundStyle(p.accent)
                        }.frame(width: 72, height: 72).background(p.accent.opacity(0.045), in: Circle())
                        VStack(alignment: .leading, spacing: 4) {
                            Text("当前环境").font(.caption).foregroundStyle(p.sub)
                            Text(profile.name).font(.title2.bold()).lineLimit(2)
                            Text("\(profile.fingerprint.os.rawValue) · \(w.region(profile))").font(.subheadline).foregroundStyle(p.sub)
                        }
                    }
                    Divider()
                    ViewThatFits(in: .horizontal) {
                        HStack { status; Spacer(); launch }
                        VStack(alignment: .leading) { status; launch }
                    }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 142), spacing: 12)], spacing: 12) {
                    MetricTile(label: "活跃环境", symbol: "square.stack", value: "\(w.activeCount)",
                               caption: "共 \(w.profiles.count) 个环境", fraction: Double(w.activeCount) / Double(w.profiles.count))
                    let total = w.profiles.filter { !$0.route.isSystem }.count
                    MetricTile(label: "独立代理", symbol: "network", value: "\(total)",
                               caption: "\(w.verifiedCount) 条已测通", fraction: Double(w.verifiedCount) / Double(max(total, 1)))
                    let enabled = profile.fingerprint.coverage
                    MetricTile(label: "指纹防护", symbol: "shield", value: "\(enabled)%",
                               caption: "当前配置开启率", fraction: Double(enabled) / 100)
                }
                HStack {
                    Text("近期环境").font(.title3.bold())
                    Spacer()
                    Button("新建", systemImage: "plus", action: create).font(.subheadline.weight(.medium))
                }.padding(.horizontal, 3)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 205), spacing: 14)], spacing: 14) {
                    ForEach(w.profiles.sorted { $0.lastUsed > $1.lastUsed }) { item in
                        Button { w.choose(item, launch: true) } label: {
                            Bento {
                                HStack {
                                    Image(systemName: device(item)).font(.title2.weight(.medium)).foregroundStyle(p.accent)
                                    Spacer()
                                    let count = w.tabCount(item.id)
                                    StatusPill(count > 0 ? "\(count) 个标签" : "已配置", count > 0 ? p.good : p.sub)
                                }
                                Text(item.name).font(.headline).lineLimit(1)
                                Text("\(item.fingerprint.os.rawValue) · \(w.region(item))")
                                    .font(.subheadline).foregroundStyle(p.sub).lineLimit(1)
                                Divider()
                                HStack {
                                    Text(item.route.isSystem ? "系统网络" : "独立代理")
                                    Spacer()
                                    Image(systemName: "arrow.up.right")
                                }.font(.caption.weight(.medium)).foregroundStyle(p.accent)
                            }
                        }.buttonStyle(.plain)
                    }
                }
            }.padding(16)
        }
    }
    private func device(_ profile: BrowserProfile) -> String {
        switch profile.fingerprint.os {
        case .iPad: "ipad"
        case .mac: "laptopcomputer"
        case .windows: "desktopcomputer"
        case .android: "smartphone"
        }
    }
    private var launch: some View {
        Button { w.show(.browser) } label: {
            Label(w.session.tabs.isEmpty ? "开始浏览" : "继续浏览", systemImage: "safari")
        }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).fixedSize()
    }
    private var status: some View {
        ViewThatFits(in: .horizontal) {
            HStack { pills }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading) { pills }
        }
    }
    @ViewBuilder private var pills: some View {
            StatusPill("已隔离", p.accent)
            if w.session.failure != nil { StatusPill("异常", p.bad) }
            else if !w.current.route.isSystem && w.reading != nil { StatusPill("代理已核验", p.good) }
            else if !w.session.tabs.isEmpty { StatusPill("运行中", p.good) }
    }
}

struct Inspector: View {
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    var close: (() -> Void)?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("环境检查器").font(.headline)
                    Spacer()
                    if let close { Button("完成", action: close) }
                }.padding(.horizontal, 4)
                Bento {
                    Label(w.current.name, systemImage: "lock.shield").font(.headline)
                    StatusPill("已隔离", p.accent)
                    Text("独立 WebKit 存储").font(.caption).foregroundStyle(p.sub)
                }
                Bento {
                    section("网络出口", .network)
                    Text(w.current.route.diagnosticSummary).font(.subheadline).foregroundStyle(p.sub)
                    if let reading = w.reading {
                        Text(reading.diagnosticSummary).monospacedDigit()
                        if let date = w.session.measuredAt {
                            Text(date, style: .relative).font(.caption2).foregroundStyle(p.sub)
                        }
                    } else if let error = w.session.failure {
                        StatusPill("异常", p.bad)
                        Text(error).font(.caption).foregroundStyle(p.bad)
                    }
                    Button(w.measuring ? "检测中…" : "通过 Cloudflare 测速") { w.measure() }
                        .buttonStyle(.bordered).disabled(w.measuring)
                }
                Bento {
                    section("指纹参数", .lab)
                    let f = w.current.fingerprint
                    Text("\(f.os.rawValue) · \(f.cpu) 核 · \(f.memory) GB")
                    Text("\(f.width) × \(f.height) · \(f.dpr.formatted())x").monospacedDigit()
                    Text(f.languages.joined(separator: " · ")).foregroundStyle(p.sub)
                    Text(f.timeZone).foregroundStyle(p.sub)
                    Button(w.inspecting ? "正在自检…" : "运行指纹实时自检") { w.inspect() }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).disabled(w.inspecting)
                    if let failure = w.session.inspectionError {
                        Text(failure).font(.caption).foregroundStyle(p.bad)
                    }
                    if !w.probes.isEmpty {
                        Text("通过 \(w.probes.filter(\.passed).count) / \(w.probes.count)").font(.headline.monospacedDigit())
                        ForEach(w.probes) { result in
                            DisclosureGroup {
                                Text(result.detail).font(.caption).textSelection(.enabled)
                            } label: {
                                let unavailable = result.status == "warn"
                                Label(result.name, systemImage: unavailable ? "questionmark.circle" :
                                    (result.passed ? "checkmark.circle" : "exclamationmark.circle"))
                                    .foregroundStyle(unavailable ? p.sub : (result.passed ? p.good : p.bad))
                            }
                        }
                    }
                }
                Bento {
                    section("登录与凭据", .vault)
                    VaultQuickActions()
                }
            }.font(.subheadline).padding(.horizontal, 12).padding(.vertical, 22)
        }
    }
    private func section(_ title: String, _ target: Destination) -> some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            Button("管理") { close?(); w.show(target) }.font(.subheadline)
        }
    }
}

struct SettingsPanel: View {
    @AppStorage("appearance") private var appearance = Appearance.system
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    @Environment(\.colorScheme) private var scheme
    @State private var confirm = false
    @State private var deleting = false
    @State private var editing = false
    @State private var transferring = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                AppUpdateCard()
                MemorySettings()
                Bento {
                    Label("引擎状态", systemImage: "cpu").font(.headline)
                    Text(RustCoreBridge.engineStatus).font(.subheadline.weight(.semibold))
                        .foregroundStyle(p.accent).fixedSize(horizontal: false, vertical: true)
                    Text(RustCoreBridge.usesRust ? "17 项指纹自检 · 62 条拦截规则" : "19 项指纹自检 · 19 条第三方域名规则")
                        .font(.subheadline).foregroundStyle(p.sub)
                    Divider()
                    Button { transferring = true } label: {
                        Label("环境导入导出（.pcenv v2）", systemImage: "lock.doc")
                    }
                    .disabled(w.busy.contains(w.current.id))
                }
                Bento {
                    Text("界面外观").font(.headline)
                    ForEach(Appearance.allCases) { theme in
                        let colors = theme.resolve(scheme)
                        Button { appearance = theme } label: {
                            HStack {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 11).fill(colors.canvas)
                                    RoundedRectangle(cornerRadius: 7).fill(colors.card).padding(5)
                                    Capsule().fill(colors.accent).frame(width: 22, height: 6)
                                }.frame(width: 52, height: 38).overlay(RoundedRectangle(cornerRadius: 11).stroke(p.line))
                                Text(theme.label)
                                Spacer()
                                if theme == appearance { Image(systemName: "checkmark.circle.fill").foregroundStyle(p.accent) }
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
                Bento {
                    Text("当前环境").font(.headline)
                    Text(w.current.name)
                    Button("修改名称与地区") { editing = true }
                    Button("关闭全部标签") { w.session.close(Set(w.session.tabs.map(\.id))) }
                        .disabled(w.session.tabs.isEmpty)
                    Divider()
                    Button("重置登录和网站数据", role: .destructive) { deleting = false; confirm = true }
                    Button("删除此环境", role: .destructive) { deleting = true; confirm = true }
                        .disabled(w.profiles.count == 1)
                    Text("至少保留一个环境。清理前请等待下载和 Cookie 写入结束。")
                        .font(.footnote).foregroundStyle(p.sub)
                }
                Bento {
                    Text("站点白名单").font(.headline)
                    Text(RustCoreBridge.usesRust ? "放行当前环境中列出的顶层域名及其子域名。" :
                         "仅放行当前环境中完全匹配的顶层域名。在地址栏菜单中可为当前网站切换。")
                        .font(.footnote).foregroundStyle(p.sub)
                    ForEach(w.current.exceptions.sorted(), id: \.self) { host in
                        HStack {
                            Text(host)
                            Spacer()
                            Button("移除", role: .destructive) { w.toggleException(host) }
                        }
                    }
                }
            }.padding(16)
        }
        .sheet(isPresented: $transferring) { EnvironmentTransfer() }
        .sheet(isPresented: $editing) { EnvironmentEditor(editing: true) }
        .confirmationDialog(deleting ? "永久删除「\(w.current.name)」？" : "清空「\(w.current.name)」的网站数据？",
                            isPresented: $confirm, titleVisibility: .visible) {
            Button(deleting ? "删除环境" : "重置登录", role: .destructive) { w.reset(delete: deleting) }
            Button("取消", role: .cancel) {}
        } message: {
            Text(deleting ? "此环境的记忆、标签、网站数据、密码本、订阅节点和下载文件均会被删除。此操作无法撤销。" :
                    "将关闭标签，清空历史、Cookie、缓存和网站存储。保留书签、笔记、环境配置、密码本与下载文件。")
        }
    }
}

private struct MemorySettings: View {
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    @State private var clearing = false

    var body: some View {
        Bento {
            Label("留白记忆", systemImage: "books.vertical").font(.headline)
            Toggle("在本机记录浏览历史", isOn: Binding(
                get: { w.memory.recordHistory }, set: { w.memory.recordHistory = $0 }
            ))
            Text("所有环境共用此开关。每个环境最多保留 200 条历史，链接会去掉查询参数和片段。关闭后保留已有记录。")
                .font(.footnote).foregroundStyle(p.sub)
            Button("清除当前环境的历史", role: .destructive) { clearing = true }
                .confirmationDialog("清除「\(w.current.name)」的浏览历史？", isPresented: $clearing, titleVisibility: .visible) {
                    Button("清除历史", role: .destructive) {
                        let task = w.memory.clear(w.current.id, historyOnly: true)
                        Task { w.notice = await task.value ? "历史已清除。" : "清除失败，请稍后重试。" }
                    }
                    Button("取消", role: .cancel) {}
                }
        }
    }
}
