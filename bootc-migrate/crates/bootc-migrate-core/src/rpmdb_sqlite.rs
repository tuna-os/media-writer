//! Read package names and file lists from an `rpmdb.sqlite` without `rpm`.
//!
//! The software report compares the host's packages with the target
//! image's. On an rpm host the target's database is read with `rpm`, but an
//! Ubuntu or Arch host has no `rpm` binary, so a package install to
//! fedora-bootc reported "executing rpm query: No such file or directory"
//! and suppressed every comparison. This module reads the database file
//! directly: SQLite's table b-tree (and its write-ahead log, when one is
//! left beside it) for the `Packages` table, then each stored rpm header for
//! its name and files. It only reads, and refuses what it does not know
//! rather than guessing.

use std::collections::HashMap;
use std::fs;
use std::path::Path;

use anyhow::{Context, Result, anyhow, bail, ensure};

use crate::software_report::InstalledPackage;

const SQLITE_MAGIC: &[u8; 16] = b"SQLite format 3\0";
const PACKAGES_TABLE: &str = "Packages";

const RPMTAG_NAME: u32 = 1000;
const RPMTAG_OLDFILENAMES: u32 = 1027;
const RPMTAG_DIRINDEXES: u32 = 1116;
const RPMTAG_BASENAMES: u32 = 1117;
const RPMTAG_DIRNAMES: u32 = 1118;

const RPM_INT32_TYPE: u32 = 4;
const RPM_STRING_TYPE: u32 = 6;
const RPM_STRING_ARRAY_TYPE: u32 = 8;

/// Every package in the `rpmdb.sqlite` at `path`, with its files.
pub fn read_packages(path: &Path) -> Result<Vec<InstalledPackage>> {
    let main = fs::read(path).with_context(|| format!("reading {}", path.display()))?;
    let mut wal_path = path.as_os_str().to_owned();
    wal_path.push("-wal");
    let wal = match fs::read(&wal_path) {
        Ok(bytes) => Some(bytes),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => {
            return Err(e).with_context(|| format!("reading {}", Path::new(&wal_path).display()));
        }
    };
    let db = Database::open(main, wal.as_deref())?;
    let root = db
        .table_root(PACKAGES_TABLE)?
        .ok_or_else(|| anyhow!("the database has no {PACKAGES_TABLE} table"))?;
    let mut packages = Vec::new();
    db.walk_table(root, 0, &mut |record| {
        let values = parse_record(record)?;
        // `hnum INTEGER PRIMARY KEY, blob BLOB`: the key is the rowid, so
        // the header is the second column.
        let Some(Value::Blob(header)) = values.get(1) else {
            bail!("a {PACKAGES_TABLE} row has no header blob");
        };
        if let Some(package) = parse_header(header)? {
            packages.push(package);
        }
        Ok(())
    })?;
    Ok(packages)
}

/// A read-only view of one SQLite file, with committed WAL frames applied.
struct Database {
    bytes: Vec<u8>,
    page_size: usize,
    usable: usize,
    pages: usize,
    /// Page number to the newest committed copy of that page in the WAL.
    wal_pages: HashMap<u32, Vec<u8>>,
}

impl Database {
    fn open(bytes: Vec<u8>, wal: Option<&[u8]>) -> Result<Self> {
        ensure!(
            bytes.len() >= 100 && &bytes[..16] == SQLITE_MAGIC,
            "not an SQLite 3 database"
        );
        let page_size = match u16::from_be_bytes([bytes[16], bytes[17]]) {
            1 => 65536,
            n => n as usize,
        };
        ensure!(
            page_size >= 512 && page_size.is_power_of_two(),
            "invalid SQLite page size {page_size}"
        );
        let reserved = bytes[20] as usize;
        let usable = page_size
            .checked_sub(reserved)
            .filter(|u| *u >= 480)
            .ok_or_else(|| anyhow!("invalid SQLite reserved space {reserved}"))?;
        let encoding = u32::from_be_bytes(bytes[56..60].try_into().expect("4 bytes"));
        ensure!(
            encoding == 1 || encoding == 0,
            "SQLite text encoding {encoding} is not UTF-8"
        );
        let wal_pages = match wal {
            Some(wal) => committed_wal_pages(wal, page_size)?,
            None => HashMap::new(),
        };
        let pages = bytes.len() / page_size;
        Ok(Self {
            bytes,
            page_size,
            usable,
            pages,
            wal_pages,
        })
    }

    fn page(&self, number: u32) -> Result<&[u8]> {
        if let Some(page) = self.wal_pages.get(&number) {
            return Ok(page);
        }
        let index = (number as usize)
            .checked_sub(1)
            .filter(|i| *i < self.pages)
            .ok_or_else(|| anyhow!("SQLite page {number} is out of range"))?;
        Ok(&self.bytes[index * self.page_size..(index + 1) * self.page_size])
    }

    /// The root page of the table `name`, from `sqlite_master`.
    fn table_root(&self, name: &str) -> Result<Option<u32>> {
        let mut root = None;
        self.walk_table(1, 0, &mut |record| {
            let values = parse_record(record)?;
            if let (Some(Value::Text(kind)), Some(Value::Text(table)), Some(Value::Int(page))) =
                (values.first(), values.get(1), values.get(3))
                && kind == "table"
                && table.eq_ignore_ascii_case(name)
            {
                root = Some(u32::try_from(*page).context("table root page")?);
            }
            Ok(())
        })?;
        Ok(root)
    }

    /// Call `visit` with the payload of every row of the table b-tree whose
    /// root is `page`.
    fn walk_table(
        &self,
        page: u32,
        depth: usize,
        visit: &mut dyn FnMut(&[u8]) -> Result<()>,
    ) -> Result<()> {
        ensure!(depth < 64, "SQLite b-tree is deeper than 64 levels");
        let data = self.page(page)?;
        let header = if page == 1 { 100 } else { 0 };
        let kind = *data.get(header).context("empty SQLite page")?;
        let cells = be16(data, header + 3)? as usize;
        let (pointers, interior) = match kind {
            0x0d => (header + 8, false),
            0x05 => (header + 12, true),
            other => bail!("SQLite page {page} has type {other:#x}, not a table b-tree page"),
        };
        for i in 0..cells {
            let offset = be16(data, pointers + 2 * i)? as usize;
            if interior {
                let child = be32(data, offset)?;
                self.walk_table(child, depth + 1, visit)?;
            } else {
                let (size, n) = varint(data, offset)?;
                let (_rowid, m) = varint(data, offset + n)?;
                let payload = self.payload(data, offset + n + m, size as usize)?;
                visit(&payload)?;
            }
        }
        if interior {
            let right = be32(data, header + 8)?;
            self.walk_table(right, depth + 1, visit)?;
        }
        Ok(())
    }

    /// A table-leaf cell's payload of `size` bytes starting at `start`,
    /// followed through its overflow pages.
    fn payload(&self, page: &[u8], start: usize, size: usize) -> Result<Vec<u8>> {
        let u = self.usable;
        let max_local = u - 35;
        let local = if size <= max_local {
            size
        } else {
            let min_local = (u - 12) * 32 / 255 - 23;
            let k = min_local + (size - min_local) % (u - 4);
            if k <= max_local { k } else { min_local }
        };
        let mut out = Vec::with_capacity(size);
        out.extend_from_slice(
            page.get(start..start + local)
                .context("SQLite cell runs past its page")?,
        );
        if local < size {
            let mut next = be32(page, start + local)?;
            let mut hops = 0usize;
            while out.len() < size {
                ensure!(next != 0, "SQLite overflow chain ends early");
                hops += 1;
                ensure!(
                    hops <= self.pages + self.wal_pages.len(),
                    "SQLite overflow chain loops"
                );
                let overflow = self.page(next)?;
                let take = (size - out.len()).min(u - 4);
                out.extend_from_slice(&overflow[4..4 + take]);
                next = be32(overflow, 0)?;
            }
        }
        Ok(out)
    }
}

/// The newest committed copy of each page in a WAL file. Frames are read
/// in order while their salts match the header and their checksums chain;
/// pages from frames after the last commit are left out, as SQLite does.
fn committed_wal_pages(wal: &[u8], page_size: usize) -> Result<HashMap<u32, Vec<u8>>> {
    let mut committed = HashMap::new();
    if wal.len() < 32 {
        return Ok(committed);
    }
    let magic = be32(wal, 0)?;
    let big_endian = match magic {
        0x377f_0682 => false,
        0x377f_0683 => true,
        _ => bail!("the write-ahead log has an unknown magic number"),
    };
    ensure!(
        be32(wal, 8)? as usize == page_size,
        "the write-ahead log's page size differs from the database's"
    );
    let salt = (be32(wal, 16)?, be32(wal, 20)?);
    let mut sum = wal_checksum(&wal[..24], (0, 0), big_endian);
    if sum != (be32(wal, 24)?, be32(wal, 28)?) {
        return Ok(committed);
    }
    let mut pending: HashMap<u32, Vec<u8>> = HashMap::new();
    let frame_size = 24 + page_size;
    let mut at = 32;
    while at + frame_size <= wal.len() {
        let frame = &wal[at..at + frame_size];
        if (be32(frame, 8)?, be32(frame, 12)?) != salt {
            break;
        }
        sum = wal_checksum(&frame[..8], sum, big_endian);
        sum = wal_checksum(&frame[24..], sum, big_endian);
        if sum != (be32(frame, 16)?, be32(frame, 20)?) {
            break;
        }
        pending.insert(be32(frame, 0)?, frame[24..].to_vec());
        if be32(frame, 4)? != 0 {
            committed.extend(pending.drain());
        }
        at += frame_size;
    }
    Ok(committed)
}

fn wal_checksum(data: &[u8], (mut s0, mut s1): (u32, u32), big_endian: bool) -> (u32, u32) {
    for pair in data.as_chunks::<8>().0 {
        let word = |b: &[u8]| {
            let b: [u8; 4] = b.try_into().expect("4 bytes");
            if big_endian {
                u32::from_be_bytes(b)
            } else {
                u32::from_le_bytes(b)
            }
        };
        s0 = s0.wrapping_add(word(&pair[..4])).wrapping_add(s1);
        s1 = s1.wrapping_add(word(&pair[4..])).wrapping_add(s0);
    }
    (s0, s1)
}

#[derive(Debug, PartialEq)]
enum Value<'a> {
    Null,
    Int(i64),
    Real,
    Blob(&'a [u8]),
    Text(String),
}

/// The columns of one SQLite record.
fn parse_record(record: &[u8]) -> Result<Vec<Value<'_>>> {
    let (header_size, mut at) = varint(record, 0)?;
    let header_size = header_size as usize;
    ensure!(
        header_size <= record.len(),
        "SQLite record header runs past the record"
    );
    let mut body = header_size;
    let mut values = Vec::new();
    while at < header_size {
        let (serial, n) = varint(record, at)?;
        at += n;
        let take = |len: usize| -> Result<&[u8]> {
            record
                .get(body..body + len)
                .context("SQLite record value runs past the record")
        };
        let (value, len) = match serial {
            0 => (Value::Null, 0),
            1..=6 => {
                let len = [0, 1, 2, 3, 4, 6, 8][serial as usize];
                let bytes = take(len)?;
                let mut v: i64 = if bytes[0] & 0x80 != 0 { -1 } else { 0 };
                for b in bytes {
                    v = (v << 8) | i64::from(*b);
                }
                (Value::Int(v), len)
            }
            7 => (Value::Real, 8),
            8 => (Value::Int(0), 0),
            9 => (Value::Int(1), 0),
            n if n >= 12 && n % 2 == 0 => {
                let len = ((n - 12) / 2) as usize;
                (Value::Blob(take(len)?), len)
            }
            n if n >= 13 => {
                let len = ((n - 13) / 2) as usize;
                let text =
                    String::from_utf8(take(len)?.to_vec()).context("SQLite text is not UTF-8")?;
                (Value::Text(text), len)
            }
            n => bail!("SQLite record has reserved serial type {n}"),
        };
        body += len;
        values.push(value);
    }
    Ok(values)
}

/// SQLite's variable-length integer at `at`, and its length in bytes.
fn varint(data: &[u8], at: usize) -> Result<(u64, usize)> {
    let mut v: u64 = 0;
    for i in 0..9 {
        let b = *data
            .get(at + i)
            .context("SQLite varint runs past its page")?;
        if i == 8 {
            return Ok(((v << 8) | u64::from(b), 9));
        }
        v = (v << 7) | u64::from(b & 0x7f);
        if b & 0x80 == 0 {
            return Ok((v, i + 1));
        }
    }
    unreachable!("the loop returns by the ninth byte")
}

fn be16(data: &[u8], at: usize) -> Result<u16> {
    let b = data
        .get(at..at + 2)
        .context("read past the end of the page")?;
    Ok(u16::from_be_bytes([b[0], b[1]]))
}

fn be32(data: &[u8], at: usize) -> Result<u32> {
    let b = data
        .get(at..at + 4)
        .context("read past the end of the page")?;
    Ok(u32::from_be_bytes([b[0], b[1], b[2], b[3]]))
}

/// One rpm header as rpm stores it in the database: the index count, the
/// data length, the index entries and the data. `None` for a header with
/// no name.
fn parse_header(blob: &[u8]) -> Result<Option<InstalledPackage>> {
    let entries = be32(blob, 0)? as usize;
    let data_len = be32(blob, 4)? as usize;
    ensure!(entries <= 0xffff, "rpm header has {entries} index entries");
    let data_start = 8 + 16 * entries;
    let data = blob
        .get(data_start..data_start + data_len)
        .context("rpm header data runs past the blob")?;

    let mut name = None;
    let mut basenames = None;
    let mut dirnames = None;
    let mut dirindexes = None;
    let mut oldfilenames = None;
    for i in 0..entries {
        let entry = &blob[8 + 16 * i..8 + 16 * (i + 1)];
        let tag = be32(entry, 0)?;
        let kind = be32(entry, 4)?;
        let offset = be32(entry, 8)? as usize;
        let count = be32(entry, 12)? as usize;
        match (tag, kind) {
            (RPMTAG_NAME, RPM_STRING_TYPE) => name = Some(strings(data, offset, 1)?.remove(0)),
            (RPMTAG_BASENAMES, RPM_STRING_ARRAY_TYPE) => {
                basenames = Some(strings(data, offset, count)?)
            }
            (RPMTAG_DIRNAMES, RPM_STRING_ARRAY_TYPE) => {
                dirnames = Some(strings(data, offset, count)?)
            }
            (RPMTAG_OLDFILENAMES, RPM_STRING_ARRAY_TYPE) => {
                oldfilenames = Some(strings(data, offset, count)?)
            }
            (RPMTAG_DIRINDEXES, RPM_INT32_TYPE) => {
                let mut v = Vec::with_capacity(count);
                for j in 0..count {
                    v.push(be32(data, offset + 4 * j)? as usize);
                }
                dirindexes = Some(v);
            }
            _ => {}
        }
    }
    let Some(name) = name else {
        return Ok(None);
    };
    let files = match (basenames, dirnames, dirindexes, oldfilenames) {
        (Some(base), Some(dirs), Some(index), _) => {
            ensure!(
                base.len() == index.len(),
                "rpm header for {name} has {} basenames and {} dirindexes",
                base.len(),
                index.len()
            );
            base.iter()
                .zip(&index)
                .map(|(base, &i)| {
                    let dir = dirs
                        .get(i)
                        .ok_or_else(|| anyhow!("rpm header for {name} has a bad dirindex {i}"))?;
                    Ok(format!("{dir}{base}"))
                })
                .collect::<Result<Vec<_>>>()?
        }
        (_, _, _, Some(old)) => old,
        _ => Vec::new(),
    };
    Ok(Some(InstalledPackage { name, files }))
}

/// `count` NUL-terminated strings from `offset` in an rpm header's data.
fn strings(data: &[u8], offset: usize, count: usize) -> Result<Vec<String>> {
    let mut out = Vec::with_capacity(count.min(4096));
    let mut at = offset;
    for _ in 0..count {
        let rest = data
            .get(at..)
            .context("rpm header string runs past the data")?;
        let end = rest
            .iter()
            .position(|b| *b == 0)
            .context("rpm header string has no terminator")?;
        out.push(String::from_utf8_lossy(&rest[..end]).into_owned());
        at += end + 1;
    }
    ensure!(
        !out.is_empty() || count == 0,
        "rpm header string is missing"
    );
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// An rpm header with the region entry first, as rpm writes it.
    fn header(name: &str, dirs: &[&str], files: &[(usize, &str)]) -> Vec<u8> {
        let mut data = Vec::new();
        let mut index: Vec<[u32; 4]> = vec![[63, 7, 0, 16]];
        data.extend_from_slice(&[0u8; 16]);
        let mut push_strings = |tag: u32, kind: u32, items: &[&str], data: &mut Vec<u8>| {
            index.push([tag, kind, data.len() as u32, items.len() as u32]);
            for s in items {
                data.extend_from_slice(s.as_bytes());
                data.push(0);
            }
        };
        push_strings(RPMTAG_NAME, RPM_STRING_TYPE, &[name], &mut data);
        push_strings(RPMTAG_DIRNAMES, RPM_STRING_ARRAY_TYPE, dirs, &mut data);
        let bases: Vec<&str> = files.iter().map(|(_, b)| *b).collect();
        push_strings(RPMTAG_BASENAMES, RPM_STRING_ARRAY_TYPE, &bases, &mut data);
        while data.len() % 4 != 0 {
            data.push(0);
        }
        index.push([
            RPMTAG_DIRINDEXES,
            RPM_INT32_TYPE,
            data.len() as u32,
            files.len() as u32,
        ]);
        for (i, _) in files {
            data.extend_from_slice(&(*i as u32).to_be_bytes());
        }
        let mut blob = Vec::new();
        blob.extend_from_slice(&(index.len() as u32).to_be_bytes());
        blob.extend_from_slice(&(data.len() as u32).to_be_bytes());
        for e in &index {
            for v in e {
                blob.extend_from_slice(&v.to_be_bytes());
            }
        }
        blob.extend_from_slice(&data);
        blob
    }

    #[test]
    fn header_gives_name_and_files() {
        let blob = header(
            "cowsay",
            &["/usr/bin/", "/usr/share/cowsay/"],
            &[(0, "cowsay"), (1, "cows")],
        );
        let package = parse_header(&blob).unwrap().unwrap();
        assert_eq!(package.name, "cowsay");
        assert_eq!(package.files, ["/usr/bin/cowsay", "/usr/share/cowsay/cows"]);
    }

    #[test]
    fn header_with_a_bad_dirindex_is_refused() {
        let blob = header("bad", &["/usr/bin/"], &[(3, "x")]);
        assert!(parse_header(&blob).is_err());
        assert!(parse_header(&blob[..20]).is_err());
    }

    #[test]
    fn varints_and_records() {
        assert_eq!(varint(&[0x05], 0).unwrap(), (5, 1));
        assert_eq!(varint(&[0x81, 0x00], 0).unwrap(), (128, 2));
        // Header of 3 bytes: an int8, then a 2-byte text.
        let record = [3, 1, 17, 0xff, b'h', b'i'];
        assert_eq!(
            parse_record(&record).unwrap(),
            [Value::Int(-1), Value::Text("hi".into())]
        );
    }

    #[test]
    fn database_fixture_lists_every_package() {
        // Made by testdata/rpmdb-sqlite/make-fixture.py: 121 packages in
        // 1024-byte pages, so the table has interior pages and the larger
        // headers spill into overflow pages. The write-ahead log beside it
        // commits one more and holds frames of a transaction that never
        // committed.
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/rpmdb-sqlite");
        let packages = read_packages(&dir.join("rpmdb.sqlite")).unwrap();
        assert_eq!(packages.len(), 122);
        let cowsay = packages.iter().find(|p| p.name == "cowsay").unwrap();
        assert_eq!(
            cowsay.files,
            ["/usr/bin/cowsay", "/usr/share/cowsay/cows/default.cow"]
        );
        let big = packages.iter().find(|p| p.name == "package-0119").unwrap();
        assert_eq!(big.files.len(), 299);
        assert_eq!(big.files[298], "/usr/share/package-0119/file-0298");
        assert!(packages.iter().any(|p| p.name == "only-in-the-wal"));
        assert!(!packages.iter().any(|p| p.name == "uncommitted"));
    }

    #[test]
    fn not_a_database_is_refused() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("rpmdb.sqlite");
        fs::write(&path, b"not sqlite").unwrap();
        assert!(read_packages(&path).is_err());
    }
}
