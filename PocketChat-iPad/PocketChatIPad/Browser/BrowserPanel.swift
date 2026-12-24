import SwiftUI
import WebKit

struct BrowserPanel: View {
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    @State private var grid = false

    var body: some View {
        Group {
            if let tab = w.session.active {
                VStack(spacing: 0) {
                    GeometryReader { bounds in
                        AddressChrome(tab: tab, narrow: bounds.size.width < 560) {
                            tab.capture()
                            grid = true
                        }
                    }
                    .frame(height: 52)
                    .padding(.horizontal, 8)
                    if w.session.tabs.count > 1 { strip(tab) }
                    ZStack(alignment: .top) {
                        WebSurface(tab: tab).id(tab.id)
                            .modifier(PagePrompt(tab: tab))
                        if tab.home && !tab.loading {
                            ScrollView {
                                VStack(spacing: 14) {
                                    Image(systemName: "safari").font(.system(size: 52, weight: .light)).foregroundStyle(p.accent)
                                    Text(w.current.name).font(.title2.bold())
                                    Text("输入网址或用 DuckDuckGo 搜索").font(.subheadline).foregroundStyle(p.sub)
                                    StatusPill("已隔离", p.good)
                                }.multilineTextAlignment(.center).padding(.horizontal).padding(.top, 56)
                            }.frame(maxWidth: .infinity).background(p.canvas)
                        }
                        if let problem = tab.error {
                            ContentUnavailableView {
                                Label("无法载入页面", systemImage: "exclamationmark.triangle")
                            } description: { Text(problem) } actions: {
                                Button("重试") { tab.retry() }.buttonStyle(.bordered)
                            }.background(p.canvas)
                        }
                        if tab.loading { ProgressView(value: tab.progress).progressViewStyle(.linear) }
                    }.clipped()
                }.id(tab.id)
            } else {
                ContentUnavailableView {
                    Label("没有打开的标签页", systemImage: "square.on.square")
                } description: {
                    Text("此环境的网站数据已保留。")
                } actions: {
                    Button("新建标签页") { w.open() }.buttonStyle(.borderedProminent)
                }
            }
        }
        .sheet(isPresented: $grid) { TabGrid() }
    }

    private func strip(_ active: BrowserTab) -> some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(w.session.tabs, id: \.id) { tab in
                        HStack(spacing: 3) {
                            Button {
                                active.capture()
                                w.session.select(tab)
                            } label: { Text(tab.title).lineLimit(1).frame(maxWidth: 156) }
                            Button { w.session.close([tab.id]) } label: {
                                Image(systemName: "xmark").frame(width: 28, height: 32)
                            }.accessibilityLabel("关闭标签页")
                        }
                        .font(.caption.weight(.medium)).padding(.leading, 12)
                        .foregroundStyle(tab === active ? p.accent : p.sub)
                        .background(tab === active ? p.accent.opacity(0.1) : p.card, in: Capsule())
                        .id(tab.id)
                    }
                    Button("新建", systemImage: "plus") { w.open() }.font(.caption)
                }.buttonStyle(.plain).padding(.horizontal, 10).padding(.vertical, 6)
            }.scrollIndicators(.hidden)
                .onAppear { reader.scrollTo(active.id) }
        }
    }
}

private struct PagePrompt: ViewModifier {
    let tab: BrowserTab
    @State private var text = ""

    func body(content: Content) -> some View {
        content
            .alert(tab.dialog?.title ?? "", isPresented: Binding(
                get: { tab.dialog != nil }, set: { _ in }
            ), presenting: tab.dialog) { dialog in
                if dialog.kind == .prompt {
                    TextField("网页输入", text: $text)
                }
                if dialog.kind != .alert {
                    Button("取消", role: .cancel) { tab.answer(nil) }
                }
                Button("确定") { tab.answer(dialog.kind == .prompt ? text : "") }
            } message: { dialog in Text(dialog.message) }
            .onChange(of: tab.dialog?.initial, initial: true) { _, value in text = value ?? "" }
            .onDisappear { tab.answer(nil) }
    }
}

private struct AddressChrome: View {
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    let tab: BrowserTab
    let narrow: Bool
    let grid: () -> Void
    @State private var text = ""
    @FocusState private var editing: Bool
    @State private var bookmark: MemoryEntry?

    var body: some View {
        ChromeCluster {
            HStack(spacing: 6) {
                if !narrow {
                    HStack(spacing: 0) {
                        Button { tab.webView.goBack() } label: { Image(systemName: "chevron.left").frame(width: 39, height: 42) }
                            .disabled(!tab.back).accessibilityLabel("后退")
                        Button { tab.webView.goForward() } label: { Image(systemName: "chevron.right").frame(width: 39, height: 42) }
                            .disabled(!tab.forward).accessibilityLabel("前进")
                    }.buttonStyle(.plain).liquid(Capsule())
                }
                HStack(spacing: 3) {
                    if !editing {
                        Image(systemName: tab.home ? "magnifyingglass" : tab.webView.hasOnlySecureContent ? "lock.fill" : "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(p.sub)
                    }
                    TextField("搜索或输入网址", text: $text).focused($editing)
                        .font(.subheadline).keyboardType(.webSearch).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().submitLabel(.go).onSubmit {
                            tab.visit(text)
                            editing = false
                        }
                    Button {
                        if editing { text = "" }
                        else if tab.loading { tab.webView.stopLoading() }
                        else { tab.retry() }
                    } label: {
                        Image(systemName: editing || tab.loading ? "xmark" : "arrow.clockwise")
                            .font(.subheadline).frame(width: 33, height: 42)
                    }.accessibilityLabel(editing ? "清空输入" : tab.loading ? "停止" : "重新载入")
                }
                .padding(.leading, 13).padding(.trailing, 4).liquid(Capsule())
                Button(action: grid) {
                    HStack(spacing: 3) {
                        Image(systemName: "square.on.square")
                        Text("\(w.session.tabs.count)").monospacedDigit()
                    }.font(.subheadline.weight(.medium)).padding(.horizontal, 11).frame(height: 42)
                }.buttonStyle(.plain).liquid(Capsule()).accessibilityLabel("管理标签页")
                actions
            }
        }
        .onChange(of: tab.address, initial: true) { _, _ in if !editing { sync() } }
        .sheet(item: $bookmark) { MemoryEditor(entry: $0) }
        .onChange(of: editing) { _, focused in
            if focused { text = tab.home ? "" : tab.address }
            else { sync() }
        }
    }

    private func sync() {
        text = tab.home ? "" : tab.address
    }

    private var actions: some View {
        Menu {
            Button("新建标签页", systemImage: "plus") { tab.capture(); w.open() }
            Button("添加书签", systemImage: "bookmark") {
                guard let url = tab.webView.url,
                      let page = MemoryEntry.page(url, title: tab.title, environment: tab.environment, bookmark: true)
                else {
                    w.notice = "此页不是普通网页，或链接可能含有敏感信息，无法添加书签。"
                    return
                }
                bookmark = page
            }.disabled(tab.home || !tab.ready)
            if narrow {
                Button("后退", systemImage: "chevron.left") { tab.webView.goBack() }.disabled(!tab.back)
                Button("前进", systemImage: "chevron.right") { tab.webView.goForward() }.disabled(!tab.forward)
            }
            Button(tab.desktop ? "切换移动布局" : "请求桌面布局", systemImage: "desktopcomputer") {
                tab.desktop.toggle()
                tab.webView.reload()
            }
            Menu("缩放 \(Int((tab.zoom * 100).rounded()))%") {
                ForEach([50, 75, 90, 100, 110, 125, 150, 175, 200], id: \.self) { amount in
                    Button("\(amount)%") { tab.zoom = Double(amount) / 100 }
                }
            }
            if let host = BrowserPolicy.allowedHost(tab.webView.url?.host ?? "") {
                let allowed = w.current.exceptions.contains(host)
                Button(allowed ? "恢复拦截 · \(host)" : "加入白名单 · \(host)", systemImage: "shield") {
                    w.toggleException(host)
                }
            }
            Button("凭据与下载", systemImage: "arrow.down.circle") { w.show(.vault) }
            Button("关闭标签页", systemImage: "xmark", role: .destructive) { w.session.close([tab.id]) }
        } label: {
            Image(systemName: "ellipsis").frame(width: 42, height: 42)
        }.liquid(Circle()).accessibilityLabel("浏览选项")
    }
}

private struct TabGrid: View {
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    @Environment(\.dismiss) private var dismiss
    @State private var marked = Set<UUID>()
    @State private var selecting = false
    @State private var confirm = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 138), spacing: 14)], spacing: 14) {
                    ForEach(w.session.tabs, id: \.id) { tab in
                        tile(tab)
                    }
                }.padding(16)
            }
            .background(p.canvas)
            .navigationTitle("\(w.session.tabs.count) 个标签页").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(selecting ? "取消" : "选择") { selecting.toggle(); marked.removeAll() }
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                ToolbarItemGroup(placement: .bottomBar) {
                    if selecting {
                        Button("全选") { marked = Set(w.session.tabs.map(\.id)) }
                        Spacer()
                        Button("关闭 \(marked.count) 项", role: .destructive) { confirm = true }.disabled(marked.isEmpty)
                    } else {
                        Button("新建标签页", systemImage: "plus") { w.open(); dismiss() }
                    }
                }
            }
            .confirmationDialog("关闭所选标签页？", isPresented: $confirm) {
                Button("确认关闭", role: .destructive) {
                    w.session.close(marked)
                    marked.removeAll()
                    selecting = false
                    if w.session.tabs.isEmpty { dismiss() }
                }
            }
        }
    }

    private func tile(_ tab: BrowserTab) -> some View {
        Button {
            if selecting {
                if !marked.insert(tab.id).inserted { marked.remove(tab.id) }
            } else {
                w.session.select(tab)
                dismiss()
            }
        } label: {
            VStack(spacing: 0) {
                Color.clear.frame(height: 142).overlay {
                    if let thumbnail = tab.thumbnail {
                        Image(uiImage: thumbnail).resizable().scaledToFill()
                    } else { Image(systemName: "safari").font(.largeTitle).foregroundStyle(p.accent) }
                }.clipped()
                HStack {
                    if selecting { Image(systemName: marked.contains(tab.id) ? "checkmark.circle.fill" : "circle") }
                    Text(tab.title).font(.caption.bold()).lineLimit(1)
                }.padding(12)
            }
            .background(p.card).clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(w.session.active === tab ? p.accent : p.line, lineWidth: 1.2))
        }.buttonStyle(.plain)
    }
}
