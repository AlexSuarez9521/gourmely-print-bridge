//! Closed lab vocabulary, not a telemetry channel. No messages, paths,
//! documents, identities or credentials cross the event-log boundary.
use std::io;

#[derive(Clone, Copy)]
#[repr(u32)]
#[allow(dead_code)] // Some stages only exist on Windows or in the fixture.
pub(crate) enum Stage {
    Started = 6490,
    Registry = 6491,
    Folder = 6492,
    Pin = 6493,
    Marker = 6494,
    Directory = 6495,
    Trust = 6496,
    Store = 6497,
    Fallback = 6498,
    Thread = 6499,
    Station = 6500,
    Heartbeat = 6501,
    Runtime = 6502,
    Read = 6503,
    Manifest = 6504,
    Floor = 6505,
    Image = 6506,
    Switch = 6507,
    Config = 6508,
    Permissions = 6509,
    Create = 6510,
    Write = 6511,
    Flush = 6512,
    Replace = 6513,
    Replay = 6514,
    ManifestSignature = 6515,
    ImageSignature = 6516,
}

impl Stage {
    pub(crate) fn failed(self, error: &io::Error) {
        let code = error.raw_os_error().and_then(|n| u16::try_from(n).ok());
        publish(self, code.unwrap_or_default());
    }

    pub(crate) fn mark(self) {
        publish(self, 0);
    }
}

#[cfg(all(not(test), not(all(windows, feature = "service-lab"))))]
fn publish(_: Stage, _: u16) {}

#[cfg(test)]
std::thread_local! {
    pub(crate) static LAST_STAGE: std::cell::Cell<Option<(u32, u16)>> = const { std::cell::Cell::new(None) };
}

#[cfg(test)]
fn publish(stage: Stage, code: u16) {
    LAST_STAGE.set(Some((stage as u32, code)));
}

// Only the disposable runner. No provider installation, registry writes,
// new file permissions or network endpoint. No event can authorize an update.
#[cfg(all(windows, feature = "service-lab", not(test)))]
fn publish(stage: Stage, code: u16) {
    use std::ptr::{null, null_mut};
    use windows_sys::Win32::System::EventLog::{
        DeregisterEventSource, RegisterEventSourceW, ReportEventW, EVENTLOG_INFORMATION_TYPE,
    };

    // SAFETY: null server means local; the source is a static wide literal.
    // Zero strings and zero bytes, no SID. Release the handle even on failure.
    unsafe {
        let handle = RegisterEventSourceW(null(), windows_sys::w!("GourmelyUpdaterLab"));
        if !handle.is_null() {
            ReportEventW(
                handle,
                EVENTLOG_INFORMATION_TYPE,
                code,
                stage as u32,
                null_mut(),
                0,
                0,
                null(),
                null(),
            );
            DeregisterEventSource(handle);
        }
    }
}
