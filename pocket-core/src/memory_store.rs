//! Per-file SQLite library. Only the special test database survives between calls.
use rusqlite::{params, Connection, OpenFlags, OptionalExtension, Row};
use serde::{Deserialize, Serialize};
use std::{collections::HashMap, sync::Mutex};

const KINDS: [&str; 5] = ["bookmark", "history", "tab", "note", "env"];

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum MemoryError {
    #[error("记忆库参数无效")]
    InvalidInput,
    #[error("无法访问记忆库")]
    Database,
}

impl From<rusqlite::Error> for MemoryError {
    fn from(_: rusqlite::Error) -> Self {
        Self::Database
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct MemoryItem {
    pub id: String,
    #[serde(alias = "envId")]
    pub env_id: String,
    pub kind: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub tags: String,
    #[serde(alias = "updatedAt")]
    pub updated_at: i64,
    #[serde(default)]
    pub pinned: bool,
}

#[derive(Debug, Serialize, uniffi::Record)]
pub struct MemoryStats {
    pub total: u64,
    pub by_kind: HashMap<String, u64>,
    pub db_bytes: u64,
}

fn open(path: &str) -> Result<Connection, MemoryError> {
    if path.trim().is_empty() || path.starts_with("file:") || path.contains('\0') {
        return Err(MemoryError::InvalidInput);
    }
    let db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE,
    )?;
    let mode: String = db.query_row("PRAGMA journal_mode = WAL", [], |r| r.get(0))?;
    // SQLite always uses the memory journal for an in-memory database.
    if path != ":memory:" && mode != "wal" {
        return Err(MemoryError::Database);
    }
    db.execute_batch(
        "PRAGMA foreign_keys = ON;
         PRAGMA synchronous = NORMAL;
         CREATE TABLE IF NOT EXISTS memory_items (
             id TEXT PRIMARY KEY NOT NULL,
             env_id TEXT NOT NULL,
             kind TEXT NOT NULL CHECK (kind IN ('bookmark','history','tab','note','env')),
             title TEXT NOT NULL, url TEXT NOT NULL, body TEXT NOT NULL, tags TEXT NOT NULL,
             updated_at INTEGER NOT NULL, pinned INTEGER NOT NULL DEFAULT 0
         );
         CREATE INDEX IF NOT EXISTS memory_recent
             ON memory_items(pinned DESC, updated_at DESC, id);
         CREATE INDEX IF NOT EXISTS memory_env
             ON memory_items(env_id, kind);
         CREATE VIRTUAL TABLE IF NOT EXISTS memory_fts USING fts5(
             title, url, body, tags, cjk_tokens, tokenize='unicode61'
         );",
    )?;
    Ok(db)
}

fn with_db<T>(
    path: &str,
    action: impl FnOnce(&mut Connection) -> rusqlite::Result<T>,
) -> Result<T, MemoryError> {
    if path == ":memory:" {
        static TEST_DB: Mutex<Option<Connection>> = Mutex::new(None);
        let mut slot = TEST_DB.lock().map_err(|_| MemoryError::Database)?;
        let db = match slot.as_mut() {
            Some(db) => db,
            None => slot.insert(open(path)?),
        };
        Ok(action(db)?)
    } else {
        Ok(action(&mut open(path)?)?)
    }
}

fn cjk(c: char) -> bool {
    matches!(c as u32, 0x3400..=0x4dbf | 0x4e00..=0x9fff | 0xf900..=0xfaff
        | 0x20000..=0x2ffff | 0x30000..=0x323af
        | 0x3041..=0x3096 | 0x30a1..=0x30fa | 0x30fc | 0x31f0..=0x31ff | 0xff66..=0xff9f
        | 0x1100..=0x11ff | 0x3131..=0x318e | 0xac00..=0xd7a3)
}

fn bigrams(run: &str) -> String {
    let mut tokens = String::new();
    for (a, b) in run.chars().zip(run.chars().skip(1)) {
        if !tokens.is_empty() {
            tokens.push(' ');
        }
        tokens.push(a);
        tokens.push(b);
    }
    tokens
}

// Spaces let unicode61 index individual characters and adjacent Latin words.
// Separate runs with a token so phrases cannot join across fields or punctuation.
fn index_text(text: &str, shadow: &mut String) -> String {
    let mut spaced = String::with_capacity(text.len());
    for c in text.chars() {
        if cjk(c) {
            spaced.push(' ');
            spaced.push(c);
            spaced.push(' ');
        } else {
            spaced.push(c);
        }
    }
    for run in text
        .split(|c| !cjk(c))
        .filter(|r| r.chars().nth(1).is_some())
    {
        if !shadow.is_empty() {
            shadow.push_str(" x ");
        }
        shadow.push_str(&bigrams(run));
    }
    spaced
}

fn save(db: &mut Connection, item: &MemoryItem) -> rusqlite::Result<bool> {
    let mut shadow = String::new();
    let [title, url, body, tags] =
        [&item.title, &item.url, &item.body, &item.tags].map(|s| index_text(s, &mut shadow));
    let tx = db.transaction()?;
    let rowid: i64 = tx.query_row(
        "INSERT INTO memory_items(id,env_id,kind,title,url,body,tags,updated_at,pinned)
         VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)
         ON CONFLICT(id) DO UPDATE SET env_id=excluded.env_id, kind=excluded.kind,
            title=excluded.title, url=excluded.url, body=excluded.body, tags=excluded.tags,
            updated_at=excluded.updated_at, pinned=excluded.pinned RETURNING rowid",
        params![
            item.id,
            item.env_id,
            item.kind,
            item.title,
            item.url,
            item.body,
            item.tags,
            item.updated_at,
            item.pinned
        ],
        |row| row.get(0),
    )?;
    tx.execute(
        "INSERT OR REPLACE INTO memory_fts(rowid,title,url,body,tags,cjk_tokens)
         VALUES (?1,?2,?3,?4,?5,?6)",
        params![rowid, title, url, body, tags, shadow],
    )?;
    tx.commit()?;
    Ok(true)
}

#[uniffi::export]
pub fn memory_upsert_item(db_path: String, item: MemoryItem) -> Result<bool, MemoryError> {
    if item.id.trim().is_empty()
        || item.env_id.trim().is_empty()
        || !KINDS.contains(&item.kind.as_str())
    {
        return Err(MemoryError::InvalidInput);
    }
    with_db(&db_path, |db| save(db, &item))
}

fn remove(db: &mut Connection, id: &str) -> rusqlite::Result<bool> {
    let tx = db.transaction()?;
    let rowid: Option<i64> = tx
        .query_row(
            "DELETE FROM memory_items WHERE id=?1 RETURNING rowid",
            [id],
            |row| row.get(0),
        )
        .optional()?;
    if let Some(rowid) = rowid {
        tx.execute("DELETE FROM memory_fts WHERE rowid=?1", [rowid])?;
    }
    tx.commit()?;
    Ok(rowid.is_some())
}

#[uniffi::export]
pub fn memory_delete_item(db_path: String, id: String) -> Result<bool, MemoryError> {
    with_db(&db_path, |db| remove(db, &id))
}

// Construct literal FTS phrases. Never accept operators or column names from input.
fn match_expression(query: &str) -> Result<String, MemoryError> {
    if query.len() > 4096 {
        return Err(MemoryError::InvalidInput);
    }
    let mut phrases = Vec::new();
    let mut rest = query;
    while let Some(c) = rest.chars().next() {
        let asian = cjk(c);
        if !asian && !c.is_alphanumeric() {
            rest = &rest[c.len_utf8()..];
            continue;
        }
        let end = rest
            .find(|ch: char| cjk(ch) != asian || (!asian && !ch.is_alphanumeric()))
            .unwrap_or(rest.len());
        let (word, tail) = rest.split_at(end);
        rest = tail;
        if phrases.len() == 64 {
            return Err(MemoryError::InvalidInput);
        }
        if asian && word.len() > c.len_utf8() {
            phrases.push(format!("cjk_tokens : \"{}\"", bigrams(word)));
        } else {
            phrases.push(format!("{{title url body tags}} : \"{word}\""));
        }
    }
    Ok(phrases.join(" AND "))
}

fn read_item(row: &Row<'_>) -> rusqlite::Result<MemoryItem> {
    Ok(MemoryItem {
        id: row.get(0)?,
        env_id: row.get(1)?,
        kind: row.get(2)?,
        title: row.get(3)?,
        url: row.get(4)?,
        body: row.get(5)?,
        tags: row.get(6)?,
        updated_at: row.get(7)?,
        pinned: row.get(8)?,
    })
}

#[uniffi::export]
pub fn memory_search(
    db_path: String,
    env_id_opt: Option<String>,
    kind_opt: Option<String>,
    query: String,
    limit: u32,
) -> Result<Vec<MemoryItem>, MemoryError> {
    let expression = match_expression(query.trim())?;
    if limit == 0 || (expression.is_empty() && !query.trim().is_empty()) {
        return Ok(Vec::new());
    }
    with_db(&db_path, |db| {
        let select = "SELECT m.id,m.env_id,m.kind,m.title,m.url,m.body,m.tags,m.updated_at,m.pinned
                      FROM memory_items m";
        let scope = "WHERE (?1 IS NULL OR m.env_id=?1) AND (?2 IS NULL OR m.kind=?2)";
        let recent = "m.pinned DESC,m.updated_at DESC,m.id LIMIT ?3";
        let args = params![env_id_opt, kind_opt, limit];
        if expression.is_empty() {
            let mut stmt = db.prepare(&format!("{select} {scope} ORDER BY {recent}"))?;
            return stmt.query_map(args, read_item)?.collect();
        }
        // SQLite's BM25 is negative. Increase relevance for pinned and recent items.
        let mut stmt = db.prepare(&format!(
            "{select} JOIN memory_fts ON memory_fts.rowid=m.rowid {scope}
             AND memory_fts MATCH ?4
             ORDER BY bm25(memory_fts,5,2,1,3,2) *
             (1 + 0.35*m.pinned + 0.15/(1+max(0,unixepoch()-m.updated_at)/604800.0)), {recent}"
        ))?;
        let rows = stmt.query_map(params![env_id_opt, kind_opt, limit, expression], read_item)?;
        rows.collect()
    })
}

#[uniffi::export]
pub fn memory_stats(
    db_path: String,
    env_id_opt: Option<String>,
) -> Result<MemoryStats, MemoryError> {
    with_db(&db_path, |db| {
        let tx = db.transaction()?;
        let mut by_kind: HashMap<_, _> = KINDS.map(|kind| (kind.to_owned(), 0u64)).into();
        let mut stmt = tx.prepare(
            "SELECT kind,count(*) FROM memory_items WHERE ?1 IS NULL OR env_id=?1 GROUP BY kind",
        )?;
        for row in stmt.query_map([env_id_opt], |row| Ok((row.get(0)?, row.get(1)?)))? {
            let (kind, count) = row?;
            by_kind.insert(kind, count);
        }
        let db_bytes = tx.query_row(
            "SELECT page_count*page_size FROM pragma_page_count,pragma_page_size",
            [],
            |r| r.get(0),
        )?;
        Ok(MemoryStats {
            total: by_kind.values().sum(),
            by_kind,
            db_bytes,
        })
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Store(String);

    impl Store {
        fn new() -> Self {
            let mut nonce = [0; 16];
            getrandom::getrandom(&mut nonce).unwrap();
            let path =
                std::env::temp_dir().join(format!("pocket-{:x}.db", u128::from_le_bytes(nonce)));
            Self(path.to_str().unwrap().to_owned())
        }

        fn put(&self, item: MemoryItem) {
            assert!(memory_upsert_item(self.0.clone(), item).unwrap());
        }

        fn ids(&self, query: &str) -> Vec<String> {
            memory_search(self.0.clone(), None, None, query.into(), 20)
                .unwrap()
                .into_iter()
                .map(|item| item.id)
                .collect()
        }
    }

    impl Drop for Store {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    fn note(id: &str, title: &str) -> MemoryItem {
        MemoryItem {
            id: id.into(),
            env_id: "demo".into(),
            kind: "note".into(),
            title: title.into(),
            url: String::new(),
            body: String::new(),
            tags: String::new(),
            updated_at: 1,
            pinned: false,
        }
    }

    #[test]
    fn bundled_fts5_and_wal_settings() {
        let store = Store::new();
        let db = open(&store.0).unwrap();
        db.execute_batch(
            "CREATE VIRTUAL TABLE probe USING fts5(text);
                          INSERT INTO probe VALUES ('fixture');",
        )
        .unwrap();
        let count: i64 = db
            .query_row(
                "SELECT count(*) FROM probe WHERE probe MATCH 'fixture'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count, 1);
        let mode: String = db
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        assert_eq!(mode, "wal");
        for sql in ["PRAGMA foreign_keys", "PRAGMA synchronous"] {
            assert_eq!(db.query_row(sql, [], |r| r.get::<_, i32>(0)).unwrap(), 1);
        }
    }

    #[test]
    fn in_memory_database_survives_api_calls() {
        let db = ":memory:".to_owned();
        let item = note("test", "sample");
        memory_upsert_item(db.clone(), item.clone()).unwrap();
        assert_eq!(
            memory_search(db.clone(), None, None, "sample".into(), 5).unwrap(),
            [item]
        );
        assert!(memory_delete_item(db, "test".into()).unwrap());
    }

    #[test]
    fn cjk_phrase_requires_contiguous_overlapping_bigrams() {
        assert_eq!(bigrams("指纹浏览器"), "指纹 纹浏 浏览 览器");
        let db = Store::new();
        db.put(note("a", "指纹浏览器"));
        db.put(note("b", "纹浏 浏览 览器"));
        assert_eq!(db.ids("纹浏览"), ["a"]);
        assert_eq!(db.ids("浏览器"), ["a"]);
        assert_eq!(db.ids("器"), ["a", "b"]);
        assert!(db.ids("x").is_empty());
    }

    #[test]
    fn japanese_korean_and_mixed_script_search() {
        let db = Store::new();
        db.put(note("a", "Rust日本語ブラウザ"));
        db.put(note("b", "기억저장소"));
        assert_eq!(db.ids("rust日本"), ["a"]);
        assert_eq!(db.ids("ラウ"), ["a"]);
        assert_eq!(db.ids("억저장"), ["b"]);
    }

    #[test]
    fn separate_fields_filters_and_literal_search_terms() {
        let db = Store::new();
        let mut a = note("a", "Café");
        a.body = "浏览器".into();
        a.url = "https://sub.example.com/".into();
        a.tags = "alpha".into();
        let mut b = a.clone();
        b.id = "b".into();
        b.env_id = "other".into();
        b.kind = "tab".into();
        db.put(a.clone());
        db.put(b);
        assert_eq!(db.ids("cafe 浏览 example alpha"), ["a", "b"]);
        assert_eq!(
            memory_search(
                db.0.clone(),
                Some("demo".into()),
                Some("note".into()),
                "浏览".into(),
                1
            )
            .unwrap(),
            [a]
        );
        assert!(memory_search(
            db.0.clone(),
            Some("demo".into()),
            Some("tab".into()),
            "".into(),
            1
        )
        .unwrap()
        .is_empty());
        assert!(db.ids("\" OR *").is_empty());
        assert!(db.ids("():*").is_empty());
        assert!(memory_search(db.0.clone(), None, None, "".into(), 0)
            .unwrap()
            .is_empty());
    }

    #[test]
    fn upsert_reindexes_and_delete_leaves_no_orphans() {
        let db = Store::new();
        db.put(note("a", "old"));
        db.put(note("a", "new"));
        assert!(db.ids("old").is_empty());
        assert_eq!(db.ids("new"), ["a"]);
        assert!(memory_delete_item(db.0.clone(), "a".into()).unwrap());
        assert!(!memory_delete_item(db.0.clone(), "a".into()).unwrap());
        let count: u32 = open(&db.0)
            .unwrap()
            .query_row("SELECT count(*) FROM memory_fts", [], |r| r.get(0))
            .unwrap();
        assert_eq!(count, 0);
    }

    #[test]
    fn broken_index_rolls_back_both_writes() {
        let mut db = open(":memory:").unwrap();
        save(&mut db, &note("a", "original")).unwrap();
        db.execute_batch("DROP TABLE memory_fts").unwrap();
        assert!(save(&mut db, &note("a", "replacement")).is_err());
        assert!(remove(&mut db, "a").is_err());
        let title: String = db
            .query_row("SELECT title FROM memory_items", [], |r| r.get(0))
            .unwrap();
        assert_eq!(title, "original");
    }

    #[test]
    fn pinned_and_recent_order_for_empty_and_ranked_search() {
        let db = Store::new();
        let mut item = note("a", "demo");
        db.put(item.clone());
        item.id = "b".into();
        item.pinned = true;
        db.put(item.clone());
        item.id = "c".into();
        item.pinned = false;
        item.updated_at = 100;
        db.put(item);
        for query in [" ", "demo"] {
            assert_eq!(db.ids(query), ["b", "c", "a"]);
        }
    }

    #[test]
    fn stats_include_empty_kinds_and_logical_file_size() {
        let db = Store::new();
        for kind in KINDS {
            let mut item = note(kind, "sample");
            item.kind = kind.into();
            db.put(item);
        }
        let stats = memory_stats(db.0.clone(), None).unwrap();
        assert_eq!(stats.total, 5);
        assert!(stats.db_bytes > 0);
        assert_eq!(stats.db_bytes, std::fs::metadata(&db.0).unwrap().len());
        let stats = memory_stats(db.0.clone(), Some("absent".into())).unwrap();
        assert_eq!(stats.total, 0);
        assert_eq!(stats.by_kind["bookmark"], 0);
    }

    #[test]
    fn invalid_kinds_and_unbounded_queries_are_rejected() {
        let mut item = note("a", "sample");
        item.kind = "other".into();
        assert!(memory_upsert_item(":memory:".into(), item).is_err());
        assert!(match_expression(&"a ".repeat(65)).is_err());
        assert!(open("file:demo?mode=memory").is_err());
    }
}
