//! Read-only access checks, separate from printing and from public health.
use super::{build_router, secret_matches, ServerState};
use crate::error::BridgeResult;
use axum::{
    body::HttpBody,
    extract::{Request, State},
    http::{header, HeaderValue, StatusCode},
    routing::post,
    Json, Router,
};
use futures_util::{stream, StreamExt};
use serde::Serialize;
use std::{io, sync::Arc, time::Duration};
use tokio::sync::{oneshot, Semaphore};
use tower_http::set_header::SetResponseHeaderLayer;

const PATH: &str = "/printers/access";
const HOST: &str = "localhost.gourmelyhub.busticco.com:8181";
const WORKERS: usize = 4;

type OpenQueue = dyn Fn(&str) -> io::Result<()> + Send + Sync;

#[derive(Clone)]
struct Checks {
    list: Arc<dyn Fn() -> BridgeResult<Vec<String>> + Send + Sync>,
    open: Arc<OpenQueue>,
    requests: Arc<Semaphore>,
    slots: Arc<Semaphore>,
    deadline: Duration,
}

impl Checks {
    fn new(
        list: impl Fn() -> BridgeResult<Vec<String>> + Send + Sync + 'static,
        open: impl Fn(&str) -> io::Result<()> + Send + Sync + 'static,
        deadline: Duration,
    ) -> Self {
        Self {
            list: Arc::new(list),
            open: Arc::new(open),
            requests: Arc::new(Semaphore::new(1)),
            slots: Arc::new(Semaphore::new(WORKERS)),
            deadline,
        }
    }

    // Windows spooler calls are synchronous, including ClosePrinter. Detach
    // only a bounded private worker, never a print or Tokio blocking-pool task.
    async fn run<T: Send + 'static>(
        &self,
        operation: impl FnOnce() -> T + Send + 'static,
    ) -> Result<T, StatusCode> {
        let busy = StatusCode::SERVICE_UNAVAILABLE;
        let permit = self.slots.clone().try_acquire_owned().map_err(|_| busy)?;
        let expires = tokio::time::Instant::now() + self.deadline;
        let (send, receive) = oneshot::channel();
        std::thread::Builder::new()
            .name("queue-access".into())
            .spawn(move || {
                let result = operation();
                // A cancelled or expired request cannot release a blocked worker.
                drop(permit);
                let _ = send.send(result);
            })
            .map_err(|_| busy)?;
        let result = tokio::time::timeout_at(expires, receive)
            .await
            .map_err(|_| StatusCode::GATEWAY_TIMEOUT)?;
        if tokio::time::Instant::now() >= expires {
            return Err(StatusCode::GATEWAY_TIMEOUT);
        }
        result.map_err(|_| busy)
    }

    async fn check(&self, name: String) -> Queue {
        let open = self.open.clone();
        let target = name.clone();
        let error = match self.run(move || open(&target)).await {
            Ok(Ok(())) => None,
            Ok(Err(error)) => Some(error.to_string()),
            // ERROR_TIMEOUT. This is our deadline; the spooler can still be blocked.
            Err(StatusCode::GATEWAY_TIMEOUT) => {
                Some(io::Error::from_raw_os_error(1460).to_string())
            }
            Err(_) => Some("No hay capacidad para comprobar la cola.".into()),
        };
        Queue {
            name,
            can_open: error.is_none(),
            error,
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Queue {
    name: String,
    can_open: bool,
    error: Option<String>,
}

#[derive(Serialize)]
struct Report {
    printers: Vec<Queue>,
}

fn authorized(request: &Request, s: &ServerState) -> bool {
    let headers = request.headers();
    let single = |key| {
        let mut values = headers.get_all(key).iter();
        let first = values.next()?.to_str().ok()?;
        values.next().is_none().then_some(first)
    };
    if request.uri().query().is_some()
        || !request.body().is_end_stream()
        || single(header::HOST) != Some(HOST)
        || headers.contains_key("x-gourmelyprint-token")
    {
        return false;
    }
    if headers.contains_key(header::ORIGIN)
        && !matches!(
            single(header::ORIGIN),
            Some("https://app-gourmelyhub.busticco.com" | "https://gourmelyhub.busticco.com")
        )
    {
        return false;
    }
    let Some(token) = single(header::AUTHORIZATION).and_then(|v| v.strip_prefix("Bearer ")) else {
        return false;
    };
    let identity = s.settings.snapshot();
    identity.is_paired()
        && !token.is_empty()
        && !token.contains([',', ' ', '\t'])
        && identity
            .local_secret
            .as_deref()
            .is_some_and(|expected| secret_matches(expected, token))
}

async fn check_all(
    State((s, checks)): State<(ServerState, Checks)>,
    request: Request,
) -> Result<Json<Report>, StatusCode> {
    if !authorized(&request, &s) {
        return Err(StatusCode::FORBIDDEN);
    }
    let _active = checks
        .requests
        .try_acquire()
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
    let list = checks.list.clone();
    let names = checks
        .run(move || list())
        .await?
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
    let printers = stream::iter(names)
        .map(|name| checks.check(name))
        .buffered(WORKERS)
        .collect()
        .await;
    Ok(Json(Report { printers }))
}

fn with_access(s: ServerState, checks: Checks) -> Router {
    let private = Router::new()
        .route(PATH, post(check_all))
        .layer(SetResponseHeaderLayer::overriding(
            header::CACHE_CONTROL,
            HeaderValue::from_static("no-store"),
        ))
        .with_state((s.clone(), checks));
    build_router(s).merge(private)
}

#[cfg(all(windows, not(debug_assertions)))]
pub(super) fn service_router(s: ServerState) -> Router {
    with_access(
        s,
        Checks::new(crate::printer::list, open_queue, Duration::from_secs(2)),
    )
}

#[cfg(windows)]
fn open_queue(name: &str) -> io::Result<()> {
    use windows_sys::Win32::Graphics::Printing::{
        ClosePrinter, OpenPrinterW, PRINTER_ACCESS_USE, PRINTER_DEFAULTSW, PRINTER_HANDLE,
    };
    if name.is_empty() || name.contains('\0') {
        return Err(io::Error::from_raw_os_error(1801)); // ERROR_INVALID_PRINTER_NAME
    }
    let wide: Vec<_> = name.encode_utf16().chain([0]).collect();
    let defaults = PRINTER_DEFAULTSW {
        DesiredAccess: PRINTER_ACCESS_USE,
        ..Default::default()
    };
    let mut handle = PRINTER_HANDLE::default();
    // SAFETY: the NUL-terminated name and defaults outlive the call. A successful
    // open owns one handle, invalid after ClosePrinter even if it reports failure.
    unsafe {
        if OpenPrinterW(wide.as_ptr(), &mut handle, &defaults) == 0 {
            return Err(io::Error::last_os_error());
        }
        if ClosePrinter(handle) == 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        config::LocalAuth,
        server::{handle_text, tests::state as unpaired},
    };
    use axum::{
        body::{to_bytes, Body},
        http::Request,
        response::Response,
    };
    use serde_json::{json, Value};
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Mutex,
    };
    use tower::ServiceExt;

    fn state(mode: LocalAuth) -> ServerState {
        let s = unpaired(mode);
        s.settings
            .update(|settings| {
                settings.station_token = Some("test-station".into());
                settings.station_id = Some("test-id".into());
            })
            .unwrap();
        s
    }

    #[tokio::test]
    async fn unpaired_service_rejects_even_its_own_local_secret() {
        let app = with_access(unpaired(LocalAuth::Off), checks());
        read(app.oneshot(request()).await.unwrap(), StatusCode::FORBIDDEN).await;
    }

    fn checks() -> Checks {
        Checks::new(
            || Ok(vec!["Installed".into(), "Gone".into(), "Denied".into()]),
            |name| match name {
                "Installed" => Ok(()),
                "Gone" => Err(io::Error::from_raw_os_error(1801)),
                _ => Err(io::Error::from_raw_os_error(5)),
            },
            Duration::from_secs(2),
        )
    }

    fn request() -> Request<Body> {
        Request::post(PATH)
            .header(header::HOST, HOST)
            .header(header::AUTHORIZATION, "Bearer s3cr3t")
            .body(Body::empty())
            .unwrap()
    }

    async fn read(reply: Response, status: StatusCode) -> Value {
        assert_eq!(reply.status(), status);
        assert_eq!(reply.headers()[header::CACHE_CONTROL], "no-store");
        let bytes = to_bytes(reply.into_body(), 16_384).await.unwrap();
        if status != StatusCode::OK {
            assert!(bytes.is_empty());
            Value::Null
        } else {
            serde_json::from_slice(&bytes).unwrap()
        }
    }

    #[tokio::test]
    async fn authenticated_service_reports_each_result_without_changing_public_health() {
        let state = state(LocalAuth::Off);
        let desktop = build_router(state.clone())
            .oneshot(request())
            .await
            .unwrap();
        assert_eq!(desktop.status(), StatusCode::NOT_FOUND);
        let app = with_access(state, checks());
        for origin in [None, Some("https://app-gourmelyhub.busticco.com")] {
            let mut req = request();
            if let Some(value) = origin {
                req.headers_mut()
                    .insert(header::ORIGIN, value.parse().unwrap());
            }
            let body = read(app.clone().oneshot(req).await.unwrap(), StatusCode::OK).await;
            assert_eq!(
                body,
                json!({"printers":[
                    {"name":"Installed","canOpen":true,"error":null},
                    {"name":"Gone","canOpen":false,"error":io::Error::from_raw_os_error(1801).to_string()},
                    {"name":"Denied","canOpen":false,"error":io::Error::from_raw_os_error(5).to_string()}
                ]})
            );
        }
        let health = app
            .oneshot(Request::get("/health").body(Body::empty()).unwrap())
            .await
            .unwrap();
        let text =
            String::from_utf8(to_bytes(health.into_body(), 4096).await.unwrap().to_vec()).unwrap();
        for private in ["Installed", "Gone", "Denied", "canOpen", "1801", "s3cr3t"] {
            assert!(!text.contains(private));
        }
    }

    #[tokio::test]
    async fn native_http1_post_without_a_body_reaches_the_private_handler() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let app = with_access(state(LocalAuth::Secret), checks());
        let socket = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let address = socket.local_addr().unwrap();
        let task = tokio::spawn(async move { axum::serve(socket, app).await.unwrap() });
        let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
        let request = format!(
            "POST {PATH} HTTP/1.1\r\nHost: {HOST}\r\nAuthorization: Bearer s3cr3t\r\nConnection: close\r\n\r\n"
        );
        stream.write_all(request.as_bytes()).await.unwrap();
        let mut response = String::new();
        tokio::time::timeout(Duration::from_secs(3), stream.read_to_string(&mut response))
            .await
            .unwrap()
            .unwrap();
        task.abort();
        assert!(response.starts_with("HTTP/1.1 200 "));
        assert!(response.contains(r#""canOpen":true"#));
        assert!(!response.contains("s3cr3t"));
    }

    #[tokio::test]
    async fn neither_legacy_auth_mode_accepts_ambiguous_inputs_or_a_named_queue() {
        for mode in [LocalAuth::Off, LocalAuth::OriginOrSecret] {
            let mut probes = checks();
            let invoked = Arc::new(AtomicBool::new(false));
            let seen = invoked.clone();
            probes.list = Arc::new(move || {
                seen.store(true, Ordering::SeqCst);
                Ok(vec![])
            });
            let app = with_access(state(mode), probes);
            let mut attempts = Vec::new();
            for key in [header::HOST, header::AUTHORIZATION] {
                let mut missing = request();
                missing.headers_mut().remove(&key);
                missing.headers_mut().insert(
                    header::ORIGIN,
                    "https://app-gourmelyhub.busticco.com".parse().unwrap(),
                );
                attempts.push(missing);
                let mut duplicate = request();
                duplicate
                    .headers_mut()
                    .append(key, "extra".parse().unwrap());
                attempts.push(duplicate);
            }
            for (key, value) in [
                ("host", "127.0.0.1:8181"),
                ("origin", "http://localhost:3000"),
                ("origin", "https://app-gourmelyhub.busticco.com.invalid"),
                ("authorization", "Bearer wrong"),
                ("authorization", "bearer s3cr3t"),
                ("x-gourmelyprint-token", "s3cr3t"),
            ] {
                let mut bad = request();
                bad.headers_mut().insert(key, value.parse().unwrap());
                attempts.push(bad);
            }
            let mut origins = request();
            for _ in 0..2 {
                origins.headers_mut().append(
                    header::ORIGIN,
                    "https://gourmelyhub.busticco.com".parse().unwrap(),
                );
            }
            attempts.push(origins);
            let mut query = request();
            *query.uri_mut() = "/printers/access?token=s3cr3t".parse().unwrap();
            attempts.push(query);
            attempts.push(request().map(|_| Body::from(r#"{"name":"Other"}"#)));
            for req in attempts {
                read(
                    app.clone().oneshot(req).await.unwrap(),
                    StatusCode::FORBIDDEN,
                )
                .await;
            }
            assert!(!invoked.load(Ordering::SeqCst));
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn slow_probe_does_not_hold_up_a_print_or_lose_its_worker_limit() {
        let mut s = state(LocalAuth::Off);
        s.print_slots = Arc::new(Semaphore::new(1));
        s.print_raw = Arc::new(|queue, bytes| {
            assert_eq!((queue, bytes), ("Fake", b"X".as_slice()));
            Ok(93)
        });
        let (started, mut entered) = tokio::sync::mpsc::unbounded_channel();
        let (finish, blocked) = mpsc::channel();
        let blocked = Mutex::new(blocked);
        let mut probes = Checks::new(
            || Ok(vec!["Slow".into()]),
            move |_| {
                started.send(()).unwrap();
                blocked
                    .lock()
                    .unwrap()
                    .recv_timeout(Duration::from_secs(3))
                    .unwrap();
                Ok(())
            },
            Duration::from_millis(250),
        );
        probes.slots = Arc::new(Semaphore::new(1));
        let app = with_access(s.clone(), probes);
        let pending = tokio::spawn(app.clone().oneshot(request()));
        entered.recv().await.unwrap();
        let printed = tokio::time::timeout(
            Duration::from_secs(1),
            handle_text(
                r#"{"op":"print","id":"a","printer":"Fake","data":"WA=="}"#,
                &s,
            ),
        )
        .await
        .unwrap();
        assert_eq!(serde_json::to_value(printed).unwrap()["jobId"], 93);
        let report = read(pending.await.unwrap().unwrap(), StatusCode::OK).await;
        assert_eq!(report["printers"][0]["canOpen"], false);
        assert!(report["printers"][0]["error"]
            .as_str()
            .unwrap()
            .contains("1460"));
        read(
            app.oneshot(request()).await.unwrap(),
            StatusCode::SERVICE_UNAVAILABLE,
        )
        .await;
        finish.send(()).unwrap();
    }

    #[tokio::test]
    async fn enumeration_has_its_own_deadline() {
        let probes = Checks::new(
            || {
                std::thread::sleep(Duration::from_millis(200));
                Ok(vec![])
            },
            |_| Ok(()),
            Duration::from_millis(30),
        );
        let app = with_access(state(LocalAuth::Secret), probes);
        read(
            app.oneshot(request()).await.unwrap(),
            StatusCode::GATEWAY_TIMEOUT,
        )
        .await;
    }

    #[cfg(windows)]
    #[test]
    #[ignore = "only on a disposable hosted Windows runner with the virtual test queue"]
    fn hosted_windows_queue() {
        assert_eq!(
            std::env::var("GOURMELYPRINT_HOSTED_PRINTER_TEST").as_deref(),
            Ok("1")
        );
        assert_eq!(
            std::env::var("RUNNER_ENVIRONMENT").as_deref(),
            Ok("github-hosted")
        );
        open_queue("M649-Access-Lab").unwrap();
        let absent = format!("M649-Absent-{}", uuid::Uuid::new_v4());
        let err = open_queue(&absent).unwrap_err();
        assert!(err.raw_os_error().is_some_and(|code| code != 0));
        eprintln!("Missing virtual queue: {err}");
    }
}
