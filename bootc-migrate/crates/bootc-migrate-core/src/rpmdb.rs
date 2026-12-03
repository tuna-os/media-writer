//! Read an rpm database without the `rpm` binary.
//!
//! The software report compares the host against the target image's
//! packages. A Debian or Arch host has no `rpm`, so the target's
//! `rpmdb.sqlite` is read here: each row of its `Packages` table is an rpm
//! header blob, and only the name and file list are needed.

use anyhow::{Context, Result, bail};
use std::path::Path;

const TAG_NAME: u32 = 1000;
const TAG_DIRINDEXES: u32 = 1116;
const TAG_BASENAMES: u32 = 1117;
const TAG_DIRNAMES: u32 = 1118;

const TYPE_INT32: u32 = 4;
const TYPE_STRING: u32 = 6;
const TYPE_STRING_ARRAY: u32 = 8;

/// One package: its name and installed file paths.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RpmPackage {
    pub name: String,
    pub files: Vec<String>,
}

struct Entry {
    tag: u32,
    kind: u32,
    offset: usize,
    count: usize,
}

fn be32(bytes: &[u8], at: usize) -> Result<u32> {
    let slice = bytes
        .get(at..at + 4)
        .context("rpm header is shorter than its index says")?;
    Ok(u32::from_be_bytes([slice[0], slice[1], slice[2], slice[3]]))
}

fn strings(data: &[u8], offset: usize, count: usize) -> Result<Vec<String>> {
    let mut out = Vec::with_capacity(count);
    let mut at = offset;
    for _ in 0..count {
        let rest = data
            .get(at..)
            .context("rpm header string runs past its data")?;
        let end = rest
            .iter()
            .position(|b| *b == 0)
            .context("rpm header string is not terminated")?;
        out.push(String::from_utf8_lossy(&rest[..end]).into_owned());
        at += end + 1;
    }
    Ok(out)
}

/// Parse one header blob as stored in `rpmdb.sqlite` (no lead, no magic).
pub fn parse_header(blob: &[u8]) -> Result<RpmPackage> {
    let index_len = be32(blob, 0)? as usize;
    let data_len = be32(blob, 4)? as usize;
    let data_start = 8 + index_len * 16;
    let data = blob
        .get(data_start..data_start + data_len)
        .context("rpm header data is truncated")?;
    let mut entries = Vec::with_capacity(index_len);
    for i in 0..index_len {
        let at = 8 + i * 16;
        entries.push(Entry {
            tag: be32(blob, at)?,
            kind: be32(blob, at + 4)?,
            offset: be32(blob, at + 8)? as usize,
            count: be32(blob, at + 12)? as usize,
        });
    }
    let find = |tag: u32, kind: u32| entries.iter().find(|e| e.tag == tag && e.kind == kind);

    let Some(name) = find(TAG_NAME, TYPE_STRING) else {
        bail!("rpm header has no name");
    };
    let name = strings(data, name.offset, 1)?.remove(0);

    let mut files = Vec::new();
    if let (Some(base), Some(dirs), Some(index)) = (
        find(TAG_BASENAMES, TYPE_STRING_ARRAY),
        find(TAG_DIRNAMES, TYPE_STRING_ARRAY),
        find(TAG_DIRINDEXES, TYPE_INT32),
    ) {
        let basenames = strings(data, base.offset, base.count)?;
        let dirnames = strings(data, dirs.offset, dirs.count)?;
        for (i, basename) in basenames.iter().enumerate() {
            let dir = be32(data, index.offset + i * 4)? as usize;
            let dir = dirnames
                .get(dir)
                .context("rpm header directory index is out of range")?;
            files.push(format!("{dir}{basename}"));
        }
    }
    Ok(RpmPackage { name, files })
}

/// Read every package in `<dbpath>/rpmdb.sqlite`, sorted by name.
pub fn read_sqlite(dbpath: &Path) -> Result<Vec<RpmPackage>> {
    let file = dbpath.join("rpmdb.sqlite");
    if !file.is_file() {
        bail!(
            "{} is not an sqlite rpm database (no rpmdb.sqlite)",
            dbpath.display()
        );
    }
    // Work on a copy: the source is read-only or an extracted image layer,
    // and sqlite must be able to replay a -wal file left next to it.
    let scratch = tempfile::tempdir().context("creating a scratch dir for the rpm database")?;
    for suffix in ["", "-wal", "-shm"] {
        let source = dbpath.join(format!("rpmdb.sqlite{suffix}"));
        if source.is_file() {
            std::fs::copy(
                &source,
                scratch.path().join(format!("rpmdb.sqlite{suffix}")),
            )
            .with_context(|| format!("copying {}", source.display()))?;
        }
    }
    let connection = rusqlite::Connection::open(scratch.path().join("rpmdb.sqlite"))
        .with_context(|| format!("opening {}", file.display()))?;
    let mut statement = connection
        .prepare("SELECT blob FROM Packages")
        .context("reading the Packages table")?;
    let mut rows = statement.query([])?;
    let mut packages = Vec::new();
    while let Some(row) = rows.next()? {
        let blob: Vec<u8> = row.get(0)?;
        let package = parse_header(&blob)?;
        if package.name != "gpg-pubkey" {
            packages.push(package);
        }
    }
    packages.sort_by(|left, right| left.name.cmp(&right.name));
    Ok(packages)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Build a header blob from (tag, type, count, data bytes) entries.
    pub(crate) fn header(entries: &[(u32, u32, u32, Vec<u8>)]) -> Vec<u8> {
        let mut index = Vec::new();
        let mut data = Vec::new();
        for (tag, kind, count, bytes) in entries {
            if *kind == TYPE_INT32 {
                while data.len() % 4 != 0 {
                    data.push(0);
                }
            }
            index.extend_from_slice(&tag.to_be_bytes());
            index.extend_from_slice(&kind.to_be_bytes());
            index.extend_from_slice(&(data.len() as u32).to_be_bytes());
            index.extend_from_slice(&count.to_be_bytes());
            data.extend_from_slice(bytes);
        }
        let mut blob = Vec::new();
        blob.extend_from_slice(&(entries.len() as u32).to_be_bytes());
        blob.extend_from_slice(&(data.len() as u32).to_be_bytes());
        blob.extend(index);
        blob.extend(data);
        blob
    }

    fn cstrings(values: &[&str]) -> Vec<u8> {
        values
            .iter()
            .flat_map(|v| v.bytes().chain(std::iter::once(0)))
            .collect()
    }

    pub(crate) fn package_blob(name: &str, dirs: &[&str], files: &[(&str, u32)]) -> Vec<u8> {
        let basenames: Vec<&str> = files.iter().map(|(b, _)| *b).collect();
        let indexes: Vec<u8> = files.iter().flat_map(|(_, d)| d.to_be_bytes()).collect();
        header(&[
            (TAG_NAME, TYPE_STRING, 1, cstrings(&[name])),
            (
                TAG_BASENAMES,
                TYPE_STRING_ARRAY,
                basenames.len() as u32,
                cstrings(&basenames),
            ),
            (
                TAG_DIRNAMES,
                TYPE_STRING_ARRAY,
                dirs.len() as u32,
                cstrings(dirs),
            ),
            (TAG_DIRINDEXES, TYPE_INT32, files.len() as u32, indexes),
        ])
    }

    #[test]
    fn header_yields_name_and_joined_file_paths() {
        let blob = package_blob(
            "cowsay",
            &["/usr/bin/", "/usr/share/cowsay/"],
            &[("cowsay", 0), ("default.cow", 1)],
        );
        let package = parse_header(&blob).unwrap();
        assert_eq!(package.name, "cowsay");
        assert_eq!(
            package.files,
            ["/usr/bin/cowsay", "/usr/share/cowsay/default.cow"]
        );
    }

    #[test]
    fn truncated_header_is_an_error_not_a_panic() {
        let blob = package_blob("cowsay", &["/usr/bin/"], &[("cowsay", 0)]);
        assert!(parse_header(&blob[..blob.len() - 3]).is_err());
        assert!(parse_header(&blob[..6]).is_err());
    }

    #[test]
    fn sqlite_database_round_trip_skips_gpg_pubkey() {
        let dir = tempfile::tempdir().unwrap();
        let connection = rusqlite::Connection::open(dir.path().join("rpmdb.sqlite")).unwrap();
        connection
            .execute(
                "CREATE TABLE Packages (hnum INTEGER PRIMARY KEY AUTOINCREMENT, blob BLOB NOT NULL)",
                [],
            )
            .unwrap();
        for blob in [
            package_blob("zsh", &["/usr/bin/"], &[("zsh", 0)]),
            package_blob("gpg-pubkey", &[], &[]),
            package_blob("bash", &["/usr/bin/"], &[("bash", 0)]),
        ] {
            connection
                .execute("INSERT INTO Packages (blob) VALUES (?1)", [blob])
                .unwrap();
        }
        drop(connection);
        let packages = read_sqlite(dir.path()).unwrap();
        let names: Vec<&str> = packages.iter().map(|p| p.name.as_str()).collect();
        assert_eq!(names, ["bash", "zsh"]);
        assert_eq!(packages[0].files, ["/usr/bin/bash"]);
    }
}
