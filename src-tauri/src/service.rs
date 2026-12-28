//! Windows own-process service. Only the SCM callback starts the engine.
use crate::{
    config::{validated_server_url, SettingsStore},
    relay::{self, RelayState},
    service_mode::{supervise, Phase},
};
use std::{
    ffi::c_void,
    io, ptr,
    sync::atomic::{AtomicBool, Ordering},
    thread,
    time::{Duration, Instant},
};
use windows_sys::{
    core::{w, PCWSTR},
    Win32::{
        Foundation::{
            ERROR_CALL_NOT_IMPLEMENTED, ERROR_GEN_FAILURE, ERROR_INVALID_DATA,
            ERROR_SHARING_VIOLATION,
        },
        System::Services::*,
    },
};

pub(crate) const NAME: PCWSTR = w!("GourmelyPrint");
static STOP: AtomicBool = AtomicBool::new(false);
static CLEAN_EXIT: AtomicBool = AtomicBool::new(false);

pub fn dispatch() -> io::Result<()> {
    let table = [
        SERVICE_TABLE_ENTRYW {
            lpServiceName: NAME.cast_mut(),
            lpServiceProc: Some(service_main),
        },
        SERVICE_TABLE_ENTRYW::default(),
    ];
    // SAFETY: synchronous call, null-terminated table and static wide name.
    if unsafe { StartServiceCtrlDispatcherW(table.as_ptr()) } == 0 {
        return Err(io::Error::last_os_error());
    }
    if !CLEAN_EXIT.load(Ordering::Acquire) {
        return Err(io::Error::other("Service failed"));
    }
    Ok(())
}

unsafe extern "system" fn control(code: u32, _: u32, _: *mut c_void, _: *mut c_void) -> u32 {
    match code {
        SERVICE_CONTROL_STOP | SERVICE_CONTROL_SHUTDOWN => STOP.store(true, Ordering::Release),
        SERVICE_CONTROL_INTERROGATE => {}
        _ => return ERROR_CALL_NOT_IMPLEMENTED,
    }
    0
}

unsafe extern "system" fn service_main(_: u32, _: *mut *mut u16) {
    // The callback only signals; this thread owns the status handle.
    let handle = unsafe { RegisterServiceCtrlHandlerExW(NAME, Some(control), ptr::null()) };
    if handle.is_null() {
        return;
    }
    let report = |state, code| {
        let pending = matches!(state, SERVICE_START_PENDING | SERVICE_STOP_PENDING);
        let status = SERVICE_STATUS {
            dwServiceType: SERVICE_WIN32_OWN_PROCESS,
            dwCurrentState: state,
            dwControlsAccepted: if state == SERVICE_RUNNING {
                SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN
            } else {
                0
            },
            dwWin32ExitCode: code,
            dwCheckPoint: u32::from(pending),
            dwWaitHint: if pending { 20000 } else { 0 },
            ..Default::default()
        };
        // SAFETY: valid until the single terminal report below.
        if unsafe { SetServiceStatus(handle, &status) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    };
    let outcome = std::panic::catch_unwind(|| {
        supervise(
            |phase| {
                report(
                    match phase {
                        Phase::Starting => SERVICE_START_PENDING,
                        Phase::Running => SERVICE_RUNNING,
                        Phase::Stopping => SERVICE_STOP_PENDING,
                    },
                    0,
                )
            },
            start,
            || {
                while !STOP.load(Ordering::Acquire) {
                    thread::sleep(Duration::from_millis(100));
                }
            },
        )
    });
    let code = match outcome {
        Ok(Ok(())) => 0,
        Ok(Err(e)) => e
            .raw_os_error()
            .map(|n| n as u32)
            .unwrap_or(ERROR_GEN_FAILURE),
        Err(_) => ERROR_GEN_FAILURE,
    };
    CLEAN_EXIT.store(code == 0, Ordering::Release);
    let _ = report(SERVICE_STOPPED, code);
}

fn start() -> io::Result<tokio::runtime::Runtime> {
    let settings = SettingsStore::load_for_service()?;
    let snapshot = settings.snapshot();
    if snapshot.is_paired() && validated_server_url(&snapshot.server_url()).is_err() {
        return Err(io::Error::from_raw_os_error(ERROR_INVALID_DATA as i32));
    }
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    let runtime = tokio::runtime::Runtime::new()?;
    let relay = relay::spawn_on(runtime.handle(), settings.clone());
    // Do not start a local print listener or report RUNNING until this
    // process owns the same durable lock as the previous desktop release.
    let deadline = Instant::now() + Duration::from_secs(10);
    while !relay.ledger_ready() {
        match relay.status().state {
            RelayState::Standby => {
                return Err(io::Error::from_raw_os_error(ERROR_SHARING_VIOLATION as i32))
            }
            RelayState::LedgerUnavailable => {
                return Err(io::Error::from_raw_os_error(ERROR_INVALID_DATA as i32))
            }
            _ if Instant::now() >= deadline => return Err(io::ErrorKind::TimedOut.into()),
            _ => thread::sleep(Duration::from_millis(25)),
        }
    }
    runtime.spawn(crate::serve_wss(settings, relay, true));
    Ok(runtime)
}
