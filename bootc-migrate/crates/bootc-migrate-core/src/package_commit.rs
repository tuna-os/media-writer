//! `bootc-rebase commit` after a package host switched (the "replace" half
//! of "Switch now, keep"): delete the old system's own files from the
//! physical root and its "Previous system" boot entry.
//!
//! `bootc install to-existing-root` puts the OSTree deployment beside the
//! old system on the same filesystem. The old `/usr`, `/etc` and friends
//! stay below `/sysroot` until this command runs. Three rules keep it safe:
//!
//! - It deletes only the top-level names in [`OLD_OS_ENTRIES`]. `home`,
//!   `boot`, `ostree`, `media`, `mnt` and anything unknown stay.
//! - It skips a name when a live mount uses a path inside it: the new
//!   system bind-mounts the old `/home` at `/var/home`, and a carried fstab
//!   can mount more.
//! - It runs only on a booted OSTree deployment that has the package
//!   rollback snapshot, which proves that the package route installed it.

use std::fs;
use std::path::PathBuf;
use std::process::Command;

use anyhow::{Context, Result, bail};

use crate::ostree_install_commit::{format_bytes, remount_command, tree_usage};
use crate::package_rollback::{self, ROLLBACK_DIR, ROLLBACK_ENTRY, ROLLBACK_ENTRY_ID};

/// Top-level names below the physical root that belong to the old system.
pub const OLD_OS_ENTRIES: &[&str] = &[
    "bin", "sbin", "lib", "lib32", "lib64", "libx32", "usr", "etc", "opt", "srv", "root", "var",
    "snap", "tmp", "cdrom",
];

/// Where the command looks; [`Layout::host`] on a real system.
#[derive(Debug, Clone)]
pub struct Layout {
    pub physical_root: PathBuf,
    pub boot_root: PathBuf,
    pub state_dir: PathBuf,
}

impl Layout {
    pub fn host() -> Self {
        Self {
            physical_root: PathBuf::from(crate::ostree_install::PHYSICAL_ROOT),
            boot_root: PathBuf::from("/boot"),
            state_dir: PathBuf::from(package_rollback::STATE_DIR),
        }
    }
}

/// One old-system entry to delete.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    pub name: String,
    pub bytes: u64,
}

/// What `commit` would do. `refusal` set means it does nothing.
#[derive(Debug, Clone, Default)]
pub struct Plan {
    pub targets: Vec<Target>,
    /// Old-system entries that stay, with the reason.
    pub kept: Vec<(String, String)>,
    pub refusal: Option<String>,
}

impl Plan {
    pub fn total_bytes(&self) -> u64 {
        self.targets.iter().map(|t| t.bytes).sum()
    }

    pub fn print(&self) {
        if let Some(why) = &self.refusal {
            println!("Refused: {why}");
            return;
        }
        for target in &self.targets {
            println!("  delete /{} ({})", target.name, format_bytes(target.bytes));
        }
        for (name, why) in &self.kept {
            println!("  keep   /{name}: {why}");
        }
        println!("  delete the \"Previous system\" boot entry and its kernel copies");
        println!("Total: {}", format_bytes(self.total_bytes()));
    }
}

/// Whether this host is a package host that switched and still has its
/// old system: the rollback snapshot exists.
pub fn applies(layout: &Layout) -> bool {
    layout
        .state_dir
        .join(package_rollback::SNAPSHOT_FILE)
        .is_file()
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Mount {
    dev: String,
    root: String,
    mountpoint: String,
}

fn unescape(field: &str) -> String {
    let mut out = String::with_capacity(field.len());
    let bytes = field.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\\'
            && i + 3 < bytes.len()
            && bytes[i + 1..i + 4]
                .iter()
                .all(|b| (b'0'..=b'7').contains(b))
        {
            let code = u8::from_str_radix(&field[i + 1..i + 4], 8).unwrap_or(b'?');
            out.push(code as char);
            i += 4;
        } else {
            out.push(bytes[i] as char);
            i += 1;
        }
    }
    out
}

fn parse_mountinfo(text: &str) -> Vec<Mount> {
    text.lines()
        .filter_map(|line| {
            let fields: Vec<&str> = line.split_whitespace().collect();
            if fields.len() < 5 {
                return None;
            }
            Some(Mount {
                dev: fields[2].to_string(),
                root: unescape(fields[3]),
                mountpoint: unescape(fields[4]),
            })
        })
        .collect()
}

fn inside(path: &str, dir: &str) -> bool {
    let dir = dir.trim_end_matches('/');
    path == dir
        || path
            .strip_prefix(dir)
            .is_some_and(|rest| rest.starts_with('/'))
}

/// Why `name` below the physical root must stay because a live mount uses
/// it, or None.
fn busy(name: &str, mounts: &[Mount], physical: &Mount) -> Option<String> {
    let base = physical.root.trim_end_matches('/');
    let on_disk = format!("{base}/{name}");
    let below_mountpoint = format!("{}/{name}", physical.mountpoint.trim_end_matches('/'));
    for mount in mounts {
        if mount == physical {
            continue;
        }
        if mount.dev == physical.dev && inside(&mount.root, &on_disk) {
            return Some(format!("{} uses it", mount.mountpoint));
        }
        if inside(&mount.mountpoint, &below_mountpoint) {
            return Some(format!("{} is mounted inside it", mount.mountpoint));
        }
    }
    None
}

/// What `commit` would delete on this host. `cmdline` is
/// `/proc/cmdline`, `mountinfo` is `/proc/self/mountinfo`.
pub fn plan(layout: &Layout, cmdline: &str, mountinfo: &str) -> Result<Plan> {
    let refuse = |why: String| {
        Ok(Plan {
            refusal: Some(why),
            ..Plan::default()
        })
    };
    if !cmdline
        .split_whitespace()
        .any(|arg| arg.starts_with("ostree="))
    {
        return refuse(
            "this system did not start from the new OSTree deployment; restart into it first"
                .into(),
        );
    }
    if !applies(layout) {
        return refuse(format!(
            "no package rollback snapshot in {}; this system has no previous package system",
            layout.state_dir.display()
        ));
    }
    let mounts = parse_mountinfo(mountinfo);
    let physical_mountpoint = layout.physical_root.to_string_lossy().to_string();
    let Some(physical) = mounts
        .iter()
        .rev()
        .find(|m| m.mountpoint == physical_mountpoint)
        .cloned()
    else {
        return refuse(format!("{physical_mountpoint} is not mounted"));
    };

    let mut plan = Plan::default();
    for name in OLD_OS_ENTRIES {
        let path = layout.physical_root.join(name);
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if let Some(why) = busy(name, &mounts, &physical) {
            plan.kept.push((name.to_string(), why));
            continue;
        }
        let bytes = if meta.file_type().is_symlink() {
            0
        } else {
            tree_usage(&path).with_context(|| format!("measuring {}", path.display()))?
        };
        plan.targets.push(Target {
            name: name.to_string(),
            bytes,
        });
    }
    Ok(plan)
}

/// Remove the rollback menu entry from a GRUB custom.cfg, keeping every
/// other line (the entry-selection block and the user's own entries).
fn without_rollback_menuentry(content: &str) -> String {
    let mut out = String::new();
    let mut skipping = false;
    for line in content.lines() {
        if !skipping
            && line.starts_with("menuentry ")
            && line.contains(&format!("--id {ROLLBACK_ENTRY_ID} "))
        {
            skipping = true;
            continue;
        }
        if skipping {
            if line == "}" {
                skipping = false;
            }
            continue;
        }
        out.push_str(line);
        out.push('\n');
    }
    out
}

/// What [`execute`] did.
#[derive(Debug, Clone, Default)]
pub struct Outcome {
    pub deleted: Vec<String>,
    pub reclaimed_bytes: u64,
}

/// Delete the plan's targets, then the "Previous system" entry, its kernel
/// copies and the rollback state (so the app stops offering the way back).
pub fn execute(layout: &Layout, plan: &Plan) -> Result<Outcome> {
    if let Some(why) = &plan.refusal {
        bail!("commit refused: {why}");
    }
    let mut outcome = Outcome::default();
    for target in &plan.targets {
        // Checked again right before the delete: only a known plain name.
        if !OLD_OS_ENTRIES.contains(&target.name.as_str()) {
            bail!(
                "refusing to delete /{}: not an old-system entry",
                target.name
            );
        }
        let path = layout.physical_root.join(&target.name);
        let meta = match fs::symlink_metadata(&path) {
            Ok(meta) => meta,
            Err(_) => continue,
        };
        if meta.is_dir() {
            fs::remove_dir_all(&path)
        } else {
            fs::remove_file(&path)
        }
        .with_context(|| format!("deleting {}", path.display()))?;
        println!("[commit] deleted {}", path.display());
        outcome.deleted.push(target.name.clone());
        outcome.reclaimed_bytes += target.bytes;
    }

    let entry = layout.boot_root.join("loader/entries").join(ROLLBACK_ENTRY);
    if entry.is_file() {
        fs::remove_file(&entry).with_context(|| format!("deleting {}", entry.display()))?;
        println!("[commit] deleted {}", entry.display());
    }
    for custom in [
        layout.boot_root.join("grub2/custom.cfg"),
        layout.boot_root.join("grub/custom.cfg"),
    ] {
        if let Ok(content) = fs::read_to_string(&custom)
            && content.contains(ROLLBACK_ENTRY_ID)
        {
            fs::write(&custom, without_rollback_menuentry(&content))
                .with_context(|| format!("rewriting {}", custom.display()))?;
            println!(
                "[commit] removed the Previous system entry from {}",
                custom.display()
            );
        }
    }
    let artifacts = layout.boot_root.join(ROLLBACK_DIR);
    if artifacts.is_dir() {
        fs::remove_dir_all(&artifacts)
            .with_context(|| format!("deleting {}", artifacts.display()))?;
        println!("[commit] deleted {}", artifacts.display());
    }
    if layout.state_dir.is_dir() {
        fs::remove_dir_all(&layout.state_dir)
            .with_context(|| format!("deleting {}", layout.state_dir.display()))?;
    }
    Ok(outcome)
}

fn run(argv: &[String]) -> Result<bool> {
    Ok(Command::new(&argv[0])
        .args(&argv[1..])
        .status()
        .with_context(|| format!("running {}", argv.join(" ")))?
        .success())
}

/// `bootc-rebase commit` on a package host that switched. Without `apply`
/// it only prints the plan. `confirm` gets the total size and says whether
/// to go ahead.
pub fn run_host(apply: bool, confirm: &dyn Fn(&str) -> Result<bool>) -> Result<()> {
    println!("=== Commit: remove the previous package system ===");
    let layout = Layout::host();
    let cmdline = fs::read_to_string("/proc/cmdline").context("reading /proc/cmdline")?;
    let mountinfo =
        fs::read_to_string("/proc/self/mountinfo").context("reading /proc/self/mountinfo")?;
    let plan = plan(&layout, &cmdline, &mountinfo)?;
    plan.print();
    if let Some(why) = &plan.refusal {
        bail!("commit refused: {why}");
    }
    if !apply {
        println!("Dry run complete: nothing was deleted. Re-run with --apply to delete.");
        return Ok(());
    }
    if !confirm(&format_bytes(plan.total_bytes()))? {
        println!("Not confirmed: nothing was deleted.");
        return Ok(());
    }
    let physical = layout.physical_root.to_string_lossy().to_string();
    if !run(&remount_command(&physical, false))? {
        bail!("could not make {physical} writable; nothing was deleted");
    }
    // /boot is read-only on some OSTree systems; a failure here shows up as
    // a failed delete below.
    let _ = run(&remount_command("/boot", false));
    let result = execute(&layout, &plan);
    let _ = run(&remount_command(&physical, true));
    let outcome = result?;
    println!(
        "Commit complete: {} old-system path(s) deleted, {} reclaimed. The previous system \
         is gone, and this system is the only one installed.",
        outcome.deleted.len(),
        format_bytes(outcome.reclaimed_bytes)
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;
    use tempfile::tempdir;

    const OSTREE_CMDLINE: &str =
        "BOOT_IMAGE=/vmlinuz root=UUID=1 rw ostree=/ostree/boot.1/default/abc/0";

    fn layout(root: &Path) -> Layout {
        Layout {
            physical_root: root.join("sysroot"),
            boot_root: root.join("boot"),
            state_dir: root.join("state"),
        }
    }

    fn old_system(root: &Path) -> Layout {
        let layout = layout(root);
        let sysroot = &layout.physical_root;
        for dir in [
            "usr/bin",
            "etc",
            "var/lib",
            "home/user",
            "ostree/repo",
            "boot",
            "mnt/data",
        ] {
            fs::create_dir_all(sysroot.join(dir)).unwrap();
        }
        fs::write(sysroot.join("usr/bin/bash"), "old bash").unwrap();
        fs::write(sysroot.join("home/user/notes.txt"), "keep me").unwrap();
        std::os::unix::fs::symlink("usr/bin", sysroot.join("bin")).unwrap();
        fs::create_dir_all(&layout.state_dir).unwrap();
        fs::write(layout.state_dir.join(package_rollback::SNAPSHOT_FILE), "{}").unwrap();
        layout
    }

    /// The physical root at /sysroot, and /var/home bound from its /home.
    fn mountinfo(layout: &Layout) -> String {
        let sysroot = layout.physical_root.display();
        format!(
            "22 1 252:3 / {sysroot} rw - ext4 /dev/vda3 rw\n\
             23 1 252:3 /ostree/deploy/default/deploy/abc.0 / rw - ext4 /dev/vda3 rw\n\
             24 23 252:3 /home /var/home rw - ext4 /dev/vda3 rw\n"
        )
    }

    #[test]
    fn plan_lists_only_old_system_entries_and_keeps_home() {
        let tmp = tempdir().unwrap();
        let layout = old_system(tmp.path());
        let plan = plan(&layout, OSTREE_CMDLINE, &mountinfo(&layout)).unwrap();
        assert!(plan.refusal.is_none());
        let names: Vec<&str> = plan.targets.iter().map(|t| t.name.as_str()).collect();
        assert_eq!(names, ["bin", "usr", "etc", "var"]);
        assert!(plan.total_bytes() > 0);
    }

    #[test]
    fn an_entry_that_a_live_mount_uses_stays() {
        let tmp = tempdir().unwrap();
        let layout = old_system(tmp.path());
        // A carried fstab bind-mounts the old /srv somewhere, and something
        // is mounted inside the old /opt.
        fs::create_dir_all(layout.physical_root.join("srv/www")).unwrap();
        fs::create_dir_all(layout.physical_root.join("opt/disk")).unwrap();
        let info = format!(
            "{}30 23 252:3 /srv/www /var/www rw - ext4 /dev/vda3 rw\n\
             31 22 8:1 / {}/opt/disk rw - vfat /dev/vda1 rw\n",
            mountinfo(&layout),
            layout.physical_root.display()
        );
        let plan = plan(&layout, OSTREE_CMDLINE, &info).unwrap();
        let names: Vec<&str> = plan.targets.iter().map(|t| t.name.as_str()).collect();
        assert!(
            !names.contains(&"srv") && !names.contains(&"opt"),
            "{names:?}"
        );
        let kept: Vec<&str> = plan.kept.iter().map(|(n, _)| n.as_str()).collect();
        assert_eq!(kept, ["opt", "srv"]);
    }

    #[test]
    fn btrfs_subvolume_roots_are_compared_below_the_physical_root() {
        let tmp = tempdir().unwrap();
        let layout = old_system(tmp.path());
        let sysroot = layout.physical_root.display();
        // Fedora: the physical root is subvolume /root; /home is its own
        // subvolume /home, which is not inside /root/home.
        let info = format!(
            "22 1 0:30 /root {sysroot} rw - btrfs /dev/vda3 rw\n\
             24 23 0:30 /home /var/home rw - btrfs /dev/vda3 rw\n\
             25 23 0:30 /root/etc /mnt/oldetc rw - btrfs /dev/vda3 rw\n"
        );
        let plan = plan(&layout, OSTREE_CMDLINE, &info).unwrap();
        let names: Vec<&str> = plan.targets.iter().map(|t| t.name.as_str()).collect();
        assert_eq!(names, ["bin", "usr", "var"]);
        assert_eq!(plan.kept[0].0, "etc");
    }

    #[test]
    fn refuses_without_an_ostree_boot_or_a_snapshot() {
        let tmp = tempdir().unwrap();
        let layout = old_system(tmp.path());
        let info = mountinfo(&layout);
        assert!(
            plan(&layout, "root=UUID=1 rw", &info)
                .unwrap()
                .refusal
                .is_some()
        );
        fs::remove_dir_all(&layout.state_dir).unwrap();
        let refused = plan(&layout, OSTREE_CMDLINE, &info).unwrap();
        assert!(refused.refusal.is_some() && refused.targets.is_empty());
        assert!(execute(&layout, &refused).is_err());
    }

    #[test]
    fn execute_deletes_the_old_system_and_its_boot_entry_only() {
        let tmp = tempdir().unwrap();
        let layout = old_system(tmp.path());
        let entries = layout.boot_root.join("loader/entries");
        fs::create_dir_all(&entries).unwrap();
        fs::write(entries.join(ROLLBACK_ENTRY), "title Previous system\n").unwrap();
        fs::write(entries.join("ostree-1.conf"), "title Bluefin\n").unwrap();
        fs::create_dir_all(layout.boot_root.join(ROLLBACK_DIR)).unwrap();
        fs::write(layout.boot_root.join(ROLLBACK_DIR).join("vmlinuz"), "k").unwrap();

        let plan = plan(&layout, OSTREE_CMDLINE, &mountinfo(&layout)).unwrap();
        let outcome = execute(&layout, &plan).unwrap();
        assert_eq!(outcome.deleted, ["bin", "usr", "etc", "var"]);
        let sysroot = &layout.physical_root;
        for gone in ["bin", "usr", "etc", "var"] {
            assert!(fs::symlink_metadata(sysroot.join(gone)).is_err(), "{gone}");
        }
        assert_eq!(
            fs::read_to_string(sysroot.join("home/user/notes.txt")).unwrap(),
            "keep me"
        );
        for kept in ["ostree/repo", "boot", "mnt/data"] {
            assert!(sysroot.join(kept).is_dir(), "{kept}");
        }
        assert!(!entries.join(ROLLBACK_ENTRY).exists());
        assert!(entries.join("ostree-1.conf").exists());
        assert!(!layout.boot_root.join(ROLLBACK_DIR).exists());
        assert!(!layout.state_dir.exists());
    }

    #[test]
    fn grub_custom_cfg_loses_only_the_rollback_entry() {
        let content = format!(
            "menuentry 'Mine' --id mine {{\n    linux /a\n}}\n\
             menuentry 'Previous system (Ubuntu)' --id {ROLLBACK_ENTRY_ID} {{\n    linux /b\n    initrd /c\n}}\n\
             ### BEGIN bootc-rebase entry selection ###\nset x=1\n### END bootc-rebase entry selection ###\n"
        );
        let out = without_rollback_menuentry(&content);
        assert!(!out.contains(ROLLBACK_ENTRY_ID));
        assert!(out.contains("--id mine") && out.contains("linux /a"));
        assert!(out.contains("### BEGIN bootc-rebase entry selection ###"));
        assert!(!out.contains("linux /b"));
    }
}
