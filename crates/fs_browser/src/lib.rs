//! File browser RPCs relative to one explicitly shared directory. Paths on the wire use
//! UTF-8 and '/' on every platform. The empty path designates the share itself for listing.
//! Bind the Sandbox lifetime to the approved peer/session. Hand files to the transfer
//! worker with open_file(), so a stale transfer plan never grants new filesystem access.
use cap_fs_ext::{DirExt, FollowSymlinks, OpenOptionsFollowExt};
use cap_std::fs::{Dir, Metadata, OpenOptions};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::io::{self, ErrorKind};
use std::path::Path;
use std::time::UNIX_EPOCH;

pub const CHANNEL: &str = "rd.fs.v1";
const MAX_ENTRIES: usize = 100_000;
const MAX_DEPTH: usize = 128;
const MAX_PATH: usize = 4096;

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(tag = "method", content = "params", deny_unknown_fields)]
pub enum Request {
    #[serde(rename = "fs.list")]
    List { path: String },
    #[serde(rename = "fs.mkdir")]
    Mkdir { path: String },
    #[serde(rename = "fs.delete")]
    Delete {
        path: String,
        #[serde(default)]
        recursive: bool,
    },
    /// Atomically renames a file or a directory. An existing destination is preserved.
    #[serde(rename = "fs.rename")]
    Rename { from: String, to: String },
    #[serde(rename = "fs.plan")]
    Plan { paths: Vec<String> },
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "result", content = "data", rename_all = "snake_case")]
pub enum Response {
    Entries(Vec<Entry>),
    Plan(Plan),
    Ok,
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    Directory,
    File,
    Link,
    Special,
    /// Visible for display, but the name cannot be addressed by the portable wire format.
    UnsupportedName,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Entry {
    pub path: String,
    pub kind: Kind,
    pub size: u64,
    pub modified_ms: Option<i64>,
    pub readonly: bool,
    /// Unix permission and special mode bits; absent on Windows.
    pub mode: Option<u32>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct Plan {
    /// Share-relative paths, directories before children. Empty directories are included.
    pub entries: Vec<Entry>,
    pub total_bytes: u64,
    /// Links and special files are visible in the UI but cannot supply transfer contents.
    pub skipped: Vec<Entry>,
}

fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(ErrorKind::InvalidInput, message.into())
}

fn check_name(name: &str) -> io::Result<()> {
    let base = name
        .split('.')
        .next()
        .unwrap_or("")
        .trim_end_matches(' ')
        .to_ascii_uppercase();
    let numbered_device = base
        .strip_prefix("COM")
        .or_else(|| base.strip_prefix("LPT"))
        .is_some_and(|n| {
            matches!(
                n,
                "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³"
            )
        });
    if name.is_empty()
        || name.to_ascii_lowercase().starts_with(".rd-publish-")
        || name.ends_with([' ', '.'])
        || name
            .chars()
            .any(|c| c.is_control() || "/\\:*?\"<>|".contains(c))
        || matches!(
            base.as_str(),
            "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
        )
        || numbered_device
    {
        return Err(invalid("unsupported path component"));
    }
    Ok(())
}

fn check_path(path: &str) -> io::Result<()> {
    if path.len() > MAX_PATH || path.split('/').count() > MAX_DEPTH {
        return Err(invalid("path limit exceeded"));
    }
    path.split('/').try_for_each(check_name)
}

fn entry(path: String, metadata: Metadata) -> Entry {
    let kind = if metadata.is_symlink() {
        Kind::Link
    } else if metadata.is_dir() {
        Kind::Directory
    } else if metadata.is_file() {
        Kind::File
    } else {
        Kind::Special
    };
    let modified_ms = metadata.modified().ok().and_then(|time| {
        let millis = match time.into_std().duration_since(UNIX_EPOCH) {
            Ok(d) => i128::try_from(d.as_millis()).ok()?,
            Err(e) => -i128::try_from(e.duration().as_millis()).ok()?,
        };
        i64::try_from(millis).ok()
    });
    #[cfg(unix)]
    let mode = {
        use cap_std::fs::PermissionsExt;
        Some(metadata.permissions().mode() & 0o7777)
    };
    #[cfg(not(unix))]
    let mode = None;
    Entry {
        path,
        kind,
        size: metadata.len(),
        modified_ms,
        readonly: metadata.permissions().readonly(),
        mode,
    }
}

pub struct Sandbox {
    root: Dir,
}

impl Sandbox {
    /// Compare actual directory identities, including case aliases on APFS/NTFS.
    pub fn overlaps(a: &Path, b: &Path) -> io::Result<bool> {
        for (ancestor, path) in [(a, b), (b, a)] {
            for p in path.ancestors() {
                if same_file::is_same_file(ancestor, p)? {
                    return Ok(true);
                }
            }
        }
        Ok(false)
    }
    pub fn open(trusted_root: impl AsRef<Path>) -> io::Result<Self> {
        Ok(Self {
            root: Dir::open_ambient_dir(trusted_root, cap_std::ambient_authority())?,
        })
    }

    fn dir(&self, path: &str) -> io::Result<Dir> {
        let mut dir = self.root.try_clone()?;
        if !path.is_empty() {
            check_path(path)?;
            for name in path.split('/') {
                dir = dir.open_dir_nofollow(name)?;
            }
        }
        Ok(dir)
    }

    fn parent<'a>(&self, path: &'a str) -> io::Result<(Dir, &'a str)> {
        check_path(path)?;
        let (parent, name) = path.rsplit_once('/').unwrap_or(("", path));
        Ok((self.dir(parent)?, name))
    }

    pub fn list(&self, path: &str) -> io::Result<Vec<Entry>> {
        read_entries(&self.dir(path)?, path, MAX_ENTRIES)
    }

    pub fn mkdir(&self, path: &str) -> io::Result<()> {
        let (dir, name) = self.parent(path)?;
        dir.create_dir(name)
    }

    pub fn ensure_directory(&self, path: &str) -> io::Result<()> {
        match self.mkdir(path) {
            Err(e) if e.kind() == ErrorKind::AlreadyExists => self.dir(path).map(drop),
            result => result,
        }
    }

    pub fn check_destination(&self, path: &str) -> io::Result<()> {
        self.parent(path).map(drop)
    }

    /// Copy verified content via an exclusive temporary inode in the selected
    /// directory. The destination is never opened for writing or replaced.
    pub fn publish_new(
        &self,
        path: &str,
        nonce: u128,
        write: impl FnOnce(&mut std::fs::File) -> io::Result<()>,
        authorize_commit: impl FnOnce() -> io::Result<()>,
    ) -> io::Result<()> {
        let (dir, name) = self.parent(path)?;
        let temp = format!(".rd-publish-{nonce:032x}");
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true).follow(FollowSymlinks::No);
        #[cfg(unix)]
        {
            use cap_std::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = dir.open_with(&temp, &opts)?.into_std();
        let result = write(&mut file)
            .and_then(|_| file.sync_all())
            .and_then(|_| authorize_commit());
        drop(file);
        let result =
            result.and_then(|_| rename_exclusive(dir.try_clone()?, &temp, dir.try_clone()?, name));
        if result.is_err() {
            let _ = dir.remove_file_or_symlink(&temp);
        }
        result
    }

    pub fn rename(&self, from: &str, to: &str) -> io::Result<()> {
        let (source, old_name) = self.parent(from)?;
        let (dest, new_name) = self.parent(to)?;
        rename_exclusive(source, old_name, dest, new_name)
    }

    pub fn delete(&self, path: &str, recursive: bool) -> io::Result<()> {
        let (dir, name) = self.parent(path)?;
        if dir.symlink_metadata(name)?.is_dir() {
            if recursive {
                dir.remove_dir_all(name)
            } else {
                dir.remove_dir(name)
            }
        } else {
            dir.remove_file_or_symlink(name)
        }
    }

    /// Recheck the session lease before each unlink, including children of a
    /// selected directory. Names from directory handles remain native names.
    pub fn delete_checked(
        &self,
        path: &str,
        recursive: bool,
        check: impl Fn() -> io::Result<()>,
    ) -> io::Result<()> {
        fn remove(
            dir: &Dir,
            name: &std::ffi::OsStr,
            recursive: bool,
            depth: usize,
            budget: &mut usize,
            check: &impl Fn() -> io::Result<()>,
        ) -> io::Result<()> {
            check()?;
            if depth > MAX_DEPTH || *budget == 0 {
                return Err(invalid("entry limit exceeded"));
            }
            *budget -= 1;
            let meta = dir.symlink_metadata(name)?;
            if meta.is_symlink() || !meta.is_dir() {
                check()?;
                return dir.remove_file_or_symlink(name);
            }
            let sub = dir.open_dir_nofollow(name)?;
            if recursive {
                for child in sub.entries()? {
                    let name = child?.file_name();
                    if name
                        .to_string_lossy()
                        .to_ascii_lowercase()
                        .starts_with(".rd-publish-")
                    {
                        return Err(io::Error::new(
                            ErrorKind::WouldBlock,
                            "file publication in progress",
                        ));
                    }
                    remove(&sub, &name, true, depth + 1, budget, check)?;
                }
            }
            check()?;
            sub.remove_open_dir()
        }
        let (dir, name) = self.parent(path)?;
        let mut budget = MAX_ENTRIES;
        remove(&dir, name.as_ref(), recursive, 0, &mut budget, &check)
    }

    /// Reopens an entry for transfer within the share. Directory and final-component
    /// lookups refuse to follow links even if a name has changed since plan creation.
    pub fn open_file(&self, path: &str) -> io::Result<std::fs::File> {
        let (dir, name) = self.parent(path)?;
        if !dir.symlink_metadata(name)?.is_file() {
            return Err(invalid("entry is not a regular file"));
        }
        let mut opts = OpenOptions::new();
        opts.read(true).follow(FollowSymlinks::No);
        #[cfg(unix)]
        {
            use cap_std::fs::OpenOptionsExt;
            opts.custom_flags(libc::O_NONBLOCK | libc::O_NOCTTY);
        }
        let file = dir.open_with(name, &opts)?;
        if !file.metadata()?.is_file() {
            return Err(invalid("entry is not a regular file"));
        }
        Ok(file.into_std())
    }

    pub fn plan(&self, paths: &[String]) -> io::Result<Plan> {
        if paths.len() > MAX_ENTRIES {
            return Err(invalid("selection limit exceeded"));
        }
        let mut roots = BTreeSet::new();
        for path in paths {
            check_path(path)?;
            roots.insert(path.as_str());
        }
        let mut plan = Plan::default();
        let mut remaining = MAX_ENTRIES;
        for path in &roots {
            if path
                .match_indices('/')
                .any(|(end, _)| roots.contains(&path[..end]))
            {
                continue;
            }
            remaining = remaining
                .checked_sub(1)
                .ok_or_else(|| invalid("entry limit exceeded"))?;
            let (parent, name) = self.parent(path)?;
            scan(
                &parent,
                entry((*path).to_owned(), parent.symlink_metadata(name)?),
                &mut plan,
                &mut remaining,
            )?;
        }
        Ok(plan)
    }

    pub fn handle(&self, request: Request) -> io::Result<Response> {
        match request {
            Request::List { path } => self.list(&path).map(Response::Entries),
            Request::Plan { paths } => self.plan(&paths).map(Response::Plan),
            Request::Mkdir { path } => self.mkdir(&path).map(|()| Response::Ok),
            Request::Rename { from, to } => self.rename(&from, &to).map(|()| Response::Ok),
            Request::Delete { path, recursive } => {
                self.delete(&path, recursive).map(|()| Response::Ok)
            }
        }
    }
}

fn read_entries(dir: &Dir, prefix: &str, budget: usize) -> io::Result<Vec<Entry>> {
    let mut entries = Vec::new();
    for item in dir.entries()? {
        if entries.len() >= budget {
            return Err(invalid("entry limit exceeded"));
        }
        let name = item?.file_name();
        if name
            .to_string_lossy()
            .to_ascii_lowercase()
            .starts_with(".rd-publish-")
        {
            continue;
        }
        let display_name = match name.to_str() {
            Some(s) => s.to_owned(),
            // The '?' makes a lossy display path unusable as input even if a
            // valid name containing U+FFFD also exists in this directory.
            None => format!("?{}", name.to_string_lossy()),
        };
        let path = if prefix.is_empty() {
            display_name
        } else {
            format!("{prefix}/{display_name}")
        };
        let addressable = check_path(&path).is_ok();
        let mut item = entry(path, dir.symlink_metadata(name)?);
        if !addressable {
            item.kind = Kind::UnsupportedName;
        }
        entries.push(item);
    }
    entries.sort_unstable_by(|a, b| {
        (b.kind == Kind::Directory)
            .cmp(&(a.kind == Kind::Directory))
            .then_with(|| a.path.cmp(&b.path))
    });
    Ok(entries)
}

fn scan(parent: &Dir, item: Entry, plan: &mut Plan, remaining: &mut usize) -> io::Result<()> {
    match item.kind {
        Kind::Directory => {
            let name = item
                .path
                .rsplit('/')
                .next()
                .expect("validated nonempty path");
            let dir = parent.open_dir_nofollow(name)?;
            let prefix = item.path.clone();
            plan.entries.push(item);
            let children = read_entries(&dir, &prefix, *remaining)?;
            *remaining -= children.len();
            for child in children {
                scan(&dir, child, plan, remaining)?;
            }
        }
        Kind::File => {
            plan.total_bytes = plan
                .total_bytes
                .checked_add(item.size)
                .ok_or_else(|| invalid("transfer byte count overflow"))?;
            plan.entries.push(item);
        }
        _ => plan.skipped.push(item),
    }
    Ok(())
}

#[cfg(any(target_vendor = "apple", target_os = "linux", target_os = "android"))]
fn rename_exclusive(source: Dir, from: &str, dest: Dir, to: &str) -> io::Result<()> {
    rustix::fs::renameat_with(source, from, dest, to, rustix::fs::RenameFlags::NOREPLACE)?;
    Ok(())
}

#[cfg(windows)]
fn rename_exclusive(source: Dir, from: &str, dest: Dir, to: &str) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::MoveFileExW;

    // cap-std directory handles deny FILE_SHARE_DELETE. Hold both handles through
    // MoveFileExW, exactly as cap-std does for its replace-existing rename. Only
    // the previously validated single component is appended to each parent.
    fn wide_path(dir: &std::fs::File, name: &str) -> io::Result<Vec<u16>> {
        let path = winx::file::get_file_path(dir)?.join(name);
        Ok(path.as_os_str().encode_wide().chain([0]).collect())
    }
    let source = source.into_std_file();
    let dest = dest.into_std_file();
    let from = wide_path(&source, from)?;
    let to = wide_path(&dest, to)?;
    // SAFETY: both buffers are NUL-terminated and live until the call returns.
    if unsafe { MoveFileExW(from.as_ptr(), to.as_ptr(), 0) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(not(any(
    target_vendor = "apple",
    target_os = "linux",
    target_os = "android",
    windows
)))]
fn rename_exclusive(_: Dir, _: &str, _: Dir, _: &str) -> io::Result<()> {
    Err(io::ErrorKind::Unsupported.into())
}
