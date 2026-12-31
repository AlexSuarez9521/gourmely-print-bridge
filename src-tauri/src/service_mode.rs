//! Process policy, independent of Windows and the desktop runtime.
use std::{ffi::OsString, io};

#[cfg(any(test, all(windows, not(debug_assertions))))]
#[path = "upgrade_guard.rs"]
pub mod upgrade_guard;

pub fn engine_version() -> &'static str {
    #[cfg(feature = "service-lab")]
    if let Some(value) = option_env!("GOURMELY_LAB_ENGINE_VERSION") {
        return value;
    }
    env!("CARGO_PKG_VERSION")
}

#[derive(Debug, PartialEq, Eq)]
pub enum Mode {
    Exit,
    Desktop,
    Startup,
    Viewer,
    Connect,
    Service,
    Engine,
}

pub fn dispatch(
    args: &[OsString],
    maintenance: Result<bool, String>,
    windows_release: bool,
) -> Result<Mode, String> {
    if maintenance? {
        return Ok(Mode::Exit);
    }
    if args.iter().any(|a| a == "--engine") {
        return if windows_release && args.len() == 1 {
            Ok(Mode::Engine)
        } else {
            Err("Expected --engine alone on a Windows release build".into())
        };
    }
    if args.iter().any(|a| a == "--service") {
        return if windows_release && args.len() == 1 {
            Ok(Mode::Service)
        } else {
            Err("Expected --service alone on a Windows release build".into())
        };
    }
    Ok(if windows_release {
        // 0.1.9 leaves a logon entry without arguments. Only the Start menu
        // shortcuts ask for a window.
        match args {
            [only] if only == "--status" => Mode::Viewer,
            [only] if only == "--connect" => Mode::Connect,
            _ => Mode::Startup,
        }
    } else {
        Mode::Desktop
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ServiceState {
    Running,
    Down,
    Missing,
}

/// Whether a logon start must tell the cashier that nothing will print.
/// Windows may sign in first, so allow the service one minute to start.
pub fn startup_needs_notice(
    mut state: impl FnMut() -> ServiceState,
    mut wait: impl FnMut(),
) -> bool {
    for _ in 0..60 {
        if state() != ServiceState::Down {
            return false;
        }
        wait();
    }
    state() == ServiceState::Down
}

#[derive(Debug, PartialEq, Eq)]
pub enum Phase {
    Starting,
    Running,
    Stopping,
}

// The SCM callback reports STOPPED exactly once, after this frame (including
// the engine) is gone. A reporting failure must also tear the engine down.
pub fn supervise<T>(
    mut report: impl FnMut(Phase) -> io::Result<()>,
    start: impl FnOnce() -> io::Result<T>,
    wait: impl FnOnce(),
) -> io::Result<()> {
    report(Phase::Starting)?;
    let _engine = start()?;
    report(Phase::Running)?;
    wait();
    report(Phase::Stopping)
}
