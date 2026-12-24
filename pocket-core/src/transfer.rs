//! Inclusive HTTP byte ranges and metadata-only ZIP/APK reuse estimates.
//! Entry names are opaque identifiers. No archive member is extracted or executed.
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs::File,
    io::{self, BufReader, Read, Seek, SeekFrom},
};

const MAX_JSON: usize = 16 * 1024 * 1024;
const MAX_CHUNKS: u64 = 1_000_000;
const MIN_REUSE: u64 = 256 * 1024;

#[derive(Debug, PartialEq, Eq, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum TransferError {
    #[error("分块大小或已下载的字节范围无效")]
    InvalidRange,
    #[error("目标文件清单无效")]
    InvalidManifest,
    #[error("压缩包目录无效或格式不受支持")]
    InvalidArchive,
    #[error("传输计划超过大小限制")]
    TooLarge,
    #[error("无法读取文件")]
    FileRead,
}
use TransferError as Error;

impl From<io::Error> for TransferError {
    fn from(_: io::Error) -> Self {
        Self::FileRead
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize, uniffi::Record)]
#[serde(deny_unknown_fields, into = "[u64; 2]")]
pub struct DownloadRange {
    pub start: u64,
    pub end: u64,
}

impl From<DownloadRange> for [u64; 2] {
    fn from(range: DownloadRange) -> Self {
        [range.start, range.end]
    }
}

/// Both input and output ranges are inclusive. Ignore completed bytes beyond EOF.
#[uniffi::export]
pub fn plan_download_ranges(
    total_bytes: u64,
    chunk_bytes: u64,
    completed_ranges_json: String,
) -> Result<Vec<DownloadRange>, TransferError> {
    if completed_ranges_json.len() > MAX_JSON {
        return Err(Error::TooLarge);
    }
    let mut completed: Vec<DownloadRange> =
        serde_json::from_str(&completed_ranges_json).map_err(|_| Error::InvalidRange)?;
    if chunk_bytes == 0 || completed.iter().any(|r| r.start > r.end) {
        return Err(Error::InvalidRange);
    }
    completed.sort_unstable_by_key(|r| r.start);

    // Cursor and gap limits are exclusive so even a u64::MAX-byte object fits.
    let mut missing = Vec::new();
    let mut cursor = 0;
    let mut gap = |mut start: u64, stop: u64| {
        let count = stop.saturating_sub(start).div_ceil(chunk_bytes);
        if count > MAX_CHUNKS - missing.len() as u64 {
            return Err(Error::TooLarge);
        }
        while start < stop {
            let next = start + (stop - start).min(chunk_bytes);
            missing.push(DownloadRange {
                start,
                end: next - 1,
            });
            start = next;
        }
        Ok(())
    };
    for range in completed {
        if range.start >= total_bytes {
            break;
        }
        gap(cursor, range.start)?;
        cursor = cursor.max(range.end.min(total_bytes - 1) + 1);
    }
    gap(cursor, total_bytes)?;
    Ok(missing)
}

#[derive(Debug, Deserialize)]
struct ManifestEntry {
    name: String,
    crc32: u32,
    #[serde(alias = "compressedSize")]
    compressed_size: u64,
    #[serde(alias = "uncompressedSize")]
    uncompressed_size: u64,
    #[serde(alias = "compressionMethod", alias = "method")]
    compression_method: u16,
}

#[derive(Debug, Serialize, uniffi::Record)]
pub struct ZipReusePlan {
    pub matched_count: u32,
    pub reused_bytes: u64,
    pub download_bytes: u64,
    pub total_bytes: u64,
    pub reuse_percent: f64,
    pub reusable_names: Vec<String>,
}

// All offsets passed to these helpers are constants in fixed-size ZIP headers.
fn le16(bytes: &[u8], i: usize) -> u16 {
    u16::from_le_bytes([bytes[i], bytes[i + 1]])
}

fn le32(bytes: &[u8], i: usize) -> u32 {
    u32::from_le_bytes([bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]])
}

struct Directory {
    count: u16,
    start: u64,
    end: u64,
}

fn directory(file: &mut File) -> Result<Directory, Error> {
    const EOCD: usize = 22;
    let size = file.metadata()?.len();
    let mut tail = vec![0; size.min((EOCD + u16::MAX as usize) as u64) as usize];
    let offset = size - tail.len() as u64;
    file.seek(SeekFrom::Start(offset))?;
    file.read_exact(&mut tail)?;
    for (i, record) in tail.windows(EOCD).enumerate().rev() {
        if !record.starts_with(b"PK\x05\x06") || i + EOCD + le16(record, 20) as usize != tail.len()
        {
            continue;
        }
        // A signature in the comment is insufficient: the CD must end here.
        let end = offset + i as u64;
        let start = u64::from(le32(record, 16));
        if start + u64::from(le32(record, 12)) != end {
            continue;
        }
        let count = le16(record, 10);
        // Fail closed for split disks and ZIP64, whose offsets use other records.
        if le32(record, 4) != 0
            || le16(record, 8) != count
            || count == u16::MAX
            || start == u64::from(u32::MAX)
            || le32(record, 12) == u32::MAX
        {
            return Err(Error::InvalidArchive);
        }
        return Ok(Directory { count, start, end });
    }
    Err(Error::InvalidArchive)
}

/// Compare raw names and compressed metadata, retaining only manifest matches.
/// The APK signing block, if present, precedes the CD and needs no special scan.
fn find_reusable(file: &mut File, entries: &[ManifestEntry]) -> Result<Vec<bool>, Error> {
    let mut index = HashMap::new();
    for (i, entry) in entries.iter().enumerate() {
        if entry.name.is_empty()
            || entry.name.contains('\0')
            || entry.name.len() > u16::MAX as usize
            || index.insert(entry.name.as_bytes(), Some(i)).is_some()
        {
            return Err(Error::InvalidManifest);
        }
    }
    let dir = directory(file)?;
    file.seek(SeekFrom::Start(dir.start))?;
    let mut reader = BufReader::new(file);
    let mut position = dir.start;
    let mut name = Vec::new();
    let mut candidates = vec![None; entries.len()];
    for _ in 0..dir.count {
        let mut header = [0; 46];
        reader.read_exact(&mut header)?;
        let flags = le16(&header, 8);
        let compressed = le32(&header, 20);
        let original = le32(&header, 24);
        let name_len = le16(&header, 28);
        let skip = u64::from(le16(&header, 30)) + u64::from(le16(&header, 32));
        let local = le32(&header, 42);
        position += 46 + u64::from(name_len) + skip;
        if !header.starts_with(b"PK\x01\x02")
            || position > dir.end
            || name_len == 0
            || le16(&header, 34) != 0
            || [compressed, original, local].contains(&u32::MAX)
            || u64::from(local) + 30 + u64::from(name_len) + u64::from(compressed) > dir.start
        {
            return Err(Error::InvalidArchive);
        }
        name.resize(name_len as usize, 0);
        reader.read_exact(&mut name)?;
        reader.seek_relative(skip as i64)?;
        let Some(slot) = index.get_mut(name.as_slice()) else {
            continue;
        };
        // Reuse by name must be unambiguous even when only one duplicate matches.
        let i = slot.take().ok_or(Error::InvalidArchive)?;
        let entry = &entries[i];
        if entry.compressed_size >= MIN_REUSE
            && !entry.name.ends_with('/')
            && flags & 0x41 == 0 // no encrypted members
            && entry.crc32 == le32(&header, 16)
            && entry.compressed_size == u64::from(compressed)
            && entry.uncompressed_size == u64::from(original)
            && entry.compression_method == le16(&header, 10)
        {
            candidates[i] = Some((u64::from(local), flags));
        }
    }
    if position != dir.end {
        return Err(Error::InvalidArchive);
    }
    // Reject bogus offsets and truncated data before promising any savings.
    let file = reader.into_inner();
    for (candidate, entry) in candidates.iter().zip(entries) {
        let Some((offset, flags)) = *candidate else {
            continue;
        };
        file.seek(SeekFrom::Start(offset))?;
        let mut local = [0; 30];
        file.read_exact(&mut local)?;
        let data = offset + 30 + u64::from(le16(&local, 26)) + u64::from(le16(&local, 28));
        // Bit 3 puts the CRC and sizes after the data in a descriptor.
        if !local.starts_with(b"PK\x03\x04")
            || le16(&local, 6) != flags
            || le16(&local, 8) != entry.compression_method
            || le16(&local, 26) as usize != entry.name.len()
            || data + entry.compressed_size > dir.start
            || (flags & 8 == 0
                && (le32(&local, 14) != entry.crc32
                    || u64::from(le32(&local, 18)) != entry.compressed_size
                    || u64::from(le32(&local, 22)) != entry.uncompressed_size))
        {
            return Err(Error::InvalidArchive);
        }
        name.resize(entry.name.len(), 0);
        file.read_exact(&mut name)?;
        if name != entry.name.as_bytes() {
            return Err(Error::InvalidArchive);
        }
    }
    Ok(candidates.iter().map(Option::is_some).collect())
}

/// Totals count compressed payload bytes only, in target manifest order.
/// Matching metadata is a planning hint. Verify the final artifact independently.
#[uniffi::export]
pub fn plan_zip_reuse(
    baseline_zip_path: String,
    target_manifest_entries_json: String,
) -> Result<ZipReusePlan, TransferError> {
    if target_manifest_entries_json.len() > MAX_JSON {
        return Err(Error::TooLarge);
    }
    let entries: Vec<ManifestEntry> =
        serde_json::from_str(&target_manifest_entries_json).map_err(|_| Error::InvalidManifest)?;
    let total_bytes = entries.iter().try_fold(0u64, |sum, entry| {
        sum.checked_add(entry.compressed_size)
            .ok_or(Error::TooLarge)
    })?;
    let matched = find_reusable(&mut File::open(baseline_zip_path)?, &entries)?;
    let mut reused_bytes = 0;
    let mut reusable_names = Vec::new();
    for (entry, reuse) in entries.into_iter().zip(matched) {
        if reuse {
            reused_bytes += entry.compressed_size;
            reusable_names.push(entry.name);
        }
    }
    Ok(ZipReusePlan {
        matched_count: reusable_names.len() as u32,
        reused_bytes,
        download_bytes: total_bytes - reused_bytes,
        total_bytes,
        reuse_percent: if total_bytes == 0 {
            0.0
        } else {
            100.0 * reused_bytes as f64 / total_bytes as f64
        },
        reusable_names,
    })
}

#[uniffi::export]
pub fn sha256_file_hex(path: String) -> Result<String, TransferError> {
    let mut file = File::open(path)?;
    let mut digest = Sha256::new();
    let mut buffer = vec![0; 64 * 1024];
    loop {
        match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(n) => digest.update(&buffer[..n]),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e.into()),
        }
    }
    Ok(format!("{:x}", digest.finalize()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::{write::DeflateEncoder, Compression, Crc};
    use serde_json::{json, Value};
    use std::{io::Write, path::PathBuf};

    #[test]
    fn uncovered_tail_and_inclusive_endpoints() {
        let ranges = plan_download_ranges(9, 4, "[]".into()).unwrap();
        assert_eq!(
            serde_json::to_value(ranges).unwrap(),
            json!([[0, 3], [4, 7], [8, 8]])
        );
    }

    #[test]
    fn completed_ranges_merge_across_overlaps_and_adjacency() {
        let done = r#"[[4,6],[1,3],[2,5],[2,2],{"start":10,"end":20},[100,101]]"#;
        let ranges = plan_download_ranges(16, 2, done.into()).unwrap();
        assert_eq!(
            serde_json::to_value(ranges).unwrap(),
            json!([[0, 0], [7, 8], [9, 9]])
        );
    }

    #[test]
    fn zero_length_and_fully_covered_objects_need_no_download() {
        for total in [0, 1, 100] {
            assert!(plan_download_ranges(total, 1, "[[0,99]]".into())
                .unwrap()
                .is_empty());
        }
    }

    #[test]
    fn maximum_object_length_and_clamped_end_do_not_wrap() {
        let max = u64::MAX;
        let ranges =
            plan_download_ranges(max, max, format!("[[0,0],[{},{}]]", max - 2, max)).unwrap();
        assert_eq!(
            ranges,
            [DownloadRange {
                start: 1,
                end: max - 3
            }]
        );
        assert_eq!(
            plan_download_ranges(max, 1, "[]".into()),
            Err(Error::TooLarge)
        );
    }

    #[test]
    fn invalid_ranges_are_rejected_even_outside_the_file() {
        for json in [
            "[[9,8]]",
            "[[-1,2]]",
            "[[0,18446744073709551616]]",
            "[[1]]",
            "[[0,1,2]]",
        ] {
            assert_eq!(
                plan_download_ranges(5, 2, json.into()),
                Err(Error::InvalidRange)
            );
        }
        assert_eq!(
            plan_download_ranges(5, 0, "[]".into()),
            Err(Error::InvalidRange)
        );
    }

    #[test]
    fn exhaustive_small_resume_plans_cover_each_missing_byte_once() {
        for mask in 0..256u32 {
            let done: Vec<_> = (0..8u64)
                .rev()
                .filter(|n| mask & (1u32 << n) != 0)
                .map(|n| [n, n])
                .collect();
            let json = serde_json::to_string(&done).unwrap();
            for chunk in 1..=8 {
                let plan = plan_download_ranges(8, chunk, json.clone()).unwrap();
                assert!(plan
                    .iter()
                    .all(|r| r.start <= r.end && r.end - r.start < chunk));
                let bytes: Vec<_> = plan.iter().flat_map(|r| r.start..=r.end).collect();
                let expected: Vec<_> = (0..8u64).filter(|n| mask & (1u32 << n) == 0).collect();
                assert_eq!(bytes, expected);
            }
        }
    }

    struct Fixture(PathBuf);
    impl Fixture {
        fn new(contents: &[u8]) -> Self {
            let mut nonce = [0; 8];
            getrandom::getrandom(&mut nonce).unwrap();
            let name = format!("pocket-transfer-{:016x}.zip", u64::from_le_bytes(nonce));
            let path = std::env::temp_dir().join(name);
            File::create_new(&path)
                .unwrap()
                .write_all(contents)
                .unwrap();
            Self(path)
        }

        fn path(&self) -> String {
            self.0.to_str().unwrap().to_owned()
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    // Build a genuine ZIP including local headers, payloads, data descriptor,
    // comments and an optional APK signing-block-shaped gap before the CD.
    fn archive(apk: bool, comment: &[u8]) -> (Vec<u8>, Value) {
        let mut bytes = Vec::new();
        let mut directory = Vec::new();
        let mut entries = Vec::new();
        for (name, length, method) in [
            ("assets/大.bin", MIN_REUSE as usize, 0u16),
            ("classes.dex", 300_000, 8),
            ("small", MIN_REUSE as usize - 1, 0),
        ] {
            let mut crc = Crc::new();
            let source = vec![42; length];
            crc.update(&source);
            let mut flags = 1u16 << 11; // UTF-8
            let compressed = if method == 8 {
                flags |= 8;
                let mut encoder = DeflateEncoder::new(Vec::new(), Compression::none());
                encoder.write_all(&source).unwrap();
                encoder.finish().unwrap()
            } else {
                source
            };
            let mut common = [0u8; 26];
            common[0..2].copy_from_slice(&20u16.to_le_bytes());
            common[2..4].copy_from_slice(&flags.to_le_bytes());
            common[4..6].copy_from_slice(&method.to_le_bytes());
            common[8..10].copy_from_slice(&33u16.to_le_bytes()); // DOS date
            common[10..14].copy_from_slice(&crc.sum().to_le_bytes());
            common[14..18].copy_from_slice(&(compressed.len() as u32).to_le_bytes());
            common[18..22].copy_from_slice(&(length as u32).to_le_bytes());
            common[22..24].copy_from_slice(&(name.len() as u16).to_le_bytes());

            directory.extend_from_slice(b"PK\x01\x02\x14\x00");
            directory.extend_from_slice(&common);
            directory.extend_from_slice(&3u16.to_le_bytes());
            directory.extend_from_slice(&[0; 8]);
            directory.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
            directory.extend_from_slice(name.as_bytes());
            directory.extend_from_slice(b"tag");

            let mut local = common;
            if flags & 8 != 0 {
                local[10..22].fill(0);
            }
            bytes.extend_from_slice(b"PK\x03\x04");
            bytes.extend_from_slice(&local);
            bytes.extend_from_slice(name.as_bytes());
            bytes.extend_from_slice(&compressed);
            if flags & 8 != 0 {
                bytes.extend_from_slice(b"PK\x07\x08");
                bytes.extend_from_slice(&common[10..22]);
            }
            entries.push(json!({
                "name": name, "crc32": crc.sum(), "compressed_size": compressed.len(),
                "uncompressed_size": length, "compression_method": method
            }));
        }
        if apk {
            bytes.extend_from_slice(&24u64.to_le_bytes());
            bytes.extend_from_slice(&24u64.to_le_bytes());
            bytes.extend_from_slice(b"APK Sig Block 42");
        }
        let start = bytes.len() as u32;
        bytes.extend_from_slice(&directory);
        bytes.extend_from_slice(b"PK\x05\x06\0\0\0\0\x03\0\x03\0");
        bytes.extend_from_slice(&(directory.len() as u32).to_le_bytes());
        bytes.extend_from_slice(&start.to_le_bytes());
        bytes.extend_from_slice(&(comment.len() as u16).to_le_bytes());
        bytes.extend_from_slice(comment);
        (bytes, Value::Array(entries))
    }

    #[test]
    fn stored_and_deflated_members_count_compressed_bytes_in_target_order() {
        let (bytes, mut manifest) = archive(false, b"");
        let file = Fixture::new(&bytes);
        let compressed = manifest[1]["compressed_size"].as_u64().unwrap();
        manifest.as_array_mut().unwrap().reverse();
        let plan = plan_zip_reuse(file.path(), manifest.to_string()).unwrap();
        assert_eq!(plan.matched_count, 2);
        assert_eq!(plan.reusable_names, ["classes.dex", "assets/大.bin"]);
        assert_eq!(plan.reused_bytes, MIN_REUSE + compressed);
        assert_eq!(plan.download_bytes, MIN_REUSE - 1);
        assert_eq!(plan.total_bytes, plan.reused_bytes + plan.download_bytes);
        assert_eq!(
            plan.reuse_percent,
            100.0 * plan.reused_bytes as f64 / plan.total_bytes as f64
        );
    }

    #[test]
    fn apk_signing_block_and_maximum_comment_with_false_eocd() {
        let mut comment = vec![0; u16::MAX as usize];
        let fake = comment.len() - 22;
        comment[fake..fake + 4].copy_from_slice(b"PK\x05\x06");
        let (bytes, manifest) = archive(true, &comment);
        let file = Fixture::new(&bytes);
        let plan = plan_zip_reuse(file.path(), manifest.to_string()).unwrap();
        assert_eq!(plan.matched_count, 2);
    }

    #[test]
    fn all_five_metadata_fields_must_match() {
        let (bytes, manifest) = archive(false, b"");
        let file = Fixture::new(&bytes);
        for (key, value) in [
            ("name", json!("renamed")),
            ("crc32", json!(0)),
            ("compressed_size", json!(MIN_REUSE + 1)),
            ("uncompressed_size", json!(MIN_REUSE + 1)),
            ("compression_method", json!(8)),
        ] {
            let mut changed = manifest[0].clone();
            changed[key] = value;
            let plan = plan_zip_reuse(file.path(), json!([changed]).to_string()).unwrap();
            assert_eq!(plan.matched_count, 0, "{key}");
            assert_eq!(plan.download_bytes, plan.total_bytes);
        }
    }

    #[test]
    fn empty_archive_and_target_have_zero_reuse() {
        let file = Fixture::new(b"PK\x05\x06\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0");
        let plan = plan_zip_reuse(file.path(), "[]".into()).unwrap();
        assert_eq!(plan.total_bytes, 0);
        assert_eq!(plan.reuse_percent, 0.0);
    }

    #[test]
    fn duplicate_targets_and_overflow_are_rejected() {
        let (bytes, mut manifest) = archive(false, b"");
        let file = Fixture::new(&bytes);
        let duplicates = json!([manifest[0], manifest[0]]);
        assert_eq!(
            plan_zip_reuse(file.path(), duplicates.to_string()).unwrap_err(),
            Error::InvalidManifest
        );
        manifest[0]["compressed_size"] = json!(u64::MAX);
        assert_eq!(
            plan_zip_reuse(file.path(), manifest.to_string()).unwrap_err(),
            Error::TooLarge
        );
    }

    #[test]
    fn truncated_or_corrupt_zip_is_never_reusable() {
        let (mut bytes, manifest) = archive(false, b"");
        let end = bytes.len() - 22;
        let start = le32(&bytes, end + 16) as usize;
        for offset in [0, 30, start, start + 42, end + 4, end + 8, end + 16] {
            bytes[offset] ^= 1;
            let file = Fixture::new(&bytes);
            assert!(
                plan_zip_reuse(file.path(), manifest.to_string()).is_err(),
                "{offset}"
            );
            bytes[offset] ^= 1;
        }
        let truncated = Fixture::new(&bytes[..bytes.len() - 1]);
        assert!(plan_zip_reuse(truncated.path(), manifest.to_string()).is_err());
    }

    #[test]
    fn encrypted_entries_are_not_reusable() {
        let (mut bytes, manifest) = archive(false, b"");
        let start = le32(&bytes, bytes.len() - 6) as usize;
        bytes[start + 8] |= 1;
        bytes[6] |= 1;
        let file = Fixture::new(&bytes);
        let plan = plan_zip_reuse(file.path(), manifest.to_string()).unwrap();
        assert_eq!(plan.reusable_names, ["classes.dex"]);
    }

    #[test]
    fn duplicate_names_in_baseline_are_ambiguous() {
        let (mut bytes, manifest) = archive(false, b"");
        let start = le32(&bytes, bytes.len() - 6) as usize;
        let first = start + 46;
        let second = first + "assets/大.bin".len() + 3;
        // Rename the first CD entry and move the spare bytes into its comment.
        bytes[start + 28] = 11;
        bytes[start + 32] = (second - first - 11) as u8;
        bytes[first..first + 11].copy_from_slice(b"classes.dex");
        let file = Fixture::new(&bytes);
        assert_eq!(
            plan_zip_reuse(file.path(), manifest.to_string()).unwrap_err(),
            Error::InvalidArchive
        );
    }

    #[test]
    fn short_file_has_no_directory() {
        let short = Fixture::new(b"PK\x05\x06");
        assert_eq!(
            plan_zip_reuse(short.path(), "[]".into()).unwrap_err(),
            Error::InvalidArchive
        );
    }

    #[test]
    fn streaming_digest_matches_empty_and_million_a_vectors() {
        let empty = Fixture::new(&[]);
        assert_eq!(
            sha256_file_hex(empty.path()).unwrap(),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        let long = Fixture::new(&vec![b'a'; 1_000_000]);
        assert_eq!(
            sha256_file_hex(long.path()).unwrap(),
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        );
    }
}
