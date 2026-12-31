//! Windows own-process service. Only the SCM callback starts the engine.
use crate::{
    config::{validated_server_url, SettingsStore},
    maintenance,
    relay::{self, RelayState},
    service_mode, service_process, service_supervisor, windows_runtime,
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
            dwWaitHint: if pending { 60000 } else { 0 },
            ..Default::default()
        };
        // SAFETY: valid until the single terminal report below.
        if unsafe { SetServiceStatus(handle, &status) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    };
    let outcome = std::panic::catch_unwind(|| {
        report(SERVICE_START_PENDING, 0)?;
        windows_runtime::require_service_user()?;
        windows_runtime::own_tree()?;
        crate::service_log::start("supervisor");
        service_supervisor::run(
            service_supervisor::Platform {
                station: crate::windows_acl::handoff::station_for_update,
                clocks: windows_runtime::clocks,
                queues: crate::service_queues::ready,
                directory: crate::windows_acl::handoff::update_dir,
            },
            || report(SERVICE_RUNNING, 0),
            || STOP.load(Ordering::Acquire),
            || report(SERVICE_STOP_PENDING, 0),
        )
    });
    if let Ok(Err(error)) = &outcome {
        tracing::error!(%error, "service stopped; Windows will start it again");
    }
    let code = match outcome {
        Ok(Ok(())) => 0,
        Ok(Err(e)) => e
            .raw_os_error()
            .map(|n| n as u32)
            .unwrap_or(ERROR_GEN_FAILURE),
        Err(_) => ERROR_GEN_FAILURE,
    };
    if code != 0 {
        // Windows only restarts a service that disappears. One that reports
        // STOPPED, even with an error, stays down until somebody notices.
        std::process::exit(code as i32);
    }
    CLEAN_EXIT.store(true, Ordering::Release);
    let _ = report(SERVICE_STOPPED, code);
}

/// The service account is required even when this command is invoked directly.
/// Hold the ledger and runtime for the entire lifetime of the inherited pipes.
pub fn engine() -> io::Result<()> {
    windows_runtime::require_service_user()?;
    crate::service_log::start("engine");
    maintenance::hold_at_boot();
    crate::service_queues::enable();
    #[cfg(feature = "service-lab")]
    if option_env!("GOURMELY_LAB_FAIL").is_some() {
        thread::sleep(Duration::from_secs(30));
        return Err(io::ErrorKind::TimedOut.into());
    }
    let _runtime = start()
        .inspect_err(|error| tracing::error!(%error, "the print engine cannot open the station"))?;
    service_process::serve_control(
        io::stdin().lock(),
        io::stdout().lock(),
        service_mode::engine_version(),
        maintenance::drain,
        maintenance::resume,
    )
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
    let deadline = Instant::now() + Duration::from_secs(25);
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
    runtime.spawn(crate::service_connect::listen(
        settings.clone(),
        relay.clone(),
    ));
    runtime.spawn(crate::serve_wss(settings, relay, true));
    Ok(runtime)
}
