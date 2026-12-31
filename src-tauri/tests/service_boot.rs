//! Portable process policy. No SCM, device, network or real configuration.
#[path = "../src/service_mode.rs"]
mod service_mode;
use service_mode::{dispatch, startup_needs_notice, supervise, Mode, Phase, ServiceState};
use std::{ffi::OsString, io};

#[test]
fn only_exact_service_invocation_can_register_with_scm() {
    for arg in [vec![], vec!["--autostart".into()], vec!["--Service".into()]] {
        assert_eq!(dispatch(&arg, Ok(false), true), Ok(Mode::Startup));
        assert_eq!(dispatch(&arg, Ok(false), false), Ok(Mode::Desktop));
    }
    let service = OsString::from("--service");
    assert_eq!(
        dispatch(std::slice::from_ref(&service), Ok(false), true),
        Ok(Mode::Service)
    );
    assert!(dispatch(std::slice::from_ref(&service), Ok(false), false).is_err());
    for args in [[service.clone(), "extra".into()], ["other".into(), service]] {
        assert!(dispatch(&args, Ok(false), true).is_err());
    }
}

// The cashier's logon entry of 0.1.9 starts this executable without arguments.
// A window there would wait for a click and keep the image in use.
#[test]
fn only_an_explicit_request_opens_the_status_window() {
    let status = OsString::from("--status");
    assert_eq!(
        dispatch(std::slice::from_ref(&status), Ok(false), true),
        Ok(Mode::Viewer)
    );
    assert_eq!(
        dispatch(&[status.clone(), "extra".into()], Ok(false), true),
        Ok(Mode::Startup)
    );
    assert_eq!(dispatch(&[status], Ok(false), false), Ok(Mode::Desktop));
    let connect = OsString::from("--connect");
    assert_eq!(
        dispatch(std::slice::from_ref(&connect), Ok(false), true),
        Ok(Mode::Connect)
    );
    // A code in the command line would stay in the process list. Refuse it.
    assert_eq!(
        dispatch(&[connect, "FJTX-35AH".into()], Ok(false), true),
        Ok(Mode::Startup)
    );
}

#[test]
fn logon_start_is_silent_unless_the_service_stays_down() {
    use ServiceState::*;
    let run = |states: &[ServiceState]| {
        let (mut reads, mut waits) = (0, 0);
        let notice = startup_needs_notice(
            || {
                let state = states[reads.min(states.len() - 1)];
                reads += 1;
                state
            },
            || waits += 1,
        );
        (notice, waits)
    };
    assert_eq!(run(&[Running]), (false, 0));
    // Windows can sign in before the service has finished starting.
    assert_eq!(run(&[Down, Down, Running]), (false, 2));
    // Removed while waiting: a return to the desktop program is in progress.
    assert_eq!(run(&[Down, Missing]), (false, 1));
    assert_eq!(run(&[Missing]), (false, 0));
    let (notice, waits) = run(&[Down]);
    assert!(notice);
    assert_eq!(waits, 60);
}

#[test]
fn maintenance_success_and_failure_are_both_terminal() {
    for release in [true, false] {
        let args = ["repair-acl".into()];
        assert_eq!(dispatch(&args, Ok(true), release), Ok(Mode::Exit));
        assert_eq!(
            dispatch(&args, Err("usage".into()), release),
            Err("usage".into())
        );
    }
}

#[test]
fn failed_boot_never_reports_running() {
    let mut phases = Vec::new();
    let result = supervise(
        |p| {
            phases.push(p);
            Ok(())
        },
        || Err::<(), _>(io::ErrorKind::PermissionDenied.into()),
        || panic!("waited after failure"),
    );
    assert_eq!(result.unwrap_err().kind(), io::ErrorKind::PermissionDenied);
    assert_eq!(phases, [Phase::Starting]);
}

#[test]
fn stop_releases_the_engine_before_returning_to_scm() {
    let engine = std::sync::Arc::new(());
    let mut phases = Vec::new();
    supervise(
        |p| {
            phases.push(p);
            Ok(())
        },
        || Ok(engine.clone()),
        || assert_eq!(std::sync::Arc::strong_count(&engine), 2),
    )
    .unwrap();
    assert_eq!(phases, [Phase::Starting, Phase::Running, Phase::Stopping]);
    assert_eq!(std::sync::Arc::strong_count(&engine), 1);
}

#[test]
fn lost_scm_connection_cannot_leave_a_worker_running() {
    let engine = std::sync::Arc::new(());
    assert!(supervise(
        |p| if p == Phase::Running {
            Err(io::Error::other("disconnected"))
        } else {
            Ok(())
        },
        || Ok(engine.clone()),
        || panic!("waited after losing SCM")
    )
    .is_err());
    assert_eq!(std::sync::Arc::strong_count(&engine), 1);
}

#[test]
fn engine_is_a_distinct_fixed_mode_and_never_a_desktop_fallback() {
    assert!(!service_mode::engine_version().is_empty());
    let arg = OsString::from("--engine");
    assert!(dispatch(std::slice::from_ref(&arg), Ok(false), false).is_err());
    assert_eq!(
        dispatch(std::slice::from_ref(&arg), Ok(false), true),
        Ok(Mode::Engine)
    );
    for args in [
        [arg.clone(), "--service".into()],
        ["untrusted.exe".into(), arg],
    ] {
        assert!(dispatch(&args, Ok(false), true).is_err());
    }
}
