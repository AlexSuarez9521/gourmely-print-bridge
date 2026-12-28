//! Signed service assets. Only the release publisher chooses the bytes; no
//! address, command, filename or credential comes from station state or JSON.
use crate::update_policy::{
    self, Manifest, MAX_IMAGE_BYTES, MAX_MANIFEST_BYTES, MAX_SIGNATURE_BYTES,
};
use reqwest::{header, redirect, Client, ClientBuilder, StatusCode, Url};
use std::time::{Duration, Instant, UNIX_EPOCH};

pub(crate) const BASE: &str =
    "https://github.com/AlexSuarez9521/gourmely-print-bridge/releases/download/service-feed/";

pub(crate) fn image_name(arch: &str) -> Result<&'static str, &'static str> {
    match arch {
        "x86_64" => Ok("service-x86_64.exe"),
        "aarch64" => Ok("service-aarch64.exe"),
        "x86" => Ok("service-x86.exe"),
        _ => Err("unsupported service architecture"),
    }
}

pub(crate) fn allowed_redirect(previous: &[Url], target: &Url) -> bool {
    matches!(previous, [origin] if origin.as_str().starts_with(BASE))
        && target.scheme() == "https"
        && target.host_str() == Some("release-assets.githubusercontent.com")
        && target.port_or_known_default() == Some(443)
        && target.username().is_empty()
        && target.password().is_none()
        && target.fragment().is_none()
}

fn builder() -> ClientBuilder {
    Client::builder()
        .use_rustls_tls()
        .no_proxy()
        .referer(false)
        .user_agent("GourmelyPrint-Service")
        .connect_timeout(Duration::from_secs(5))
        .read_timeout(Duration::from_secs(10))
        .no_gzip()
        .no_brotli()
        .no_deflate()
        .no_zstd()
        .redirect(redirect::Policy::custom(|attempt| {
            if allowed_redirect(attempt.previous(), attempt.url()) {
                attempt.follow()
            } else {
                attempt.stop()
            }
        }))
}

pub struct FeedClient {
    http: Client,
    #[cfg(test)]
    local_port: Option<u16>,
}

impl FeedClient {
    pub fn new() -> Result<Self, &'static str> {
        Ok(Self {
            http: builder()
                .https_only(true)
                .timeout(Duration::from_secs(90))
                .build()
                .map_err(|_| "feed client unavailable")?,
            #[cfg(test)]
            local_port: None,
        })
    }

    #[cfg(test)]
    pub fn loopback(port: u16, timeout: Duration) -> Self {
        Self {
            http: builder().timeout(timeout).build().unwrap(),
            local_port: Some(port),
        }
    }

    async fn fetch(
        &self,
        name: &'static str,
        limit: usize,
        clock: Option<(u64, Instant)>,
    ) -> Result<Vec<u8>, &'static str> {
        let url = format!("{BASE}{name}");
        #[cfg(test)]
        let url = match self.local_port {
            Some(port) => format!("http://127.0.0.1:{port}/{name}"),
            None => url,
        };

        // Redirect URLs can include bearer tokens. Never return reqwest errors,
        // response bodies or URLs to the service log.
        let mut response = self
            .http
            .get(format!("{url}?poll={}", uuid::Uuid::new_v4()))
            .header(header::CACHE_CONTROL, "no-cache, no-store")
            .header(header::ACCEPT_ENCODING, "identity")
            .send()
            .await
            .map_err(|_| "feed unavailable")?;
        if response.status() != StatusCode::OK {
            return Err("feed response rejected");
        }
        if response.content_length().is_some_and(|n| n > limit as u64) {
            return Err("feed asset too large");
        }

        // The final HTTPS response can veto a suspect clock, never authorize
        // a release. A stale cache or missing/ambiguous Date defers the poll.
        let date = response.headers().get_all(header::DATE);
        let mut dates = date.iter();
        let issued = dates
            .next()
            .and_then(|value| value.to_str().ok())
            .and_then(|s| httpdate::parse_http_date(s).ok())
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .filter(|_| dates.next().is_none());
        let received = clock.map(|(now, start)| now.saturating_add(start.elapsed().as_secs()));
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| "incomplete feed body")? {
            if chunk.len() > limit - bytes.len() {
                return Err("feed asset too large");
            }
            bytes
                .try_reserve(chunk.len())
                .map_err(|_| "feed buffer unavailable")?;
            bytes.extend_from_slice(&chunk);
        }
        if bytes.is_empty() {
            return Err("incomplete feed body");
        }
        if received.is_some_and(|now| issued.is_none_or(|date| date.as_secs().abs_diff(now) > 120))
        {
            return Err("untrusted feed clock");
        }
        Ok(bytes)
    }

    pub async fn manifest(
        &self,
        public_key: &str,
        now: u64,
        floor: Option<(u64, &str)>,
    ) -> Result<Manifest, &'static str> {
        let start = Instant::now();
        let bytes = self
            .fetch("service.json", MAX_MANIFEST_BYTES, Some((now, start)))
            .await?;
        let sig = self
            .fetch("service.json.sig", MAX_SIGNATURE_BYTES, Some((now, start)))
            .await?;
        let signature = std::str::from_utf8(&sig).map_err(|_| "invalid feed signature")?;
        let received = now.saturating_add(start.elapsed().as_secs());
        update_policy::verify_manifest(&bytes, signature, public_key, received, floor)
    }

    /// The caller must check station eligibility before downloading and recheck
    /// the feed before switching. Only return bytes verified against this offer.
    pub async fn image(&self, offer: &Manifest, public_key: &str) -> Result<Vec<u8>, &'static str> {
        if !(1..=MAX_IMAGE_BYTES).contains(&offer.size) {
            return Err("invalid image size");
        }
        let name = image_name(std::env::consts::ARCH)?;
        let bytes = self.fetch(name, offer.size as usize, None).await?;
        offer.verify_image(&bytes, public_key)?;
        Ok(bytes)
    }
}
