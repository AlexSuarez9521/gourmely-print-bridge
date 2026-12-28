//! Both ingress paths must reserve before enqueueing or claiming. Hold
//! through the blocking printer call even if the requesting socket dies.
use std::{
    sync::{LazyLock, Mutex},
    time::Instant,
};

static ENGINE: LazyLock<Gate> = LazyLock::new(Gate::new);
pub(crate) fn reserve() -> Option<Permit<'static>> {
    ENGINE.enter()
}

struct State {
    active: usize,
    last: Instant,
    closed: bool,
}

struct Gate(Mutex<State>);
pub(crate) struct Permit<'a>(&'a Gate);

impl Gate {
    fn new() -> Self {
        Self(Mutex::new(State {
            active: 0,
            last: Instant::now(),
            closed: false,
        }))
    }
    fn enter(&self) -> Option<Permit<'_>> {
        let mut state = self.0.lock().ok()?;
        if state.closed {
            return None;
        }
        state.active += 1;
        Some(Permit(self))
    }
    #[cfg(any(test, all(windows, not(debug_assertions))))]
    fn drain(&self, now: Instant, minute: u16) -> bool {
        let Ok(mut state) = self.0.lock() else {
            return false;
        };
        if state.active != 0
            || now.saturating_duration_since(state.last)
                < std::time::Duration::from_secs(if cfg!(feature = "service-lab") {
                    12
                } else {
                    crate::update_policy::required_idle(minute)
                })
        {
            return false;
        }
        state.closed = true;
        true
    }
    #[cfg(any(test, all(windows, not(debug_assertions))))]
    fn resume(&self) {
        if let Ok(mut state) = self.0.lock() {
            state.closed = false;
        }
    }
}

impl Drop for Permit<'_> {
    fn drop(&mut self) {
        if let Ok(mut state) = self.0 .0.lock() {
            state.last = Instant::now();
            state.active -= 1;
        }
    }
}

#[cfg(all(windows, not(debug_assertions)))]
pub(crate) fn hold_at_boot() {
    ENGINE.0.lock().expect("single-threaded startup").closed = true;
}
#[cfg(all(windows, not(debug_assertions)))]
pub(crate) fn drain() -> bool {
    crate::service_queues::tracked()
        && ENGINE.drain(Instant::now(), crate::windows_runtime::clocks().0)
}
#[cfg(all(windows, not(debug_assertions)))]
pub(crate) fn resume() {
    ENGINE.resume();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[cfg(not(feature = "service-lab"))]
    fn service_close_needs_a_long_idle_after_the_last_print() {
        let gate = Gate::new();
        drop(gate.enter().unwrap());
        let last = gate.0.lock().unwrap().last;
        assert!(!gate.drain(last + std::time::Duration::from_secs(1799), 1350));
        assert!(gate.drain(last + std::time::Duration::from_secs(1800), 1350));
        assert!(gate.enter().is_none());
    }

    #[test]
    fn pending_and_recent_prints_block_cutover_and_the_drain_blocks_new_writers() {
        let gate = Gate::new();
        let start = Instant::now();
        let late = start + std::time::Duration::from_secs(601);
        let first = gate.enter().unwrap();
        let second = gate.enter().unwrap();
        assert!(!gate.drain(late, 240));
        // Even an expired spooler hold cannot override an engine permit.
        assert!(!gate.drain(start + std::time::Duration::from_secs(7200), 240));
        drop(first);
        assert!(!gate.drain(late, 240));
        drop(second);
        assert!(!gate.drain(start, 240));
        assert!(gate.drain(late, 240));
        assert!(gate.enter().is_none());
        gate.resume();
        assert!(gate.enter().is_some());
    }
}
