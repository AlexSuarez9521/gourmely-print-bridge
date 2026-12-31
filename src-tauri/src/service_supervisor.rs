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
        let mut store = Store::open(&path)
            .inspect_err(|e| Stage::Store.failed(e))
            .ok()?;
        if let Err(error) = store.outgrow(env!("CARGO_PKG_VERSION")) {
            tracing::warn!(%error, "could not forget an older engine on disk");
        }
        Some(Self {
            baseline_only: AtomicBool::new(false),
            store: Mutex::new(store),
            key,
            _root: root,
        })
    }

    fn store(&self) -> io::Result<MutexGuard<'_, Store>> {
        self.store
            .lock()
            .map_err(|_| io::Error::other("update lock failed"))
    }

    fn launch(&self, image: Option<&Image>, limit: Duration) -> io::Result<Worker> {
        match image {
            None => start_base(),
            Some(image) => {
                let (_pin, path) = {
                    let store = self.store()?;
                    (store.verified(image, &self.key)?, store.path(image))
                };
                start(path, &image.version, limit)
            }
        }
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

    // A till that has just been switched on can be too slow once. Give the
    // selected engine a second chance before going back for good.
    fn boot(&self) -> io::Result<Worker> {
        let mut second = false;
        loop {
            let current = self.selected()?;
            match self.launch(current.as_ref(), BOOT_LIMIT).and_then(activate) {
                Ok(worker) => return Ok(worker),
                Err(e) if current.is_none() => return Err(e),
                Err(error) if !second => {
                    tracing::warn!(%error, version = version_of(&current), "engine did not start; trying it once more");
                    second = true;
                }
                Err(error) => {
                    tracing::error!(%error, version = version_of(&current), "engine does not start; going back to the previous one");
                    self.restore_selection();
                    second = false;
                }
            }
        }
    }

    fn restart(&self, go_back: bool) -> io::Result<Worker> {
        if go_back && self.selected()?.is_some() {
            self.restore_selection();
        }
        self.boot()
    }
}

fn version_of(image: &Option<Image>) -> &str {
    image
        .as_ref()
        .map_or(env!("CARGO_PKG_VERSION"), |image| &image.version)
}

/// A cold till is slow; a trial during the quiet hours need not wait as long.
const BOOT_LIMIT: Duration = Duration::from_secs(40);
const TRIAL_LIMIT: Duration = Duration::from_secs(20);

/// After serving this long, one failure is an accident, not a bad version.
const PROVEN: Duration = Duration::from_secs(1800);

struct Recovery {
    failures: u32,
    since: Instant,
}

impl Recovery {
    fn new(since: Instant) -> Self {
        Self { failures: 0, since }
    }

    // There is no last attempt. A shop with no printing and nobody to call
    // must come back by itself, without spinning on a broken disk.
    fn wait(&self) -> Duration {
        Duration::from_secs(match self.failures {
            0 | 1 => 0,
            2 => 5,
            3 => 15,
            4 => 30,
            5 => 60,
            6 => 120,
            _ => 300,
        })
    }
}

/// `start` receives whether it must first go back to the previous engine.
/// `pause` answers false when Windows asks the service to stop.
fn recover_worker(
    worker: &mut Worker,
    recovery: &mut Recovery,
    now: impl Fn() -> Instant,
    mut start: impl FnMut(bool) -> io::Result<Worker>,
    pause: impl Fn(Duration) -> bool,
) -> io::Result<()> {
    // Never overlap two engines, including on loss of the control pipe.
    worker.terminate()?;
    let mut go_back = now().saturating_duration_since(recovery.since) < PROVEN;
    if !go_back {
        recovery.failures = 0;
    }
    loop {
        recovery.failures = recovery.failures.saturating_add(1);
        tracing::warn!(
            failures = recovery.failures,
            wait_seconds = recovery.wait().as_secs(),
            go_back,
            "print engine lost; starting it again"
        );
        if !pause(recovery.wait()) {
            return Ok(());
        }
        match start(go_back) {
            Ok(fresh) => {
                *worker = fresh;
                recovery.since = now();
                return Ok(());
            }
            Err(error) => tracing::error!(%error, "print engine did not start"),
        }
        go_back = true;
    }
}

fn restart(installed: Option<&Installation>, go_back: bool) -> io::Result<Worker> {
    match installed {
        Some(install) => install.restart(go_back),
        None => start_base().and_then(activate),
    }
}

fn activate(mut worker: Worker) -> io::Result<Worker> {
    worker.resume()?;
    Ok(worker)
}

fn start_base() -> io::Result<Worker> {
    start(
        std::env::current_exe()?,
        env!("CARGO_PKG_VERSION"),
        BOOT_LIMIT,
    )
}

fn start(executable: PathBuf, version: &str, limit: Duration) -> io::Result<Worker> {
    let base = std::env::current_exe()?;
    let trusted = base.parent().ok_or(io::ErrorKind::InvalidInput)?;
    let mut worker = Worker::launch(
        Command::new(executable)
            .arg("--engine")
            .current_dir(trusted),
    )?;
    if let Err(error) = worker.ready(version, limit) {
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
    recovery: &'a mut Recovery,
    pause: &'a dyn Fn(Duration) -> bool,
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
                    self.worker,
                    self.recovery,
                    Instant::now,
                    |go_back| self.install.restart(go_back),
                    self.pause,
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
        *self.worker = self.install.launch(Some(&trial), TRIAL_LIMIT)?;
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
        self.recovery.since = Instant::now();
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
    let mut recovery = Recovery::new(Instant::now());
    let pause = |limit: Duration| {
        let until = Instant::now() + limit;
        while !stop() {
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return true;
            }
            thread::sleep(left.min(Duration::from_millis(100)));
        }
        false
    };
    let mut pending: Option<Check> = None;
    while !stop() {
        if installed
            .as_ref()
            .is_some_and(|i| i.baseline_only.load(Ordering::Acquire))
        {
            installed = None;
        }
        if !worker.running()? || (Instant::now() >= probe_at && worker.heartbeat().is_err()) {
            recover_worker(
                &mut worker,
                &mut recovery,
                Instant::now,
                |go_back| restart(installed.as_deref(), go_back),
                pause,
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
                        recovery: &mut recovery,
                        pause: &pause,
                        install,
                        before: &state,
                        station: &station,
                        window,
                        platform: &platform,
                        proposal,
                        live: true,
                    };
                    let version = change.proposal.offer.version.clone();
                    let outcome = switch(&mut change);
                    let live = change.live;
                    match outcome {
                        Ok(()) => {
                            recovery.since = Instant::now();
                            tracing::info!(%version, "print engine updated");
                        }
                        Err(error) => {
                            Stage::Switch.failed(&error);
                            tracing::warn!(%version, %error, live, "update not applied; keeping the previous engine");
                            if !live {
                                recover_worker(
                                    &mut worker,
                                    &mut recovery,
                                    Instant::now,
                                    |go_back| install.restart(go_back),
                                    pause,
                                )?;
                            }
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
    fn answering() -> io::Result<Worker> {
        let script = "read go; echo LIVE; read ping; echo PONG; read stop";
        Worker::launch(Command::new("/bin/sh").arg("-c").arg(script)).and_then(activate)
    }

    #[cfg(unix)]
    fn mute() -> Worker {
        Worker::launch(Command::new("/bin/sh").arg("-c").arg("read first")).unwrap()
    }

    #[cfg(unix)]
    #[test]
    fn a_dying_engine_is_started_for_ever_with_growing_waits() {
        use std::cell::RefCell;
        let start = Instant::now();
        let waits = RefCell::new(Vec::new());
        let mut recovery = Recovery::new(start);
        let mut worker = mute();
        let mut tries = 0;
        recover_worker(
            &mut worker,
            &mut recovery,
            || start,
            |_| {
                tries += 1;
                if tries < 10 {
                    return Err(io::ErrorKind::TimedOut.into());
                }
                answering()
            },
            |wait| {
                waits.borrow_mut().push(wait.as_secs());
                true
            },
        )
        .unwrap();
        assert!(worker.running().unwrap());
        assert_eq!(
            waits.into_inner(),
            [0, 5, 15, 30, 60, 120, 300, 300, 300, 300]
        );
        // An engine that starts and dies at once does not reset the wait.
        let next = std::cell::Cell::new(None);
        recover_worker(
            &mut worker,
            &mut recovery,
            || start + Duration::from_secs(1),
            |_| answering(),
            |wait| {
                next.set(Some(wait.as_secs()));
                true
            },
        )
        .unwrap();
        assert_eq!(next.get(), Some(300));
        worker.stop().unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn windows_can_stop_the_service_during_a_long_wait() {
        let start = Instant::now();
        let mut worker = mute();
        let mut recovery = Recovery::new(start);
        recover_worker(
            &mut worker,
            &mut recovery,
            || start,
            |_| panic!("no start after a stop request"),
            |_| false,
        )
        .unwrap();
        assert!(!worker.running().unwrap());
        worker.stop().unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn one_accident_keeps_a_proven_engine_and_a_second_one_goes_back() {
        let start = Instant::now();
        let mut recovery = Recovery::new(start);
        let mut worker = mute();
        for (after, expected) in [(PROVEN.as_secs(), false), (PROVEN.as_secs() + 5, true)] {
            let mut seen = None;
            recover_worker(
                &mut worker,
                &mut recovery,
                || start + Duration::from_secs(after),
                |go_back| {
                    seen = Some(go_back);
                    answering()
                },
                |_| true,
            )
            .unwrap();
            assert_eq!(seen, Some(expected));
        }
        worker.stop().unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_failed_restart_of_a_proven_engine_goes_back_on_the_next_try() {
        let start = Instant::now();
        let mut recovery = Recovery::new(start);
        let mut worker = mute();
        let mut seen = Vec::new();
        recover_worker(
            &mut worker,
            &mut recovery,
            || start + PROVEN,
            |go_back| {
                seen.push(go_back);
                if go_back {
                    answering()
                } else {
                    Err(io::ErrorKind::TimedOut.into())
                }
            },
            |_| true,
        )
        .unwrap();
        assert_eq!(seen, [false, true]);
        worker.stop().unwrap();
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
        worker.terminate().unwrap();
        installation.restore_selection();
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
        engine.terminate().unwrap();
        installation.restore_selection();
        assert!(!engine.running().unwrap());
        let restored = Store::open(&dir).unwrap();
        assert_eq!(restored.state.version(), "0.2.1");
        assert!(!restored.can_try("0.2.2"));
        drop(installation);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
