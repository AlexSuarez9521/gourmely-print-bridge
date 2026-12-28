//! This control flow is shared by the service and the fault-injection tests.
use std::io;

pub(crate) trait Cutover {
    fn drain(&mut self) -> io::Result<()>;
    fn stage(&mut self) -> io::Result<()>;
    fn recheck(&mut self) -> io::Result<()>;
    fn stop(&mut self) -> io::Result<()>;
    fn start_trial(&mut self) -> io::Result<()>;
    fn commit(&mut self) -> io::Result<()>;
    fn undo_commit(&mut self) -> io::Result<()>;
    fn restart_previous(&mut self) -> io::Result<()>;
    fn resume(&mut self) -> io::Result<()>;
}

pub(crate) fn switch(c: &mut impl Cutover) -> io::Result<()> {
    c.drain()?;
    if let Err(error) = c.stage().and_then(|_| c.recheck()) {
        c.resume()?;
        return Err(error);
    }
    // Never launch a second engine on an uncertain exit. The SCM job
    // object is the last line of defence if bootstrap recovery fails.
    c.stop()?;
    if let Err(error) = c.start_trial().and_then(|_| c.commit()) {
        c.stop()?;
        c.restart_previous()?;
        return Err(error);
    }
    if let Err(error) = c.resume() {
        // READY and PONG alone do not establish that the engine went live.
        c.stop()?;
        c.undo_commit()?;
        c.restart_previous()?;
        return Err(error);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_crash_or_timeout_must_reap_the_trial_before_starting_the_old_worker() {
        for failure in [Fail::Spawn, Fail::Health, Fail::Commit] {
            let mut test = Rehearsal::new(failure);
            assert!(switch(&mut test).is_err());
            assert_eq!(test.running, Some("old"));
            assert_eq!(test.attempts, 1);
            assert_eq!(test.returned, 1);
            assert!(!test.committed);
        }
    }

    #[test]
    fn a_busy_queue_or_a_failed_checkpoint_never_stops_the_worker() {
        for failure in [Fail::Busy, Fail::Checkpoint] {
            let mut test = Rehearsal::new(failure);
            assert!(switch(&mut test).is_err());
            assert_eq!(test.running, Some("old"));
            assert_eq!(test.attempts, 0);
            assert!(!test.closed);
            assert_eq!(test.returned, 0);
        }
    }

    #[test]
    fn slow_stage_must_leave_the_original_worker_live_at_the_deadline() {
        let mut test = Rehearsal::new(Fail::SlowStage);
        assert!(switch(&mut test).is_err());
        assert_eq!(test.clock, 720);
        assert_eq!(test.running, Some("old"));
        assert!(!test.closed);
        assert_eq!((test.attempts, test.returned), (0, 0));
    }

    #[test]
    fn an_unreaped_worker_never_allows_a_second_one() {
        for failure in [Fail::Stuck, Fail::StuckTrial] {
            let mut test = Rehearsal::new(failure);
            assert!(switch(&mut test).is_err());
            assert_eq!(test.returned, 0);
            assert!(!test.committed);
            assert_eq!(test.attempts, u32::from(failure == Fail::StuckTrial));
        }
    }

    #[test]
    fn only_a_healthy_worker_can_print_after_commit() {
        let mut test = Rehearsal::new(Fail::None);
        switch(&mut test).unwrap();
        assert_eq!(test.running, Some("new"));
        assert!(test.committed && !test.closed);
        assert_eq!(test.returned, 0);
    }

    #[test]
    fn failed_live_ack_restores_the_previous_version_and_does_not_retry() {
        let mut test = Rehearsal::new(Fail::Live);
        assert!(switch(&mut test).is_err());
        assert_eq!(test.running, Some("old"));
        assert!(!test.committed && !test.closed);
        assert_eq!((test.attempts, test.returned), (1, 1));
    }

    #[derive(Clone, Copy, PartialEq)]
    enum Fail {
        None,
        Busy,
        Checkpoint,
        SlowStage,
        Stuck,
        Spawn,
        Health,
        StuckTrial,
        Commit,
        Live,
    }

    struct Rehearsal {
        fail: Fail,
        clock: u16,
        running: Option<&'static str>,
        closed: bool,
        committed: bool,
        attempts: u32,
        returned: u32,
    }

    impl Rehearsal {
        fn new(fail: Fail) -> Self {
            Self {
                fail,
                clock: 719,
                running: Some("old"),
                closed: false,
                committed: false,
                attempts: 0,
                returned: 0,
            }
        }

        fn check(&self, failure: Fail) -> io::Result<()> {
            if self.fail == failure {
                Err(io::Error::other("injected fault"))
            } else {
                Ok(())
            }
        }
    }

    impl Cutover for Rehearsal {
        fn drain(&mut self) -> io::Result<()> {
            self.check(Fail::Busy)?;
            self.closed = true;
            Ok(())
        }
        fn stage(&mut self) -> io::Result<()> {
            assert!(self.closed);
            if self.fail == Fail::SlowStage {
                self.clock += 1;
            }
            self.check(Fail::Checkpoint)
        }
        fn recheck(&mut self) -> io::Result<()> {
            if self.clock >= 720 {
                return Err(io::ErrorKind::TimedOut.into());
            }
            Ok(())
        }
        fn stop(&mut self) -> io::Result<()> {
            if self.running == Some("old") {
                self.check(Fail::Stuck)?;
            }
            if self.running == Some("new") {
                self.check(Fail::StuckTrial)?;
            }
            self.running = None;
            Ok(())
        }
        fn start_trial(&mut self) -> io::Result<()> {
            assert!(self.running.is_none());
            self.attempts += 1;
            self.check(Fail::Spawn)?;
            self.running = Some("new");
            self.check(Fail::Health)?;
            self.check(Fail::StuckTrial)
        }
        fn commit(&mut self) -> io::Result<()> {
            assert!(self.closed && self.running == Some("new"));
            self.check(Fail::Commit)?;
            self.committed = true;
            Ok(())
        }
        fn undo_commit(&mut self) -> io::Result<()> {
            assert!(self.running.is_none() && self.committed);
            self.committed = false;
            Ok(())
        }
        fn restart_previous(&mut self) -> io::Result<()> {
            assert!(self.running.is_none() && !self.committed);
            self.running = Some("old");
            self.returned += 1;
            self.resume()
        }
        fn resume(&mut self) -> io::Result<()> {
            assert!(self.running == Some("old") || self.committed);
            if self.running == Some("new") {
                self.check(Fail::Live)?;
            }
            self.closed = false;
            Ok(())
        }
    }
}
