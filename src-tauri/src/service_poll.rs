//! Signed checks run on a separate thread. Neither stalled DNS nor a
//! blocked spooler driver may hold up the service control thread.
use crate::{
    service_update::Store,
    update_policy::{quiet_window, Manifest},
    update_trace::Stage,
};
use std::{
    io,
    sync::Mutex,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

pub(crate) fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[derive(Clone, Copy)]
pub(crate) struct Window {
    pub boot: Instant,
    pub catch_up_until: Option<u64>,
}

impl Window {
    fn permits(self, minute: u16, monotonic: Instant, queue: Option<bool>) -> bool {
        let elapsed = monotonic.saturating_duration_since(self.boot).as_secs();
        // The exception belongs to this boot afternoon only. Check both
        // clocks: a wall-clock rollback or a sleeping host cannot extend it.
        let catch_up =
            elapsed < 5 * 3600 && self.catch_up_until.is_some_and(|deadline| now() < deadline);
        // The disposable runner advances only this eligibility clock. The
        // engine separately checks real time since the last completed job.
        #[cfg(feature = "service-lab")]
        let elapsed = elapsed.saturating_mul(50);
        quiet_window(minute, elapsed, elapsed, false, queue, catch_up)
    }
}

fn current(before: &str, after: &str, checked: Instant, now: Instant) -> bool {
    before == after && now.saturating_duration_since(checked) < Duration::from_secs(5)
}

pub(crate) struct Proposal {
    pub offer: Manifest,
    pub bytes: Vec<u8>,
    checked: Instant,
}

impl Proposal {
    pub fn valid(&self, station: &str, version: &str, window: Window, minute: u16) -> bool {
        self.offer
            .eligible(station, version, std::env::consts::ARCH)
            && now() < self.offer.expires_at
            && self.checked.elapsed() < Duration::from_secs(5)
            && window.permits(minute, Instant::now(), Some(true))
    }
}

pub(crate) fn public_key() -> Option<String> {
    #[cfg(feature = "service-lab")]
    {
        option_env!("GOURMELY_LAB_PUBLIC_KEY").map(str::to_owned)
    }
    #[cfg(not(feature = "service-lab"))]
    {
        let config: serde_json::Value =
            serde_json::from_str(include_str!("../tauri.conf.json")).ok()?;
        config
            .pointer("/plugins/updater/pubkey")?
            .as_str()
            .map(str::to_owned)
    }
}

#[cfg(not(feature = "service-lab"))]
type Client = crate::update_feed::FeedClient;

// This file-only fixture adapter is never included in a normal executable.
// It cannot supply an address, key, command or executable path to launch.
#[cfg(feature = "service-lab")]
struct Client;

#[cfg(feature = "service-lab")]
impl Client {
    fn new() -> Result<Self, &'static str> {
        Ok(Self)
    }

    fn read(name: &str, limit: u64) -> Result<Vec<u8>, &'static str> {
        use std::io::Read;
        let path = std::path::Path::new(r"C:\ProgramData\GourmelyPrintLabFeed").join(name);
        let mut bytes = Vec::new();
        std::fs::File::open(path)
            .inspect_err(|e| Stage::Read.failed(e))
            .map_err(|_| "missing fixture")?
            .take(limit + 1)
            .read_to_end(&mut bytes)
            .inspect_err(|e| Stage::Read.failed(e))
            .map_err(|_| "unreadable fixture")?;
        if bytes.len() as u64 > limit {
            return Err("oversized fixture");
        }
        Ok(bytes)
    }

    async fn manifest(
        &self,
        key: &str,
        now: u64,
        floor: Option<(u64, &str)>,
    ) -> Result<Manifest, &'static str> {
        use crate::update_policy::*;
        let body = Self::read("service.json", MAX_MANIFEST_BYTES as u64)?;
        let sig = Self::read("service.json.sig", MAX_SIGNATURE_BYTES as u64)?;
        verify_manifest(
            &body,
            std::str::from_utf8(&sig).map_err(|_| "bad signature")?,
            key,
            now,
            floor,
        )
    }

    async fn image(&self, offer: &Manifest, key: &str) -> Result<Vec<u8>, &'static str> {
        let bytes = Self::read(
            crate::update_feed::image_name(std::env::consts::ARCH)?,
            offer.size,
        )?;
        offer.verify_image(&bytes, key)?;
        Ok(bytes)
    }
}

// Network reads and spooler calls must never hold the supervisor's store
// lock. A hung poll cannot keep it from restoring a responsive engine.
async fn refresh(client: &Client, store: &Mutex<Store>, key: &str) -> Option<Manifest> {
    let state = store.lock().ok()?.state.clone();
    let offer = client
        .manifest(key, now(), state.floor())
        .await
        .inspect_err(|_| Stage::Manifest.mark())
        .ok()?;
    store
        .lock()
        .ok()?
        .observe(offer.sequence, &offer.digest)
        .inspect_err(|e| Stage::Floor.failed(e))
        .ok()?;
    Some(offer)
}

pub(crate) fn poll(
    store: &Mutex<Store>,
    key: &str,
    station: &str,
    window: Window,
    minute: fn() -> u16,
    queues: fn() -> Option<bool>,
) -> io::Result<Option<Proposal>> {
    store
        .lock()
        .map_err(|_| io::Error::other("update lock failed"))?
        .heartbeat(now())
        .inspect_err(|e| Stage::Heartbeat.failed(e))?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .inspect_err(|e| Stage::Runtime.failed(e))?;
    Ok(runtime.block_on(async {
        let client = Client::new().ok()?;
        let offer = refresh(&client, store, key).await?;
        {
            let state = store.lock().ok()?;
            if !state.can_try(&offer.version)
                || !offer.eligible(station, state.state.version(), std::env::consts::ARCH)
            {
                return None;
            }
        }
        if !window.permits(minute(), Instant::now(), Some(true)) {
            return None;
        }
        let bytes = client
            .image(&offer, key)
            .await
            .inspect_err(|_| Stage::Image.mark())
            .ok()?;
        // Any change of offer (including a signed pause) cancels this
        // switch. A bad response cannot authorize cached work.
        let fresh = refresh(&client, store, key).await?;
        let checked = Instant::now();
        if !window.permits(minute(), checked, queues())
            || !current(&offer.digest, &fresh.digest, checked, Instant::now())
            || now() >= fresh.expires_at
        {
            return None;
        }
        Some(Proposal {
            offer: fresh,
            bytes,
            checked,
        })
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn heartbeat_failure_reports_a_numeric_stage_without_contacting_the_feed() {
        let missing = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        let store = Mutex::new(Store::open(&missing).unwrap());
        let window = Window {
            boot: Instant::now(),
            catch_up_until: None,
        };
        let result = poll(&store, "", "", window, || unreachable!(), || unreachable!());
        let error = result.err().expect("no parent for the heartbeat");
        assert_eq!(error.kind(), io::ErrorKind::NotFound);
        assert_eq!(
            crate::update_trace::LAST_STAGE.take(),
            Some((6501, error.raw_os_error().unwrap() as u16))
        );
        assert!(store.lock().unwrap().state.last_alive.is_none());
    }

    #[test]
    fn signed_offer_must_still_be_current_when_the_queue_is_clear() {
        let now = Instant::now();
        assert!(current("one", "one", now, now));
        assert!(!current("one", "stop", now, now));
        assert!(!current("one", "one", now, now + Duration::from_secs(15)));
    }

    #[test]
    fn a_cold_boot_may_catch_up_but_a_live_machine_does_not() {
        let boot = Instant::now();
        let gate = Window {
            boot,
            catch_up_until: Some(now() + 4 * 3600),
        };
        let later = boot + Duration::from_secs(601);
        assert!(!gate.permits(750, boot, Some(true)));
        assert!(gate.permits(750, later, Some(true)));
        assert!(!gate.permits(750, later + Duration::from_secs(86400), Some(true)));
        assert!(!Window {
            boot,
            catch_up_until: Some(now() - 1)
        }
        .permits(750, later, Some(true)));
        assert!(!gate.permits(750, later, None));
        assert!(!gate.permits(750, later, Some(false)));
        assert!(!gate.permits(1020, later, Some(true)));
        assert!(!Window {
            boot,
            catch_up_until: None
        }
        .permits(750, later, Some(true)));
    }
}
