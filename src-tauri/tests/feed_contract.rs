//! The publisher is JavaScript and the shop's program is Rust. Read what the
//! first one writes with the code that decides an update.
use print_bridge_lib::update_policy::verify_manifest;

#[test]
fn the_program_accepts_what_the_publisher_writes() {
    let Ok(folder) = std::env::var("GOURMELY_FEED_FIXTURE").map(std::path::PathBuf::from) else {
        println!("run through tests/feed.test.mjs");
        return;
    };
    let key = std::env::var("GOURMELY_FEED_KEY").unwrap();
    let station = std::env::var("GOURMELY_FEED_STATION").unwrap();
    let read = |name: &str| std::fs::read(folder.join(name)).unwrap();
    let bytes = read("next-00000005.json");
    let signature = String::from_utf8(read("next-00000005.json.sig")).unwrap();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let offer = verify_manifest(&bytes, &signature, &key, now, None).unwrap();
    assert!(offer.eligible(&station, "0.2.0", "x86_64"));
    assert!(!offer.eligible(&station, "0.2.1", "x86_64"));
    assert!(!offer.eligible("3af76e37-6db6-44ac-9f1e-08a098ac9cf5", "0.2.0", "x86_64"));
    offer
        .verify_image(&read("service-x86_64.exe"), &key)
        .unwrap();
    assert!(verify_manifest(&bytes, &signature, &key, now + 8 * 86400, None).is_err());
}
