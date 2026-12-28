//! Verification and install gates for the Windows print service. No I/O.
use base64::{engine::general_purpose::STANDARD, Engine};
use minisign_verify::{PublicKey, Signature};
use semver::Version;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use uuid::Uuid;

pub const MAX_IMAGE_BYTES: u64 = 128 * 1024 * 1024;
pub const MAX_MANIFEST_BYTES: usize = 64 * 1024;
pub const MAX_SIGNATURE_BYTES: usize = 4096;

type Checked<T> = Result<T, &'static str>;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Feed {
    schema: u8,
    sequence: u64,
    issued_at: u64,
    expires_at: u64,
    stopped: bool,
    // A stop needs no release metadata.
    #[serde(default)]
    stations: Vec<String>,
    #[serde(default)]
    minimum_version: String,
    #[serde(default)]
    version: String,
    #[serde(default)]
    arch: String,
    #[serde(default)]
    size: u64,
    #[serde(default)]
    sha256: String,
    #[serde(default)]
    signature: String,
}

pub struct Manifest {
    pub sequence: u64,
    pub expires_at: u64,
    pub digest: String,
    pub version: String,
    pub size: u64,
    pub sha256: String,
    pub signature: String,
    stations: Vec<String>,
    minimum_version: String,
    arch: String,
    stopped: bool,
}

fn stable(text: &str) -> Checked<Version> {
    Version::parse(text)
        .ok()
        .filter(|v| v.pre.is_empty() && v.build.is_empty())
        .ok_or("expected a stable bridge version")
}

fn armor(b64: &str, lines: usize) -> Checked<String> {
    if b64.len() > MAX_SIGNATURE_BYTES {
        return Err("oversized signature or key");
    }
    let raw = STANDARD
        .decode(b64.trim_end_matches(['\r', '\n']))
        .map_err(|_| "invalid base64")?;
    let text = String::from_utf8(raw).map_err(|_| "invalid minisign text")?;
    if !text.starts_with("untrusted comment: ") || text.lines().count() != lines {
        return Err("invalid minisign envelope");
    }
    Ok(text)
}

fn authenticate(bytes: &[u8], signature: &str, key: &str) -> Checked<()> {
    let key = PublicKey::decode(&armor(key, 2)?).map_err(|_| "invalid update key")?;
    let sig = Signature::decode(&armor(signature, 4)?).map_err(|_| "invalid signature")?;
    key.verify(bytes, &sig, false)
        .map_err(|_| "signature rejected")
}

/// Authenticate a previously installed image offline. The protected installation
/// record, not a remote feed, selects the version and path on a rollback.
pub fn verify_installed(bytes: &[u8], signature: &str, key: &str) -> Checked<()> {
    if bytes.is_empty() || bytes.len() as u64 > MAX_IMAGE_BYTES {
        return Err("invalid image size");
    }
    authenticate(bytes, signature, key)
}

/// Persist (sequence, digest) before acting, including a stop or excluded station.
/// An identical poll is safe while waiting; changed bytes require a new sequence.
pub fn verify_manifest(
    bytes: &[u8],
    signature: &str,
    public_key: &str,
    now_unix: u64,
    floor: Option<(u64, &str)>,
) -> Checked<Manifest> {
    if bytes.is_empty() || bytes.len() > MAX_MANIFEST_BYTES {
        return Err("invalid feed size");
    }
    authenticate(bytes, signature, public_key)?;
    // Serde also accepts structs as positional arrays; this wire format does not.
    if !bytes.trim_ascii_start().starts_with(b"{") {
        return Err("expected a manifest object");
    }
    let f: Feed = serde_json::from_slice(bytes).map_err(|_| "invalid update manifest")?;
    if f.schema != 1
        || f.sequence == 0
        || f.issued_at > now_unix.saturating_add(300)
        || f.expires_at <= now_unix
        || f.expires_at <= f.issued_at
        || f.expires_at - f.issued_at > 7 * 86400
    {
        return Err("unsupported or stale update manifest");
    }
    let digest = format!("{:x}", Sha256::digest(bytes));
    if let Some((sequence, previous)) = floor {
        if f.sequence < sequence || (f.sequence == sequence && previous != digest) {
            return Err("update manifest replay");
        }
    }
    if !f.stopped {
        if stable(&f.minimum_version)? >= stable(&f.version)?
            || !matches!(f.arch.as_str(), "x86" | "x86_64" | "aarch64")
            || !(1..=MAX_IMAGE_BYTES).contains(&f.size)
            || f.sha256.len() != 64
            || !f.sha256.bytes().all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f'))
            || f.stations.is_empty()
            || f.stations.iter().any(|id| {
                !matches!(Uuid::parse_str(id), Ok(uuid) if !uuid.is_nil() && uuid.to_string() == *id)
            })
        {
            return Err("invalid update offer");
        }
        Signature::decode(&armor(&f.signature, 4)?).map_err(|_| "bad image signature format")?;
    }

    Ok(Manifest {
        sequence: f.sequence,
        expires_at: f.expires_at,
        digest,
        version: f.version,
        size: f.size,
        sha256: f.sha256,
        signature: f.signature,
        stations: f.stations,
        minimum_version: f.minimum_version,
        arch: f.arch,
        stopped: f.stopped,
    })
}

impl Manifest {
    pub fn eligible(&self, station_id: &str, current: &str, arch: &str) -> bool {
        if self.stopped || self.arch != arch || !self.stations.iter().any(|id| id == station_id) {
            return false;
        }
        matches!(
            (stable(&self.minimum_version), stable(current), stable(&self.version)),
            (Ok(minimum), Ok(installed), Ok(target)) if minimum <= installed && installed < target
        )
    }

    pub fn verify_image(&self, bytes: &[u8], public_key: &str) -> Checked<()> {
        if self.stopped
            || self.size != bytes.len() as u64
            || self.sha256 != format!("{:x}", Sha256::digest(bytes))
        {
            return Err("image does not match signed offer");
        }
        verify_installed(bytes, &self.signature, public_key)
    }
}

// The worker checks its own monotonic last-print time under the ingress
// lock. The supervisor only knows elapsed service time and spooler state.
pub(crate) fn required_idle(minute: u16) -> u64 {
    if closing(minute) {
        1800
    } else {
        600
    }
}

pub(crate) fn closing(minute: u16) -> bool {
    minute < 30 || (22 * 60 + 30..1440).contains(&minute)
}

/// `missed_window` must be backed by today's Windows boot or wake and prior record.
pub fn quiet_window(
    local_minute: u16,
    uptime_secs: u64,
    since_print_secs: u64,
    open_work: bool,
    queue_empty: Option<bool>,
    missed_window: bool,
) -> bool {
    let idle = required_idle(local_minute);
    let normal = (3 * 60..12 * 60).contains(&local_minute);
    let opening = (12 * 60..17 * 60 + 30).contains(&local_minute) && uptime_secs < 1800;
    (normal || (missed_window && (opening || closing(local_minute))))
        && uptime_secs >= idle
        && since_print_secs >= idle
        && !open_work
        && queue_empty == Some(true)
}
