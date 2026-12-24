import SwiftUI

private enum MemoryFilter: String, CaseIterable {
    case all, env, bookmark, history, note

    var label: String {
        switch self {
        case .all: "全部"
        case .env: "环境"
        case .bookmark: "书签"
        case .history: "历史"
        case .note: "笔记"
        }
    }
    var symbol: String {
        switch self {
        case .all: "magnifyingglass"
        case .env: "square.stack"
        case .bookmark: "bookmark"
        case .history: "clock"
        case .note: "note.text"
        }
    }
}

struct MemorySearchPanel: View {
    @Environment(Workspace.self) private var w
    @Environment(\.palette) private var p
    @State private var query = ""
    @State private var selection = MemoryFilter.all
    @State private var results: [MemoryEntry] = []
    @State private var draft: MemoryEntry?
    @State private var deleting: MemoryEntry?
    @State private var limit: UInt32 = 12
    @State private var failed = false
    @State private var loaded = false
    @FocusState private var focused: Bool
    var close: (() -> Void)?

    private var expanded: Bool { close != nil || focused || !query.isEmpty || selection != .all }

    private struct SearchRequest: Equatable {
        let expanded: Bool
        let query: String
        let filter: MemoryFilter
        let revision: Int
        let limit: UInt32
    }

    var body: some View {
        let request = SearchRequest(expanded: expanded, query: query, filter: selection,
                                    revision: w.memory.revision, limit: limit)
        Bento {
            HStack {
                Label(RustCoreBridge.usesRust ? "全局记忆搜索（FTS5）" : "全局记忆搜索", systemImage: "sparkles")
                    .font(.headline).foregroundStyle(p.ink)
                Spacer(minLength: 4)
                Button {
                    draft = MemoryEntry(id: UUID().uuidString, envId: w.current.id.uuidString, kind: "note", title: "")
                } label: {
                    Image(systemName: "square.and.pencil").frame(width: 36, height: 36)
                }.accessibilityLabel("新建笔记").help("新建笔记")
                if let close { Button("完成", action: close) }
            }
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(p.sub)
                TextField("搜索环境、书签、历史、笔记", text: $query)
                    .focused($focused).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .foregroundStyle(p.sub).accessibilityLabel("清空搜索")
                }
            }
            .font(.subheadline).padding(.horizontal, 14).frame(minHeight: 44)
            .background(p.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(focused ? p.accent : p.line))
            filters
            if w.memory.failed || failed {
                Text("暂时无法更新记忆，请检查输入长度或设备存储空间。").font(.footnote).foregroundStyle(p.bad)
                Button("重试") { w.memory.synchronize(w.profiles) }
            } else if expanded {
                if !loaded {
                    ProgressView().controlSize(.small)
                } else if results.isEmpty {
                    Text(query.isEmpty ? "此分类暂无记录" : "没有找到匹配的记忆")
                        .font(.subheadline).foregroundStyle(p.sub)
                } else {
                    ForEach(results.prefix(Int(limit))) { item in
                        if let owner = w.profiles.first(where: { $0.id.uuidString == item.envId }) {
                            Divider()
                            row(item, owner: owner)
                        }
                    }
                    if results.count > Int(limit) {
                        Button("显示更多") { limit += 24 }.font(.subheadline)
                    }
                }
            }
        }
        .task(id: request) {
            loaded = false
            failed = false
            guard request.expanded else { results = []; return }
            do {
                if !request.query.isEmpty { try await Task.sleep(for: .milliseconds(120)) }
                let hits = try await w.memory.search(query: request.query,
                    kind: request.filter == .all ? nil : request.filter.rawValue, limit: request.limit + 1)
                try Task.checkCancellation()
                results = hits
                loaded = true
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onAppear { if close != nil { focused = true } }
        .onChange(of: query) { _, _ in limit = 12 }
        .sheet(item: $draft) { MemoryEditor(entry: $0) }
        .confirmationDialog("从本地记忆中删除此项？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { item in
            Button("删除", role: .destructive) { w.memory.remove(item) }
            Button("取消", role: .cancel) {}
        }
    }

    private var filters: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(MemoryFilter.allCases, id: \.rawValue) { kind in
                    let selected = kind == selection
                    Button {
                        selection = kind
                        limit = 12
                        if kind == .all && close == nil { focused = true }
                    } label: {
                        Text(kind.label).font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12).frame(minHeight: 36)
                            .background(selected ? p.accent.opacity(0.12) : p.raised, in: Capsule())
                            .foregroundStyle(selected ? p.accent : p.sub)
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }.scrollIndicators(.hidden)
    }

    private func row(_ item: MemoryEntry, owner: BrowserProfile) -> some View {
        let kind = MemoryFilter(rawValue: item.kind) ?? .all
        return HStack(spacing: 10) {
            Button {
                if kind == .note { draft = item; return }
                w.choose(owner, launch: kind == .env)
                if kind != .env, w.current.id == owner.id,
                   let url = URL(string: item.url), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                   url.host != nil, url.user == nil, url.password == nil {
                    w.open(URLRequest(url: url))
                    w.destination = .browser
                }
                close?()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: kind.symbol).foregroundStyle(p.accent)
                        .frame(width: 36, height: 36).background(p.accent.opacity(0.08), in: Circle())
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).font(.subheadline.weight(.semibold)).foregroundStyle(p.ink)
                        Text([kind.label, owner.name, item.url.isEmpty ? item.tags : item.url]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(p.sub)
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if kind != .env {
                Menu {
                    if kind == .bookmark || kind == .note {
                        Button("编辑", systemImage: "pencil") { draft = item }
                    }
                    Button("删除", systemImage: "trash", role: .destructive) { deleting = item }
                } label: { Image(systemName: "ellipsis").frame(width: 36, height: 44) }
                .accessibilityLabel("管理此项")
            }
        }
        .disabled(w.busy.contains(owner.id))
    }
}

struct MemoryEditor: View {
    @Environment(Workspace.self) private var w
    @Environment(\.dismiss) private var dismiss
    @State var entry: MemoryEntry
    @State private var saving = false
    @State private var error = false

    private var owner: BrowserProfile? { w.profiles.first { $0.id.uuidString == entry.envId } }
    private var title: String { entry.title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section(owner?.name ?? "环境不可用") {
                    TextField("标题", text: $entry.title)
                    if entry.kind == "note" {
                        TextField("写下笔记", text: $entry.body, axis: .vertical).lineLimit(5...14)
                    } else {
                        Text(entry.url).font(.footnote).foregroundStyle(.secondary)
                        Text("保存的链接已去除查询参数和片段。").font(.caption).foregroundStyle(.secondary)
                    }
                    TextField("标签（选填）", text: $entry.tags)
                }
                Text("仅保存在此设备，可跨环境搜索。请勿在这里填写密码或密钥。")
                    .font(.footnote).foregroundStyle(.secondary)
                if error { Text("保存失败，请检查设备存储空间后重试。").foregroundStyle(.red) }
                if tooLong { Text("标题或标签最多 160 字，正文最多 8,000 字。").foregroundStyle(.red) }
            }
            .disabled(saving)
            .navigationTitle(entry.kind == "note" ? "留白笔记" : "保存书签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        entry.title = title
                        entry.updatedAt = Int64(Date().timeIntervalSince1970)
                        saving = true
                        Task {
                            if await w.memory.save(entry).value { dismiss() }
                            else { error = true }
                            saving = false
                        }
                    }.disabled(saving || title.isEmpty || tooLong || owner == nil || w.busy.contains(where: { $0.uuidString == entry.envId }))
                }
            }
        }.interactiveDismissDisabled(saving)
    }

    private var tooLong: Bool { title.count > 160 || entry.tags.count > 160 || entry.body.count > 8_000 }
}
