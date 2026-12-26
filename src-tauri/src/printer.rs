//! RAW printing via Winspool on Windows and the printers crate on Unix.
//! Both paths keep the debug-only file sink and the existing wire contract.

use std::path::PathBuf;

use crate::error::{BridgeError, BridgeResult};
#[cfg(not(windows))]
use printers::common::base::job::PrinterJobOptions;
#[cfg(not(windows))]
use printers::common::base::printer::Printer;
#[cfg(not(windows))]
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
#[cfg(windows)]
pub fn list() -> BridgeResult<Vec<String>> {
    crate::spooler::windows::list().map_err(|_| {
        BridgeError::SpoolerFailed(
            "Windows no pudo consultar las impresoras. Revisa el servicio de impresión.".into(),
        )
    })
}

#[cfg(not(windows))]
pub fn list() -> BridgeResult<Vec<String>> {
    let printers = printers::get_printers();
    Ok(printers.into_iter().map(|p| p.name).collect())
}

/// Sends `bytes` to `printer_name` as a RAW print job. Returns the print
/// job id (or 0 if the underlying API doesn't expose one).
pub fn print_raw(printer_name: &str, bytes: &[u8]) -> BridgeResult<u32> {
    print_if_current(printer_name, bytes, || true, false)
}

/// The relay must recheck the pairing when a queue becomes available again.
pub(crate) fn print_if_current(
    printer_name: &str,
    bytes: &[u8],
    current: impl Fn() -> bool,
    relay: bool,
) -> BridgeResult<u32> {
    if !current() {
        return Err(BridgeError::SpoolerFailed(
            "La estación cambió antes del envío.".into(),
        ));
    }
    if let Some(dir) = sink_dir() {
        return print_to_sink(&dir, printer_name, bytes);
    }
    #[cfg(windows)]
    {
        use crate::spooler::{windows, Failure};
        windows::print(printer_name, bytes, current, relay).map_err(|failure| match failure {
            Failure::Missing => BridgeError::PrinterNotFound(printer_name.to_owned()),
            Failure::Changed => BridgeError::SpoolerFailed("La estación cambió antes del envío.".into()),
            Failure::Rejected(code) => BridgeError::SpoolerFailed(format!(
                "Windows rechazó el trabajo ({code}). Revisa los permisos y el soporte RAW de la impresora."
            )),
            Failure::Unavailable => BridgeError::NotSubmitted,
            Failure::Unconfirmed(id) => BridgeError::SpoolerFailed(format!(
                "Windows no confirmó la impresión del trabajo {id}. Revisa el papel y la cola antes de volver a imprimir. No se reenvió."
            )),
        })
    }
    #[cfg(not(windows))]
    {
        let _ = relay;
        print_native(printer_name, bytes)
    }
}

#[cfg(not(windows))]
fn print_native(printer_name: &str, bytes: &[u8]) -> BridgeResult<u32> {
    let printer = find_printer(printer_name)?;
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
    // Preserve the existing non-Windows response.
    Ok(0)
}

#[cfg(not(windows))]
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
