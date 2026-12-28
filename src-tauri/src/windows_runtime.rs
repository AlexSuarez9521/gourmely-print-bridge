//! Privilege checks and OS snapshots for the service supervisor.
use std::{io, mem::size_of};

#[cfg(windows)]
pub(crate) use platform::{clocks, own_tree, queues_empty, require_service_user};

// Windows may preserve kernel uptime across a hybrid shutdown. Read the
// last sleep and wake against the same 100 ns interrupt clock, never UTC.
#[cfg(all(windows, not(debug_assertions), not(feature = "service-lab")))]
pub(crate) fn sleep_wake_ages() -> Option<(u64, u64)> {
    use windows_sys::Win32::System::{
        Power::{CallNtPowerInformation, LastSleepTime, LastWakeTime},
        WindowsProgramming::QueryInterruptTime,
    };
    let read = |level| {
        let mut ticks = 0u64;
        // SAFETY: both query levels take no input and return one ULONGLONG.
        let status = unsafe {
            CallNtPowerInformation(
                level,
                std::ptr::null(),
                0,
                std::ptr::from_mut(&mut ticks).cast(),
                size_of::<u64>() as u32,
            )
        };
        (status == 0 && ticks != 0).then_some(ticks)
    };
    let sleep = read(LastSleepTime)?;
    let wake = read(LastWakeTime)?;
    let mut current = 0u64;
    // SAFETY: QueryInterruptTime writes a single ULONGLONG.
    unsafe { QueryInterruptTime(&mut current) };
    Some((
        current.checked_sub(sleep)? / 10_000_000,
        current.checked_sub(wake)? / 10_000_000,
    ))
}

fn check_account(session: u32, actual: &str, expected: &str) -> io::Result<()> {
    if session != 0 || !expected.starts_with("S-1-5-80-") || actual != expected {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "expected the GourmelyPrint virtual service account in session zero",
        ));
    }
    Ok(())
}

// EnumPrintersW packs fixed-size records first, then variable-length data.
// Only the reported records count; allocation padding is not an idle queue.
fn snapshot<T>(
    rows: &[T],
    count: u32,
    written: u32,
    capacity: u32,
    idle: impl Fn(&T) -> Option<bool>,
) -> Option<bool> {
    let count = count as usize;
    if count == 0 || written > capacity || count.checked_mul(size_of::<T>())? > written as usize {
        return None;
    }
    let mut empty = true;
    for row in rows.get(..count)? {
        empty &= idle(row)?;
    }
    Some(empty)
}

fn clock_values(hour: u16, minute: u16, ticks: u64) -> (u16, u64) {
    let local_minute = if hour < 24 && minute < 60 {
        hour * 60 + minute
    } else {
        u16::MAX
    };
    (local_minute, ticks / 1000)
}

#[cfg(windows)]
mod platform {
    use super::{check_account, clock_values, snapshot};
    use crate::windows_acl::{handoff::service_sid, sid_text};
    use std::{
        io,
        mem::size_of,
        os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
        ptr::{self, null, null_mut},
        sync::Mutex,
    };
    use windows_sys::Win32::{
        Foundation::{GetLastError, ERROR_INSUFFICIENT_BUFFER, SYSTEMTIME},
        Graphics::Printing::{
            EnumPrintersW, PRINTER_ENUM_CONNECTIONS, PRINTER_ENUM_LOCAL, PRINTER_INFO_2W,
            PRINTER_STATUS_BUSY, PRINTER_STATUS_IO_ACTIVE, PRINTER_STATUS_NOT_AVAILABLE,
            PRINTER_STATUS_PRINTING, PRINTER_STATUS_PROCESSING, PRINTER_STATUS_SERVER_UNKNOWN,
        },
        Security::{
            GetTokenInformation, IsValidSid, TokenSessionId, TokenUser, SECURITY_MAX_SID_SIZE,
            TOKEN_QUERY, TOKEN_USER,
        },
        System::{
            JobObjects::{
                AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
                SetInformationJobObject, JOBOBJECT_BASIC_LIMIT_INFORMATION,
                JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
            },
            SystemInformation::{GetLocalTime, GetTickCount64},
            Threading::{GetCurrentProcess, OpenProcessToken},
        },
    };

    /// Call before any child can start. The process retains the only handle;
    /// children inherit membership at CreateProcess time, never the handle.
    pub(crate) fn own_tree() -> io::Result<()> {
        static TREE: Mutex<Option<OwnedHandle>> = Mutex::new(None);
        let mut owner = TREE
            .lock()
            .map_err(|_| io::Error::other("service job lock failed"))?;
        if owner.is_some() {
            return Ok(());
        }
        // SAFETY: null attributes make the handle non-inheritable; null name
        // creates a new anonymous job instead of opening an existing object.
        let raw = unsafe { CreateJobObjectW(null(), null()) };
        if raw.is_null() {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: this is the unique owned handle; every error below drops it.
        let job = unsafe { OwnedHandle::from_raw_handle(raw) };
        let limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
            BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION {
                LimitFlags: JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
                ..Default::default()
            },
            ..Default::default()
        };
        // SAFETY: the information class matches the live, aligned input.
        // Neither breakaway flag is set. The current process pseudo-handle is borrowed.
        unsafe {
            if SetInformationJobObject(
                job.as_raw_handle(),
                JobObjectExtendedLimitInformation,
                ptr::from_ref(&limits).cast(),
                size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            ) == 0
                || AssignProcessToJobObject(job.as_raw_handle(), GetCurrentProcess()) == 0
            {
                return Err(io::Error::last_os_error());
            }
        }
        *owner = Some(job);
        Ok(())
    }

    #[repr(C)]
    struct UserBuffer {
        info: TOKEN_USER,
        sid: [u8; SECURITY_MAX_SID_SIZE as usize],
    }

    pub(crate) fn require_service_user() -> io::Result<()> {
        let mut raw = null_mut();
        // SAFETY: only query the process's primary token, not thread impersonation
        // or membership in a group that happens to contain the service SID.
        if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut raw) } == 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: OpenProcessToken succeeded and gave us a new token handle.
        let token = unsafe { OwnedHandle::from_raw_handle(raw) };
        let mut session = u32::MAX;
        let mut user = UserBuffer {
            info: TOKEN_USER::default(),
            sid: [0; SECURITY_MAX_SID_SIZE as usize],
        };
        let mut written = 0;
        // SAFETY: both output buffers have the layout required by their
        // information classes. The SID stays in user until conversion finishes.
        unsafe {
            if GetTokenInformation(
                token.as_raw_handle(),
                TokenSessionId,
                ptr::from_mut(&mut session).cast(),
                size_of::<u32>() as u32,
                &mut written,
            ) == 0
            {
                return Err(io::Error::last_os_error());
            }
            if written as usize != size_of::<u32>() {
                return Err(io::ErrorKind::InvalidData.into());
            }
            if GetTokenInformation(
                token.as_raw_handle(),
                TokenUser,
                ptr::from_mut(&mut user).cast(),
                size_of::<UserBuffer>() as u32,
                &mut written,
            ) == 0
            {
                return Err(io::Error::last_os_error());
            }
            if !(size_of::<TOKEN_USER>()..=size_of::<UserBuffer>()).contains(&(written as usize))
                || user.info.User.Sid.is_null()
                || IsValidSid(user.info.User.Sid) == 0
            {
                return Err(io::ErrorKind::InvalidData.into());
            }
        }
        check_account(session, &sid_text(user.info.User.Sid)?, &service_sid()?)
    }

    /// Synchronous spooler RPC. Run only on the isolated update poller.
    pub(crate) fn queues_empty() -> Option<bool> {
        const FLAGS: u32 = PRINTER_ENUM_LOCAL | PRINTER_ENUM_CONNECTIONS;
        const UNKNOWN: u32 = PRINTER_STATUS_NOT_AVAILABLE | PRINTER_STATUS_SERVER_UNKNOWN;
        const ACTIVE: u32 = PRINTER_STATUS_PRINTING
            | PRINTER_STATUS_PROCESSING
            | PRINTER_STATUS_BUSY
            | PRINTER_STATUS_IO_ACTIVE;
        let mut needed = 0;
        let mut count = 0;
        // SAFETY: null name requests installed queues and connections, and
        // the initial zero-size buffer only queries the required allocation.
        unsafe {
            if EnumPrintersW(FLAGS, null(), 2, null_mut(), 0, &mut needed, &mut count) != 0
                || GetLastError() != ERROR_INSUFFICIENT_BUFFER
            {
                return None;
            }
        }
        if !(1..=16 * 1024 * 1024).contains(&needed) {
            return None;
        }
        let slots = (needed as usize).div_ceil(size_of::<PRINTER_INFO_2W>());
        let mut rows = Vec::new();
        rows.try_reserve_exact(slots).ok()?;
        rows.resize(slots, PRINTER_INFO_2W::default());
        let mut written = 0;
        // SAFETY: aligned storage covers at least 'needed' bytes. The API can
        // write trailing strings there; no returned pointers are dereferenced.
        if unsafe {
            EnumPrintersW(
                FLAGS,
                null(),
                2,
                rows.as_mut_ptr().cast(),
                needed,
                &mut written,
                &mut count,
            )
        } == 0
        {
            return None;
        }
        snapshot(&rows, count, written, needed, |row| {
            if row.pPrinterName.is_null() || row.Status & UNKNOWN != 0 {
                return None;
            }
            Some(row.cJobs == 0 && row.Status & ACTIVE == 0)
        })
    }

    pub(crate) fn clocks() -> (u16, u16, u64) {
        let mut local = SYSTEMTIME::default();
        // SAFETY: GetLocalTime writes a full SYSTEMTIME; GetTickCount64
        // returns milliseconds since OS boot, independent of service restarts.
        let ticks = unsafe {
            GetLocalTime(&mut local);
            GetTickCount64()
        };
        let now = clock_values(local.wHour, local.wMinute, ticks);
        if cfg!(feature = "service-lab") {
            (4 * 60, 0, now.1)
        } else {
            (now.0, local.wSecond, now.1)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_zero_and_exact_virtual_token_user_are_both_required() {
        const SERVICE: &str = "S-1-5-80-123-45-6-789-10";
        assert!(check_account(0, SERVICE, SERVICE).is_ok());
        for (session, actual, expected) in [
            (1, SERVICE, SERVICE),
            (u32::MAX, SERVICE, SERVICE),
            (0, "S-1-5-18", SERVICE),
            (0, "S-1-5-80-123-45-6-789-101", SERVICE),
            (0, "S-1-5-18", "S-1-5-18"),
            (0, "", ""),
        ] {
            assert_eq!(
                check_account(session, actual, expected).unwrap_err().kind(),
                std::io::ErrorKind::PermissionDenied
            );
        }
    }

    #[test]
    fn only_a_complete_nonempty_snapshot_can_report_idle() {
        let read = |rows: &[u32], count, written, capacity| {
            snapshot(rows, count, written, capacity, |&n| {
                (n != u32::MAX).then_some(n == 0)
            })
        };
        assert_eq!(read(&[0, 0], 2, 8, 8), Some(true));
        assert_eq!(read(&[0, 1], 2, 8, 8), Some(false));
        assert_eq!(read(&[1, 0], 2, 8, 8), Some(false));
        assert_eq!(read(&[], 0, 0, 0), None);
        assert_eq!(read(&[0, 0], 2, 7, 8), None);
        assert_eq!(read(&[0, 0], 2, 9, 8), None);
        assert_eq!(read(&[0, 0], u32::MAX, 8, 8), None);
        assert_eq!(read(&[0, u32::MAX], 2, 8, 8), None);
        assert_eq!(read(&[1, u32::MAX], 2, 8, 8), None);
    }

    #[test]
    fn local_minute_and_whole_uptime_seconds_do_not_round_up() {
        assert_eq!(clock_values(0, 0, 999), (0, 0));
        assert_eq!(clock_values(3, 0, 599_999), (180, 599));
        assert_eq!(clock_values(11, 59, 600_000), (719, 600));
        assert_eq!(clock_values(12, 0, 600_999), (720, 600));
        assert_eq!(clock_values(23, 59, 5_000_000_000), (1439, 5_000_000));
        assert!(clock_values(24, 0, 0).0 >= 1440);
        assert!(clock_values(2, 60, 0).0 >= 1440);
    }
}
