//! Stable, unprivileged SCM parent. The MSI image is the last known baseline;
//! only authenticated slot images can take over from it.
use crate::{
    service_poll::{self, Proposal, Window},
    service_process::Worker,
    service_update::{self, Image, Store},
    service_watch::{switch, Cutover},
    update_trace::Stage,
};
use std::{
    fs::File,
    io,
    path::PathBuf,
    process::Command,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex, MutexGuard,
    },
    thread,
    time::{Duration, Instant},
};

pub(crate) struct Platform {
    pub station: fn() -> Option<String>,
    pub clocks: fn() -> (u16, u16, u64),
    pub queues: fn() -> Option<bool>,
    pub directory: fn() -> io::Result<(PathBuf, File)>,
}

struct Installation {
    baseline_only: AtomicBool,
    store: Mutex<Store>,
    key: String,
    _root: File,
}

impl Installation {
    fn open(platform: &Platform) -> Option<Self> {
        let (path, root) = (platform.directory)()
            .inspect_err(|e| Stage::Directory.failed(e))
            .ok()?;
        let Some(key) = service_poll::public_key() else {
            Stage::Trust.mark();
            return None;
        };
        Some(Self {
            baseline_only: AtomicBool::new(false),
            store: Mutex::new(
                Store::open(&path)
                    .inspect_err(|e| Stage::Store.failed(e))
                    .ok()?,
            ),
            key,
            _root: root,
        })
    }

    fn store(&self) -> io::Result<MutexGuard<'_, Store>> {
        self.store
            .lock()
            .map_err(|_| io::Error::other("update lock failed"))
    }

    fn launch(&self, image: Option<&Image>) -> io::Result<Worker> {
        match image {
            None => start_base(),
            Some(image) => {
                let (_pin, path) = {
                    let store = self.store()?;
                    (store.verified(image, &self.key)?, store.path(image))
                };
                start(path, &image.version)
            }
        }
    }

    // True means a downloaded engine failed and we selected a fallback.
    fn retire(&self, worker: &mut Worker) -> io::Result<bool> {
        // Never overlap two engines, including on loss of the control pipe.
        worker.terminate()?;
        if self.selected()?.is_none() {
            return Ok(false);
        }
        self.restore_selection();
        Ok(true)
    }

    fn restore_selection(&self) {
        // The active record can still name the failed engine if the disk
        // filled up. Never reselect that slot during this service lifetime.
        if self.store().and_then(|mut state| state.fallback()).is_err() {
            self.baseline_only.store(true, Ordering::Release);
        }
    }

    fn selected(&self) -> io::Result<Option<Image>> {
        if self.baseline_only.load(Ordering::Acquire) {
            return Ok(None);
        }
        Ok(self.store()?.state.active.clone())
    }

    fn boot(&self) -> io::Result<Worker> {
        loop {
            let current = self.selected()?;
            match self.launch(current.as_ref()).and_then(activate) {
                Ok(worker) => return Ok(worker),
                Err(e) if current.is_none() => return Err(e),
                Err(_) => self.restore_selection(),
            }
        }
    }
}

// A fresh installation has no signed slot to retire. Reap the failed
// baseline before starting one replacement, even with no writable store.
// Do not turn a broken immutable image into a tight crash loop.
fn recover_worker(
    installed: Option<&Installation>,
    worker: &mut Worker,
    last_restart: &mut Option<Instant>,
    now: Instant,
    launch: impl FnOnce() -> io::Result<Worker>,
) -> io::Result<()> {
    if let Some(install) = installed {
        if install.retire(worker)? {
            *worker = install.boot()?;
            return Ok(());
        }
    } else {
        worker.terminate()?;
    }
    if last_restart.is_some_and(|then| now.duration_since(then) < Duration::from_secs(60)) {
        return Err(io::Error::other("Repeated MSI engine failure"));
    }
    *last_restart = Some(now);
    *worker = activate(launch()?)?;
    Ok(())
}

fn activate(mut worker: Worker) -> io::Result<Worker> {
    worker.resume()?;
    Ok(worker)
}

fn start_base() -> io::Result<Worker> {
    start(std::env::current_exe()?, env!("CARGO_PKG_VERSION"))
}

fn start(executable: PathBuf, version: &str) -> io::Result<Worker> {
    let base = std::env::current_exe()?;
    let trusted = base.parent().ok_or(io::ErrorKind::InvalidInput)?;
    let mut worker = Worker::launch(
        Command::new(executable)
            .arg("--engine")
            .current_dir(trusted),
    )?;
    if let Err(error) = worker.ready(version, Duration::from_secs(12)) {
        worker.terminate()?;
        return Err(error);
    }
    Ok(worker)
}

// The first check ran before drain/staging. Re-read after closing ingress,
// bounding the wait and keeping at most one stuck driver thread.
fn confirm_empty(queues: fn() -> Option<bool>) -> bool {
    static CHECK: Mutex<()> = Mutex::new(());
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    thread::Builder::new()
        .spawn(move || {
            if let Ok(guard) = CHECK.try_lock() {
                let empty = queues();
                drop(guard);
                let _ = tx.send(empty);
            }
        })
        .is_ok()
        && matches!(rx.recv_timeout(Duration::from_secs(2)), Ok(Some(true)))
}

struct Switch<'a> {
    worker: &'a mut Worker,
    last_restart: &'a mut Option<Instant>,
    install: &'a Installation,
    proposal: Proposal,
    before: &'a service_update::Record,
    station: &'a str,
    window: Window,
    platform: &'a Platform,
    live: bool,
}

impl Cutover for Switch<'_> {
    fn drain(&mut self) -> io::Result<()> {
        self.live = false;
        match self.worker.drain() {
            Ok(true) => Ok(()),
            Ok(false) => {
                self.live = true;
                Err(io::ErrorKind::WouldBlock.into())
            }
            Err(error) => {
                recover_worker(
                    Some(self.install),
                    self.worker,
                    self.last_restart,
                    Instant::now(),
                    start_base,
                )?;
                self.live = true;
                Err(error)
            }
        }
    }

    fn stage(&mut self) -> io::Result<()> {
        let offer = &self.proposal.offer;
        self.install
            .store()?
            .stage(&offer.version, &offer.signature, &self.proposal.bytes)
    }

    fn recheck(&mut self) -> io::Result<()> {
        if confirm_empty(self.platform.queues)
            && (self.platform.station)().as_deref() == Some(self.station)
            && self
                .proposal
                .valid(self.station, self.before.version(), self.window)
        {
            return Ok(());
        }
        self.install.store()?.defer(self.before)?;
        Err(io::ErrorKind::TimedOut.into())
    }

    fn stop(&mut self) -> io::Result<()> {
        self.worker.stop()
    }

    fn start_trial(&mut self) -> io::Result<()> {
        let trial = self
            .install
            .store()?
            .trial
            .clone()
            .ok_or(io::ErrorKind::InvalidData)?;
        *self.worker = self.install.launch(Some(&trial))?;
        Ok(())
    }

    fn commit(&mut self) -> io::Result<()> {
        self.install.store()?.accept()
    }

    fn undo_commit(&mut self) -> io::Result<()> {
        self.install.restore_selection();
        Ok(())
    }

    fn restart_previous(&mut self) -> io::Result<()> {
        *self.worker = self.install.boot()?;
        self.live = true;
        Ok(())
    }

    fn resume(&mut self) -> io::Result<()> {
        self.worker.resume()?;
        self.live = true;
        Ok(())
    }
}

type Check = thread::JoinHandle<(String, Option<Proposal>)>;

pub(crate) fn run(
    platform: Platform,
    mut running: impl FnMut() -> io::Result<()>,
    stop: impl Fn() -> bool,
    stopping: impl FnOnce() -> io::Result<()>,
) -> io::Result<()> {
    Stage::Started.mark();
    let mut installed = Installation::open(&platform);
    let mut worker = match &mut installed {
        Some(install) => match install.boot() {
            Ok(worker) => worker,
            Err(error) => {
                Stage::Fallback.failed(&error);
                // Storage failure cannot take the immutable MSI baseline down.
                installed = None;
                activate(start_base()?)?
            }
        },
        None => activate(start_base()?)?,
    };
    running()?;
    let mut installed = installed.map(Arc::new);
    // Snapshot before the first poll overwrites the previous boot's record.
    let mut window = Window::open(
        platform.clocks,
        installed
            .as_ref()
            .and_then(|s| s.store().ok()?.state.last_alive),
    );
    let mut next = Instant::now();
    let mut probe_at = next + Duration::from_secs(5);
    let mut discard_pending = false;
    let mut last_restart = None;
    let mut pending: Option<Check> = None;
    while !stop() {
        if installed
            .as_ref()
            .is_some_and(|i| i.baseline_only.load(Ordering::Acquire))
        {
            installed = None;
        }
        if !worker.running()? || (Instant::now() >= probe_at && worker.probe().is_err()) {
            recover_worker(
                installed.as_deref(),
                &mut worker,
                &mut last_restart,
                Instant::now(),
                start_base,
            )?;
            probe_at = Instant::now() + Duration::from_secs(5);
            discard_pending = pending.is_some();
            continue;
        }
        if Instant::now() >= probe_at {
            probe_at = Instant::now() + Duration::from_secs(5);
        }
        if pending.as_ref().is_some_and(Check::is_finished) {
            let handle = pending.take().expect("checked above");
            if let (Ok((station, proposal)), Some(install)) = (handle.join(), installed.as_ref()) {
                let state = install.store()?.state.clone();
                if let Some(proposal) = proposal.filter(|candidate| {
                    !discard_pending
                        && (platform.station)().as_ref() == Some(&station)
                        && candidate.valid(&station, state.version(), window)
                }) {
                    let mut change = Switch {
                        worker: &mut worker,
                        last_restart: &mut last_restart,
                        install,
                        before: &state,
                        station: &station,
                        window,
                        platform: &platform,
                        proposal,
                        live: true,
                    };
                    if let Err(error) = switch(&mut change) {
                        Stage::Switch.failed(&error);
                        if !change.live {
                            return Err(error);
                        }
                    }
                }
            }
            discard_pending = false;
            next = Instant::now()
                + Duration::from_secs(if cfg!(feature = "service-lab") {
                    3
                } else {
                    300
                });
        }

        if pending.is_none() && Instant::now() >= next {
            if let Some(install) = installed.clone() {
                // Read the pre-sleep heartbeat before poll records this wake.
                window = window.before_poll(install.store().ok().and_then(|s| s.state.last_alive));
                let station = platform.station;
                let queues = platform.queues;
                pending = thread::Builder::new()
                    .spawn(move || {
                        let station = station().unwrap_or_default();
                        let proposal = if station.is_empty() {
                            Stage::Station.mark();
                            None
                        } else {
                            service_poll::poll(
                                &install.store,
                                &install.key,
                                &station,
                                window,
                                queues,
                            )
                            .unwrap_or_default()
                        };
                        (station, proposal)
                    })
                    .inspect_err(|e| Stage::Thread.failed(e))
                    .ok();
                next = Instant::now() + Duration::from_secs(300);
            }
        }
        thread::sleep(Duration::from_millis(100));
    }
    stopping()?;
    worker.stop()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn service_rechecks_the_spooler_after_staging() {
        assert!(confirm_empty(|| Some(true)));
        assert!(!confirm_empty(|| Some(false)));
        assert!(!confirm_empty(|| None));
    }

    #[cfg(unix)]
    #[test]
    fn directory_denial_preserves_the_baseline_fallback_and_the_os_code() {
        let platform = Platform {
            directory: || Err(io::Error::from_raw_os_error(5)),
            station: || unreachable!(),
            clocks: || unreachable!(),
            queues: || unreachable!(),
        };
        assert!(Installation::open(&platform).is_none());
        assert_eq!(crate::update_trace::LAST_STAGE.take(), Some((6495, 5)));
    }

    #[cfg(unix)]
    #[test]
    fn baseline_reap_does_not_require_a_previous_update() {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir(&dir).unwrap();
        let installation = Installation {
            baseline_only: AtomicBool::new(false),
            store: Mutex::new(Store::open(&dir).unwrap()),
            key: String::new(),
            _root: File::open(&dir).unwrap(),
        };
        let mut worker =
            Worker::launch(Command::new("/bin/sh").arg("-c").arg("read first")).unwrap();
        let launch = || {
            let script = "read go; echo LIVE; read ping; echo PONG; read stop";
            Worker::launch(Command::new("/bin/sh").arg("-c").arg(script))
        };
        let now = Instant::now();
        let mut last = None;
        recover_worker(Some(&installation), &mut worker, &mut last, now, launch).unwrap();
        assert!(worker.running().unwrap());
        assert!(installation.selected().unwrap().is_none());
        assert!(installation.store().unwrap().can_try("0.2.1"));
        assert!(recover_worker(None, &mut worker, &mut last, now, || panic!("loop")).is_err());
        assert!(!worker.running().unwrap());
        recover_worker(
            None,
            &mut worker,
            &mut last,
            now + Duration::from_secs(60),
            launch,
        )
        .unwrap();
        assert!(worker.running().unwrap());
        worker.stop().unwrap();
        drop(installation);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn recovery_does_not_require_a_writable_record_after_reaping() {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir(&dir).unwrap();
        let mut store = Store::open(&dir).unwrap();
        store.stage("0.2.1", "test", b"fixture").unwrap();
        store.accept().unwrap();
        std::fs::remove_file(dir.join("update.json")).unwrap();
        std::fs::create_dir(dir.join("update.json")).unwrap();
        let installation = Installation {
            baseline_only: AtomicBool::new(false),
            store: Mutex::new(store),
            key: String::new(),
            _root: File::open(&dir).unwrap(),
        };
        let mut worker =
            Worker::launch(Command::new("/bin/sh").arg("-c").arg("read first")).unwrap();
        installation.retire(&mut worker).unwrap();
        assert!(!worker.running().unwrap());
        assert!(installation.selected().unwrap().is_none());
        assert!(installation.baseline_only.load(Ordering::Acquire));
        drop(installation);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_late_hang_reaps_the_worker_and_persists_the_previous_slot() {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir(&dir).unwrap();
        let mut store = Store::open(&dir).unwrap();
        for version in ["0.2.1", "0.2.2"] {
            store.stage(version, "test", b"fixture").unwrap();
            store.accept().unwrap();
        }
        let installation = Installation {
            baseline_only: AtomicBool::new(false),
            store: Mutex::new(store),
            key: String::new(),
            _root: File::open(&dir).unwrap(),
        };
        let script = "echo 'READY 0.2.2'; read p; echo PONG; read g; echo LIVE; read p; echo PONG; while read p; do :; done";
        let mut engine = Worker::launch(Command::new("/bin/sh").arg("-c").arg(script)).unwrap();
        engine.ready("0.2.2", Duration::from_secs(2)).unwrap();
        engine.resume().unwrap();
        assert!(engine.running().unwrap());
        assert!(engine.probe().is_err());
        installation.retire(&mut engine).unwrap();
        assert!(!engine.running().unwrap());
        let restored = Store::open(&dir).unwrap();
        assert_eq!(restored.state.version(), "0.2.1");
        assert!(!restored.can_try("0.2.2"));
        drop(installation);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
