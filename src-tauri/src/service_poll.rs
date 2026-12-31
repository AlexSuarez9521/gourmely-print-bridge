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

type Clocks = fn() -> (u16, u16, u64);

#[derive(Clone, Copy)]
struct Sample {
    monotonic: Instant,
    utc: u64,
    local: u64,
    uptime: u64,
}

impl Sample {
    fn read(clocks: Clocks) -> Self {
        let (minute, second, uptime) = clocks();
        Self {
            monotonic: Instant::now(),
            utc: now(),
            local: if minute < 1440 && second < 60 {
                u64::from(minute) * 60 + u64::from(second)
            } else {
                86400
            },
            uptime,
        }
    }
}

// Verify both instants against a single snapshot of Windows' historical
// time-zone rules. A one-hour jump alone is not evidence of daylight saving.
#[cfg(all(windows, not(debug_assertions), not(feature = "service-lab")))]
fn same_zone(first: Sample, last: Sample) -> bool {
    use windows_sys::Win32::{
        Foundation::{FILETIME, SYSTEMTIME},
        System::Time::*,
    };
    let mut zone = DYNAMIC_TIME_ZONE_INFORMATION::default();
    // SAFETY: local initialized structures, synchronous writes, no retained pointers.
    if unsafe { GetDynamicTimeZoneInformation(&mut zone) } == TIME_ZONE_ID_INVALID {
        return false;
    }
    [first, last].into_iter().all(|s| {
        let Some(t) = s
            .utc
            .checked_add(11644473600)
            .and_then(|v| v.checked_mul(10000000))
        else {
            return false;
        };
        let file = FILETIME {
            dwLowDateTime: t as u32,
            dwHighDateTime: (t >> 32) as u32,
        };
        let (mut utc, mut local) = (SYSTEMTIME::default(), SYSTEMTIME::default());
        // SAFETY: zone and file remain alive; the two outputs do not alias.
        if unsafe {
            FileTimeToSystemTime(&file, &mut utc) == 0
                || SystemTimeToTzSpecificLocalTimeEx(&zone, &utc, &mut local) == 0
        } {
            return false;
        }
        let actual = u64::from(local.wHour) * 3600
            + u64::from(local.wMinute) * 60
            + u64::from(local.wSecond);
        let diff = actual.abs_diff(s.local);
        diff <= 2 || diff >= 86398
    })
}

#[derive(Clone, Copy)]
pub(crate) struct Window {
    start: Sample,
    last_alive: Option<u64>,
    sleep_wake: Option<(u64, u64)>,
    clocks: Clocks,
}

impl Window {
    pub fn open(clocks: Clocks, last_alive: Option<u64>) -> Self {
        Self {
            start: Sample::read(clocks),
            #[cfg(all(windows, not(debug_assertions), not(feature = "service-lab")))]
            sleep_wake: crate::windows_runtime::sleep_wake_ages(),
            #[cfg(not(all(windows, not(debug_assertions), not(feature = "service-lab"))))]
            sleep_wake: None,
            last_alive,
            clocks,
        }
    }

    // If the kernel predates noon, a service restart proves nothing.
    // Require Windows to bracket the entire window with a single sleep,
    // consistent with the prior protected poll and current kernel age.
    fn startup_age(self) -> Option<u64> {
        let start = self.start;
        let since_noon = start.local.checked_sub(12 * 3600)?;
        if start.uptime < since_noon {
            if self
                .sleep_wake
                .is_some_and(|(sleep, wake)| sleep > start.uptime || sleep <= wake)
            {
                return None;
            }
            return Some(start.uptime);
        }
        let (sleep, wake) = self.sleep_wake?;
        let since_poll = start.utc.checked_sub(self.last_alive?)?;
        (sleep <= start.uptime
            && sleep <= since_poll
            && sleep > since_noon + 9 * 3600
            && wake < since_noon)
            // The first poll can land in the first second after a real wake.
            .then_some(wake.max(1))
    }

    // Polling can resume in the same process after an overnight sleep.
    // Never rebase just because the local clock or a heartbeat changed.
    #[cfg(any(test, not(feature = "service-lab")))]
    fn advance(self, next: Self, zone: fn(Sample, Sample) -> bool) -> Self {
        let Some((elapsed, skew)) = self.progress(next.start) else {
            return self;
        };
        let offset_change = skew > 2;
        if offset_change && !zone(self.start, next.start) {
            return self;
        }
        let woke = next
            .sleep_wake
            .is_some_and(|(_, age)| age < elapsed && next.startup_age() == Some(age.max(1)));
        if offset_change || woke {
            next
        } else {
            self
        }
    }

    pub fn before_poll(self, last_alive: Option<u64>) -> Self {
        #[cfg(all(windows, not(debug_assertions), not(feature = "service-lab")))]
        return self.advance(Self::open(self.clocks, last_alive), same_zone);
        #[cfg(not(all(windows, not(debug_assertions), not(feature = "service-lab"))))]
        {
            let _ = last_alive;
            self
        }
    }

    fn permits(self, queue: Option<bool>) -> bool {
        let sample = Sample::read(self.clocks);
        #[cfg(feature = "service-lab")]
        {
            // Only the file-backed simulator uses the accelerated clock.
            let elapsed = sample
                .monotonic
                .duration_since(self.start.monotonic)
                .as_secs()
                .saturating_mul(50);
            quiet_window(
                (sample.local / 60) as u16,
                elapsed,
                elapsed,
                false,
                queue,
                false,
            )
        }
        #[cfg(not(feature = "service-lab"))]
        self.permits_at(sample, queue)
    }

    #[cfg(any(test, not(feature = "service-lab")))]
    fn progress(self, sample: Sample) -> Option<(u64, u64)> {
        let start = self.start;
        let elapsed = sample
            .monotonic
            .saturating_duration_since(start.monotonic)
            .as_secs();
        let agrees = |delta: Option<u64>| delta.is_some_and(|s| s.abs_diff(elapsed) <= 2);
        let expected = (start.local + elapsed) % 86400;
        let skew = expected.abs_diff(sample.local);
        if start.utc == 0
            || start.local >= 86400
            || sample.local >= 86400
            || self.last_alive.is_some_and(|last| last > start.utc)
            || !agrees(sample.utc.checked_sub(start.utc))
            || !agrees(sample.uptime.checked_sub(start.uptime))
        {
            return None;
        }
        Some((elapsed, skew.min(86400 - skew)))
    }

    #[cfg(any(test, not(feature = "service-lab")))]
    fn permits_at(self, sample: Sample, queue: Option<bool>) -> bool {
        let start = self.start;
        let Some((elapsed, 0..=2)) = self.progress(sample) else {
            return false;
        };
        let minute = (sample.local / 60) as u16;
        let age = self.startup_age().unwrap_or_default();
        let missed = crate::service_update::missed(
            start.utc,
            (start.local / 60) as u16,
            (start.local % 60) as u16,
            age,
            self.last_alive,
        ) && start.local + elapsed < 86400 + 1800
            && (age.saturating_add(elapsed) < 1800 || crate::update_policy::closing(minute));
        quiet_window(minute, elapsed, elapsed, false, queue, missed)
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
    pub fn valid(&self, station: &str, version: &str, window: Window) -> bool {
        self.offer
            .eligible(station, version, std::env::consts::ARCH)
            && now() < self.offer.expires_at
            && self.checked.elapsed() < Duration::from_secs(5)
            && window.permits(Some(true))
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

#[cfg(all(test, not(feature = "service-lab")))]
#[test]
fn the_embedded_key_is_the_one_made_for_this_version() {
    use base64::{engine::general_purpose::STANDARD, Engine};
    let text = String::from_utf8(STANDARD.decode(public_key().unwrap()).unwrap()).unwrap();
    assert!(text.starts_with("untrusted comment: minisign public key: DEA28817609B5517\n"));
    minisign_verify::PublicKey::decode(&text).unwrap();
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
        .inspect_err(|&why| match why {
            "update manifest replay" => Stage::Replay.mark(),
            "signature rejected" => Stage::ManifestSignature.mark(),
            _ => {}
        })
    }

    async fn image(&self, offer: &Manifest, key: &str) -> Result<Vec<u8>, &'static str> {
        let bytes = Self::read(
            crate::update_feed::image_name(std::env::consts::ARCH)?,
            offer.size,
        )?;
        offer.verify_image(&bytes, key).inspect_err(|&why| {
            if why == "signature rejected" {
                Stage::ImageSignature.mark();
            }
        })?;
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
        if !window.permits(Some(true)) {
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
        if !window.permits(queues())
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
        let window = Window::open(|| (0, 0, 1), None);
        let result = poll(&store, "", "", window, || unreachable!());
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

    #[cfg(feature = "service-lab")]
    #[test]
    fn service_lab_only_accelerates_the_morning_gate() {
        let mut gate = Window::open(|| (240, 0, 86445), None);
        assert!(!gate.permits(Some(true)));
        gate.start.monotonic -= Duration::from_secs(12);
        assert!(gate.permits(Some(true)));
        assert!(!gate.permits(None));
        gate.clocks = || (1020, 0, 86445);
        assert!(!gate.permits(Some(true)));
    }

    fn shift(start: Sample, seconds: u64, offset: i64) -> Sample {
        Sample {
            utc: start.utc + seconds,
            uptime: start.uptime + seconds,
            monotonic: start.monotonic + Duration::from_secs(seconds),
            local: (start.local as i64 + seconds as i64 + offset).rem_euclid(86400) as u64,
        }
    }

    #[test]
    fn service_overnight_resume_refreshes_before_the_first_heartbeat_only() {
        let mut gate = Window::open(|| (1380, 0, 86400), None);
        gate.start.utc = 1_800_000_000;
        let wake = shift(gate.start, 18 * 3600, 0);
        let next = Window {
            start: wake,
            last_alive: Some(gate.start.utc),
            sleep_wake: Some((64770, 45)),
            ..gate
        };
        let resume = gate.advance(next, |_, _| false);
        let mut immediate = next;
        immediate.sleep_wake = Some((64770, 0));
        let ready = shift(wake, 600, 0);
        assert!(!resume.permits_at(shift(wake, 599, 0), Some(true)));
        assert!(resume.permits_at(ready, Some(true)));
        assert!(gate
            .advance(immediate, |_, _| false)
            .permits_at(ready, Some(true)));
        assert!(resume.permits_at(shift(wake, 19800, 0), Some(true)));
        assert!(!resume.permits_at(ready, Some(false)));
        let repeated = Window {
            start: shift(wake, 300, 0),
            last_alive: Some(wake.utc),
            sleep_wake: Some((65070, 345)),
            ..next
        };
        assert!(resume
            .advance(repeated, |_, _| false)
            .permits_at(ready, Some(true)));
        for proof in [None, Some((400, 45)), Some((64770, 22000))] {
            let other = gate.advance(
                Window {
                    sleep_wake: proof,
                    ..next
                },
                |_, _| false,
            );
            assert!(!other.permits_at(ready, Some(true)));
        }
    }

    #[test]
    fn service_recovers_mornings_only_for_verified_offset_changes() {
        let gate = Window::open(|| (60, 0, 86400), None);
        for offset in [-3600, 3600] {
            let start = shift(gate.start, 4 * 3600, offset);
            let next = Window {
                start,
                last_alive: Some(start.utc - 300),
                ..gate
            };
            let ready = shift(start, 600, 0);
            let refreshed = gate.advance(next, |_, _| true);
            assert!(refreshed.permits_at(ready, Some(true)));
            assert!(!refreshed.permits_at(shift(start, 599, 0), Some(true)));
            assert!(!gate
                .advance(next, |_, _| false)
                .permits_at(ready, Some(true)));
            for wrong in [
                Sample {
                    utc: start.utc + 60,
                    ..start
                },
                Sample {
                    uptime: start.uptime - 60,
                    ..start
                },
            ] {
                let gate = gate.advance(
                    Window {
                        start: wrong,
                        ..next
                    },
                    |_, _| true,
                );
                assert!(!gate.permits_at(shift(wrong, 600, 0), Some(true)));
            }
        }
    }

    #[test]
    fn service_hybrid_start_requires_an_independent_overnight_sleep_witness() {
        for (uptime, expected) in [(45, true), (86445, true), (21645, false)] {
            let start = Sample {
                monotonic: Instant::now(),
                utc: 1_800_000_000,
                local: 17 * 3600,
                uptime,
            };
            let gate = Window {
                start,
                last_alive: Some(start.utc - 18 * 3600),
                sleep_wake: (uptime != 45).then_some((18 * 3600 - 30, 45)),
                clocks: || unreachable!(),
            };
            let slots: Vec<_> = (600..=21600)
                .step_by(300)
                .filter(|&secs| {
                    gate.permits_at(
                        Sample {
                            monotonic: start.monotonic + Duration::from_secs(secs),
                            utc: start.utc + secs,
                            local: start.local + secs,
                            uptime: start.uptime + secs,
                        },
                        Some(true),
                    )
                })
                .collect();
            let allowed = if expected {
                vec![
                    600, 900, 1200, 1500, 19800, 20100, 20400, 20700, 21000, 21300, 21600,
                ]
            } else {
                vec![]
            };
            assert_eq!(slots, allowed, "uptime={uptime}");
            if uptime == 86445 {
                for witness in [
                    None,
                    Some((3600, 45)),
                    Some((64810, 45)),
                    Some((64770, 21600)),
                ] {
                    assert_eq!(
                        Window {
                            sleep_wake: witness,
                            ..gate
                        }
                        .startup_age(),
                        None
                    );
                }
                assert_eq!(
                    Window {
                        last_alive: Some(start.utc - 60),
                        ..gate
                    }
                    .startup_age(),
                    None
                );
            }
        }
    }

    #[test]
    fn a_cold_boot_may_catch_up_but_a_live_machine_does_not() {
        let start = Sample {
            monotonic: Instant::now(),
            utc: 1_800_000_000,
            local: 17 * 3600,
            uptime: 45,
        };
        let gate = Window {
            start,
            last_alive: Some(start.utc - 18 * 3600),
            sleep_wake: None,
            clocks: || unreachable!(),
        };
        let after = |secs| Sample {
            monotonic: start.monotonic + Duration::from_secs(secs),
            utc: start.utc + secs,
            local: (start.local + secs) % 86400,
            uptime: start.uptime + secs,
        };
        let ready = after(600);
        for (secs, allowed) in [
            (599, false),
            (600, true),
            (1754, true),
            (1755, false),
            (2 * 3600, false),
            (5 * 3600 + 1800, true),
            (7 * 3600, true),
            (7 * 3600 + 1800, false),
            (86400 + 6 * 3600, false),
        ] {
            assert_eq!(gate.permits_at(after(secs), Some(true)), allowed, "{secs}");
        }
        assert!(!gate.permits_at(ready, None));
        assert!(!gate.permits_at(ready, Some(false)));
        assert!(!Window {
            last_alive: None,
            ..gate
        }
        .permits_at(ready, Some(true)));
        for wrong in [
            Sample {
                utc: ready.utc - 60,
                ..ready
            },
            Sample {
                utc: ready.utc + 3600,
                ..ready
            },
            Sample {
                local: ready.local + 3600,
                ..ready
            },
            Sample { uptime: 1, ..ready },
        ] {
            assert!(!gate.permits_at(wrong, Some(true)));
        }
        let live = Window {
            start: Sample {
                uptime: 86400,
                ..start
            },
            ..gate
        };
        for (secs, allowed) in [
            (600, false),
            (6 * 3600, false),
            (10 * 3600, true),
            (19 * 3600, false),
        ] {
            let sample = Sample {
                uptime: 86400 + secs,
                ..after(secs)
            };
            assert_eq!(live.permits_at(sample, Some(true)), allowed);
        }
    }
}
