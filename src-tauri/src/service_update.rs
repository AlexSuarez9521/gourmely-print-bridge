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
        use crate::update_trace::Stage;
        let mut file = File::create_new(&temp).inspect_err(|e| Stage::Create.failed(e))?;
        let result = (|| {
            file.write_all(bytes)
                .inspect_err(|e| Stage::Write.failed(e))?;
            file.sync_all().inspect_err(|e| Stage::Flush.failed(e))?;
            drop(file);
            replace(&temp, path).inspect_err(|e| Stage::Replace.failed(e))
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

    // No engine has been stopped or launched. Undo the attempt floor but
    // never restore a previous pointer to the overwritten inactive slot.
    pub fn defer(&mut self, before: &Record) -> io::Result<()> {
        self.trial.take().ok_or_else(invalid)?;
        let mut next = self.state.clone();
        next.blocked_through = before.blocked_through.clone();
        self.commit(next)
    }

    pub fn accept(&mut self) -> io::Result<()> {
        let image = self.trial.take().ok_or_else(invalid)?;
        let mut next = self.state.clone();
        next.previous = next.active.replace(image);
        self.commit(next)
    }

    // A newer MSI brings its own engine. One downloaded earlier must not win
    // over it, or the installer sees another version and goes back.
    pub fn outgrow(&mut self, installed: &str) -> io::Result<()> {
        let keep = |image: &Option<Image>| {
            image.clone().filter(|image| {
                matches!((Version::parse(&image.version), Version::parse(installed)),
                    (Ok(slot), Ok(msi)) if slot > msi)
            })
        };
        let (active, previous) = (keep(&self.state.active), keep(&self.state.previous));
        if active.is_some() == self.state.active.is_some()
            && previous.is_some() == self.state.previous.is_some()
        {
            return Ok(());
        }
        let mut next = self.state.clone();
        next.active = active;
        next.previous = previous;
        // In memory first: a full disk must not bring the old engine back.
        self.state = next.clone();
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

// Evidence of a missed service window, not a claim of continuous power
// loss. Require both a Windows boot after noon and a protected poll before
// 03:00 with at least one polling interval to spare. Never infer an
// outage from a missing or arbitrarily old record.
pub(crate) fn missed(
    now: u64,
    minute: u16,
    second: u16,
    system_uptime: u64,
    last_alive: Option<u64>,
) -> bool {
    if !(720..1440).contains(&minute) || second >= 60 || system_uptime == 0 {
        return false;
    }
    let after_noon = u64::from(minute - 720) * 60 + u64::from(second);
    system_uptime < after_noon
        && last_alive
            .and_then(|last| now.checked_sub(last))
            .is_some_and(|gap| gap > after_noon + 9 * 3600 + 300 && gap <= 7 * 86400)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_newer_installer_wins_over_an_engine_downloaded_before() {
        let dir = scratch();
        let mut store = Store::open(&dir).unwrap();
        for version in ["0.2.1", "0.2.3"] {
            store.stage(version, "s", b"engine").unwrap();
            store.accept().unwrap();
        }
        store.outgrow("0.2.0").unwrap();
        assert_eq!(store.state.version(), "0.2.3");
        store.outgrow("0.2.2").unwrap();
        assert_eq!(store.state.version(), "0.2.3");
        assert!(
            store.state.previous.is_none(),
            "0.2.1 is older than the MSI"
        );
        store.outgrow("0.2.3").unwrap();
        assert!(Store::open(&dir).unwrap().state.active.is_none());
        std::fs::remove_dir_all(dir).unwrap();
    }

    fn scratch() -> PathBuf {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir(&dir).unwrap();
        dir
    }

    #[test]
    fn heartbeat_errors_locate_publication_and_never_advance_memory() {
        use crate::update_trace::LAST_STAGE;
        let root = scratch();
        let mut store = Store::open(&root).unwrap();
        fs::remove_dir(&root).unwrap();
        LAST_STAGE.with(|s| s.set(None));
        assert!(store.heartbeat(1).is_err());
        assert_eq!(LAST_STAGE.with(|s| s.take()).map(|v| v.0), Some(6510));
        assert_eq!(store.state.last_alive, None);

        fs::create_dir(&root).unwrap();
        let record = root.join("update.json");
        fs::create_dir(&record).unwrap();
        assert!(store.heartbeat(2).is_err());
        assert_eq!(LAST_STAGE.with(|s| s.take()).map(|v| v.0), Some(6513));
        assert_eq!(store.state.last_alive, None);
        assert_eq!(fs::read_dir(&root).unwrap().count(), 1);
        fs::remove_dir(record).unwrap();
        store.heartbeat(3).unwrap();
        assert_eq!(Store::open(&root).unwrap().state.last_alive, Some(3));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_deferred_cutover_neither_selects_the_trial_nor_bans_tomorrows_attempt() {
        let dir = scratch();
        let mut store = Store::open(&dir).unwrap();
        store.stage("0.2.1", "prior", b"old").unwrap();
        store.accept().unwrap();
        let before = store.state.clone();
        store.stage("0.2.2", "next", b"new").unwrap();
        store.defer(&before).unwrap();
        assert!(store.accept().is_err());
        let recovered = Store::open(&dir).unwrap();
        assert_eq!(recovered.state.version(), "0.2.1");
        assert!(recovered.can_try("0.2.2"));
        assert!(!recovered.can_try("0.2.1"));
        fs::remove_dir_all(dir).unwrap();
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
    fn service_restart_cannot_reuse_a_previous_evening_after_interrupted_update() {
        let dir = scratch();
        let start = 1_800_000_000;
        let mut store = Store::open(&dir).unwrap();
        store.heartbeat(start - 18 * 3600).unwrap();
        drop(store);
        let mut store = Store::open(&dir).unwrap();
        let last = store.state.last_alive;
        assert!(missed(start, 1020, 0, 45, last));
        assert!(!missed(start, 1020, 0, 86400, last));
        store.heartbeat(start).unwrap();
        store.stage("0.2.1", "synthetic", b"test").unwrap();
        drop(store);
        let restored = Store::open(&dir).unwrap();
        assert!(!missed(
            start + 180,
            1023,
            0,
            225,
            restored.state.last_alive
        ));
        assert!(restored.state.active.is_none());
        assert!(!restored.can_try("0.2.1"));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn restart_after_noon_is_not_enough_to_prove_a_missed_window() {
        let now = 19_000_000;
        let noon = now - 1200;
        let early = Some(noon - 36_000);
        assert!(missed(noon + 30, 720, 30, 20, early));
        assert!(!missed(noon + 30, 720, 30, 31, early));
        assert!(missed(now, 740, 0, 900, early));
        for last in [
            None,
            Some(noon - 9 * 3600 - 120),
            Some(noon - 9 * 3600),
            Some(now + 1),
            Some(now - 8 * 86400),
        ] {
            assert!(!missed(now, 740, 0, 900, last));
        }
        for uptime in [0, 1200, 20_000] {
            assert!(!missed(now, 740, 0, uptime, early));
        }
        assert!(!missed(now, 730, 0, 650, early));
        assert!(!missed(now, 740, 60, 10, early));
        assert!(!missed(now, 1440, 0, 10, early));
    }
}
