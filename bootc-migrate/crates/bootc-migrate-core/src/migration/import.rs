//! Phase 1: import OSTree file objects into the composefs object store.

use super::*;
use anyhow::bail;
use composefs::fsverity::{
    FsVerityHashValue, Sha512HashValue, enable_verity_with_retry, measure_verity_opt,
};

// ---- Phase 1 ----

pub fn phase1_import_objects(report: &PreflightReport, dry_run: bool) -> Result<()> {
    println!("=== Phase 1: Importing OSTree objects ===");
    let ostree_repo = "/sysroot/ostree/repo";
    if !Path::new(ostree_repo).exists() {
        println!("No OSTree repository found. Skipping.");
        return Ok(());
    }

    let file_objects = crate::ostree::scan_ostree_file_objects(ostree_repo)
        .context("failed to scan ostree repository")?;
    let total_objects = file_objects.len();
    println!("Found {} file objects to import.", total_objects);

    if dry_run {
        println!(
            "[DRY RUN] Would import {} objects into composefs store.",
            total_objects
        );
        return Ok(());
    }

    let mut count = 0usize;
    let mut reflink_count = 0usize;
    // The store keys objects by content alone; see `completeness`.
    let mut contents = std::collections::HashSet::new();
    for obj in file_objects {
        let digest = crate::composefs::compute_fsverity_sha512(&obj.path)?;
        contents.insert(digest.to_hex());
        let target_path = Path::new("/sysroot/composefs/objects").join(digest.to_object_pathname());

        if !target_path.exists() {
            let target_dir = target_path
                .parent()
                .expect("object path always has a parent directory");
            fs::create_dir_all(target_dir)?;
            if report.supports_reflink {
                if crate::reflink::reflink(&obj.path, &target_path).is_ok() {
                    reflink_count += 1;
                } else {
                    fs::copy(&obj.path, &target_path)?;
                }
            } else {
                fs::copy(&obj.path, &target_path)?;
            }
        }

        let actual = crate::composefs::compute_fsverity_sha512(&target_path)?;
        if actual != digest {
            bail!(
                "imported composefs object {} has digest {}, expected {}",
                target_path.display(),
                actual.to_hex(),
                digest.to_hex()
            );
        }
        let object = fs::File::open(&target_path)
            .with_context(|| format!("opening imported object {}", target_path.display()))?;
        match measure_verity_opt::<Sha512HashValue>(&object)
            .with_context(|| format!("measuring {}", target_path.display()))?
        {
            Some(measured) if measured != digest => bail!(
                "imported composefs object {} has fs-verity digest {}, expected {}",
                target_path.display(),
                measured.to_hex(),
                digest.to_hex()
            ),
            Some(_) => {}
            None => enable_verity_with_retry::<Sha512HashValue>(&object)
                .with_context(|| format!("enabling fs-verity on {}", target_path.display()))?,
        }
        count += 1;
        if count.is_multiple_of(1000) {
            println!("Imported {}/{} objects...", count, total_objects);
        }
    }
    println!("Imported {} objects ({} reflinked).", count, reflink_count);

    // Post-Phase-1 completeness verification: every distinct content must
    // be in the store. A shortfall means the store lost objects after they
    // were written and verified above.
    let composefs_objects_dir = Path::new("/sysroot/composefs/objects");
    if composefs_objects_dir.exists() {
        let stored = crate::preflight::count_composefs_files(composefs_objects_dir);
        match completeness(stored, contents.len()) {
            Completeness::Complete => println!(
                "[phase1] composefs object completeness OK: {} stored for {} distinct contents \
                 ({} OSTree file objects; objects that differ only in owner, mode or xattrs \
                 share one composefs object).",
                stored,
                contents.len(),
                total_objects
            ),
            Completeness::Missing(missing) => eprintln!(
                "[phase1] WARNING: composefs object store has {} objects but {} distinct \
                 contents were imported ({} missing). The resulting composefs image may not \
                 boot correctly.",
                stored,
                contents.len(),
                missing
            ),
        }
    }
    Ok(())
}

/// The outcome of the post-import count.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Completeness {
    Complete,
    /// This many distinct contents are not in the store.
    Missing(usize),
}

/// Compare the objects in the composefs store with the distinct contents
/// that Phase 1 imported. Not with the number of OSTree file objects: an
/// OSTree checksum covers owner, mode and xattrs as well as the content, and
/// a composefs object name covers the content only. OSTree objects that
/// differ only in that metadata (empty files, the same file with two SELinux
/// labels) become one composefs object. Utah testing has 94008 file objects
/// and 93362 distinct contents; the old count warned of 646 missing objects
/// that were never missing. The store may hold more (objects of an earlier
/// run), never fewer.
pub(crate) fn completeness(stored: usize, distinct_contents: usize) -> Completeness {
    match distinct_contents.checked_sub(stored) {
        Some(missing) if missing > 0 => Completeness::Missing(missing),
        _ => Completeness::Complete,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn completeness_counts_distinct_contents() {
        for (stored, distinct, expected) in [
            // Utah testing, run 47450783625: every distinct content stored.
            (93362, 93362, Completeness::Complete),
            (93400, 93362, Completeness::Complete),
            (0, 0, Completeness::Complete),
            (93361, 93362, Completeness::Missing(1)),
            (0, 5, Completeness::Missing(5)),
        ] {
            assert_eq!(
                completeness(stored, distinct),
                expected,
                "{stored} for {distinct}"
            );
        }
    }
}
