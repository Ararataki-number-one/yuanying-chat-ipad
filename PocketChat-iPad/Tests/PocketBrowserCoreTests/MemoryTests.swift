import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import PocketBrowserCore
#else
@testable import PocketChatIPad
#endif

final class MemoryTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testEngineStatus() {
        #if canImport(PocketCoreFFI)
        XCTAssertEqual(RustCoreBridge.coreVersion.version, "0.2.0")
        XCTAssertEqual(RustCoreBridge.coreVersion.modules.count, 8)
        XCTAssertEqual(RustCoreBridge.engineStatus, "Rust Core 0.2.0 (UniFFI) · 8 模块 (SQLite FTS5 / 路由 / Cookie / 保险库)")
        #else
        XCTAssertEqual(RustCoreBridge.engineStatus, "Swift Fallback")
        #endif
    }

    func testChineseEnglishMixedScriptAndLiteralQueries() throws {
        let path = try temporaryDirectory().appending(path: "memory.sqlite3").path
        var note = MemoryEntry(id: "a", envId: "home", kind: "note", title: "Café 指纹浏览器",
                               body: "Rust日本語", tags: "Research", updatedAt: 15)
        try RustCoreBridge.memoryUpsertItem(dbPath: path, item: note)
        try RustCoreBridge.memoryUpsertItem(dbPath: path, item: MemoryEntry(
            id: "b", envId: "work", kind: "bookmark", title: "纹浏 浏览 览器", url: "https://example.org", pinned: true))
        func ids(_ query: String, _ kind: String? = nil) throws -> [String] {
            try RustCoreBridge.memorySearch(dbPath: path, kindOpt: kind, query: query).map(\.id)
        }
        XCTAssertEqual(try ids("纹浏览"), ["a"])
        XCTAssertEqual(try ids("器", "note"), ["a"])
        XCTAssertEqual(try ids("cafe 浏览 research"), ["a"])
        XCTAssertEqual(try ids("rust日本"), ["a"])
        XCTAssertEqual(try ids("example"), ["b"])
        XCTAssertEqual(try ids(""), ["b", "a"])
        XCTAssertTrue(try ids("():*").isEmpty)
        XCTAssertTrue(try ids(#"" OR *"#).isEmpty)
        XCTAssertThrowsError(try ids(String(repeating: "a ", count: 65)))
        XCTAssertTrue(try RustCoreBridge.memorySearch(dbPath: path, envIdOpt: "work", query: "cafe").isEmpty)
        XCTAssertTrue(try RustCoreBridge.memorySearch(dbPath: path, query: "", limit: 0).isEmpty)
        note.title = "Updated"
        try RustCoreBridge.memoryUpsertItem(dbPath: path, item: note)
        XCTAssertTrue(try ids("指纹").isEmpty)
        XCTAssertEqual(try ids("updated"), ["a"])
        let stats = try RustCoreBridge.memoryStats(dbPath: path, envIdOpt: "home")
        XCTAssertEqual(stats.total, 1)
        XCTAssertEqual(stats.byKind["note"], 1)
        XCTAssertEqual(stats.byKind["bookmark"], 0)
        XCTAssertTrue(try RustCoreBridge.memoryDeleteItem(dbPath: path, id: "a"))
        XCTAssertFalse(try RustCoreBridge.memoryDeleteItem(dbPath: path, id: "a"))
        XCTAssertTrue(try ids("updated").isEmpty)
        note.kind = "credential"
        XCTAssertThrowsError(try RustCoreBridge.memoryUpsertItem(dbPath: path, item: note))
        XCTAssertThrowsError(try RustCoreBridge.memoryStats(dbPath: "file:unsafe"))
    }

    func testPagePrivacy() throws {
        let environment = UUID()
        for raw in ["about:blank", "file:///doc", "https://user@example.org/", "https://example.org/sub/fixture",
                    "https://example.org/oauth/callback", "https://example.org/reset/fixture",
                    "https://example.org/" + String(repeating: "a", count: 40)] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(MemoryEntry.page(url, title: "", environment: environment, bookmark: false))
        }
        let url = try XCTUnwrap(URL(string: "https://example.org/docs?q=fixture#fragment"))
        let item = try XCTUnwrap(MemoryEntry.page(url, title: "fixture", environment: environment, bookmark: true))
        XCTAssertEqual(item.title, "example.org")
        XCTAssertEqual(item.url, "https://example.org/docs")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(item), as: UTF8.self).contains("fixture"))
    }

    func testRestoreUpdateResetAndPruneOrphans() async throws {
        let folder = try temporaryDirectory()
        let library = MemoryLibrary(directory: folder)
        let owner = UUID()
        let id = owner.uuidString
        var env = MemoryEntry(id: "env:" + id, envId: id, kind: "env", title: "个人空间")
        let other = MemoryEntry(id: "env:other", envId: "other", kind: "env", title: "工作")
        try await library.synchronize([env, other])
        let page = try XCTUnwrap(URL(string: "https://example.org/guide"))
        for bookmark in [true, false, false] {
            let item = try XCTUnwrap(MemoryEntry.page(page, title: "留白", environment: owner, bookmark: bookmark))
            try await library.save(item)
        }
        let note = MemoryEntry(id: "n", envId: id, kind: "note", title: "清单", body: "双语资料")
        try await library.save(note)
        env.title = "阅读"
        try await library.synchronize([env, other])
        let renamed = try await library.search(query: "个人", kind: "env", limit: 1)
        XCTAssertTrue(renamed.isEmpty)
        let reopened = MemoryLibrary(directory: folder)
        try await reopened.synchronize([env, other])
        let restored = try await reopened.search(query: "", kind: nil, limit: 10)
        XCTAssertEqual(restored.count, 5)
        XCTAssertTrue(restored.contains(env))
        try await reopened.clear(environment: id, historyOnly: true)
        let pages = try await reopened.search(query: "留白", kind: nil, limit: 5)
        XCTAssertEqual(pages.map(\.kind), ["bookmark"])
        let notes = try await reopened.search(query: "双语", kind: "note", limit: 1)
        XCTAssertEqual(notes, [note])
        try await reopened.remove(id: "n")
        try await reopened.synchronize([other])
        let remaining = try await reopened.search(query: "", kind: nil, limit: 10)
        XCTAssertEqual(remaining, [other])
        let contents = try Data(contentsOf: folder.appending(path: "pocket_library.json"))
        XCTAssertFalse(String(decoding: contents, as: UTF8.self).contains(id))
        XCTAssertEqual(FileManager.default.fileExists(atPath: folder.appending(path: "pocket_memory.sqlite3").path),
                       RustCoreBridge.usesRust)
    }
}
