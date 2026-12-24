import Foundation

extension MemoryEntry {
    /// Only keep repeatable HTTP(S) links. Drop URL credentials, search queries, fragments,
    /// subscription links, opaque path tokens and common account recovery endpoints.
    static func page(_ url: URL, title: String, environment: UUID, bookmark: Bool) -> MemoryEntry? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.path.utf8.count <= 1024 else { return nil }
        let path = parts.path
        let sensitive = #"(?i)(?:^|/)(?:sub|subscribe|token|auth|oauth2?|callback|login|reset|verify|invite)(?:/|$)|[a-z0-9_-]{32,}|[@;=?#%\\]"#
        guard path.range(of: sensitive, options: .regularExpression) == nil,
              RustCoreBridge.sanitizeDiagnosticText(raw: path) == path else { return nil }
        let useHost = parts.query != nil || parts.fragment != nil
        parts.query = nil
        parts.fragment = nil
        guard let link = parts.url?.absoluteString else { return nil }
        let cleaned = RustCoreBridge.sanitizeDiagnosticText(raw: String(title.prefix(160)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let label = useHost || cleaned.isEmpty || cleaned.contains("://") || cleaned.contains("@") ? host : cleaned
        return MemoryEntry(id: UUID().uuidString, envId: environment.uuidString,
                           kind: bookmark ? "bookmark" : "history", title: label, url: link)
    }
}

/// A single writer keeps the protected, engine-independent user library and its replaceable
/// search index in sync. The index can be rebuilt after an interrupted write or engine switch.
actor MemoryLibrary {
    private let file: URL
    private let database: URL
    private var rows: [String: MemoryEntry] = [:]
    private var indexed: [String: MemoryEntry]?
    private var loaded = false

    init(directory: URL) {
        file = directory.appending(path: "pocket_library.json")
        database = directory.appending(path: "pocket_memory.sqlite3")
    }

    private func protect(_ url: URL) throws {
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
        #endif
    }

    private func prepare() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: file.path) {
            try protect(file)
            rows = try JSONDecoder().decode([String: MemoryEntry].self, from: Data(contentsOf: file))
            guard rows.allSatisfy({ $0.key == $0.value.id && ["bookmark", "history", "note"].contains($0.value.kind) })
            else { throw MemoryIssue.invalidInput }
        }
        #if canImport(PocketCoreFFI)
        if !manager.fileExists(atPath: database.path) {
            try Data().write(to: database, options: .withoutOverwriting)
        }
        #endif
        for suffix in ["-wal", "-shm", "-journal", ""] {
            let path = database.path + suffix
            guard manager.fileExists(atPath: path) else { continue }
            #if canImport(PocketCoreFFI)
            try protect(URL(fileURLWithPath: path))
            #else
            // Otherwise deleting history in Swift mode would leave a previous Rust index behind.
            try manager.removeItem(atPath: path)
            #endif
        }
        loaded = true
    }

    func synchronize(_ environments: [MemoryEntry]) throws {
        if !loaded { try prepare() }
        let ids = Set(environments.map(\.envId))
        let hasOrphans = rows.values.contains { $0.kind != "env" && !ids.contains($0.envId) }
        var next = rows.filter { ids.contains($0.value.envId) && $0.value.kind != "env" }
        for item in environments { next[item.id] = item }
        try commit(next, persist: hasOrphans)
    }

    func save(_ entry: MemoryEntry) throws {
        guard loaded, rows["env:" + entry.envId]?.kind == "env",
              ["history", "note", "bookmark"].contains(entry.kind),
              rows[entry.id].map({ $0.envId == entry.envId && $0.kind == entry.kind }) ?? true
        else { throw MemoryIssue.invalidInput }
        var item = entry
        if item.kind != "note" {
            guard let url = URL(string: item.url), let id = UUID(uuidString: item.envId),
                  MemoryEntry.page(url, title: item.title, environment: id, bookmark: item.kind == "bookmark")?.url == item.url
            else { throw MemoryIssue.invalidInput }
            if let old = rows.values.first(where: {
                $0.envId == item.envId && $0.kind == item.kind && $0.url == item.url
            }) { item.id = old.id }
        }
        var next = rows
        next[item.id] = item
        if item.kind == "history" {
            let previous = rows.values.filter { $0.kind == "history" && $0.envId == item.envId && $0.id != item.id }
            if previous.count >= 200 {
                for old in previous.sorted(by: { $0.updatedAt > $1.updatedAt }).dropFirst(199) {
                    next[old.id] = nil
                }
            }
        }
        try commit(next, persist: true)
    }

    func remove(id: String) throws {
        guard loaded, rows[id]?.kind != "env" else { throw MemoryIssue.invalidInput }
        var next = rows
        next[id] = nil
        try commit(next, persist: true)
    }

    func clear(environment: String, historyOnly: Bool) throws {
        guard loaded else { throw MemoryIssue.unavailable }
        let next = rows.filter {
            $0.value.envId != environment || $0.value.kind == "env" || (historyOnly && $0.value.kind != "history")
        }
        try commit(next, persist: true)
    }

    private func commit(_ next: [String: MemoryEntry], persist: Bool) throws {
        if persist {
            let data = try JSONEncoder().encode(next.filter { $0.value.kind != "env" })
            #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: file, options: .atomic)
            #endif
            do { try protect(file) }
            catch {
                // The atomic write already succeeded. Reload it before accepting more changes.
                loaded = false
                indexed = nil
                throw error
            }
        }
        rows = next
        let path = database.path
        do {
            if indexed == nil {
                let stored = try RustCoreBridge.memorySearch(dbPath: path, query: "", limit: .max)
                indexed = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
            }
            if let indexed {
                for key in indexed.keys where next[key] == nil {
                    try RustCoreBridge.memoryDeleteItem(dbPath: path, id: key)
                }
            }
            for item in next.values where indexed?[item.id] != item {
                try RustCoreBridge.memoryUpsertItem(dbPath: path, item: item)
            }
            indexed = next
        } catch {
            indexed = nil
            throw error
        }
    }

    func search(query: String, kind: String?, limit: UInt32) throws -> [MemoryEntry] {
        guard loaded, indexed != nil else { throw MemoryIssue.unavailable }
        return try RustCoreBridge.memorySearch(dbPath: database.path, kindOpt: kind, query: query, limit: limit)
    }
}
