//! The SCM parent and exactly one print worker communicate over inherited
//! anonymous pipes. No control socket, shell commands, tokens or job payloads.
use std::{
    io::{self, BufRead, BufReader, Read, Write},
    process::{Child, Command, Stdio},
    sync::mpsc::{self, Receiver},
    thread,
    time::{Duration, Instant},
};

// Worker side. Only the inherited pipes carry control messages. A bounded,
// terminated frame is required, including for the last command before EOF.
pub(crate) fn serve_control(
    mut input: impl BufRead,
    mut output: impl Write,
    version: &str,
    mut drain: impl FnMut() -> bool,
    mut resume: impl FnMut(),
) -> io::Result<()> {
    writeln!(output, "READY {version}")?;
    output.flush()?;
    let mut checked = false;
    let mut live = false;
    loop {
        let mut command = String::new();
        if input.by_ref().take(128).read_line(&mut command)? == 0 {
            return Ok(());
        }
        let reply = match command.as_str() {
            "STOP\n" => return Ok(()),
            "PING\n" => {
                checked = true;
                "PONG"
            }
            "GO\n" if checked && !live => {
                resume();
                live = true;
                "LIVE"
            }
            "DRAIN\n" if live => {
                if drain() {
                    live = false;
                    "DRAINED"
                } else {
                    "BUSY"
                }
            }
            _ => return Err(io::ErrorKind::InvalidData.into()),
        };
        writeln!(output, "{reply}")?;
        output.flush()?;
    }
}

pub(crate) struct Worker {
    child: Child,
    replies: Receiver<String>,
}

impl Worker {
    pub fn launch(command: &mut Command) -> io::Result<Self> {
        let child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        let (tx, replies) = mpsc::sync_channel(2);
        let mut worker = Self { child, replies };
        let output = worker
            .child
            .stdout
            .take()
            .ok_or(io::ErrorKind::BrokenPipe)?;
        thread::Builder::new().spawn(move || {
            let mut reader = BufReader::new(output);
            loop {
                let mut line = String::new();
                if reader.by_ref().take(128).read_line(&mut line).is_err()
                    || !line.ends_with('\n')
                    || tx.send(line.trim_end().to_owned()).is_err()
                {
                    break;
                }
            }
        })?;
        Ok(worker)
    }

    fn read(&self, timeout: Duration) -> io::Result<String> {
        self.replies
            .recv_timeout(timeout)
            .map_err(|_| io::ErrorKind::TimedOut.into())
    }

    fn send(&mut self, message: &str) -> io::Result<()> {
        let pipe = self.child.stdin.as_mut().ok_or(io::ErrorKind::BrokenPipe)?;
        writeln!(pipe, "{message}")?;
        pipe.flush()
    }

    fn expect(&self, value: &str, timeout: Duration) -> io::Result<()> {
        if self.read(timeout)? != value {
            return Err(io::Error::other("wrong engine response or version"));
        }
        Ok(())
    }

    pub fn ready(&mut self, version: &str, timeout: Duration) -> io::Result<()> {
        self.expect(&format!("READY {version}"), timeout)?;
        self.probe()
    }

    pub fn probe(&mut self) -> io::Result<()> {
        self.send("PING")?;
        self.expect("PONG", Duration::from_secs(2))
    }

    /// Periodic check of a live engine. A till that swaps for a few seconds
    /// must not lose the ticket being printed.
    pub fn heartbeat(&mut self) -> io::Result<()> {
        self.send("PING")?;
        self.expect("PONG", Duration::from_secs(10))
    }

    pub fn drain(&mut self) -> io::Result<bool> {
        self.send("DRAIN")?;
        match self.read(Duration::from_secs(2))?.as_str() {
            "DRAINED" => Ok(true),
            "BUSY" => Ok(false),
            _ => Err(io::Error::other("unknown drain result")),
        }
    }

    pub fn resume(&mut self) -> io::Result<()> {
        self.send("GO")?;
        self.expect("LIVE", Duration::from_secs(2))?;
        self.probe()
    }

    pub fn running(&mut self) -> io::Result<bool> {
        Ok(self.child.try_wait()?.is_none())
    }

    pub fn stop(&mut self) -> io::Result<()> {
        if !self.running()? {
            return Ok(());
        }
        let _ = self.send("STOP");
        let deadline = Instant::now() + Duration::from_secs(4);
        while self.running()? {
            if Instant::now() >= deadline {
                return self.terminate();
            }
            thread::sleep(Duration::from_millis(25));
        }
        Ok(())
    }

    pub fn terminate(&mut self) -> io::Result<()> {
        if self.running()? {
            self.child.kill()?;
        }
        self.child.wait().map(|_| ())
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        let _ = self.terminate();
    }
}

#[cfg(test)]
mod control_tests {
    use super::*;

    #[test]
    fn handover_is_closed_until_a_live_controller_and_reopens_only_on_go() {
        let mut output = Vec::new();
        let mut resumes = 0;
        let mut answers = [false, true].into_iter();
        serve_control(
            &b"PING\nGO\nDRAIN\nDRAIN\nGO\nSTOP\nGO\n"[..],
            &mut output,
            "0.2.1",
            || answers.next().unwrap(),
            || resumes += 1,
        )
        .unwrap();
        assert_eq!(resumes, 2);
        assert_eq!(output, b"READY 0.2.1\nPONG\nLIVE\nBUSY\nDRAINED\nLIVE\n");
    }

    #[test]
    fn a_missing_controller_cannot_enable_work() {
        let mut output = Vec::new();
        serve_control(&b""[..], &mut output, "v", || panic!(), || panic!()).unwrap();
        assert_eq!(output, b"READY v\n");
        for request in [
            "GO\n",
            "PING\nGO",
            "PING\nDRAIN\n",
            "START\n",
            &"X".repeat(129),
        ] {
            assert!(serve_control(
                request.as_bytes(),
                Vec::new(),
                "v",
                || panic!(),
                || panic!()
            )
            .is_err());
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn version_mismatch_fails_before_permitting_work() {
        let mut worker = fixture("echo 'READY 0.2.0'; read first; exit 1");
        assert!(worker.ready("0.2.1", Duration::from_secs(2)).is_err());
        worker.stop().unwrap();
    }

    #[test]
    fn silent_trial_is_killed_and_reaped() {
        let mut worker = fixture("read first; read second");
        assert!(worker.ready("0.2.0", Duration::from_millis(100)).is_err());
        worker.terminate().unwrap();
        assert!(worker.child.try_wait().unwrap().is_some());
    }

    #[test]
    fn a_ready_worker_answers_before_starting_prints() {
        let mut worker = fixture("echo 'READY 0.2.1'; while read line; do case $line in PING) echo PONG;; GO) echo LIVE;; DRAIN) echo BUSY;; STOP) exit 0;; *) exit 1;; esac; done");
        worker.ready("0.2.1", Duration::from_secs(2)).unwrap();
        worker.resume().unwrap();
        assert!(!worker.drain().unwrap());
        worker.stop().unwrap();
        assert!(worker.child.try_wait().unwrap().unwrap().success());
    }

    #[test]
    fn a_trial_that_hangs_after_live_cannot_pass_activation() {
        let mut worker = fixture("echo 'READY 0.2.1'; read first; echo PONG; read go; echo LIVE; while read line; do :; done");
        worker.ready("0.2.1", Duration::from_secs(1)).unwrap();
        assert!(worker.resume().is_err());
        worker.terminate().unwrap();
    }

    #[test]
    fn a_slow_answer_from_a_live_engine_is_not_a_failure() {
        let mut worker = fixture("read ping; sleep 3; echo PONG; read stop");
        worker.heartbeat().unwrap();
        worker.stop().unwrap();
    }

    fn fixture(script: &str) -> Worker {
        Worker::launch(Command::new("/bin/sh").arg("-c").arg(script)).unwrap()
    }
}
