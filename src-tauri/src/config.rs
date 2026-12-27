//! Build-time constants and the on-disk settings of the print bridge.
//!
//! The TLS material is NO LONGER hardcoded here: `tls_material::resolve` reads
//! it from `%PROGRAMDATA%\GourmelyPrint\certs` when present and falls back to
//! the pair embedded at compile time, so renewing the certificate no longer
//! needs a rebuild.
//!
//! Everything the operator can change at runtime — which server this till talks
//! to, the station token it got when it was paired, the secret the local POS
//! must present — lives in `%PROGRAMDATA%\GourmelyPrint\config.json`, next to
//! the certs and for the same reason: machine-wide (one bridge serves every
//! Windows account on the till) and protected for the active cashier, SYSTEM,
//! and Administrators. Existing installs that cannot be repaired stay readable.
//!
//! The origin allowlist below is still compile-time. Moving it to the settings
//! file — so support can point one install at a staging origin without a
//! rebuild — is the remaining half of that idea.

use std::io::Write;
use std::path::PathBuf;
use std::sync::{Arc, RwLock};

use base64::{engine::general_purpose::URL_SAFE_NO_PAD as BASE64URL, Engine as _};
use serde::{Deserialize, Serialize};

use crate::error::{BridgeError, BridgeResult};

/// The HTTPS port the bridge listens on. Matches what
/// `apps/platform-web/lib/print-bridge.ts` connects to.
pub const BIND_PORT: u16 = 8181;

/// Env var that moves the local server off [`BIND_PORT`].
///
/// It exists for `tests/app_smoke.rs`, which starts the **real binary** and asks
/// it whether it is alive. Without a port of its own that test either fights
/// whatever holds 8181 on the machine running it or, worse, passes because it
/// probed somebody else's bridge. Support gets the same knob for free when two
/// installs have to coexist for an afternoon.
///
/// Nothing else changes with it: the POS connects to 8181 by name, so a value
/// here is a deliberate, temporary thing.
const BIND_PORT_ENV: &str = "GOURMELYPRINT_BIND_PORT";

/// [`BIND_PORT`], unless [`BIND_PORT_ENV`] says otherwise. A value that is not a
/// port is ignored — falling back to the default beats refusing to start over a
/// typo in an environment variable.
pub fn bind_port() -> u16 {
    match std::env::var(BIND_PORT_ENV) {
        Ok(raw) => match raw.trim().parse::<u16>() {
            Ok(port) if port > 0 => {
                tracing::warn!(
                    port,
                    "{BIND_PORT_ENV} is set: not listening on the usual {BIND_PORT}"
                );
                port
            }
            _ => {
                tracing::error!(value = %raw, "{BIND_PORT_ENV} is not a port; using {BIND_PORT}");
                BIND_PORT
            }
        },
        Err(_) => BIND_PORT,
    }
}

/// The DNS name the cert is issued for. Frontend MUST connect via this
/// name (NOT raw `127.0.0.1`) for the TLS handshake to succeed.
pub const BRIDGE_HOST: &str = "localhost.gourmelyhub.busticco.com";

/// Browser origins that may open a WebSocket to the bridge. Any request
/// whose `Origin` header is not in this list is rejected with HTTP 403
/// before the WebSocket upgrade. Prevents random sites the cashier
/// happens to visit from talking to the printer.
pub const ALLOWED_ORIGINS: &[&str] = &[
    "https://app-gourmelyhub.busticco.com",
    "https://gourmelyhub.busticco.com",
    // The bridge's OWN settings window (Tauri WebView2) fetches /health
    // for the status badge. Its origin is tauri.localhost on Windows /
    // tauri://localhost on macOS — without these the badge showed
    // "Sin conexión" even though the service was up (CORS-blocked the
    // self-fetch). 2026-06-09 fix.
    "http://tauri.localhost",
    "https://tauri.localhost",
    "tauri://localhost",
    // Dev origins — keep these only while we're testing locally. Strip
    // before release builds.
    "http://localhost:3000",
    "http://localhost:1420",
];

/// Maximum size of a single print payload in bytes (after base64 decode).
/// A receipt is < 10 KB; we cap at 1 MB to keep one bad actor from
/// hogging RAM by streaming MB of binary into the WSS.
pub const MAX_PRINT_BYTES: usize = 1_024 * 1_024;

/// Where the relay points when nobody has said otherwise.
pub const DEFAULT_SERVER_URL: &str = "https://api-gourmelyhub.busticco.com";

/// A station credential may only leave over TLS. Plaintext is useful for an
/// explicitly local simulator, but a hostname that merely starts with
/// `localhost` is not local. Return a canonical base URL for both pairing and
/// the outbound relay so persisted settings cannot bypass the pairing check.
pub fn validated_server_url(raw: &str) -> Result<String, String> {
    let raw = raw.trim();
    if raw.is_empty() {
        return Err("Falta la dirección del servidor de GourmelyHub.".into());
    }
    let candidate = if raw.contains("://") {
        raw.to_string()
    } else {
        format!("https://{raw}")
    };
    let url = reqwest::Url::parse(&candidate)
        .map_err(|_| "La dirección del servidor no es una URL válida.".to_string())?;
    let host = url
        .host_str()
        .ok_or_else(|| "La dirección del servidor necesita un host.".to_string())?;
    if !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(
            "La dirección del servidor no puede incluir credenciales ni parámetros.".into(),
        );
    }
    let loopback = host.eq_ignore_ascii_case("localhost")
        || host
            .trim_start_matches('[')
            .trim_end_matches(']')
            .parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback());
    if url.scheme() != "https" && !(url.scheme() == "http" && loopback) {
        return Err("Usa HTTPS para servidores remotos; HTTP solo se permite en localhost.".into());
    }
    Ok(url.to_string().trim_end_matches('/').to_string())
}

/// How the local WSS decides whether a caller may print.
///
/// # Why three modes and not a boolean
///
/// Until this change the local socket had **no** authentication at all, and the
/// origin allowlist that the module header advertises never rejected anything:
/// `CorsLayer` only decorates responses, and a browser does not apply CORS to a
/// WebSocket handshake. Any page open on the till could print.
///
/// Closing it fully means the web must start presenting a secret, and the web
/// is another repo shipping on its own clock. Breaking printing at the till to
/// win a security property is a bad trade, so the knob has three positions:
///
/// * [`LocalAuth::OriginOrSecret`] — the default and the safe value for a new
///   install. A caller passes if it presents the shared secret **or** if it
///   arrives with an allowlisted `Origin`. A browser cannot forge `Origin`, so
///   this shuts the door on exactly the attack that was open (a random tab on
///   the cashier's Chrome) without the web changing a line.
/// * [`LocalAuth::Secret`] — the end state: the secret is mandatory for
///   everyone, origin or not. Turn this on once the POS sends it.
/// * [`LocalAuth::Off`] — escape hatch for support. Documented, never default.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum LocalAuth {
    Off,
    /// The default, and the safe value for a new install.
    #[default]
    OriginOrSecret,
    Secret,
}

/// Everything the bridge remembers between restarts.
///
/// `station_token` is the credential the relay authenticates with, so this file
/// is as sensitive as a password: it lives under `%PROGRAMDATA%` and is never
/// logged, never returned by `/health`, and never sent to the settings window.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Settings {
    /// Base URL of the GourmelyHub API this till reports to.
    pub server_url: Option<String>,
    /// Opaque station credential handed out by `POST /v1/print-relay/pair`.
    pub station_token: Option<String>,
    pub station_id: Option<String>,
    pub tenant_id: Option<String>,
    pub branch_id: Option<String>,
    /// Human name of the station, so the settings window can say "Caja
    /// Principal" instead of a uuid.
    pub label: Option<String>,
    pub roles: Vec<String>,
    /// Printer to use when a job arrives without an explicit OS printer name.
    pub default_printer: Option<String>,
    pub local_auth: LocalAuth,
    /// Shared secret for the local WSS. Generated on first run.
    pub local_secret: Option<String>,
}

impl Settings {
    pub fn is_paired(&self) -> bool {
        self.station_token.is_some()
    }

    /// Where the relay connects. Trailing slashes are trimmed so callers can
    /// concatenate paths without doubling the separator.
    pub fn server_url(&self) -> String {
        let raw = self
            .server_url
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(DEFAULT_SERVER_URL);
        raw.trim().trim_end_matches('/').to_string()
    }
}

/// Directory that holds `config.json` (and the cert override).
///
/// Debug builds may redirect it with `GOURMELYPRINT_DATA_DIR` for isolated
/// tests. Release builds always use the machine-wide location.
pub fn data_dir() -> Option<PathBuf> {
    #[cfg(debug_assertions)]
    {
        if let Some(dir) = std::env::var_os("GOURMELYPRINT_DATA_DIR") {
            return Some(PathBuf::from(dir));
        }
    }
    std::env::var_os("PROGRAMDATA").map(|p| PathBuf::from(p).join("GourmelyPrint"))
}

fn settings_path() -> Option<PathBuf> {
    data_dir().map(|d| d.join("config.json"))
}

/// 32 bytes of CSPRNG, base64url. Same shape as the station token the server
/// mints, for the same reason: it is a bearer credential.
///
/// Fails loudly rather than falling back to a weaker source: a predictable
/// "secret" is worse than no secret, because it looks like protection.
fn generate_secret() -> BridgeResult<String> {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes)
        .map_err(|e| BridgeError::Config(format!("el CSPRNG del sistema falló: {e}")))?;
    Ok(BASE64URL.encode(bytes))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ConfigReadIssue {
    Malformed,
    Unreadable,
}

#[cfg(windows)]
const ACL_REPAIR_ACTION: &str = "La configuración necesita reparación: cierra Bridge y ejecuta 'print-bridge repair-acl --account <usuario-de-caja>' como administrador con la sesión de caja activa; luego reinicia Bridge normalmente.";

#[cfg(windows)]
const MALFORMED_CONFIG_ACTION: &str = "config.json está dañado: detén GourmelyPrint Bridge, haz un respaldo seguro del archivo y restaura una copia válida o renómbralo; luego reinicia y vuelve a emparejar la estación.";

#[cfg(windows)]
const OTHER_USER_ACTION: &str = "Los archivos protegidos pertenecen a otro usuario de Windows. No se cambiaron los permisos: cierra Bridge, inicia la sesión de caja correcta y ejecuta 'print-bridge repair-acl --account <usuario-de-caja>' como administrador con esa sesión activa.";

/// Reads the settings file, tolerating every way it can be absent or broken.
///
/// A corrupt file must never stop the bridge from booting: the till would lose
/// printing over a JSON typo. It falls back to defaults and logs loudly, the
/// same posture as `tls_material`.
fn load_from_disk() -> (Settings, Option<ConfigReadIssue>) {
    let Some(path) = settings_path() else {
        tracing::warn!("no data directory resolvable; running with in-memory settings");
        return (Settings::default(), None);
    };
    match std::fs::read(&path) {
        Ok(bytes) => match serde_json::from_slice::<Settings>(&bytes) {
            Ok(s) => (s, None),
            Err(e) => {
                tracing::error!(path = %path.display(), err = %e, "config.json does not parse; starting from defaults");
                (Settings::default(), Some(ConfigReadIssue::Malformed))
            }
        },
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (Settings::default(), None),
        Err(e) => {
            tracing::error!(path = %path.display(), err = %e, "config.json unreadable; starting from defaults");
            (Settings::default(), Some(ConfigReadIssue::Unreadable))
        }
    }
}

/// Writes the settings atomically: a half-written `config.json` would take the
/// station token with it and the till would silently stop printing remotely.
fn save_to_disk(settings: &Settings, acl_user_sid: Option<&str>) -> BridgeResult<()> {
    let Some(path) = settings_path() else {
        return Err(BridgeError::Config(
            "no hay carpeta de datos donde guardar la configuración".into(),
        ));
    };
    if let Some(parent) = path.parent() {
        #[cfg(windows)]
        {
            let sid = acl_user_sid.ok_or_else(|| {
                BridgeError::Config("config security repair requires an interactive user".into())
            })?;
            crate::windows_acl::protect_data_dir_for_user(parent, sid)?;
        }
        #[cfg(not(windows))]
        let _ = acl_user_sid;
        std::fs::create_dir_all(parent)?;
    }
    let body = serde_json::to_vec_pretty(settings)
        .map_err(|e| BridgeError::Config(format!("serializar configuración: {e}")))?;

    let tmp = path.with_extension("json.tmp");
    {
        let mut file = std::fs::File::create(&tmp)?;
        #[cfg(windows)]
        crate::windows_acl::protect_file_for_user(
            &tmp,
            acl_user_sid.expect("preflight required a Windows SID"),
        )?;
        file.write_all(&body)?;
        file.sync_all()?;
    }
    std::fs::rename(&tmp, &path)?;
    Ok(())
}

/// Process-wide settings, shared by the local server, the relay and the UI.
///
/// A single `RwLock` and not a channel per consumer: reads are constant and
/// cheap (every WS frame checks the auth mode), writes happen when someone
/// pairs — twice in the life of an install.
#[derive(Clone)]
pub struct SettingsStore {
    inner: Arc<RwLock<Settings>>,
    persist: bool,
    security_issue: Option<String>,
    #[cfg(windows)]
    acl_user_sid: Option<String>,
}

#[cfg(windows)]
pub(crate) fn provision_service_settings(dir: &std::path::Path) -> std::io::Result<()> {
    let settings = Settings {
        local_secret: Some(
            generate_secret().map_err(|_| std::io::Error::other("secure random unavailable"))?,
        ),
        ..Settings::default()
    };
    let mut file = std::fs::File::create_new(dir.join("config.json"))?;
    serde_json::to_writer_pretty(&mut file, &settings)?;
    file.sync_all()
}

// A service handover is not first-run enrollment. Read once, fail closed,
// and never write new credentials during an upgrade or recovery.
#[cfg(any(test, windows))]
pub(crate) fn read_for_service(path: &std::path::Path) -> std::io::Result<Settings> {
    let invalid = || {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "invalid station credentials",
        )
    };
    let settings: Settings =
        serde_json::from_slice(&std::fs::read(path)?).map_err(|_| invalid())?;
    let blank = |s: &str| s.trim().is_empty();
    if settings.local_secret.as_deref().is_none_or(blank)
        || settings.station_token.is_some() != settings.station_id.is_some()
        || settings.station_token.as_deref().is_some_and(blank)
        || settings.station_id.as_deref().is_some_and(blank)
    {
        return Err(invalid());
    }
    Ok(settings)
}

impl SettingsStore {
    /// Session zero must not discover a cashier or silently replace lost credentials.
    #[cfg(windows)]
    pub fn load_for_service() -> std::io::Result<Self> {
        let sid = crate::windows_acl::handoff::verify_service_dir()?;
        let path =
            settings_path().ok_or_else(|| std::io::Error::other("missing machine folder"))?;
        let settings = read_for_service(&path)?;
        Ok(Self::finish_load(settings, None, Some(sid)))
    }

    /// Loads from disk and makes sure a local secret exists.
    ///
    /// Generating it here — at boot, not at first use — is what makes the
    /// secure default real: an install that has never been configured still
    /// comes up with a secret ready for the web to present.
    pub fn load() -> Self {
        #[cfg(windows)]
        let acl = {
            // CI has no cashier session. The override is compiled out of
            // release builds and only applies to an isolated data directory.
            #[cfg(debug_assertions)]
            let fixture_sid = std::env::var("GOURMELYPRINT_ACL_TEST_SID")
                .ok()
                .filter(|_| std::env::var_os("GOURMELYPRINT_DATA_DIR").is_some());
            #[cfg(not(debug_assertions))]
            let fixture_sid: Option<String> = None;
            fixture_sid
                .map(Ok)
                .unwrap_or_else(crate::windows_acl::interactive_user_sid)
        }
        .and_then(|sid| {
            let dir = data_dir().ok_or_else(|| {
                std::io::Error::new(std::io::ErrorKind::NotFound, "data directory unavailable")
            })?;
            crate::windows_acl::protect_data_dir_for_user(&dir, &sid)?;
            Ok(sid)
        });
        #[cfg(windows)]
        return Self::load_with_acl(acl);
        #[cfg(not(windows))]
        Self::load_with_acl(())
    }

    #[cfg(windows)]
    fn load_with_acl(acl: std::io::Result<String>) -> Self {
        let (settings, read_issue) = load_from_disk();
        let other_user = acl
            .as_ref()
            .err()
            .and_then(|error| error.get_ref())
            .is_some_and(|error| error.is::<crate::windows_acl::ProtectedUserMismatch>());
        let acl_error = acl.as_ref().err().map(|e| e.to_string());
        let acl_user_sid = acl.ok();
        let security_issue = if other_user {
            Some(OTHER_USER_ACTION.to_string())
        } else {
            match (acl_error.is_some(), read_issue) {
                (true, _) | (_, Some(ConfigReadIssue::Unreadable)) => {
                    Some(ACL_REPAIR_ACTION.to_string())
                }
                (false, Some(ConfigReadIssue::Malformed)) => {
                    Some(MALFORMED_CONFIG_ACTION.to_string())
                }
                (false, None) => None,
            }
        };
        if let Some(error) = acl_error {
            tracing::error!(%error, "Windows credential ACL migration failed; preserving existing files read-only");
        }
        Self::finish_load(settings, security_issue, acl_user_sid)
    }

    #[cfg(not(windows))]
    fn load_with_acl(_: ()) -> Self {
        let (settings, _) = load_from_disk();
        Self::finish_load(settings, None)
    }

    fn finish_load(
        mut settings: Settings,
        security_issue: Option<String>,
        #[cfg(windows)] acl_user_sid: Option<String>,
    ) -> Self {
        #[cfg(windows)]
        let mut security_issue = security_issue;
        if settings.local_secret.is_none() {
            match generate_secret() {
                Ok(secret) => {
                    settings.local_secret = Some(secret);
                    if security_issue.is_none() {
                        #[cfg(windows)]
                        let sid = acl_user_sid.as_deref();
                        #[cfg(not(windows))]
                        let sid = None;
                        if let Err(e) = save_to_disk(&settings, sid) {
                            // Not fatal: the bridge runs with an in-memory secret
                            // and the POS keeps printing through the origin check.
                            // It just has to be re-issued on the next boot.
                            tracing::error!(err = %e, "could not persist the generated local secret");
                            #[cfg(windows)]
                            {
                                security_issue = Some(ACL_REPAIR_ACTION.to_string());
                            }
                        }
                    }
                }
                Err(e) => tracing::error!(err = %e, "could not generate the local secret"),
            }
        }
        Self {
            inner: Arc::new(RwLock::new(settings)),
            persist: true,
            security_issue,
            #[cfg(windows)]
            acl_user_sid,
        }
    }

    /// In-memory store: nothing is read from or written to disk.
    ///
    /// Not `#[cfg(test)]` because the integration tests under `tests/` link
    /// against the library compiled *without* `cfg(test)`, and they are exactly
    /// the ones that need to pin an auth mode without touching `%PROGRAMDATA%`
    /// on the machine running them.
    pub fn in_memory(settings: Settings) -> Self {
        Self {
            inner: Arc::new(RwLock::new(settings)),
            persist: false,
            security_issue: None,
            #[cfg(windows)]
            acl_user_sid: None,
        }
    }

    pub fn security_issue(&self) -> Option<&str> {
        self.security_issue.as_deref()
    }

    #[cfg(test)]
    pub(crate) fn with_security_issue(mut self, detail: &str) -> Self {
        self.security_issue = Some(detail.to_string());
        self
    }

    /// A snapshot. Callers get a clone rather than a guard so a slow consumer
    /// can never hold the lock across an await point.
    pub fn snapshot(&self) -> Settings {
        match self.inner.read() {
            Ok(g) => g.clone(),
            // A poisoned lock means another thread panicked mid-write. The data
            // is still readable and losing printing over it helps nobody.
            Err(poisoned) => poisoned.into_inner().clone(),
        }
    }

    /// Mutates and persists in one step. The in-memory copy is only updated
    /// when the write succeeded, so what the process believes and what survives
    /// a restart cannot drift.
    pub fn update(&self, f: impl FnOnce(&mut Settings)) -> BridgeResult<Settings> {
        let mut guard = match self.inner.write() {
            Ok(g) => g,
            Err(poisoned) => poisoned.into_inner(),
        };
        let mut next = guard.clone();
        f(&mut next);
        if let Some(issue) = &self.security_issue {
            return Err(BridgeError::Config(issue.clone()));
        }
        if self.persist {
            #[cfg(windows)]
            let sid = self.acl_user_sid.as_deref();
            #[cfg(not(windows))]
            let sid = None;
            save_to_disk(&next, sid)?;
        }
        *guard = next.clone();
        Ok(next)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn in_memory_store_updates_without_a_data_directory() {
        let store = SettingsStore::in_memory(Settings::default());
        store
            .update(|settings| settings.station_token = Some("station-a".into()))
            .expect("in-memory update");
        assert_eq!(store.snapshot().station_token.as_deref(), Some("station-a"));
    }

    #[test]
    fn server_url_falls_back_and_trims() {
        let mut s = Settings::default();
        assert_eq!(s.server_url(), DEFAULT_SERVER_URL);
        s.server_url = Some("  https://api.example.com/  ".into());
        assert_eq!(s.server_url(), "https://api.example.com");
        s.server_url = Some("   ".into());
        assert_eq!(s.server_url(), DEFAULT_SERVER_URL);
    }

    #[test]
    fn station_endpoint_requires_tls_except_for_explicit_loopback() {
        for (input, expected) in [
            ("https://api.example.com/", "https://api.example.com"),
            (" api.example.com ", "https://api.example.com"),
            ("http://localhost:3000/", "http://localhost:3000"),
            ("http://127.0.0.1:3000/", "http://127.0.0.1:3000"),
            ("http://[::1]:3000/", "http://[::1]:3000"),
        ] {
            assert_eq!(
                validated_server_url(input).as_deref(),
                Ok(expected),
                "{input}"
            );
        }
        for input in [
            "http://api.example.com",
            "http://192.0.2.1",
            "http://localhost.evil",
            "https://user:pass@api.example.com",
            "https://api.example.com?token=secret",
            "https://api.example.com#fragment",
            "ftp://api.example.com",
            "",
        ] {
            assert!(validated_server_url(input).is_err(), "accepted {input}");
        }
    }

    #[test]
    fn local_auth_defaults_to_the_safe_value() {
        // The whole point of the change: a fresh install is not permissive.
        assert_eq!(Settings::default().local_auth, LocalAuth::OriginOrSecret);
    }

    #[test]
    fn unknown_fields_do_not_wipe_the_station_token() {
        // A config written by a NEWER bridge must still load on an older one:
        // failing here would drop the pairing and leave the till mute.
        let json = r#"{"stationToken":"tok","somethingFromTheFuture":42}"#;
        let parsed: Settings = serde_json::from_str(json).expect("parse");
        assert_eq!(parsed.station_token.as_deref(), Some("tok"));
        assert!(parsed.is_paired());
    }

    #[test]
    fn generated_secrets_are_unique_and_long() {
        let a = generate_secret().expect("csprng");
        let b = generate_secret().expect("csprng");
        assert_ne!(a, b);
        assert!(a.len() >= 40, "32 bytes base64url should be 43 chars");
    }
}

#[cfg(test)]
mod service_tests {
    #[test]
    fn service_refuses_incomplete_pairing_without_rewriting_original_bytes() {
        let path = std::env::temp_dir().join(format!("bridge-transfer-{}", uuid::Uuid::new_v4()));
        for original in [
            r#"{"stationToken":"fixture"}"#,
            r#"{"stationToken":"fixture","localSecret":null}"#,
            r#"{"localSecret":"  "}"#,
            r#"{"localSecret":"valid","stationId":"a"}"#,
            "{",
        ] {
            std::fs::write(&path, original).unwrap();
            assert!(super::read_for_service(&path).is_err());
            assert_eq!(std::fs::read(&path).unwrap(), original.as_bytes());
        }
        let original = r#"{"stationToken":"fixture","localSecret":"valid","stationId":"a","defaultPrinter":"Lab"}"#;
        std::fs::write(&path, original).unwrap();
        let read = super::read_for_service(&path).unwrap();
        assert!(read.is_paired());
        assert_eq!(read.default_printer.as_deref(), Some("Lab"));
        assert_eq!(std::fs::read(&path).unwrap(), original.as_bytes());
        std::fs::remove_file(path).unwrap();
    }
}
