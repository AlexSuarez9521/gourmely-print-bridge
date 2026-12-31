//! Offline integration: the local Tauri CLI signs disposable, non-executable bytes.
#[path = "../src/update_policy.rs"]
mod update_policy;

use serde_json::json;
use sha2::{Digest, Sha256};
use std::{fs, path::PathBuf, process::Command};
use update_policy::*;

const STATION: &str = "2af76e37-6db6-44ac-9f1e-08a098ac9cf5";
const NOW: u64 = 1_800_000_000;
const IMAGE: &[u8] = b"synthetic test image";

#[test]
fn normal_window_and_missed_window_respect_quiet_time_and_sales() {
    for (minute, ordinary, missed) in [
        (179, false, false),
        (180, true, true),
        (719, true, true),
        (720, false, true),
        (1019, false, true),
        (1020, false, true),
        (1380, false, false),
        (1440, false, false),
    ] {
        for (catch_up, allowed) in [(false, ordinary), (true, missed)] {
            assert_eq!(
                quiet_window(minute, 600, 600, false, Some(true), catch_up),
                allowed
            );
            assert!(!quiet_window(minute, 599, 600, false, Some(true), catch_up));
            assert!(!quiet_window(minute, 600, 599, false, Some(true), catch_up));
            assert!(!quiet_window(minute, 600, 600, true, Some(true), catch_up));
            for queue in [None, Some(false)] {
                assert!(!quiet_window(minute, 600, 600, false, queue, catch_up));
            }
        }
    }
}

struct Lab(PathBuf);

impl Lab {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!("policy-{}", uuid::Uuid::new_v4()));
        #[cfg_attr(windows, allow(unused_mut))]
        let mut builder = fs::DirBuilder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        builder.create(&dir).unwrap();
        let lab = Self(dir);
        for key in ["first.key", "other.key"] {
            lab.signer(&["generate", "--ci", "-p", "", "-w", key]);
        }
        lab
    }

    fn signer(&self, args: &[&str]) {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../node_modules");
        let cli = if cfg!(windows) {
            "@tauri-apps/cli/tauri.js"
        } else {
            ".bin/tauri"
        };
        let status = Command::new("node")
            .current_dir(&self.0)
            .env_remove("TAURI_SIGNING_PRIVATE_KEY")
            .env_remove("TAURI_SIGNING_PRIVATE_KEY_PASSWORD")
            .env_remove("TAURI_SIGNING_PRIVATE_KEY_PATH")
            .arg(root.join(cli))
            .arg("signer")
            .args(args)
            .output()
            .expect("install the repository dev dependencies before testing")
            .status;
        assert!(status.success(), "local Tauri signer failed: {status}");
    }

    fn sign(&self, data: &[u8], key: &str) -> String {
        fs::write(self.0.join("fixture"), data).unwrap();
        self.signer(&["sign", "-f", key, "-p", "", "fixture"]);
        fs::read_to_string(self.0.join("fixture.sig")).unwrap()
    }
}

impl Drop for Lab {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).unwrap();
    }
}

#[test]
fn authenticated_feed_and_independent_image_signature() {
    let lab = Lab::new();
    let public = fs::read_to_string(lab.0.join("first.key.pub")).unwrap();
    let image_sig = lab.sign(IMAGE, "first.key");
    let wrong = lab.sign(IMAGE, "other.key");
    let offer = json!({
        "schema":1, "sequence":7, "issued_at":NOW, "expires_at":NOW + 3600,
        "stopped":false, "stations":[STATION], "arch":"x86_64",
        "version":"0.2.10", "minimum_version":"0.2.0", "size":IMAGE.len(),
        "sha256":format!("{:x}", Sha256::digest(IMAGE)), "signature":image_sig,
    });
    let data = serde_json::to_vec(&offer).unwrap();
    let sig = lab.sign(&data, "first.key");
    let read =
        |bytes: &[u8], signature: &str| verify_manifest(bytes, signature, &public, NOW, None);
    let accepted = read(&data, &sig).unwrap();
    assert_eq!(accepted.expires_at, NOW + 3600);
    assert!(accepted.eligible(STATION, "0.2.0", "x86_64"));
    assert!(accepted.eligible(STATION, "0.2.9", "x86_64"));
    assert!(!accepted.eligible(STATION, "0.1.9", "x86_64"));
    assert!(!accepted.eligible(STATION, "0.2.10", "x86_64"));
    assert!(!accepted.eligible(STATION, "0.3.0", "x86_64"));
    assert!(!accepted.eligible(STATION, "0.2.0", "aarch64"));
    assert!(!accepted.eligible(&uuid::Uuid::new_v4().to_string(), "0.2.0", "x86_64"));
    assert!(accepted.verify_image(IMAGE, &public).is_ok());
    assert!(accepted.verify_image(&[1; IMAGE.len()], &public).is_err());
    assert!(verify_installed(IMAGE, &wrong, &public).is_err());
    assert!(verify_installed(IMAGE, &image_sig, &public).is_ok());
    assert!(read(&data, &lab.sign(&data, "other.key")).is_err());
    assert!(read(&[data.as_slice(), b" "].concat(), &sig).is_err());
    assert!(read(&data, "not base64").is_err());
    assert!(verify_manifest(&data, &sig, &public, NOW - 300, None).is_ok());
    assert!(verify_manifest(&data, &sig, &public, NOW - 301, None).is_err());
    assert!(verify_manifest(&data, &sig, &public, NOW + 3600, None).is_err());
    let retry = Some((accepted.sequence, accepted.digest.as_str()));
    assert!(verify_manifest(&data, &sig, &public, NOW, retry).is_ok());
    let stop =
        json!({"schema":1,"sequence":8,"issued_at":NOW,"expires_at":NOW+3600,"stopped":true});
    let bytes = serde_json::to_vec(&stop).unwrap();
    let paused = read(&bytes, &lab.sign(&bytes, "first.key")).unwrap();
    assert!(!paused.eligible(STATION, "0.2.0", "x86_64"));
    let floor = Some((paused.sequence, paused.digest.as_str()));
    assert!(verify_manifest(&data, &sig, &public, NOW, floor).is_err());
    assert!(verify_manifest(&data, &sig, &public, NOW, Some((7, &paused.digest))).is_err());

    let mut complete_stop = offer.clone();
    complete_stop["stopped"] = json!(true);
    let bytes = serde_json::to_vec(&complete_stop).unwrap();
    let paused = read(&bytes, &lab.sign(&bytes, "first.key")).unwrap();
    assert!(!paused.eligible(STATION, "0.2.0", "x86_64"));
    assert!(paused.verify_image(IMAGE, &public).is_err());

    let positional = json!([1, 8, NOW, NOW + 3600, true]);
    let bytes = serde_json::to_vec(&positional).unwrap();
    assert!(
        read(&bytes, &lab.sign(&bytes, "first.key")).is_err(),
        "expected JSON object"
    );

    for (field, invalid) in [
        ("url", json!("https://example.invalid/")),
        ("version", json!("0.3.0+patch")),
        ("stations", json!(["*"])),
        ("expires_at", json!(NOW + 604801)),
    ] {
        let mut bad = offer.clone();
        bad[field] = invalid;
        let bytes = serde_json::to_vec(&bad).unwrap();
        assert!(
            read(&bytes, &lab.sign(&bytes, "first.key")).is_err(),
            "{field}"
        );
    }
    for (field, value) in [
        ("size", json!(IMAGE.len() + 1)),
        ("sha256", json!("a".repeat(64))),
        ("signature", json!(wrong)),
    ] {
        let mut bad = offer.clone();
        bad[field] = value;
        let bytes = serde_json::to_vec(&bad).unwrap();
        let manifest = read(&bytes, &lab.sign(&bytes, "first.key")).unwrap();
        assert!(manifest.verify_image(IMAGE, &public).is_err(), "{field}");
    }
}

#[test]
fn evening_boot_and_close_are_bounded_and_require_real_idle() {
    for minute in [17 * 60 + 10, 17 * 60 + 29] {
        assert!(quiet_window(minute, 600, 600, false, Some(true), true));
        assert!(!quiet_window(minute, 600, 599, false, Some(true), true));
        assert!(!quiet_window(minute, 1800, 1800, false, Some(true), true));
    }
    for minute in [17 * 60 + 30, 19 * 60, 22 * 60 + 29, 30] {
        assert!(!quiet_window(minute, 600, 600, false, Some(true), true));
        assert!(!quiet_window(minute, 21600, 21600, false, Some(true), true));
    }
    for minute in [22 * 60 + 30, 22 * 60 + 59, 23 * 60, 0, 29] {
        for (work, empty, idle, allowed) in [
            (false, Some(true), 1800, true),
            (false, Some(true), 1799, false),
            (true, Some(true), 1800, false),
            (false, None, 1800, false),
            (false, Some(false), 1800, false),
        ] {
            assert_eq!(
                quiet_window(minute, 21600, idle, work, empty, true),
                allowed
            );
            assert!(!quiet_window(minute, 21600, idle, work, empty, false));
        }
    }
}
