//! The SCM bootstrap never replaces itself. Slots are fixed names under a
//! service-private directory. Only a healthy process can become active.
use crate::update_policy::{verify_installed, MAX_IMAGE_BYTES};
use semver::Version;
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    path::{Path, PathBuf},
};

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Image {
    alternate: bool,
    pub version: String,
    signature: String,
}

#[derive(Default, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Record {
    feed: Option<(u64, String)>,
    pub active: Option<Image>,
    previous: Option<Image>,
    blocked_through: Option<String>,
    pub last_alive: Option<u64>,
}

impl Record {
    pub fn floor(&self) -> Option<(u64, &str)> {
        self.feed.as_ref().map(|(n, hash)| (*n, hash.as_str()))
    }

    pub fn version(&self) -> &str {
        self.active
            .as_ref()
            .map_or(env!("CARGO_PKG_VERSION"), |v| &v.version)
    }
}

pub(crate) struct Store {
    dir: PathBuf,
    pub state: Record,
    pub trial: Option<Image>,
}

fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid service update state")
}

fn read(file: &File, limit: u64) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    file.take(limit + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > limit {
        return Err(invalid());
    }
    Ok(bytes)
}

// Keep a read handle through CreateProcess. Windows denies deletes, renames,
// and writes while it is held. Never follow a final reparse point.
fn pin(path: &Path) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        use windows_sys::Win32::Storage::FileSystem::{
            FILE_FLAG_OPEN_REPARSE_POINT, FILE_SHARE_READ,
        };
        options
            .share_mode(FILE_SHARE_READ)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    let file = options.open(path)?;
    if !file.metadata()?.is_file() {
        return Err(invalid());
    }
    Ok(file)
}

impl Store {
    pub fn open(dir: &Path) -> io::Result<Self> {
        let state = match pin(&dir.join("update.json")) {
            Ok(file) => serde_json::from_slice(&read(&file, 32768)?)?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => Record::default(),
            Err(e) => return Err(e),
        };
        Ok(Self {
            dir: dir.into(),
            state,
            trial: None,
        })
    }

    pub fn path(&self, image: &Image) -> PathBuf {
        self.dir.join(if image.alternate {
            "engine-b.exe"
        } else {
            "engine-a.exe"
        })
    }

    pub fn verified(&self, image: &Image, key: &str) -> io::Result<File> {
        let file = pin(&self.path(image))?;
        verify_installed(&read(&file, MAX_IMAGE_BYTES)?, &image.signature, key)
            .map_err(|_| invalid())?;
        Ok(file)
    }

    fn write(&self, path: &Path, bytes: &[u8]) -> io::Result<()> {
        let temp = self.dir.join(format!("{}.part", uuid::Uuid::new_v4()));
        let mut file = File::create_new(&temp)?;
        let result = (|| {
            file.write_all(bytes)?;
            file.sync_all()?;
            drop(file);
            replace(&temp, path)
        })();
        if result.is_err() {
            let _ = fs::remove_file(temp);
        }
        result
    }

    fn commit(&mut self, next: Record) -> io::Result<()> {
        self.write(&self.dir.join("update.json"), &serde_json::to_vec(&next)?)?;
        self.state = next;
        Ok(())
    }

    pub fn observe(&mut self, sequence: u64, digest: &str) -> io::Result<()> {
        if let Some((n, hash)) = self.state.floor() {
            if (n, hash) == (sequence, digest) {
                return Ok(());
            }
            if sequence <= n {
                return Err(invalid());
            }
        }
        let mut next = self.state.clone();
        next.feed = Some((sequence, digest.to_owned()));
        self.commit(next)
    }

    pub fn heartbeat(&mut self, now: u64) -> io::Result<()> {
        let mut next = self.state.clone();
        next.last_alive = Some(now);
        self.commit(next)
    }

    pub fn can_try(&self, version: &str) -> bool {
        let Ok(target) = Version::parse(version) else {
            return false;
        };
        [
            Some(self.state.version()),
            self.state.blocked_through.as_deref(),
        ]
        .into_iter()
        .flatten()
        .all(|v| Version::parse(v).is_ok_and(|floor| target > floor))
    }

    // Only called with a freshly authenticated image. Record the trial as
    // already attempted BEFORE asking the running engine to exit. A power
    // loss at any point before accept() selects the old slot on next boot.
    pub fn stage(&mut self, version: &str, signature: &str, bytes: &[u8]) -> io::Result<()> {
        if !self.can_try(version) {
            return Err(invalid());
        }
        let image = Image {
            alternate: self.state.active.as_ref().is_some_and(|v| !v.alternate),
            version: version.to_owned(),
            signature: signature.to_owned(),
        };
        self.write(&self.path(&image), bytes)?;
        let mut next = self.state.clone();
        next.previous = None; // overwritten inactive slot
        next.blocked_through = Some(version.to_owned());
        self.commit(next)?;
        self.trial = Some(image);
        Ok(())
    }

    pub fn accept(&mut self) -> io::Result<()> {
        let image = self.trial.take().ok_or_else(invalid)?;
        let mut next = self.state.clone();
        next.previous = next.active.replace(image);
        self.commit(next)
    }

    pub fn fallback(&mut self) -> io::Result<()> {
        let mut next = self.state.clone();
        next.active = next.previous.take();
        self.commit(next)
    }
}

#[cfg(windows)]
fn replace(source: &Path, target: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{
        MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
    };
    let wide = |p: &Path| p.as_os_str().encode_wide().chain([0]).collect::<Vec<_>>();
    let (src, dst) = (wide(source), wide(target));
    // SAFETY: owned, NUL-terminated names in the same protected directory.
    if unsafe {
        MoveFileExW(
            src.as_ptr(),
            dst.as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(not(windows))]
fn replace(source: &Path, target: &Path) -> io::Result<()> {
    fs::rename(source, target)
}

// Require evidence of a machine boot, not just a service restart. If the
// previous heartbeat is missing or recent, wait for tomorrow instead.
pub(crate) fn missed(
    now: u64,
    minute: u16,
    second: u16,
    system_uptime: u64,
    last_alive: Option<u64>,
) -> bool {
    if !(720..1020).contains(&minute) || second >= 60 {
        return false;
    }
    let after_noon = u64::from(minute - 720) * 60 + u64::from(second);
    system_uptime <= after_noon
        && last_alive.is_some_and(|last| now.saturating_sub(last) > after_noon + 9 * 3600 + 60)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch() -> PathBuf {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir(&dir).unwrap();
        dir
    }

    #[test]
    fn an_interrupted_trial_cannot_replace_the_previous_version_or_loop() {
        let dir = scratch();
        let mut store = Store::open(&dir).unwrap();
        store.observe(7, "one").unwrap();
        store.stage("0.2.1", "signature", b"fixture1").unwrap();
        let interrupted = Store::open(&dir).unwrap();
        assert!(interrupted.state.active.is_none());
        assert!(!interrupted.can_try("0.2.1"));
        assert!(interrupted.can_try("0.2.2"));
        store.accept().unwrap();
        assert_eq!(store.state.version(), "0.2.1");
        store.stage("0.2.2", "other", b"fixture2").unwrap();
        let failed = Store::open(&dir).unwrap();
        assert!(!failed.can_try("0.2.2"));
        assert_eq!(failed.state.version(), "0.2.1");
        assert_eq!(
            fs::read(failed.path(failed.state.active.as_ref().unwrap())).unwrap(),
            b"fixture1"
        );
        store.accept().unwrap();
        let mut restarted = Store::open(&dir).unwrap();
        assert_eq!(restarted.state.version(), "0.2.2");
        restarted.fallback().unwrap();
        assert_eq!(Store::open(&dir).unwrap().state.version(), "0.2.1");
        assert!(!restarted.can_try("0.2.2"));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_signed_stop_and_a_corrupt_record_survive_restart_fail_closed() {
        let dir = scratch();
        let mut store = Store::open(&dir).unwrap();
        store.observe(7, "release").unwrap();
        store.observe(8, "stop").unwrap();
        let mut next = Store::open(&dir).unwrap();
        assert_eq!(next.state.floor(), Some((8, "stop")));
        assert!(next.observe(7, "release").is_err());
        assert!(next.observe(8, "rewrite").is_err());
        next.observe(8, "stop").unwrap();
        fs::write(dir.join("update.json"), b"{").unwrap();
        assert!(Store::open(&dir).is_err());
        assert_eq!(fs::read(dir.join("update.json")).unwrap(), b"{");
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn failed_state_commit_does_not_activate_an_uncheckpointed_image() {
        let dir = scratch();
        let mut store = Store::open(&dir).unwrap();
        fs::create_dir(dir.join("update.json")).unwrap();
        assert!(store.stage("0.2.1", "sig", b"image").is_err());
        assert!(store.accept().is_err());
        assert!(store.state.active.is_none());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn restart_after_noon_is_not_enough_to_prove_a_missed_window() {
        let now = 19_000_000;
        let noon = now - 1200;
        // 12:00:30, powered on at 12:00:10.
        assert!(missed(now, 720, 30, 20, Some(noon - 36_000)));
        assert!(!missed(now, 720, 30, 31, Some(noon - 36_000)));
        assert!(missed(now, 740, 0, 900, Some(noon - 36_000)));
        assert!(!missed(now, 740, 0, 900, None));
        assert!(!missed(now, 740, 0, 900, Some(noon - 1200)));
        assert!(!missed(now, 740, 0, 20_000, Some(noon - 36_000)));
        assert!(!missed(now, 730, 0, 650, Some(noon - 36_000)));
    }
}
