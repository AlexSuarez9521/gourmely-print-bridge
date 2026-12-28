//! The socket tests bind only an ephemeral IPv4 loopback port. No signer needed.
use print_bridge_lib::update_policy;
use reqwest::Url;
use std::time::Duration;
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::TcpListener,
    task::JoinHandle,
    time::timeout,
};

#[path = "../src/update_feed.rs"]
pub mod update_feed;
use update_feed::{allowed_redirect, image_name, FeedClient, BASE};

#[test]
fn destinations_are_fixed_and_only_one_github_asset_hop_is_allowed() {
    assert!(FeedClient::new().is_ok());
    assert_eq!(
        BASE,
        "https://github.com/AlexSuarez9521/gourmely-print-bridge/releases/download/service-feed/"
    );
    for arch in ["x86_64", "aarch64", "x86"] {
        assert_eq!(image_name(arch).unwrap(), format!("service-{arch}.exe"));
    }
    assert!(image_name("../other").is_err());
    let github = Url::parse(&format!("{BASE}service.json?poll=123")).unwrap();
    let asset = Url::parse("https://release-assets.githubusercontent.com/asset?x=123").unwrap();
    let first = std::slice::from_ref(&github);
    assert!(allowed_redirect(first, &asset));
    assert!(!allowed_redirect(&[github.clone(), asset.clone()], &asset));
    assert!(!allowed_redirect(std::slice::from_ref(&asset), &asset));
    for to in [
        "http://release-assets.githubusercontent.com/asset",
        "https://release-assets.githubusercontent.com:444/asset",
        "https://guest@release-assets.githubusercontent.com/asset",
        "https://release-assets.githubusercontent.com.invalid/asset",
        "https://github.com/anything",
        "https://127.0.0.1/asset",
    ] {
        assert!(!allowed_redirect(first, &Url::parse(to).unwrap()), "{to}");
    }
}

async fn serve(responses: Vec<String>) -> (FeedClient, JoinHandle<Vec<String>>) {
    let socket = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = socket.local_addr().unwrap().port();
    let task = tokio::spawn(async move {
        let mut paths = Vec::new();
        for response in responses {
            let (stream, _) = socket.accept().await.unwrap();
            let mut reader = BufReader::new(stream);
            let mut request = String::new();
            while !request.ends_with("\r\n\r\n") {
                assert_ne!(reader.read_line(&mut request).await.unwrap(), 0);
            }
            let headers = request.to_ascii_lowercase();
            assert!(headers.contains("\r\ncache-control: no-cache, no-store\r\n"));
            assert!(headers.contains("\r\naccept-encoding: identity\r\n"));
            for sensitive in ["authorization:", "cookie:", "referer:"] {
                assert!(!headers.contains(sensitive));
            }
            paths.push(request.split_ascii_whitespace().nth(1).unwrap().to_string());
            if response.is_empty() {
                tokio::time::sleep(Duration::from_millis(800)).await;
            } else {
                let _ = reader.get_mut().write_all(response.as_bytes()).await;
            }
        }
        paths
    });
    (FeedClient::loopback(port, Duration::from_millis(400)), task)
}

fn ok(body: &str) -> String {
    format!(
        "HTTP/1.1 200 OK\r\nDate: Thu, 01 Jan 1970 00:00:01 GMT\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    )
}

async fn rejected(responses: Vec<String>) -> (&'static str, Vec<String>) {
    let (client, task) = serve(responses).await;
    timeout(Duration::from_secs(3), async {
        let error = client
            .manifest("invalid key", 1, None)
            .await
            .err()
            .expect("must not accept");
        (error, task.await.unwrap())
    })
    .await
    .unwrap()
}

#[tokio::test]
async fn reads_both_uncached_assets_then_rejects_invalid_authentication() {
    let (error, paths) = rejected(vec![ok("{}"), ok("invalid signature")]).await;
    assert_eq!(error, "invalid base64");
    assert!(paths[0].starts_with("/service.json?poll="));
    assert!(paths[1].starts_with("/service.json.sig?poll="));
    assert_ne!(
        paths[0].split_once('?').unwrap().1,
        paths[1].split_once('?').unwrap().1
    );
}

#[tokio::test]
async fn refuses_errors_redirects_partial_bodies_and_stalled_servers() {
    for response in [
        "HTTP/1.1 404 Missing\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 206 Partial\r\nContent-Length: 2\r\n\r\n{}",
        "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/private\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n{}",
        "",
    ] {
        let (error, paths) = rejected(vec![response.into()]).await;
        assert_eq!(paths.len(), 1);
        assert!(matches!(
            error,
            "feed unavailable" | "feed response rejected" | "incomplete feed body"
        ));
    }
}

#[tokio::test]
async fn rejects_oversized_assets_with_and_without_content_length() {
    let declared = "HTTP/1.1 200 OK\r\nContent-Length: 65537\r\n\r\n";
    assert_eq!(
        rejected(vec![declared.into()]).await.0,
        "feed asset too large"
    );
    let chunked = format!(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1000\r\n{}\r\n1\r\nx\r\n0\r\n\r\n",
        "a".repeat(4096)
    );
    assert_eq!(
        rejected(vec![ok(&"x".repeat(65536)), chunked]).await.0,
        "feed asset too large"
    );
}

#[tokio::test]
async fn the_clock_must_agree_with_both_responses_before_authentication() {
    let fresh = "Date: Sun, 06 Nov 1994 08:49:37 GMT\r\n";
    for suspect in [
        "",
        "Date: invalid\r\n",
        "Date: Sun, 06 Nov 1994 08:39:37 GMT\r\n",
        "Date: Sun, 06 Nov 1994 09:49:37 GMT\r\n",
        "Date: Sun, 06 Nov 1994 08:49:37 GMT\r\nDate: Sun, 06 Nov 1994 08:49:37 GMT\r\n",
        fresh,
    ] {
        let dated = |date: &str| ok("{}").replace("Date: Thu, 01 Jan 1970 00:00:01 GMT\r\n", date);
        let (client, task) = serve(vec![dated(fresh), dated(suspect)]).await;
        let error = client
            .manifest("invalid key", 784111777, None)
            .await
            .err()
            .unwrap();
        assert_eq!(task.await.unwrap().len(), 2);
        assert_eq!(
            error,
            if suspect == fresh {
                "invalid base64"
            } else {
                "untrusted feed clock"
            }
        );
    }
}
