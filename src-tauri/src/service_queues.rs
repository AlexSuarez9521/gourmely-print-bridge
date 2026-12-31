//! Scope the automatic engine switch, never the MSI or the engine's own
//! pending-work gate. No job, document, username or printer name is stored.
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs, io,
    path::{Path, PathBuf},
    time::{Instant, SystemTime},
};

#[cfg(all(windows, not(debug_assertions)))]
mod windows;
#[cfg(all(windows, not(debug_assertions)))]
pub(crate) use windows::{before_print, enable, only_abandoned, ready, tracked};

// A morning outage can last several days. Match the missed-window history.
const RECENT: u64 = 7 * 86400;
const ACCELERATED: bool = cfg!(all(feature = "service-lab", not(test)));
const HOLD: u64 = if ACCELERATED { 30 } else { 3600 };
const OBSERVE: u64 = if ACCELERATED { 3 } else { 60 };

fn marker(root: &Path, name: &str) -> PathBuf {
    root.join(format!("queue-{:x}.use", Sha256::digest(name.as_bytes())))
}

fn remember(root: &Path, name: &str, at: SystemTime) -> io::Result<()> {
    let mut options = fs::OpenOptions::new();
    options.create(true).truncate(false).write(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.custom_flags(windows_sys::Win32::Storage::FileSystem::FILE_FLAG_OPEN_REPARSE_POINT);
    }
    let f = options.open(marker(root, name))?;
    let meta = f.metadata()?;
    if !meta.is_file() || meta.len() != 0 {
        return Err(io::Error::other("invalid queue marker"));
    }
    f.set_modified(at)
}

fn recent(root: &Path, name: &str, at: SystemTime) -> Option<bool> {
    match fs::symlink_metadata(marker(root, name)) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Some(false),
        Ok(meta) if meta.is_file() && meta.len() == 0 => {
            // A future timestamp is not permission to skip a queue.
            Some(
                at.duration_since(meta.modified().ok()?)
                    .unwrap_or_default()
                    .as_secs()
                    <= RECENT,
            )
        }
        _ => None,
    }
}

#[derive(Clone, Copy, Hash, Eq, PartialEq)]
struct Job {
    queue: [u8; 32],
    id: u32,
    submitted: u64,
    pages: u32,
    activity: u32,
    paused: bool,
}
// Two dead jobs from April must not keep every later installer out of a shop.
// Unlike the updater there is no second look, so an unknown date is recent.
fn abandoned(jobs: &[Job], utc: u64) -> bool {
    !jobs.is_empty()
        && jobs.iter().all(|job| {
            job.submitted != 0 && job.activity == 0 && utc.saturating_sub(job.submitted) >= 3600
        })
}

#[derive(Default)]
struct Watch {
    // The deadline is monotonic once observed. A reused ID, new queue,
    // different submission or progress must not inherit an exemption.
    deadlines: HashMap<([u8; 32], u32, u64), (Job, Instant)>,
    reported: Option<bool>,
}

impl Watch {
    fn ready(
        &mut self,
        jobs: Option<Vec<Job>>,
        utc: u64,
        now: Instant,
        mut notice: impl FnMut(bool) -> bool,
    ) -> Option<bool> {
        let jobs = jobs?;
        let mut current = HashMap::new();
        let mut overdue = true;
        let mut changed = false;
        for job in jobs {
            let key = (job.queue, job.id, job.submitted);
            let previous = self.deadlines.get(&key);
            let deadline = if let Some((_, old)) = previous.filter(|(prior, _)| prior == &job) {
                *old
            } else {
                changed = true;
                // Only the first sight of an inactive job earns age credit.
                // Resuming to queued (no PRINTING bit yet) is also progress.
                let age = if previous.is_some() || job.submitted == 0 || job.activity != 0 {
                    0
                } else {
                    utc.saturating_sub(job.submitted)
                };
                now.checked_add(std::time::Duration::from_secs(
                    HOLD.saturating_sub(age).max(OBSERVE),
                ))?
            };
            if job.id == 0 || current.insert(key, (job, deadline)).is_some() {
                return None;
            }
            overdue &= now >= deadline;
        }
        if changed || current.is_empty() {
            self.reported = None;
        }
        self.deadlines = current;
        if self.deadlines.is_empty() {
            return Some(true);
        }
        if self.reported != Some(overdue) {
            if !notice(overdue) {
                return Some(false);
            }
            self.reported = Some(overdue);
        }
        Some(overdue)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    const HOUR: u64 = 3600;
    const NOW: u64 = 1_800_000_000;
    const JOB: Job = Job {
        queue: [1; 32],
        id: 42,
        submitted: NOW,
        pages: 0,
        activity: 0,
        paused: false,
    };

    #[test]
    fn only_recent_service_destinations_are_opened_even_after_restart() {
        let root = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir(&root).unwrap();
        let start = SystemTime::now();
        remember(&root, "Thermal A", start).unwrap();
        assert_eq!(recent(&root, "Unrelated dead queue", start), Some(false));
        let later = start + Duration::from_secs(6 * 24 * HOUR);
        assert_eq!(recent(&root, "Thermal A", later), Some(true));
        assert_eq!(
            recent(
                &root,
                "Thermal A",
                start + Duration::from_secs(8 * 24 * HOUR)
            ),
            Some(false)
        );
        remember(&root, "Thermal A", later).unwrap();
        assert_eq!(
            recent(
                &root,
                "Thermal A",
                later + Duration::from_secs(2 * 24 * HOUR)
            ),
            Some(true)
        );
        let marker = std::fs::read_dir(&root).unwrap().next().unwrap().unwrap();
        assert!(!marker.file_name().to_string_lossy().contains("Thermal"));
        assert_eq!(marker.metadata().unwrap().len(), 0);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn setup_ignores_only_jobs_that_everybody_has_forgotten() {
        let old = Job {
            submitted: NOW - HOUR,
            activity: 0,
            ..JOB
        };
        assert!(abandoned(&[old, Job { id: 7, ..old }], NOW));
        for other in [
            Job {
                submitted: NOW - HOUR + 1,
                ..old
            },
            Job {
                submitted: 0,
                ..old
            },
            Job {
                submitted: NOW + 60,
                ..old
            },
            Job { activity: 1, ..old },
        ] {
            assert!(!abandoned(&[old, other], NOW));
        }
        assert!(!abandoned(&[], NOW));
    }

    #[test]
    fn old_ticket_defers_once_then_requires_notice_before_switching() {
        let mut watch = Watch::default();
        let start = Instant::now();
        let stale = Job {
            submitted: NOW - 2 * HOUR,
            ..JOB
        };
        let rows = || Some(vec![stale]);
        let mut notes = vec![];
        let mut poll = |secs, ok| {
            watch.ready(
                rows(),
                NOW + secs,
                start + Duration::from_secs(secs),
                |overdue| {
                    notes.push(overdue);
                    ok
                },
            )
        };
        assert_eq!(poll(0, true), Some(false));
        assert_ne!(poll(300, false), Some(true));
        assert_eq!(poll(600, true), Some(true));
        assert_eq!(poll(601, true), Some(true));
        assert_eq!(notes, [false, true, true]);
    }

    #[test]
    fn new_job_or_progress_restarts_the_hold_even_with_a_reused_id() {
        let mut watch = Watch::default();
        let start = Instant::now();
        let mut check = |secs, rows| {
            watch.ready(rows, NOW + secs, start + Duration::from_secs(secs), |_| {
                true
            })
        };
        assert_eq!(check(0, Some(vec![JOB])), Some(false));
        assert_eq!(check(HOUR - 1, Some(vec![JOB])), Some(false));
        assert_eq!(check(HOUR, Some(vec![JOB])), Some(true));
        for (n, new) in [
            Job { pages: 1, ..JOB },
            Job {
                submitted: NOW + HOUR,
                ..JOB
            },
            Job {
                queue: [2; 32],
                ..JOB
            },
        ]
        .into_iter()
        .enumerate()
        {
            assert_eq!(check(HOUR + 1 + n as u64, Some(vec![new])), Some(false));
        }
        assert_eq!(check(7200, None), None);
        assert_eq!(check(7201, Some(vec![])), Some(true));
    }

    #[test]
    fn newly_active_job_without_a_completed_page_gets_a_full_hold() {
        let start = Instant::now();
        let mut watch = Watch::default();
        let old = Job {
            submitted: NOW - 2 * HOUR,
            ..JOB
        };
        let mut poll = |secs, activity| {
            watch.ready(
                Some(vec![Job { activity, ..old }]),
                NOW + secs,
                start + Duration::from_secs(secs),
                |_| true,
            )
        };
        assert_eq!(poll(0, 0), Some(false));
        assert_eq!(poll(120, 16), Some(false));
        assert_eq!(poll(120 + HOUR - 1, 16), Some(false));
        // Even a driver frozen in PRINTING must not veto updates forever.
        assert_eq!(poll(120 + HOUR, 16), Some(true));
    }

    #[test]
    fn resumed_but_still_queued_cannot_inherit_an_expired_hold() {
        let mut watch = Watch::default();
        let start = Instant::now();
        for (secs, paused, expected) in [
            (0, true, false),
            (60, true, true),
            (120, false, false),
            (120 + HOUR - 1, false, false),
            (120 + HOUR, false, true),
        ] {
            let job = Job {
                paused,
                submitted: NOW - 2 * HOUR,
                ..JOB
            };
            assert_eq!(
                watch.ready(
                    Some(vec![job]),
                    NOW + secs,
                    start + Duration::from_secs(secs),
                    |_| true
                ),
                Some(expected)
            );
        }
    }

    #[test]
    fn one_stale_job_never_waives_a_fresh_one_or_a_failed_read() {
        let mut watch = Watch::default();
        let start = Instant::now();
        let old = Job {
            submitted: NOW - 2 * HOUR,
            ..JOB
        };
        let fresh = Job { id: 43, ..JOB };
        let mut notices = Vec::new();
        let mut poll = |secs, jobs| {
            watch.ready(
                jobs,
                NOW + secs,
                start + Duration::from_secs(secs),
                |expired| {
                    notices.push(expired);
                    true
                },
            )
        };
        assert_eq!(poll(0, Some(vec![old, fresh])), Some(false));
        assert_eq!(poll(300, Some(vec![fresh, old])), Some(false));
        assert_eq!(poll(HOUR, None), None);
        assert_eq!(poll(HOUR, Some(vec![old, fresh])), Some(true));
        let arrival = Job {
            id: 44,
            submitted: NOW + HOUR,
            ..JOB
        };
        assert_eq!(poll(HOUR, Some(vec![old, fresh, arrival])), Some(false));
        assert_eq!(notices, [false, true, false]);
    }

    #[test]
    fn unknown_submission_or_clock_jump_cannot_age_a_fresh_job() {
        let mut watch = Watch::default();
        let start = Instant::now();
        let held = Job {
            submitted: 0,
            ..JOB
        };
        for (secs, expected) in [(0, false), (300, false), (3600, true)] {
            assert_eq!(
                watch.ready(
                    Some(vec![held]),
                    NOW + secs * 20,
                    start + Duration::from_secs(secs),
                    |_| true
                ),
                Some(expected)
            );
        }
        let mut watch = Watch::default();
        assert_eq!(
            watch.ready(Some(vec![JOB]), NOW, start, |_| true),
            Some(false)
        );
        assert_eq!(
            watch.ready(
                Some(vec![JOB]),
                NOW + 7200,
                start + Duration::from_secs(90),
                |_| true
            ),
            Some(false)
        );
    }
}
