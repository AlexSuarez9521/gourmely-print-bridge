//! Only a single SCM supervisor and its single engine may remain at cutover.
// (PID, baseline executable, correct service account in session zero).
fn idle(supervisor: u32, processes: &[(u32, bool, bool)], queues: Option<bool>) -> bool {
    supervisor != 0
        && processes.len() == 2
        && processes[0].0 != processes[1].0
        && processes.contains(&(supervisor, true, true))
        && processes.iter().all(|(pid, _, owned)| *pid != 0 && *owned)
        && queues == Some(true)
}

#[cfg(all(windows, not(test)))]
pub use native::{check, resume};

#[cfg(all(windows, not(test)))]
mod native {
    use crate::{service::NAME, windows_acl, windows_runtime};
    use std::{mem::size_of, ptr, sync::mpsc, thread, time::Duration};
    use windows_sys::Win32::{
        Foundation::{GetLastError, ERROR_SERVICE_ALREADY_RUNNING},
        Security::IsValidSid,
        System::{RemoteDesktop::*, Services::*},
    };

    // Never take a service name, executable, arguments or a path from the caller.
    fn with_service(
        access: u32,
        action: impl FnOnce(SC_HANDLE, SERVICE_STATUS_PROCESS) -> bool,
    ) -> bool {
        // SAFETY: local SCM only. Both handles have a single owner and the output
        // buffer lives through the synchronous call, with its exact size and type.
        unsafe {
            let manager = OpenSCManagerW(ptr::null(), ptr::null(), SC_MANAGER_CONNECT);
            if manager.is_null() {
                return false;
            }
            let service = OpenServiceW(manager, NAME, SERVICE_QUERY_STATUS | access);
            CloseServiceHandle(manager);
            if service.is_null() {
                return false;
            }
            let mut status = SERVICE_STATUS_PROCESS::default();
            let mut needed = 0;
            let ok = QueryServiceStatusEx(
                service,
                SC_STATUS_PROCESS_INFO,
                ptr::from_mut(&mut status).cast(),
                size_of::<SERVICE_STATUS_PROCESS>() as u32,
                &mut needed,
            ) != 0
                && action(service, status);
            CloseServiceHandle(service);
            ok
        }
    }

    pub fn resume() -> bool {
        with_service(SERVICE_START, |service, status| {
            match status.dwCurrentState {
                SERVICE_RUNNING | SERVICE_START_PENDING => true,
                // SAFETY: borrowed handle for the fixed service, no service arguments.
                SERVICE_STOPPED => unsafe {
                    StartServiceW(service, 0, ptr::null()) != 0
                        || GetLastError() == ERROR_SERVICE_ALREADY_RUNNING
                },
                _ => false,
            }
        })
    }

    fn inspect() -> bool {
        let Ok(expected) = windows_acl::handoff::service_sid() else {
            return false;
        };
        let mut raw = ptr::null_mut();
        let mut count = 0;
        let mut processes = Vec::new();
        // SAFETY: WTS owns this counted array, its terminated process names and
        // SIDs until WTSFreeMemory. Only copy PIDs and classification flags out.
        unsafe {
            if WTSEnumerateProcessesW(WTS_CURRENT_SERVER_HANDLE, 0, 1, &mut raw, &mut count) == 0
                || raw.is_null()
            {
                return false;
            }
            for row in std::slice::from_raw_parts(raw, count as usize) {
                if row.pProcessName.is_null() {
                    continue;
                }
                // All bridge image names fit. Ignore longer unrelated names.
                let Some(len) = (0..20).find(|n| *row.pProcessName.add(*n) == 0) else {
                    continue;
                };
                let name =
                    String::from_utf16_lossy(std::slice::from_raw_parts(row.pProcessName, len));
                let baseline = name.eq_ignore_ascii_case("print-bridge.exe");
                if !baseline
                    && !name.eq_ignore_ascii_case("engine-a.exe")
                    && !name.eq_ignore_ascii_case("engine-b.exe")
                {
                    continue;
                }
                let owned = row.SessionId == 0
                    && !row.pUserSid.is_null()
                    && IsValidSid(row.pUserSid) != 0
                    && windows_acl::sid_text(row.pUserSid).is_ok_and(|sid| sid == expected);
                processes.push((row.ProcessId, baseline, owned));
            }
            WTSFreeMemory(raw.cast());
        }
        with_service(0, |_, status| {
            status.dwCurrentState == SERVICE_RUNNING
                && super::idle(
                    status.dwProcessId,
                    &processes,
                    windows_runtime::queues_empty()
                        .map(|empty| empty || crate::service_queues::only_abandoned()),
                )
        })
    }

    pub fn check() -> bool {
        // A stalled printer driver must not hold setup indefinitely. The MSI
        // launches a dedicated process which exits immediately on timeout.
        let (tx, rx) = mpsc::sync_channel(1);
        thread::Builder::new()
            .spawn(move || {
                let _ = tx.send(inspect());
            })
            .is_ok()
            && matches!(rx.recv_timeout(Duration::from_secs(8)), Ok(true))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refuse_viewers_unknown_owners_and_busy_or_unknown_queues() {
        let supervisor = (41, true, true);
        let worker = (42, true, true);
        let slot = (43, false, true);
        for engine in [worker, slot] {
            assert!(idle(41, &[supervisor, engine], Some(true)));
            assert!(!idle(41, &[supervisor, engine], Some(false)));
            assert!(!idle(41, &[supervisor, engine], None));
            assert!(!idle(
                41,
                &[supervisor, engine, (44, true, false)],
                Some(true)
            ));
        }
        assert!(!idle(41, &[supervisor], Some(true)));
        assert!(!idle(41, &[supervisor, (42, true, false)], Some(true)));
        assert!(!idle(41, &[supervisor, supervisor], Some(true)));
        assert!(!idle(43, &[slot, worker], Some(true)));
        assert!(!idle(99, &[supervisor, worker], Some(true)));
    }
}
