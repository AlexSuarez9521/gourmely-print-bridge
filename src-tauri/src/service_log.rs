//! The service has no window and no console. Without a file nobody can tell
//! why a till stopped printing last night, short of visiting the shop.
//!
//! Two files per process, 1 MiB each, inside the station's private folder:
//! only Windows, administrators and the service itself can read them. A log
//! failure never stops a print.
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Write},
    path::PathBuf,
};

const LIMIT: u64 = 1024 * 1024;

pub(crate) struct Rotating {
    path: PathBuf,
    limit: u64,
    file: Option<(File, u64)>,
}

impl Rotating {
    fn new(path: PathBuf, limit: u64) -> Self {
        Self {
            path,
            limit,
            file: None,
        }
    }

    fn append(&mut self, line: &[u8]) -> io::Result<()> {
        if self
            .file
            .as_ref()
            .is_some_and(|(_, size)| size + line.len() as u64 > self.limit)
        {
            // Windows does not rename a file that is still open.
            self.file = None;
            let old = self.path.with_extension("old.log");
            let moved = match fs::remove_file(&old) {
                Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
                _ => fs::rename(&self.path, old),
            };
            if moved.is_err() {
                // Somebody has the old file open. Losing lines is better than
                // filling the disk of a till.
                File::create(&self.path)?;
            }
        }
        if self.file.is_none() {
            let file = OpenOptions::new()
                .create(true)
                .append(true)
                .open(&self.path)?;
            let size = file.metadata()?.len();
            self.file = Some((file, size));
        }
        if let Some((file, size)) = &mut self.file {
            file.write_all(line)?;
            *size += line.len() as u64;
        }
        Ok(())
    }
}

impl Write for Rotating {
    fn write(&mut self, line: &[u8]) -> io::Result<usize> {
        // A full disk is not a reason to report, retry or stop anything.
        let _ = self.append(line);
        Ok(line.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Fixed level: an environment variable must not turn on the frame traces,
/// which would write tickets to disk.
fn subscriber(path: PathBuf, limit: u64) -> impl tracing::Subscriber + Send + Sync {
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::new("print_bridge_lib=info"))
        .with_ansi(false)
        .with_writer(std::sync::Mutex::new(Rotating::new(path, limit)))
        .finish()
}

#[cfg(all(windows, not(debug_assertions)))]
pub(crate) fn start(name: &str) {
    let Some(dir) = crate::windows_acl::handoff::log_dir() else {
        return;
    };
    let path = dir.join(name).with_extension("log");
    if tracing::subscriber::set_global_default(subscriber(path, LIMIT)).is_err() {
        return;
    }
    std::panic::set_hook(Box::new(|panic| {
        // The location is ours. The message could quote a ticket.
        let at = panic.location().map(|l| (l.file(), l.line()));
        tracing::error!(?at, "unexpected failure");
    }));
    tracing::info!(
        version = crate::service_mode::engine_version(),
        name,
        "started"
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    fn folder() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("log-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&dir).unwrap();
        dir
    }

    #[test]
    fn the_log_keeps_the_recent_past_in_a_bounded_space() {
        let dir = folder();
        let path = dir.join("engine.log");
        fs::write(&path, "before the restart\n").unwrap();
        let mut log = Rotating::new(path.clone(), 100);
        for n in 0..50 {
            log.write_all(format!("line {n:02}\n").as_bytes()).unwrap();
        }
        let mut names: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .map(|e| {
                let e = e.unwrap();
                assert!(e.metadata().unwrap().len() <= 100);
                e.file_name().into_string().unwrap()
            })
            .collect();
        names.sort();
        assert_eq!(names, ["engine.log", "engine.old.log"]);
        assert!(fs::read_to_string(&path).unwrap().ends_with("line 49\n"));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn an_old_file_that_cannot_be_deleted_does_not_let_the_log_grow() {
        let dir = folder();
        let path = dir.join("engine.log");
        // A folder with that name cannot be removed as a file.
        fs::create_dir_all(dir.join("engine.old.log/busy")).unwrap();
        let mut log = Rotating::new(path.clone(), 100);
        for n in 0..500 {
            log.write_all(format!("line {n:03}\n").as_bytes()).unwrap();
        }
        assert!(fs::metadata(&path).unwrap().len() <= 100);
        assert!(fs::read_to_string(&path).unwrap().ends_with("line 499\n"));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_restart_adds_to_the_same_file() {
        let dir = folder();
        let path = dir.join("engine.log");
        for text in ["one\n", "two\n"] {
            Rotating::new(path.clone(), 100)
                .write_all(text.as_bytes())
                .unwrap();
        }
        assert_eq!(fs::read_to_string(&path).unwrap(), "one\ntwo\n");
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn an_unwritable_folder_never_stops_the_program() {
        let mut log = Rotating::new(folder().join("missing/engine.log"), 100);
        log.write_all(b"line\n").unwrap();
    }

    #[test]
    fn frames_are_not_written_and_events_are() {
        let dir = folder();
        let path = dir.join("engine.log");
        tracing::subscriber::with_default(subscriber(path.clone(), LIMIT), || {
            tracing::trace!(target: "print_bridge_lib::relay", "ticket text");
            tracing::debug!(target: "print_bridge_lib::relay", "ticket text");
            tracing::info!(target: "hyper", "https://example.invalid/?token=x");
            tracing::info!(target: "print_bridge_lib::relay", "relay connected");
        });
        let text = fs::read_to_string(&path).unwrap();
        assert!(text.contains("relay connected") && text.lines().count() == 1);
        assert!(!text.contains('\u{1b}'));
        fs::remove_dir_all(dir).unwrap();
    }
}
