//! Windows RAW delivery. Opening a queue may be repeated; writing a ticket may not.
//! GetJob reports the monitor's view, not proof that paper came out.

use std::time::Duration;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Failure {
    Missing,
    Rejected(u32),
    Unavailable,
    Changed,
    Unconfirmed(u32),
}

// Win32 codes: stale handle, broken pipe, service timeout/stopped,
// retry requested or RPC server unavailable / call failed on restart.
// Unknown errors, access denial and unsupported RAW are terminal.
fn preparation_error(code: u32) -> Failure {
    match code {
        6 | 109 | 1053 | 1062 | 1237 | 1722 | 1726 | 1727 => Failure::Unavailable,
        _ => Failure::Rejected(code),
    }
}

fn run<T>(
    relay: bool,
    mut open: impl FnMut() -> Result<T, Failure>,
    write: impl FnOnce(&mut T) -> Result<u32, Failure>,
    mut observe: impl FnMut(&mut T, u32) -> Option<u32>,
    current: impl Fn() -> bool,
    mut wait: impl FnMut(Duration),
) -> Result<u32, Failure> {
    // Leave headroom under the local client's 8 s timeout. Windows calls
    // themselves are synchronous and may take longer than this sleep budget.
    let budget = Duration::from_secs(if relay { 60 } else { 5 });
    let deadline = std::time::Instant::now() + budget;
    let step = Duration::from_millis(250);
    let mut remaining = budget;
    let mut job = loop {
        if !current() {
            return Err(Failure::Changed);
        }
        if std::time::Instant::now() >= deadline {
            return Err(Failure::Unavailable);
        }
        match open() {
            Err(Failure::Unavailable) if remaining >= step => {
                remaining -= step;
                wait(step.min(deadline.saturating_duration_since(std::time::Instant::now())));
            }
            result => break result?,
        }
    };
    if !current() {
        return Err(Failure::Changed);
    }
    // An open call itself can block. Never start writing after abandoning
    // the preparation window, even if the handle eventually became valid.
    if std::time::Instant::now() >= deadline {
        return Err(Failure::Unavailable);
    }
    let id = write(&mut job)?;
    for attempt in 0..=20 {
        if attempt != 0 {
            wait(Duration::from_millis(100));
        }
        // PRINTED may coexist with COMPLETE or RETAINED. No other flags
        // (including DELETING, OFFLINE or an unknown flag) are safe to accept.
        const PRINTED: u32 = 0x80;
        const COMPLETE_OR_RETAINED: u32 = 0x1000 | 0x2000;
        const DELETING_OR_DELETED: u32 = 0x4 | 0x100;
        match observe(&mut job, id) {
            Some(flags) if flags & DELETING_OR_DELETED != 0 => break,
            Some(flags) if flags & !COMPLETE_OR_RETAINED == PRINTED => return Ok(id),
            _ => {}
        }
    }
    Err(Failure::Unconfirmed(id))
}

#[cfg(windows)]
pub(crate) mod windows {
    use super::{preparation_error, run, Failure};
    use std::{mem::size_of, ptr};
    use windows_sys::Win32::{
        Foundation::{GetLastError, ERROR_INSUFFICIENT_BUFFER},
        Graphics::Printing::*,
    };

    // The system writes variable-length records and their UTF-16 strings
    // into one caller-owned buffer. Keep it alive until strings are copied.
    struct Buffer(Vec<usize>);

    impl Buffer {
        fn read(mut fill: impl FnMut(*mut u8, u32, &mut u32) -> i32) -> Result<Self, Failure> {
            let mut data = Vec::<usize>::new();
            for _ in 0..3 {
                let mut needed = 0;
                let len = (data.len() * size_of::<usize>()) as u32;
                let dst = if len == 0 {
                    ptr::null_mut()
                } else {
                    data.as_mut_ptr().cast()
                };
                if fill(dst, len, &mut needed) != 0 {
                    return Ok(Self(data));
                }
                // SAFETY: called immediately after the failed spooler API.
                let code = unsafe { GetLastError() };
                if code != ERROR_INSUFFICIENT_BUFFER {
                    return Err(preparation_error(code));
                }
                if needed <= len || needed > 16 * 1024 * 1024 {
                    break;
                }
                data.resize((needed as usize).div_ceil(size_of::<usize>()), 0);
            }
            Err(Failure::Unavailable)
        }

        fn text(&self, ptr: *const u16) -> Option<String> {
            let start = (ptr as usize).checked_sub(self.0.as_ptr() as usize)?;
            let len = std::mem::size_of_val(self.0.as_slice());
            if !start.is_multiple_of(2) || start >= len {
                return None;
            }
            // SAFETY: aligned, in bounds, fully initialized; derive the slice
            // from the allocation, not a pointer supplied by a driver.
            let units = unsafe {
                std::slice::from_raw_parts(
                    self.0.as_ptr().cast::<u16>().add(start / 2),
                    (len - start) / 2,
                )
            };
            String::from_utf16(&units[..units.iter().position(|v| *v == 0)?]).ok()
        }
    }

    pub(crate) fn list() -> Result<Vec<String>, Failure> {
        let mut count = 0;
        // SAFETY: level 4 uses PRINTER_INFO_4W, including connected queues.
        // Level 4 reads the local catalog rather than querying every device.
        let buf = Buffer::read(|ptr, len, needed| unsafe {
            EnumPrintersW(
                PRINTER_ENUM_LOCAL | PRINTER_ENUM_CONNECTIONS,
                ptr::null(),
                4,
                ptr,
                len,
                needed,
                &mut count,
            )
        })?;
        if count as usize > std::mem::size_of_val(buf.0.as_slice()) / size_of::<PRINTER_INFO_4W>() {
            return Err(Failure::Unavailable);
        }
        (0..count as usize)
            .map(|i| {
                // SAFETY: count is bounded above; the zero-printer path never dereferences.
                let record = unsafe {
                    buf.0
                        .as_ptr()
                        .cast::<PRINTER_INFO_4W>()
                        .add(i)
                        .read_unaligned()
                };
                buf.text(record.pPrinterName).ok_or(Failure::Unavailable)
            })
            .collect()
    }

    struct Queue {
        handle: PRINTER_HANDLE,
        active: Option<u32>,
    }

    impl Drop for Queue {
        fn drop(&mut self) {
            // SAFETY: this handle belongs to this call alone. Abandon an
            // incomplete document, but never cancel a submitted job on doubt.
            unsafe {
                if self.active.is_some() {
                    AbortPrinter(self.handle);
                }
                ClosePrinter(self.handle);
            }
        }
    }

    fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().chain([0]).collect()
    }

    fn open(name: &str) -> Result<Queue, Failure> {
        // Never pass an arbitrary UNC path or print-server command from a
        // socket to OpenPrinterW. Only open an existing registered queue.
        if !list()?.iter().any(|installed| installed == name) {
            return Err(Failure::Missing);
        }
        let name = wide(name);
        let mut handle = PRINTER_HANDLE::default();
        // SAFETY: name is NUL-terminated, handle is a valid output slot.
        if unsafe { OpenPrinterW(name.as_ptr(), &mut handle, ptr::null()) } == 0 {
            return Err(preparation_error(unsafe { GetLastError() }));
        }
        Ok(Queue {
            handle,
            active: None,
        })
    }

    fn prepare(name: &str, document: &str) -> Result<Queue, Failure> {
        let mut queue = open(name)?;
        let mut title = wide(document);
        let mut raw = wide("RAW");
        let info = DOC_INFO_1W {
            pDocName: title.as_mut_ptr(),
            pDatatype: raw.as_mut_ptr(),
            pOutputFile: ptr::null_mut(),
        };
        // SAFETY: the queue lives throughout and both strings are NUL-terminated.
        unsafe {
            let id = StartDocPrinterW(queue.handle, 1, &info);
            if id == 0 {
                return Err(preparation_error(GetLastError()));
            }
            queue.active = Some(id);
            if StartPagePrinter(queue.handle) == 0 {
                return Err(preparation_error(GetLastError()));
            }
        }
        Ok(queue)
    }

    fn send(queue: &mut Queue, bytes: &[u8]) -> Result<u32, Failure> {
        let id = queue.active.ok_or(Failure::Unavailable)?;
        let len = u32::try_from(bytes.len()).map_err(|_| Failure::Unavailable)?;
        let mut written = 0;
        // SAFETY: the input is valid for exactly len bytes. Even a failed
        // WritePrinter may already have sent data: never repeat this call.
        unsafe {
            if WritePrinter(queue.handle, bytes.as_ptr().cast(), len, &mut written) == 0
                || written != len
                || EndPagePrinter(queue.handle) == 0
                || EndDocPrinter(queue.handle) == 0
            {
                return Err(Failure::Unconfirmed(id));
            }
        }
        queue.active = None;
        Ok(id)
    }

    fn status(queue: &Queue, document: &str, id: u32) -> Option<u32> {
        // SAFETY: level 1 writes JOB_INFO_1W into the supplied byte range.
        let buf = Buffer::read(|ptr, len, needed| unsafe {
            GetJobW(queue.handle, id, 1, ptr, len, needed)
        })
        .ok()?;
        if std::mem::size_of_val(buf.0.as_slice()) < size_of::<JOB_INFO_1W>() {
            return None;
        }
        // SAFETY: at least one fully initialized record, checked above.
        let job = unsafe { buf.0.as_ptr().cast::<JOB_INFO_1W>().read_unaligned() };
        // pStatus takes precedence over Status. Driver-localized free text
        // is not a machine-readable acknowledgement. IDs alone can be reused.
        if !job.pStatus.is_null() || job.JobId != id || buf.text(job.pDocument)? != document {
            return None;
        }
        Some(job.Status)
    }

    pub(crate) fn print(
        name: &str,
        bytes: &[u8],
        current: impl Fn() -> bool,
        relay: bool,
    ) -> Result<u32, Failure> {
        let document = format!("GourmelyPrint {}", uuid::Uuid::new_v4());
        // A restart can invalidate the original handle. Reopen for
        // observation only; the document tag protects against ID reuse.
        let mut refreshed = false;
        run(
            relay,
            || prepare(name, &document),
            |queue| send(queue, bytes),
            |queue, id| {
                let result = status(queue, &document, id);
                if result.is_none() && !refreshed {
                    if let Ok(next) = open(name) {
                        *queue = next;
                        refreshed = true;
                    }
                }
                result
            },
            &current,
            std::thread::sleep,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn permanent_queue_errors_do_not_starve_the_next_printer() {
        for code in [5, 1804, 99999] {
            let mut waits = 0;
            let result = run(
                true,
                || Err::<(), _>(preparation_error(code)),
                |_| panic!("rejected"),
                |_, _| None,
                || true,
                |_| waits += 1,
            );
            assert_eq!((result, waits), (Err(Failure::Rejected(code)), 0));
        }
        for code in [6, 1062, 1722, 1726] {
            assert_eq!(preparation_error(code), Failure::Unavailable);
        }
    }

    #[test]
    fn restart_beyond_original_wait_budgets_submits_once() {
        for (relay, ready_ms) in [(false, 4250u128), (true, 30250)] {
            let elapsed = std::cell::Cell::new(0u128);
            let mut writes = 0;
            let result = run(
                relay,
                || {
                    if elapsed.get() >= ready_ms {
                        Ok(())
                    } else {
                        Err(Failure::Unavailable)
                    }
                },
                |_| {
                    writes += 1;
                    Ok(11)
                },
                |_, _| Some(0x80),
                || true,
                |d| elapsed.set(elapsed.get() + d.as_millis()),
            );
            assert_eq!((result, writes), (Ok(11), 1));
        }
    }

    #[test]
    fn only_positive_windows_evidence_acknowledges_a_job() {
        for flags in [
            0,
            8,
            16,
            0x1000,
            0x2000,
            0x80 | 4,
            0x80 | 0x100,
            0x80 | 2,
            0x80 | 1,
            0x80 | 0x20,
            0x80 | 0x40,
            0x80 | 0x800,
            0x80 | 0x400,
            u32::MAX,
        ] {
            let result = run(
                false,
                || Ok(()),
                |_| Ok(73),
                |_, _| Some(flags),
                || true,
                |_| {},
            );
            assert_eq!(result, Err(Failure::Unconfirmed(73)), "flags {flags:#x}");
        }
        for flags in [0x80, 0x2080, 0x1080] {
            let result = run(
                false,
                || Ok(()),
                |_| Ok(73),
                |_, _| Some(flags),
                || true,
                |_| {},
            );
            assert_eq!(result, Ok(73));
        }
    }

    #[test]
    fn restart_before_submission_keeps_the_waiting_jobs_in_order() {
        let mut opens = 0;
        let mut writes = vec![];
        for id in [73, 74] {
            let result = run(
                true,
                || {
                    opens += 1;
                    if opens < 21 {
                        Err(Failure::Unavailable)
                    } else {
                        Ok(())
                    }
                },
                |_| {
                    writes.push(id);
                    Ok(id)
                },
                |_, _| Some(0x80),
                || true,
                |_| {},
            );
            assert_eq!(result, Ok(id));
        }
        assert_eq!(writes, [73, 74]);
    }

    #[test]
    fn lost_result_only_repeats_observation_not_submission() {
        for terminal in [None, Some(0x80)] {
            let mut writes = 0;
            let mut states = [Some(8), None, Some(16), terminal].into_iter();
            let result = run(
                false,
                || Ok(()),
                |_| {
                    writes += 1;
                    Ok(73)
                },
                |_, id| {
                    assert_eq!(id, 73);
                    states.next().flatten()
                },
                || true,
                |_| {},
            );
            assert_eq!(writes, 1);
            assert_eq!(result, terminal.map(|_| 73).ok_or(Failure::Unconfirmed(73)));
        }
    }

    #[test]
    fn partial_write_is_final_even_if_the_service_returns() {
        let mut writes = 0;
        let result = run(
            false,
            || Ok(()),
            |_| {
                writes += 1;
                Err(Failure::Unconfirmed(73))
            },
            |_, _| panic!("partial write cannot be confirmed"),
            || true,
            |_| {},
        );
        assert_eq!(result, Err(Failure::Unconfirmed(73)));
        assert_eq!(writes, 1);
    }

    #[test]
    fn unpair_during_recovery_fences_the_old_station() {
        let paired = std::cell::Cell::new(true);
        let result = run(
            false,
            || Err::<(), _>(Failure::Unavailable),
            |_| panic!("unpaired ticket"),
            |_, _| unreachable!(),
            || paired.get(),
            |_| paired.set(false),
        );
        assert_eq!(result, Err(Failure::Changed));
    }

    #[test]
    fn missing_queue_and_unavailable_service_never_write() {
        for reason in [Failure::Missing, Failure::Unavailable] {
            let result = run(
                false,
                || Err::<(), _>(reason),
                |_| panic!("no handle"),
                |_, _| unreachable!(),
                || true,
                |_| {},
            );
            assert_eq!(result, Err(reason));
        }
    }

    #[test]
    fn canceled_job_cannot_be_resurrected_by_a_late_status() {
        let mut states = [0x100, 0x80].into_iter();
        let result = run(
            false,
            || Ok(()),
            |_| Ok(73),
            |_, _| states.next(),
            || true,
            |_| {},
        );
        assert_eq!(result, Err(Failure::Unconfirmed(73)));
    }
}
