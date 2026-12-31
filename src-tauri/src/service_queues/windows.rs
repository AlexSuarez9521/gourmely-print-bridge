//! Keep registration in the engine. Only the supervisor polls the spooler.
use super::*;
use std::{
    mem::size_of,
    ptr::{null, null_mut},
    sync::{
        atomic::{AtomicBool, Ordering},
        LazyLock, Mutex, OnceLock,
    },
};
use windows_sys::{
    core::w,
    Win32::{
        Foundation::FILETIME,
        Graphics::Printing::*,
        System::{EventLog::*, Time::SystemTimeToFileTime},
    },
};

static ENGINE: OnceLock<Option<(PathBuf, fs::File)>> = OnceLock::new();
static LOST: AtomicBool = AtomicBool::new(false);

pub(crate) fn enable() {
    ENGINE.get_or_init(|| crate::windows_acl::handoff::update_dir().ok());
}

pub(crate) fn before_print(name: &str) {
    let Some(root) = ENGINE.get() else { return }; // desktop mode
    if !root
        .as_ref()
        .is_some_and(|(dir, _)| remember(dir, name, SystemTime::now()).is_ok())
    {
        // Do not lose a ticket or let the running engine attest to a quiet
        // spooler when its routing marker could not be recorded.
        LOST.store(true, Ordering::Release);
    }
}
pub(crate) fn tracked() -> bool {
    !LOST.load(Ordering::Acquire)
}

pub(crate) fn ready() -> Option<bool> {
    static WATCH: LazyLock<Mutex<Watch>> = LazyLock::new(Mutex::default);
    let (dir, _pin) = crate::windows_acl::handoff::update_dir().ok()?;
    let jobs = read_jobs(&dir);
    WATCH
        .lock()
        .ok()?
        .ready(jobs, crate::service_poll::now(), Instant::now(), report)
}

// Level 4 reads the installed names from the registry rather than opening
// network printers. Only an exact, recent service destination gets an RPC.
fn installed_names() -> Option<Vec<String>> {
    let mut storage = vec![0usize; (1024 * 1024) / size_of::<usize>()];
    let bytes = std::mem::size_of_val(&storage[..]);
    let (mut written, mut count) = (0, 0);
    let start = storage.as_mut_ptr().cast::<u8>();
    // SAFETY: initialized aligned byte buffer outlives its records and names.
    if unsafe {
        EnumPrintersW(
            PRINTER_ENUM_LOCAL | PRINTER_ENUM_CONNECTIONS,
            null(),
            4,
            start,
            bytes as u32,
            &mut written,
            &mut count,
        )
    } == 0
    {
        return None;
    }
    queue_names(&storage, written as usize, count)
}

fn queue_names(storage: &[usize], used: usize, count: u32) -> Option<Vec<String>> {
    let start = storage.as_ptr().cast::<u8>();
    let bytes = std::mem::size_of_val(storage);
    let rows = (count as usize).checked_mul(size_of::<PRINTER_INFO_4W>())?;
    if used > bytes || rows > used {
        return None;
    }
    let mut names = Vec::new();
    for i in 0..count as usize {
        // SAFETY: each fixed-size record fits within rows. Never dereference
        // an API-returned string pointer before checking bounds and alignment.
        let p = unsafe { start.cast::<PRINTER_INFO_4W>().add(i).read().pPrinterName };
        let offset = (p as usize).checked_sub(start as usize)?;
        // A spooler can pack strings backwards from the end of the
        // supplied allocation. pcbNeeded bounds the rows, not this offset.
        if offset < rows || offset >= bytes || offset % 2 != 0 {
            return None;
        }
        // SAFETY: bounded view of the initialized trailing UTF-16 data.
        let wide = unsafe {
            std::slice::from_raw_parts(start.add(offset).cast::<u16>(), (bytes - offset) / 2)
        };
        let n = wide.iter().position(|&ch| ch == 0)?;
        if n == 0 {
            return None;
        }
        names.push(String::from_utf16(&wide[..n]).ok()?);
    }
    Some(names)
}

/// For the installer only: every queue, whoever printed on it.
pub(crate) fn only_abandoned() -> bool {
    jobs_where(|_| Some(true)).is_some_and(|jobs| abandoned(&jobs, crate::service_poll::now()))
}

fn read_jobs(root: &Path) -> Option<Vec<Job>> {
    let at = SystemTime::now();
    jobs_where(|name| recent(root, name, at))
}

fn jobs_where(wanted: impl Fn(&str) -> Option<bool>) -> Option<Vec<Job>> {
    let mut jobs = Vec::new();
    for name in installed_names()? {
        if !wanted(&name)? {
            continue;
        }
        let wide: Vec<_> = name.encode_utf16().chain([0]).collect();
        let mut printer = PRINTER_HANDLE::default();
        // SAFETY: name is NUL terminated, use default print access, no document.
        if unsafe { OpenPrinterW(wide.as_ptr(), &mut printer, null()) } == 0 {
            return None;
        }
        let result = append(printer, Sha256::digest(name.as_bytes()).into(), &mut jobs);
        // SAFETY: close exactly the handle opened above, including on errors.
        unsafe { ClosePrinter(printer) };
        result?;
    }
    Some(jobs)
}

fn append(printer: PRINTER_HANDLE, queue: [u8; 32], jobs: &mut Vec<Job>) -> Option<()> {
    const MAX: u32 = 4096;
    let mut rows = vec![JOB_INFO_1W::default(); (2 * 1024 * 1024) / size_of::<JOB_INFO_1W>()];
    let capacity = std::mem::size_of_val(&rows[..]);
    let (mut written, mut count) = (0, 0);
    // SAFETY: bounded contiguous storage for rows and trailing strings.
    // Ignore all spooler string fields, including document and user names.
    if unsafe {
        EnumJobsW(
            printer,
            0,
            MAX,
            1,
            rows.as_mut_ptr().cast(),
            capacity as u32,
            &mut written,
            &mut count,
        )
    } == 0
        || count >= MAX
        || written as usize > capacity
        || (count as usize).checked_mul(size_of::<JOB_INFO_1W>())? > written as usize
        || jobs.len() + count as usize > MAX as usize
    {
        return None;
    }
    for row in rows.get(..count as usize)? {
        let mut time = FILETIME::default();
        // SAFETY: Submitted is UTC; a missing timestamp earns no age credit.
        let submitted = if unsafe { SystemTimeToFileTime(&row.Submitted, &mut time) } != 0 {
            let ticks = (u64::from(time.dwHighDateTime) << 32) | u64::from(time.dwLowDateTime);
            (ticks / 10_000_000).saturating_sub(11_644_473_600)
        } else {
            0
        };
        jobs.push(Job {
            queue,
            id: row.JobId,
            submitted,
            pages: row.PagesPrinted,
            activity: active_phase(row.Status),
            paused: row.Status & JOB_STATUS_PAUSED != 0,
        });
    }
    Some(())
}

// Error flags can flap on a dead printer. Only an actual transition
// into a work phase (including resuming the first page) renews the hour.
fn active_phase(status: u32) -> u32 {
    let held = JOB_STATUS_PAUSED
        | JOB_STATUS_ERROR
        | JOB_STATUS_OFFLINE
        | JOB_STATUS_PAPEROUT
        | JOB_STATUS_BLOCKED_DEVQ
        | JOB_STATUS_USER_INTERVENTION;
    if status & held != 0 {
        return 0;
    }
    status
        & (JOB_STATUS_SPOOLING
            | JOB_STATUS_PRINTING
            | JOB_STATUS_RESTART
            | JOB_STATUS_RENDERING_LOCALLY)
}

#[test]
fn paused_job_resuming_is_new_activity_even_with_zero_pages_printed() {
    assert_eq!(active_phase(JOB_STATUS_PAUSED), 0);
    assert_eq!(active_phase(JOB_STATUS_PAUSED | JOB_STATUS_PRINTING), 0);
    assert_ne!(active_phase(JOB_STATUS_PRINTING), 0);
}

// Operator-visible warning with a fixed event ID and a static insertion
// string only. No registry changes or dependency on lab instrumentation.
fn report(overdue: bool) -> bool {
    let (id, text) = if overdue {
        (6521,w!("GourmelyPrint: la cola sigue pendiente. Se permite actualizar el motor sin borrar ni reenviar trabajos. Revisa el papel."))
    } else {
        (6520,w!("GourmelyPrint: actualización aplazada por trabajos en una cola de impresión utilizada recientemente."))
    };
    // SAFETY: local event log and static wide strings; the handle is ours.
    unsafe {
        let source = RegisterEventSourceW(null(), w!("GourmelyPrint"));
        if source.is_null() {
            return false;
        }
        let ok = ReportEventW(
            source,
            EVENTLOG_WARNING_TYPE,
            0,
            id,
            null_mut(),
            1,
            0,
            &text,
            null(),
        );
        DeregisterEventSource(source);
        ok != 0
    }
}

#[test]
fn printer_name_at_allocation_end_still_needs_a_terminator() {
    let mut storage = [0usize; 256];
    let end = storage
        .as_mut_ptr()
        .wrapping_add(storage.len())
        .cast::<u16>();
    let row = storage.as_mut_ptr().cast::<PRINTER_INFO_4W>();
    // SAFETY: the first record and the final two UTF-16 units are
    // disjoint and fit within this aligned, zero-filled allocation.
    unsafe {
        (*row).pPrinterName = end.sub(2);
        end.sub(2).write(b'A' as u16);
    }
    let used = size_of::<PRINTER_INFO_4W>() + 4;
    assert_eq!(queue_names(&storage, used, 1).unwrap(), ["A"]);
    // SAFETY: overwrite only the final unit, leaving no terminator.
    unsafe { end.sub(1).write(b'B' as u16) };
    assert!(queue_names(&storage, used, 1).is_none());
    assert!(queue_names(&storage, used, 2).is_none());
}

#[cfg(windows)]
#[test]
#[ignore = "hosted Windows only with installed, unmarked M649-Access-Lab"]
fn hosted_oversized_inventory_with_unmarked_printer() {
    assert_eq!(
        std::env::var("GOURMELYPRINT_HOSTED_PRINTER_TEST").as_deref(),
        Ok("1")
    );
    assert_eq!(
        std::env::var("RUNNER_ENVIRONMENT").as_deref(),
        Ok("github-hosted")
    );
    let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    fs::create_dir(&dir).unwrap();
    assert!(installed_names()
        .unwrap()
        .iter()
        .any(|name| name == "M649-Access-Lab"));
    assert!(read_jobs(&dir).unwrap().is_empty());
    fs::remove_dir(dir).unwrap();
}
