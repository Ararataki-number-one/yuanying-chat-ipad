import SwiftUI
import UIKit

struct Workbench: View {
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    @Environment(\.horizontalSizeClass) private var horizontal
    @Environment(\.dynamicTypeSize) private var type
    @State private var inspector = true
    @State private var drawer = false
    @State private var navigation = false
    @State private var editor = false
    @State private var sidebar = true
    @State private var searching = false

    var body: some View {
        GeometryReader { geometry in
            let wide = horizontal == .regular && geometry.size.width >= 750 && !type.isAccessibilitySize
            let triple = wide && geometry.size.width >= 980
            HStack(spacing: 0) {
                if wide && sidebar {
                    EnvironmentSidebar(create: { editor = true }, finish: {})
                        .frame(width: geometry.size.width >= 1200 ? 258 : 222)
                    rule
                }
                VStack(spacing: 0) {
                    header(wide, triple)
                    ZStack {
                        if w.busy.contains(w.current.id) {
                            ProgressView("正在清理环境")
                        } else {
                            pane.id(w.current.id)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .safeAreaInset(edge: .bottom, spacing: 2) {
                    if !wide { CompactDock { navigation = true }.padding(.horizontal, 9).padding(.vertical, 5) }
                }
                if triple && inspector {
                    rule
                    Inspector().id(w.current.id)
                        .frame(width: geometry.size.width >= 1200 ? 312 : 274).background(p.sidebar)
                        .disabled(w.busy.contains(w.current.id))
                }
            }
            .background(p.canvas.ignoresSafeArea())
        }
        .sheet(isPresented: $navigation) {
            EnvironmentSidebar(create: { editor = true }, finish: { navigation = false })
                .presentationDragIndicator(.visible)
                .sheet(isPresented: $editor) { EnvironmentEditor() }
        }
        .sheet(isPresented: Binding(get: { editor && !navigation }, set: { editor = $0 })) { EnvironmentEditor() }
        .sheet(isPresented: $drawer) {
            Inspector(close: { drawer = false }).id(w.current.id)
                .background(p.sidebar).presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $searching) {
            ScrollView {
                MemorySearchPanel(close: { searching = false }).padding(16)
            }
            .background(p.canvas)
            .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .alert("PocketChat", isPresented: Binding(get: { w.notice != nil }, set: { if !$0 { w.notice = nil } })) {
            Button("好") { w.notice = nil }
        } message: { Text(w.notice ?? "") }
    }

    private var rule: some View { Rectangle().fill(p.line).frame(width: 0.6).ignoresSafeArea() }

    @ViewBuilder private var pane: some View {
        switch w.destination {
        case .overview: Overview(create: { editor = true })
        case .browser: BrowserPanel().modifier(DownloadConfirmation())
        case .network: NetworkPanel()
        case .lab: FingerprintPanel()
        case .vault: VaultPanel()
        case .settings: SettingsPanel()
        }
    }

    private func header(_ wide: Bool, _ triple: Bool) -> some View {
        ChromeCluster {
            HStack(spacing: 10) {
                GlassButton(wide ? "sidebar.left" : "line.3.horizontal", "环境与导航") {
                    if wide { sidebar.toggle() } else { navigation = true }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(w.destination.rawValue).font(.title3.bold())
                    Menu {
                        ForEach(w.profiles) { profile in
                            Button(profile.name) { w.choose(profile, launch: w.destination == .browser) }
                        }
                        Divider()
                        Button("新建环境", systemImage: "plus") { editor = true }
                    } label: {
                        HStack(spacing: 5) {
                            Text(w.current.name)
                            Image(systemName: "chevron.down").font(.caption2.bold())
                        }.font(.subheadline).foregroundStyle(p.sub)
                    }
                }.lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                GlassButton("magnifyingglass", "全局记忆搜索") { searching = true }
                    .keyboardShortcut("k", modifiers: .command)
                if wide {
                    Button { w.show(w.destination == .browser ? .overview : .browser) } label: {
                        Label(w.destination == .browser ? "总览" : "浏览器",
                              systemImage: w.destination == .browser ? "square.grid.2x2" : "safari")
                            .font(.subheadline.weight(.medium)).padding(.horizontal, 14).frame(height: 42)
                    }.buttonStyle(.plain).liquid(Capsule())
                }
                GlassButton(triple ? "sidebar.right" : "slider.horizontal.3", "环境检查器") {
                    if triple { inspector.toggle() } else { drawer = true }
                }.disabled(w.busy.contains(w.current.id))
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
    }
}

private struct CompactDock: View {
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    var more: () -> Void
    private let items: [Destination] = [.overview, .browser, .network, .lab]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items) { item in
                Button { w.show(item) } label: {
                    icon(item.symbol, w.destination == item)
                }.accessibilityLabel(item.rawValue)
                    .accessibilityAddTraits(w.destination == item ? .isSelected : [])
            }
            Button(action: more) { icon("ellipsis", !items.contains(w.destination)) }
                .accessibilityLabel("全部功能与环境")
        }
        .buttonStyle(.plain).padding(5).frame(maxWidth: 480).liquid(Capsule())
    }
    private func icon(_ name: String, _ selected: Bool) -> some View {
        Image(systemName: name).font(.system(size: 20, weight: .medium))
            .foregroundStyle(selected ? p.accent : p.ink)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(selected ? p.accent.opacity(0.12) : Color.clear, in: Capsule())
            .contentShape(Rectangle())
    }
}

private struct EnvironmentSidebar: View {
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    @State private var query = ""
    @State private var filter = 0
    let create, finish: () -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 7) {
                HStack {
                    Image(systemName: "safari.fill").foregroundStyle(p.accent)
                    Text("PocketChat").font(.title3.bold()).minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                    GlassButton("plus", "新建环境", action: create)
                }.padding(.bottom, 12)
                ForEach(Destination.allCases) { destination in
                    Button {
                        w.show(destination)
                        finish()
                    } label: {
                        HStack {
                            Label(destination.rawValue, systemImage: destination.symbol)
                            if destination == .settings && w.updates.hasUpdate {
                                Spacer(minLength: 0)
                                StatusPill("更新", p.accent)
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(w.destination == destination ? p.accent : p.ink)
                        .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                        .background(w.destination == destination ? p.accent.opacity(0.1) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 13))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                Divider().padding(.vertical, 10)
                GlassSearch(text: $query)
                Picker("按状态筛选", selection: $filter) {
                    Text("全部").tag(0)
                    Text("运行中").tag(1)
                    Text("已配置").tag(2)
                }.pickerStyle(.segmented).padding(.vertical, 5)
                let matches = w.profiles.filter {
                    query.isEmpty || [$0.name, w.region($0), $0.fingerprint.os.rawValue].joined().localizedCaseInsensitiveContains(query)
                }
                if filter != 2 { rows(matches.filter { w.tabCount($0.id) > 0 }, "运行中") }
                if filter != 1 { rows(matches.filter { w.tabCount($0.id) == 0 }, "已配置") }
                if matches.isEmpty { Text("没有匹配的环境").font(.caption).foregroundStyle(p.sub) }
            }.padding(.horizontal, 14).padding(.vertical, 20)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(p.sidebar.ignoresSafeArea())
    }

    @ViewBuilder private func rows(_ items: [BrowserProfile], _ title: String) -> some View {
        if !items.isEmpty || filter != 0 {
            Text("\(title) · \(items.count)").font(.caption.weight(.semibold)).foregroundStyle(p.sub).padding(.top, 8)
            ForEach(items) { profile in
                Button {
                    w.choose(profile, launch: true)
                    finish()
                } label: {
                    HStack(spacing: 9) {
                        Circle().fill(w.tabCount(profile.id) > 0 ? p.good : p.sub.opacity(0.45)).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name).font(.subheadline.weight(.semibold))
                            Text("\(profile.fingerprint.os.rawValue) · \(w.region(profile))")
                                .font(.caption).foregroundStyle(p.sub)
                        }.lineLimit(1)
                        Spacer(minLength: 0)
                        if w.current.id == profile.id { Image(systemName: "checkmark").foregroundStyle(p.accent) }
                    }
                    .padding(11)
                    .background(w.current.id == profile.id ? p.card : Color.clear, in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }
}

struct AppUpdateCard: View {
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    @Environment(\.openURL) private var openURL
    @State private var copied = false

    var body: some View {
        let updates = w.updates
        Bento {
            Label("应用更新与 SideStore 源", systemImage: "arrow.down.circle").font(.headline)
            actions {
                VStack(alignment: .leading, spacing: 5) {
                    Text("当前版本 v\(updates.currentVersion)（构建 \(updates.currentBuild)）")
                        .foregroundStyle(p.sub).monospacedDigit()
                    HStack {
                        if updates.isChecking { ProgressView().controlSize(.small) }
                        Text(updates.status).fontWeight(.medium)
                            .foregroundStyle(updates.hasUpdate ? p.accent : p.ink)
                    }
                }
                Button("检查更新", systemImage: "arrow.clockwise") {
                    Task { await w.checkForUpdates() }
                }
                .buttonStyle(.bordered).disabled(updates.isChecking)
            }
            if let release = updates.latest {
                Divider()
                Text(details(release)).font(.caption.monospacedDigit()).foregroundStyle(p.sub)
                if !release.localizedDescription.isEmpty {
                    Text(release.localizedDescription).lineLimit(4)
                }
                if updates.hasUpdate {
                    actions {
                        Button("用 SideStore 一键更新", systemImage: "arrow.down.app") {
                            openURL(AppUpdater.sidestoreInstallURL(ipaURL: release.downloadURL)) { opened in
                                if !opened { w.notice = "无法打开 SideStore。可在 Safari 下载 .ipa 后手动安装。" }
                            }
                        }.buttonStyle(.borderedProminent)
                        Button("在 Safari 下载 .ipa", systemImage: "safari") {
                            openURL(release.downloadURL) { opened in
                                if !opened { openURL(AppUpdater.releasesURL) }
                            }
                        }.buttonStyle(.bordered)
                    }
                }
            }
            Divider()
            actions {
                Button("一键添加 SideStore 更新源", systemImage: "plus.circle") {
                    addSource(AppUpdater.sidestoreAddSourceURL(sourceURL: AppUpdater.sourceURL))
                }
                Button(copied ? "已复制更新源链接" : "复制更新源链接", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = AppUpdater.sourceURL.absoluteString
                    copied = true
                }
            }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
            actions {
                let altStore = AppUpdater.altstoreAddSourceURL(sourceURL: AppUpdater.sourceURL)
                if UIApplication.shared.canOpenURL(altStore) {
                    Button("添加到 AltStore") { addSource(altStore) }
                }
                Button("GitHub 发布页", systemImage: "arrow.up.right") { openURL(AppUpdater.releasesURL) }
            }.font(.footnote)
        }
        .font(.subheadline).buttonBorderShape(.capsule)
    }

    private func actions<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14, content: content).fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 10, content: content)
        }
    }

    private func details(_ release: AppUpdater.Release) -> String {
        let build = release.buildVersion.map { "（构建 \($0)）" } ?? ""
        let size = (Double(release.size) / 1_000_000).formatted(.number.precision(.fractionLength(2)))
        let checksum = release.sha256.map { " · SHA-256 \($0.prefix(12))…" } ?? ""
        return "v\(release.version)\(build) · \(size) MB\(checksum)"
    }

    private func addSource(_ url: URL) {
        openURL(url) { opened in
            if !opened { w.notice = "无法打开商店。请复制更新源链接，在 SideStore 或 AltStore 中手动添加。" }
        }
    }
}

struct EnvironmentEditor: View {
    @Environment(Workspace.self) private var w
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var region = ""
    @State private var os = FingerprintProfile.OS.iPad
    @State private var issue: String?
    var editing = false

    var body: some View {
        NavigationStack {
            Form {
                Section("环境标识") {
                    TextField("名称", text: $name)
                    TextField("地区标签（选填）", text: $region)
                }
                if !editing {
                    Section("初始指纹") {
                        Picker("操作系统", selection: $os) {
                            ForEach(FingerprintProfile.OS.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        Text("将创建独立的持久化存储和随机种子。初始线路跟随系统，可在网络与订阅库修改。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let issue { Text(issue).foregroundStyle(.red) }
            }
            .navigationTitle(editing ? "编辑环境" : "新建环境")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .onAppear { if editing { name = w.current.name; region = w.current.region } }
    }
    private func save() {
        let title = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        do {
            if editing { try w.rename(title, region: String(region.prefix(40))) }
            else {
                let profile = BrowserProfile(name: title, region: String(region.prefix(40)),
                                             fingerprint: FingerprintProfile(os: os))
                try w.add(profile)
                w.show(.overview)
            }
            dismiss()
        } catch { issue = RustCoreBridge.sanitizeDiagnosticText(raw: error.localizedDescription) }
    }
}
