//! Printer access via the `printers` crate.
//!
//! Wraps the OS print spooler (Windows Print Spooler on Windows,
//! CUPS on macOS/Linux) so this module stays small and any future
//! macOS/Linux port works without ifdef'ing every call.
//!
//! For Windows we send the bytes with the `RAW` datatype — i.e. no
//! spooler-side translation, the bytes hit the wire exactly as we
//! emit them, which is what ESC/POS requires.

use std::{path::PathBuf, time::Duration};

use crate::error::{BridgeError, BridgeResult};
use printers::common::base::job::PrinterJobOptions;
use printers::common::base::printer::Printer;
use printers::common::converters::Converter;

/// Env var that redirects every print job to a file instead of the spooler.
///
/// This is a debug-build QA hatch: the relay has to
/// be provable end to end — pair, connect, receive, print, ack — and a CI
/// runner has no thermal printer, nor does the machine of whoever is debugging
/// a customer's ticket at two in the morning. Writing the ESC/POS bytes to a
/// file exercises the same path the spooler does, up to the spooler itself.
///
/// Compiled out of release builds. In debug builds, every redirected job logs where
/// the paper went — an install that silently swallowed tickets into a folder
/// would be indistinguishable from a printer that works.
const SINK_ENV: &str = "GOURMELYPRINT_SINK_DIR";

fn sink_dir() -> Option<PathBuf> {
    #[cfg(debug_assertions)]
    {
        std::env::var_os(SINK_ENV)
            .map(PathBuf::from)
            .filter(|p| !p.as_os_str().is_empty())
    }
    #[cfg(not(debug_assertions))]
    {
        None
    }
}

/// Returns the printable names of every printer registered on this
/// machine.
pub fn list() -> BridgeResult<Vec<String>> {
    let printers = printers::get_printers();
    Ok(printers.into_iter().map(|p| p.name).collect())
}

/// How long a ticket waits for the Windows spooler to come back. Restarting it
/// is the usual cure for a stuck printer, and the server does not send a failed
/// ticket again. The browser gives up after eight seconds and asks the cashier
/// to look at the paper, so a ticket from there must not come out later.
pub const PATIENCE_SERVER: Duration = Duration::from_secs(90);
const PATIENCE_BROWSER: Duration = Duration::from_secs(5);

// Nothing has been handed to Windows yet, so waiting cannot duplicate paper.
#[cfg(any(windows, test))]
fn wait_for_spooler(
    patience: Duration,
    mut running: impl FnMut() -> bool,
    mut pause: impl FnMut(Duration),
) {
    const STEP: Duration = Duration::from_millis(500);
    let mut waited = Duration::ZERO;
    while !running() && waited < patience {
        if waited.is_zero() {
            tracing::warn!("the Windows print spooler is stopped; the ticket waits");
        }
        pause(STEP);
        waited += STEP;
    }
}

/// Sends `bytes` to `printer_name` as a RAW print job. Returns the print
/// job id (or 0 if the underlying API doesn't expose one).
pub fn print_raw(printer_name: &str, bytes: &[u8]) -> BridgeResult<u32> {
    print_raw_patient(printer_name, bytes, PATIENCE_BROWSER)
}

pub fn print_raw_patient(
    printer_name: &str,
    bytes: &[u8],
    patience: Duration,
) -> BridgeResult<u32> {
    if let Some(dir) = sink_dir() {
        return print_to_sink(&dir, printer_name, bytes);
    }
    #[cfg(windows)]
    wait_for_spooler(
        patience,
        crate::windows_acl::spooler_running,
        std::thread::sleep,
    );
    #[cfg(not(windows))]
    let _ = patience;
    let printer = find_printer(printer_name)?;
    #[cfg(all(windows, not(debug_assertions)))]
    crate::service_queues::before_print(&printer.name);
    // RAW (no-conversion) datatype is what ESC/POS thermal printers need;
    // the spooler must pass bytes through untouched.
    let opts = PrinterJobOptions {
        name: Some("GourmelyPrint Job"),
        raw_properties: &[],
        converter: Converter::None,
    };
    printer
        .print(bytes, opts)
        .map_err(|e| BridgeError::SpoolerFailed(format!("{e:?}")))?;
    // Preserve the existing wire result; native job IDs are local to a queue.
    Ok(0)
}

fn find_printer(name: &str) -> BridgeResult<Printer> {
    printers::get_printers()
        .into_iter()
        .find(|p| p.name == name)
        .ok_or_else(|| BridgeError::PrinterNotFound(name.to_string()))
}

/// Writes the raw ESC/POS bytes to
/// `<dir>/<printer>-<timestamp>-<pid>-<seq>.escpos`.
///
/// The bytes land untouched, so the file can be piped at a real printer later
/// (`copy /b file \\host\printer`) or read with a hex viewer to check that the
/// cut command and the logo raster survived the round trip.
///
/// # Why the name carries the pid and a counter
///
/// The name used to be printer + milliseconds, and everything that counts
/// duplicates counts *files*. Two bridges printing the same job react to the
/// same socket frame and land inside the same millisecond routinely, so the
/// second write overwrote the first and **two tickets showed up as one** — the
/// duplicate would have been invisible to the very test written to catch it.
/// The pid separates two processes, the counter separates two jobs in one.
fn print_to_sink(dir: &PathBuf, printer_name: &str, bytes: &[u8]) -> BridgeResult<u32> {
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};

    static SEQ: AtomicU64 = AtomicU64::new(0);

    std::fs::create_dir_all(dir)?;
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let safe: String = printer_name
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
        .collect();
    let path = dir.join(format!(
        "{safe}-{stamp}-{}-{}.escpos",
        std::process::id(),
        SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::write(&path, bytes)?;
    tracing::warn!(
        path = %path.display(),
        printer = printer_name,
        bytes = bytes.len(),
        "{SINK_ENV} is set: the job went to a FILE, not to the printer"
    );
    Ok(0)
}

/// Canonical ESC/POS test ticket — used by both the tray menu and the
/// WS `test` op so the two flows print byte-identical pages. Kept here
/// so anything that wants "a known-good print job for QA" reaches for
/// the same template.
pub fn test_ticket_bytes() -> Vec<u8> {
    let mut b = Vec::with_capacity(128);
    // ESC @  init
    // ESC a 0x01  center
    // ESC ! 0x30  double height + width
    b.extend_from_slice(b"\x1b@\x1ba\x01\x1b!\x30");
    b.extend_from_slice("GOURMELYPRINT\n".as_bytes());
    // ESC ! 0x00  normal size
    b.extend_from_slice(b"\x1b!\x00");
    b.extend_from_slice("Test desde el bridge\n\n".as_bytes());
    // LF×4 + GS V 0x01  feed + partial cut
    b.extend_from_slice(b"\x0a\x0a\x0a\x0a\x1dV\x01");
    b
}

#[cfg(test)]
mod spooler_tests {
    use super::*;

    #[test]
    fn a_ticket_waits_for_the_spooler_and_never_for_ever() {
        let mut checks = 0;
        let mut waited = Duration::ZERO;
        wait_for_spooler(
            PATIENCE_SERVER,
            || {
                checks += 1;
                checks > 20
            },
            |step| waited += step,
        );
        assert_eq!(waited, Duration::from_secs(10));
        waited = Duration::ZERO;
        wait_for_spooler(PATIENCE_BROWSER, || false, |step| waited += step);
        assert_eq!(waited, PATIENCE_BROWSER);
        wait_for_spooler(PATIENCE_SERVER, || true, |_| panic!("no wait"));
        // The page stops listening after eight seconds.
        assert!(PATIENCE_BROWSER < Duration::from_secs(8));
    }

    /// Stops the real spooler of a disposable machine for five seconds.
    #[cfg(windows)]
    #[test]
    #[ignore = "hosted Windows only with installed M649-Access-Lab"]
    fn hosted_ticket_survives_a_spooler_restart() {
        for (name, value) in [
            ("GOURMELYPRINT_HOSTED_PRINTER_TEST", "1"),
            ("RUNNER_ENVIRONMENT", "github-hosted"),
        ] {
            assert_eq!(std::env::var(name).as_deref(), Ok(value));
        }
        let net = |verb: &str| {
            let done = std::process::Command::new("net")
                .args([verb, "spooler", "/y"])
                .status();
            assert!(done.unwrap().success(), "net {verb} spooler");
        };
        net("stop");
        assert!(!crate::windows_acl::spooler_running());
        let back = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_secs(5));
            net("start");
        });
        let started = std::time::Instant::now();
        // An unknown queue reaches the spooler and prints nothing.
        let error = print_raw_patient("M649-No-Such-Queue", b"x", PATIENCE_SERVER).unwrap_err();
        assert!(matches!(error, BridgeError::PrinterNotFound(_)));
        assert!(started.elapsed() >= Duration::from_secs(4));
        back.join().unwrap();
        assert!(list().unwrap().iter().any(|name| name == "M649-Access-Lab"));
    }
}
