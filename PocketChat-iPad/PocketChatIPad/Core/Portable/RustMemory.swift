import Foundation
#if canImport(PocketCoreFFI)
import PocketCore
#endif

/// Engine-independent value type. Never pass BrowserProfile, route or vault data to the index.
struct MemoryEntry: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var envId: String
    var kind: String
    var title: String
    var url = ""
    var body = ""
    var tags = ""
    var updatedAt = Int64(Date().timeIntervalSince1970)
    var pinned = false
}

struct MemoryCounts: Sendable {
    let total: UInt64
    let byKind: [String: UInt64]
    let dbBytes: UInt64
}

enum MemoryIssue: Error { case invalidInput, unavailable }

extension RustCoreBridge {
    @discardableResult
    static func memoryUpsertItem(dbPath: String, item: MemoryEntry) throws -> Bool {
        #if canImport(PocketCoreFFI)
        let row = PocketCore.MemoryItem(id: item.id, envId: item.envId, kind: item.kind,
                                        title: item.title, url: item.url, body: item.body,
                                        tags: item.tags, updatedAt: item.updatedAt, pinned: item.pinned)
        return try PocketCore.memoryUpsertItem(dbPath: dbPath, item: row)
        #else
        guard !item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !item.envId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              SwiftMemory.kinds.contains(item.kind) else { throw MemoryIssue.invalidInput }
        let indexed = SwiftMemory.Indexed(item)
        return try SwiftMemory.shared.access(dbPath) { rows in
            rows[item.id] = indexed
            return true
        }
        #endif
    }

    static func memorySearch(dbPath: String, envIdOpt: String? = nil, kindOpt: String? = nil,
                             query: String, limit: UInt32 = 40) throws -> [MemoryEntry] {
        #if canImport(PocketCoreFFI)
        return try PocketCore.memorySearch(dbPath: dbPath, envIdOpt: envIdOpt, kindOpt: kindOpt,
                                           query: query, limit: limit).map {
            MemoryEntry(id: $0.id, envId: $0.envId, kind: $0.kind, title: $0.title, url: $0.url,
                        body: $0.body, tags: $0.tags, updatedAt: $0.updatedAt, pinned: $0.pinned)
        }
        #else
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 4096 else { throw MemoryIssue.invalidInput }
        let terms = SwiftMemory.tokens(text)
        guard terms.count <= 64 else { throw MemoryIssue.invalidInput }
        guard limit > 0, text.isEmpty || !terms.isEmpty else { return [] }
        let matches = try SwiftMemory.shared.access(dbPath) { rows in
            rows.values.compactMap { row -> MemoryEntry? in
                let item = row.item
                guard envIdOpt == nil || item.envId == envIdOpt,
                      kindOpt == nil || item.kind == kindOpt else { return nil }
                let matches = terms.allSatisfy { term in
                    if let first = term.unicodeScalars.first, SwiftMemory.isCJK(first) {
                        return row.words.contains { $0.contains(term) }
                    }
                    return row.words.contains(term)
                }
                return matches ? item : nil
            }
        }
        return Array(matches.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id < $1.id
        }.prefix(Int(limit)))
        #endif
    }

    @discardableResult
    static func memoryDeleteItem(dbPath: String, id: String) throws -> Bool {
        #if canImport(PocketCoreFFI)
        return try PocketCore.memoryDeleteItem(dbPath: dbPath, id: id)
        #else
        return try SwiftMemory.shared.access(dbPath) { $0.removeValue(forKey: id) != nil }
        #endif
    }

    static func memoryStats(dbPath: String, envIdOpt: String? = nil) throws -> MemoryCounts {
        #if canImport(PocketCoreFFI)
        let stats = try PocketCore.memoryStats(dbPath: dbPath, envIdOpt: envIdOpt)
        return MemoryCounts(total: stats.total, byKind: stats.byKind, dbBytes: stats.dbBytes)
        #else
        return try SwiftMemory.shared.access(dbPath) { rows in
            var counts = Dictionary(uniqueKeysWithValues: SwiftMemory.kinds.map { ($0, UInt64(0)) })
            for row in rows.values where envIdOpt == nil || row.item.envId == envIdOpt {
                counts[row.item.kind, default: 0] += 1
            }
            return MemoryCounts(total: counts.values.reduce(0, +), byKind: counts, dbBytes: 0)
        }
        #endif
    }
}

#if !canImport(PocketCoreFFI)
/// Rebuilt from the protected library at launch. A Swift-only build never writes JSON to a SQLite path.
private final class SwiftMemory: @unchecked Sendable {
    struct Indexed {
        let item: MemoryEntry
        let words: Set<String>

        init(_ item: MemoryEntry) {
            self.item = item
            words = Set([item.title, item.url, item.body, item.tags].flatMap(SwiftMemory.tokens))
        }
    }

    static let shared = SwiftMemory()
    static let kinds = ["bookmark", "history", "tab", "note", "env"]
    private let lock = NSLock()
    private var databases: [String: [String: Indexed]] = [:]

    func access<T>(_ path: String, _ action: (inout [String: Indexed]) -> T) throws -> T {
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !path.hasPrefix("file:"), !path.contains("\0") else { throw MemoryIssue.invalidInput }
        lock.lock()
        defer { lock.unlock() }
        return action(&databases[path, default: [:]])
    }

    static func isCJK(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x3400...0x4dbf, 0x4e00...0x9fff, 0xf900...0xfaff, 0x20000...0x323af,
             0x3041...0x3096, 0x30a1...0x30fa, 0x30fc, 0x31f0...0x31ff, 0xff66...0xff9f,
             0x1100...0x11ff, 0x3131...0x318e, 0xac00...0xd7a3: return true
        default: return false
        }
    }

    // Match whole Latin tokens and contiguous CJK runs. Punctuation never becomes an operator.
    static func tokens(_ text: String) -> [String] {
        var words: [String] = []
        var word = ""
        var asian = false
        for scalar in text.unicodeScalars {
            let next = isCJK(scalar)
            let keep = next || CharacterSet.alphanumerics.contains(scalar)
            if !word.isEmpty && (!keep || asian != next) {
                words.append(word)
                word = ""
            }
            asian = next
            if keep { word.unicodeScalars.append(scalar) }
        }
        if !word.isEmpty { words.append(word) }
        return words.map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
    }
}
#endif
