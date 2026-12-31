//! The only way to connect a till to its station once the desktop is gone.
//!
//! An administrator types the code from GourmelyHub in a small window. The
//! window talks to the running service through a named pipe that only Windows,
//! administrators and the service itself can open. The code travels in the
//! message, never in a command line or a log, and the token never comes back.
use crate::{config::SettingsStore, maintenance, pairing};
use serde::{Deserialize, Serialize};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};

pub(crate) const PIPE: &str = r"\\.\pipe\GourmelyPrint.Connect";
const MAX_REQUEST: u64 = 256;
pub(crate) const MAX_REPLY: u64 = 8192;

/// Not `Debug`: a pairing code must not reach a log through a formatter.
#[derive(Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "kebab-case", deny_unknown_fields)]
pub(crate) enum Request {
    Status {},
    Pair { code: String },
}

#[derive(Default, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Reply {
    pub ok: bool,
    /// The installer reads this instead of the local HTTPS port, which goes
    /// away on the day the certificate expires.
    pub version: String,
    pub message: String,
    pub paired: bool,
    pub connected: bool,
    pub label: Option<String>,
    pub printers: u32,
}

pub(crate) trait Station: Clone {
    fn settings(&self) -> &SettingsStore;
    fn connected(&self) -> bool;
    fn reconnect(&self);
    fn printers(&self) -> impl std::future::Future<Output = Vec<String>> + Send;
}

async fn describe(station: &impl Station, ok: bool, message: impl Into<String>) -> Reply {
    let settings = station.settings().snapshot();
    Reply {
        ok,
        version: crate::service_mode::engine_version().to_string(),
        message: message.into(),
        paired: settings.is_paired(),
        connected: station.connected(),
        label: settings.label,
        printers: station.printers().await.len() as u32,
    }
}

async fn answer(station: &impl Station, request: Request, patience: Duration) -> Reply {
    let Request::Pair { code } = request else {
        return describe(station, true, "").await;
    };
    // An incomplete code never costs one of the five attempts.
    let code = pairing::normalize_code(&code);
    if code.len() != 9 || !code.contains('-') {
        return describe(
            station,
            false,
            "El código tiene 8 letras y números, como FJTX-35AH. Revísalo y vuelve a escribirlo.",
        )
        .await;
    }
    // The same reservation as a print: an engine that is about to be replaced
    // must not receive the only copy of the station's credential.
    let Some(_busy) = maintenance::reserve() else {
        return describe(
            station,
            false,
            "El programa se está actualizando. Espera un minuto y vuelve a intentarlo con el mismo código.",
        )
        .await;
    };
    let server = station.settings().snapshot().server_url();
    let printers = station.printers().await;
    if let Err(error) = pairing::pair(station.settings(), &server, &code, printers).await {
        tracing::warn!("the station was not connected");
        return describe(station, false, error.to_string()).await;
    }
    station.reconnect();
    let until = tokio::time::Instant::now() + patience;
    // `reconnect` first drops the previous socket. Look only after that.
    tokio::time::sleep(Duration::from_millis(300)).await;
    while !station.connected() && tokio::time::Instant::now() < until {
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    let message = if station.connected() {
        "Listo. Este computador ya imprime para la estación."
    } else {
        "El código funcionó, pero todavía no hay conexión con GourmelyHub. El programa sigue intentando solo; no pidas otro código."
    };
    describe(station, true, message).await
}

/// One request, one answer. A silent or oversized caller only loses its turn.
pub(crate) async fn serve_one(
    stream: &mut (impl AsyncRead + AsyncWrite + Unpin),
    station: &impl Station,
    patience: Duration,
) -> std::io::Result<()> {
    let invalid = || std::io::Error::from(std::io::ErrorKind::InvalidData);
    let mut line = Vec::new();
    tokio::time::timeout(
        Duration::from_secs(10),
        BufReader::new((&mut *stream).take(MAX_REQUEST)).read_until(b'\n', &mut line),
    )
    .await??;
    if line.last() != Some(&b'\n') {
        return Err(invalid());
    }
    let request = serde_json::from_slice(&line).map_err(|_| invalid())?;
    let mut reply = serde_json::to_vec(&answer(station, request, patience).await)?;
    reply.push(b'\n');
    stream.write_all(&reply).await?;
    stream.flush().await
}

#[cfg(all(windows, not(debug_assertions)))]
pub(crate) use native::{ask, listen};

#[cfg(all(windows, not(debug_assertions)))]
mod native {
    use super::*;
    use crate::{
        printer,
        relay::RelayHandle,
        windows_acl::{self, handoff::service_sid},
    };
    use std::{
        ffi::c_void,
        io::{self, BufRead, Read, Write},
        mem::size_of,
        os::windows::{fs::OpenOptionsExt, io::AsRawHandle},
        ptr::null_mut,
    };
    use tokio::net::windows::named_pipe::{NamedPipeServer, ServerOptions};
    use windows_sys::Win32::{
        Foundation::{LocalFree, ERROR_PIPE_BUSY},
        Security::{
            Authorization::{
                ConvertStringSecurityDescriptorToSecurityDescriptorW, GetSecurityInfo,
                SDDL_REVISION_1, SE_KERNEL_OBJECT,
            },
            OWNER_SECURITY_INFORMATION, SECURITY_ATTRIBUTES,
        },
        Storage::FileSystem::SECURITY_IDENTIFICATION,
    };

    #[derive(Clone)]
    struct Live {
        settings: SettingsStore,
        relay: RelayHandle,
    }

    impl Station for Live {
        fn settings(&self) -> &SettingsStore {
            &self.settings
        }
        fn connected(&self) -> bool {
            self.relay.status().connected
        }
        fn reconnect(&self) {
            self.relay.reconnect();
        }
        async fn printers(&self) -> Vec<String> {
            // A dead network printer must not hold the person at the till.
            let list = tokio::task::spawn_blocking(|| printer::list().unwrap_or_default());
            tokio::time::timeout(Duration::from_secs(5), list)
                .await
                .ok()
                .and_then(Result::ok)
                .unwrap_or_default()
        }
    }

    fn create(name: &str, service: &str, first: bool) -> io::Result<NamedPipeServer> {
        // A normal session, even of an administrator without elevation, holds
        // that group as deny-only and is refused by Windows.
        let sddl = format!("O:{service}D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;{service})");
        let text: Vec<u16> = sddl.encode_utf16().chain([0]).collect();
        let mut descriptor = null_mut();
        // SAFETY: NUL-terminated text; Windows owns nothing after LocalFree.
        // The pipe is created synchronously while the descriptor is alive.
        unsafe {
            if ConvertStringSecurityDescriptorToSecurityDescriptorW(
                text.as_ptr(),
                SDDL_REVISION_1,
                &mut descriptor,
                null_mut(),
            ) == 0
            {
                return Err(io::Error::last_os_error());
            }
            let mut attributes = SECURITY_ATTRIBUTES {
                nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
                lpSecurityDescriptor: descriptor,
                bInheritHandle: 0,
            };
            let pipe = ServerOptions::new()
                .first_pipe_instance(first)
                .reject_remote_clients(true)
                .max_instances(4)
                .create_with_security_attributes_raw(
                    name,
                    std::ptr::from_mut(&mut attributes).cast::<c_void>(),
                );
            LocalFree(descriptor);
            pipe
        }
    }

    /// Never part of starting the engine: a till prints without this window.
    pub(crate) async fn listen(settings: SettingsStore, relay: RelayHandle) {
        let station = Live { settings, relay };
        loop {
            let served = match service_sid() {
                Ok(sid) => serve(PIPE, &sid, &station, Duration::from_secs(15)).await,
                Err(error) => Err(error),
            };
            if let Err(error) = served {
                tracing::warn!(%error, "the connection window is not available; trying again");
            }
            tokio::time::sleep(Duration::from_secs(5)).await;
        }
    }

    /// A new pipe for every caller. One that was used keeps, inside the async
    /// library, the end of the previous conversation and hands it to the next
    /// caller as if that one had left: only the first caller was ever answered,
    /// and the installer took a healthy program for a dead one (31 Dec 2026).
    async fn serve(
        name: &str,
        owner: &str,
        station: &impl Station,
        patience: Duration,
    ) -> io::Result<()> {
        let mut waiting = create(name, owner, true)?;
        loop {
            waiting.connect().await?;
            // The next one exists before this caller is answered, so the name
            // is never free for another program.
            let next = create(name, owner, false);
            let mut pipe = waiting;
            match serve_one(&mut pipe, station, patience).await {
                // Closing discards what the window has not read yet.
                Ok(()) => {
                    let mut rest = [0u8; 1];
                    let _ =
                        tokio::time::timeout(Duration::from_secs(5), pipe.read(&mut rest)).await;
                }
                Err(error) => tracing::warn!(kind = ?error.kind(), "request refused"),
            }
            drop(pipe);
            waiting = next?;
        }
    }

    /// Called by the elevated window. Blocking, on its own thread.
    pub(crate) fn ask(request: &Request) -> io::Result<Reply> {
        ask_on(PIPE, &service_sid()?, request)
    }

    fn ask_on(name: &str, expected: &str, request: &Request) -> io::Result<Reply> {
        let mut tries = 0;
        let mut pipe = loop {
            match std::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .security_qos_flags(SECURITY_IDENTIFICATION)
                .open(name)
            {
                Err(e) if e.raw_os_error() == Some(ERROR_PIPE_BUSY as i32) && tries < 25 => {
                    tries += 1;
                    std::thread::sleep(Duration::from_millis(200));
                }
                other => break other?,
            }
        };
        // Only the service account can own this pipe. Another program that took
        // the name first must not receive the code.
        if owner(&pipe)? != expected {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        let mut line = serde_json::to_vec(request)?;
        line.push(b'\n');
        pipe.write_all(&line)?;
        let mut reply = Vec::new();
        io::BufReader::new(pipe)
            .take(MAX_REPLY)
            .read_until(b'\n', &mut reply)?;
        serde_json::from_slice(&reply).map_err(|_| io::ErrorKind::InvalidData.into())
    }

    fn owner(pipe: &std::fs::File) -> io::Result<String> {
        let mut sid = null_mut();
        let mut descriptor = null_mut();
        // SAFETY: the handle outlives the call. `sid` points inside the
        // descriptor, which is released only after copying the text out.
        unsafe {
            let code = GetSecurityInfo(
                pipe.as_raw_handle(),
                SE_KERNEL_OBJECT,
                OWNER_SECURITY_INFORMATION,
                &mut sid,
                null_mut(),
                null_mut(),
                null_mut(),
                &mut descriptor,
            );
            if code != 0 {
                return Err(io::Error::from_raw_os_error(code as i32));
            }
            let text = windows_acl::sid_text(sid);
            LocalFree(descriptor);
            text
        }
    }

    /// With the real pipes of Windows. The fault that this pins only exists
    /// there: every caller after the first one was cut off.
    #[cfg(test)]
    #[tokio::test(flavor = "multi_thread")]
    async fn every_caller_is_answered_and_not_only_the_first() {
        #[derive(Clone)]
        struct Till(SettingsStore);
        impl Station for Till {
            fn settings(&self) -> &SettingsStore {
                &self.0
            }
            fn connected(&self) -> bool {
                false
            }
            fn reconnect(&self) {}
            async fn printers(&self) -> Vec<String> {
                vec!["CAJA".into()]
            }
        }
        let who = std::process::Command::new("whoami")
            .args(["/user", "/fo", "csv", "/nh"])
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&who.stdout).into_owned();
        let sid = text
            .trim()
            .rsplit(',')
            .next()
            .unwrap()
            .trim_matches('"')
            .to_owned();
        let name = format!(r"\\.\pipe\GourmelyPrint.Test.{}", uuid::Uuid::new_v4());
        let server = {
            let (name, sid) = (name.clone(), sid.clone());
            tokio::spawn(async move {
                let till = Till(SettingsStore::in_memory(Default::default()));
                serve(&name, &sid, &till, Duration::from_secs(1)).await
            })
        };
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert!(create(&name, &sid, true).is_err(), "the name is taken");
        let call = |request| {
            let (name, sid) = (name.clone(), sid.clone());
            tokio::task::spawn_blocking(move || ask_on(&name, &sid, &request))
        };
        for turn in 1..=6 {
            let reply = call(Request::Status {}).await.unwrap();
            assert!(
                reply.is_ok_and(|r| r.ok && r.printers == 1),
                "caller {turn}"
            );
        }
        // Somebody who opens it and leaves without a word costs nobody a turn.
        for _ in 0..3 {
            drop(
                std::fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .open(&name),
            );
            assert!(call(Request::Status {}).await.unwrap().is_ok());
        }
        // The installer and the window at the same time.
        let both = tokio::join!(call(Request::Status {}), call(Request::Status {}));
        assert!(both.0.unwrap().is_ok() && both.1.unwrap().is_ok());
        let short = Request::Pair {
            code: "FJTX".into(),
        };
        assert!(!call(short).await.unwrap().unwrap().ok);
        assert!(!server.is_finished());
        server.abort();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{extract::Json as Body, routing::post, Json, Router};
    use std::sync::{
        atomic::{AtomicUsize, Ordering::SeqCst},
        Arc,
    };

    #[derive(Clone)]
    struct Till {
        settings: SettingsStore,
        reconnects: Arc<AtomicUsize>,
        online: bool,
    }

    impl Station for Till {
        fn settings(&self) -> &SettingsStore {
            &self.settings
        }
        fn connected(&self) -> bool {
            self.online && self.reconnects.load(SeqCst) > 0
        }
        fn reconnect(&self) {
            self.reconnects.fetch_add(1, SeqCst);
        }
        async fn printers(&self) -> Vec<String> {
            vec!["CAJA".into(), "cocina".into()]
        }
    }

    fn till(server: Option<String>, online: bool) -> Till {
        Till {
            settings: SettingsStore::in_memory(crate::config::Settings {
                server_url: server,
                ..Default::default()
            }),
            reconnects: Default::default(),
            online,
        }
    }

    async fn exchange(till: &Till, line: &str) -> std::io::Result<String> {
        let (mut near, mut far) = tokio::io::duplex(1024);
        near.write_all(line.as_bytes()).await?;
        near.shutdown().await?;
        serve_one(&mut far, till, Duration::from_millis(500)).await?;
        drop(far);
        let mut text = String::new();
        near.read_to_string(&mut text).await?;
        Ok(text)
    }

    async fn hub(calls: Arc<AtomicUsize>, accept: bool) -> String {
        let app = Router::new().route(
            "/v1/print-relay/pair",
            post(move |Body(body): Body<serde_json::Value>| {
                let calls = calls.clone();
                async move {
                    calls.fetch_add(1, SeqCst);
                    assert_eq!(body["code"], "FJTX-35AH");
                    assert_eq!(body["machineInfo"]["printers"][0], "CAJA");
                    Json(if accept {
                        serde_json::json!({"success":true,"data":{"stationToken":"PRIVATE-TOKEN",
                            "stationId":"s","tenantId":"t","branchId":"b","label":"Caja","roles":[]}})
                    } else {
                        serde_json::json!({"success":false,"error":{"code":"X","message":"Este código ya se usó."}})
                    })
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        url
    }

    #[tokio::test]
    async fn the_code_connects_the_station_and_no_credential_comes_back() {
        let calls = Arc::new(AtomicUsize::new(0));
        let till = till(Some(hub(calls.clone(), true).await), true);
        let text = exchange(&till, "{\"op\":\"pair\",\"code\":\"fjtx 35ah\"}\n")
            .await
            .unwrap();
        let reply: Reply = serde_json::from_str(&text).unwrap();
        assert!(reply.ok && reply.paired && reply.connected && reply.printers == 2);
        assert_eq!(reply.label.as_deref(), Some("Caja"));
        assert!(!text.contains("PRIVATE") && !text.contains("35AH"));
        assert_eq!(
            (calls.load(SeqCst), till.reconnects.load(SeqCst)),
            (1, 1),
            "one use of the code, one reconnection"
        );
        assert_eq!(
            till.settings.snapshot().station_token.as_deref(),
            Some("PRIVATE-TOKEN")
        );
    }

    #[tokio::test]
    async fn a_good_code_without_a_connection_does_not_ask_for_another() {
        let till = till(Some(hub(Default::default(), true).await), false);
        let text = exchange(&till, "{\"op\":\"pair\",\"code\":\"FJTX35AH\"}\n")
            .await
            .unwrap();
        let reply: Reply = serde_json::from_str(&text).unwrap();
        assert!(reply.ok && reply.paired && !reply.connected);
        assert!(reply.message.contains("no pidas otro código"));
    }

    #[tokio::test]
    async fn a_refused_code_is_tried_once_and_keeps_the_previous_station() {
        let calls = Arc::new(AtomicUsize::new(0));
        let till = till(Some(hub(calls.clone(), false).await), true);
        till.settings
            .update(|s| {
                s.station_token = Some("previous".into());
                s.label = Some("Barra".into());
            })
            .unwrap();
        let text = exchange(&till, "{\"op\":\"pair\",\"code\":\"FJTX-35AH\"}\n")
            .await
            .unwrap();
        let reply: Reply = serde_json::from_str(&text).unwrap();
        assert!(!reply.ok && reply.message.contains("Este código ya se usó."));
        assert_eq!(reply.label.as_deref(), Some("Barra"));
        assert_eq!(
            till.settings.snapshot().station_token.as_deref(),
            Some("previous")
        );
        assert_eq!((calls.load(SeqCst), till.reconnects.load(SeqCst)), (1, 0));
    }

    #[tokio::test]
    async fn a_short_code_never_reaches_the_server() {
        let calls = Arc::new(AtomicUsize::new(0));
        let till = till(Some(hub(calls.clone(), true).await), true);
        for code in ["", "FJTX", "FJTX-35AHZ"] {
            let text = exchange(&till, &format!("{{\"op\":\"pair\",\"code\":\"{code}\"}}\n"))
                .await
                .unwrap();
            assert!(text.contains("8 letras"));
        }
        assert_eq!(calls.load(SeqCst), 0);
    }

    #[tokio::test]
    async fn status_is_read_only_and_anything_else_is_refused() {
        let till = till(None, true);
        let text = exchange(&till, "{\"op\":\"status\"}\n").await.unwrap();
        let reply: Reply = serde_json::from_str(&text).unwrap();
        assert!(reply.ok && !reply.paired && reply.printers == 2);
        assert_eq!(reply.version, env!("CARGO_PKG_VERSION"));
        for bad in [
            "{\"op\":\"status\"}",
            "{\"op\":\"unpair\"}\n",
            "{\"op\":\"pair\"}\n",
            "{\"op\":\"pair\",\"code\":\"FJTX-35AH\",\"serverUrl\":\"https://evil.invalid\"}\n",
            "\n",
        ] {
            assert!(exchange(&till, bad).await.is_err(), "accepted {bad}");
        }
        let long = format!("{{\"op\":\"pair\",\"code\":\"{}\"}}\n", "A".repeat(300));
        assert!(exchange(&till, &long).await.is_err());
        assert_eq!(till.reconnects.load(SeqCst), 0);
    }
}
