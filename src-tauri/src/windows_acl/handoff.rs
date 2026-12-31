#[cfg(windows)]
use crate::update_trace::Stage;
use std::io;

#[cfg(test)]
#[allow(clippy::items_after_test_module)]
mod tests {
    use super::*;

    #[test]
    fn cached_value_does_not_prove_a_successful_flush() {
        let mut writes = 0;
        let mut flushes = 0;
        for (cached, healthy) in [(false, false), (true, false), (true, true)] {
            let outcome = checkpoint(
                cached,
                || {
                    writes += 1;
                    Ok(())
                },
                || {
                    flushes += 1;
                    if healthy {
                        Ok(())
                    } else {
                        Err(io::Error::other("flush failed"))
                    }
                },
            );
            assert_eq!(outcome.is_ok(), healthy);
        }
        assert_eq!((writes, flushes), (1, 3));
    }

    #[cfg(windows)]
    #[test]
    fn pins_exclude_previous_and_new_writers_until_the_acl_is_verified() {
        use std::fs::OpenOptions;
        let path = std::env::temp_dir().join(format!("handoff-{}", uuid::Uuid::new_v4()));
        let write = || OpenOptions::new().write(true).open(&path);
        std::fs::write(&path, b"fixture").unwrap();
        let existing = write().unwrap();
        assert!(pin(&path, false).is_err());
        drop(existing);
        let pinned = pin(&path, false).unwrap();
        assert!(write().is_err());
        drop(pinned);
        std::fs::remove_file(path).unwrap();
    }

    #[cfg(windows)]
    #[test]
    fn runtime_pin_allows_publication_but_not_root_replacement() {
        use crate::service_update::Store;
        use std::fs;

        // A/B on the same volume. The reference may succeed on another
        // filesystem: report its result, never use it to waive a failure.
        let unique = || std::env::temp_dir().join(format!("pin-{}", uuid::Uuid::new_v4()));
        let reference = unique();
        fs::create_dir(&reference).unwrap();
        let old = pin(&reference, true).unwrap();
        let result = Store::open(&reference).unwrap().heartbeat(1);
        println!(
            "Migration pin: heartbeat={} stage/os={:?}",
            result.is_ok(),
            crate::update_trace::LAST_STAGE.with(|s| s.take())
        );
        drop(old);
        fs::remove_dir_all(reference).unwrap();

        let root = unique();
        let moved = unique();
        fs::create_dir(&root).unwrap();
        let held = pin_runtime(&root).unwrap();
        let id = directory_id(&held).unwrap();
        assert!(fs::rename(&root, &moved).is_err());
        let mut store = Store::open(&root).unwrap();
        store.heartbeat(1).unwrap();
        store.heartbeat(2).unwrap();
        store.observe(1, "fixture").unwrap();
        store.stage("0.2.1", "fixture", b"inert").unwrap();
        let reopened = Store::open(&root).unwrap();
        assert_eq!(reopened.state.last_alive, Some(2));
        assert_eq!(reopened.state.floor(), Some((1, "fixture")));
        assert!(!reopened.can_try("0.2.1"));
        assert_eq!(fs::read(root.join("engine-a.exe")).unwrap(), b"inert");
        assert_eq!(directory_id(&held).unwrap(), id);
        assert!(fs::rename(&root, &moved).is_err());
        drop(held);
        fs::rename(&root, &moved).unwrap();
        fs::remove_dir_all(moved).unwrap();
    }

    #[test]
    fn clean_install_is_distinct_from_missing_data_during_a_migration() {
        assert!(plan(false, false, false).is_err()); // upgrade
        assert!(plan(false, true, true).is_err()); // missing migration data
        assert_eq!(plan(false, false, true).unwrap(), Setup::Provision);
        assert_eq!(plan(true, false, false).unwrap(), Setup::Inspect);
        assert_eq!(plan(true, true, false).unwrap(), Setup::Inspect);
        assert!(require_fresh_marker(None, "station").is_err());
        assert!(require_fresh_marker(Some("other"), "station").is_err());
        assert!(require_fresh_marker(Some("station"), "station").is_ok());
    }

    #[test]
    fn failed_fresh_write_does_not_poison_a_retry_or_replace_a_station() {
        use std::fs;
        let root = std::env::temp_dir().join(format!("msi-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let live = root.join("station");
        let stage = root.join("stage");
        let install = |fail| {
            checkpoint_directory(
                &live,
                &stage,
                |dir| fs::create_dir(dir),
                |dir| {
                    fs::write(dir.join("config.json"), "fixture")?;
                    if fail {
                        Err(io::Error::other("disk full"))
                    } else {
                        Ok(())
                    }
                },
                |src, dst| fs::rename(src, dst),
            )
        };
        assert!(install(true).is_err());
        assert!(!live.exists() && !stage.exists());
        assert_eq!(plan(live.exists(), false, true).unwrap(), Setup::Provision);
        install(false).unwrap();
        fs::write(live.join("config.json"), "paired").unwrap();
        assert!(install(false).is_err());
        assert_eq!(fs::read(live.join("config.json")).unwrap(), b"paired");
        assert!(!stage.exists());
        fs::remove_file(live.join("config.json")).unwrap();
        fs::remove_dir(live).unwrap();
        fs::remove_dir(root).unwrap();
    }

    #[test]
    fn an_interrupted_update_checkpoint_leaves_no_live_directory() {
        use std::fs;
        let root = std::env::temp_dir().join(format!("update-retry-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let live = root.join("updates");
        let stage = root.join("new");
        let attempt = |error| {
            checkpoint_directory(
                &live,
                &stage,
                |p| fs::create_dir(p),
                |p| {
                    assert_eq!(p, stage);
                    assert!(!live.exists());
                    if error {
                        Err(io::Error::other("failed registry flush"))
                    } else {
                        Ok(())
                    }
                },
                |s, d| fs::rename(s, d),
            )
        };
        assert!(attempt(true).is_err());
        assert!(!stage.exists() && !live.exists());
        attempt(false).unwrap();
        assert!(live.is_dir() && !stage.exists());
        fs::remove_dir(live).unwrap();
        fs::remove_dir(root).unwrap();
    }

    const OLD: &str = "S-1-5-21-1-2-3-1001";
    const SERVICE: &str = "S-1-5-80-12-34-56-78-90";

    #[test]
    fn interrupted_handoff_never_guesses_the_old_user() {
        assert!(cashier(SERVICE, SERVICE, None, true).is_err());
        assert!(cashier(SERVICE, SERVICE, None, false).is_err());
        assert!(cashier(OLD, SERVICE, None, true).is_err());
        assert_eq!(cashier(OLD, SERVICE, None, false).unwrap(), OLD);
        for root in [OLD, SERVICE] {
            for restore in [true, false] {
                assert_eq!(cashier(root, SERVICE, Some(OLD), restore).unwrap(), OLD);
            }
        }
    }

    #[test]
    fn unrelated_principals_cannot_replace_the_cashier() {
        for bad in [
            "",
            "S-1-5-18",
            "S-1-5-32-544",
            "S-1-5-21-1-2-3-1002",
            SERVICE,
        ] {
            assert!(cashier(OLD, SERVICE, Some(bad), true).is_err());
        }
        assert!(cashier("S-1-5-18", SERVICE, None, false).is_err());
    }
}

// A previous attempt may have cached the value but failed to flush it.
// Even on retry, require a durable checkpoint before the first ACL write.
fn checkpoint(
    cached: bool,
    save: impl FnOnce() -> io::Result<()>,
    flush: impl FnOnce() -> io::Result<()>,
) -> io::Result<()> {
    if !cached {
        save()?;
    }
    flush()
}

// The elevated installer takes its target from the existing protected DACL,
// never from a command line, a user-writable file or the elevating account.
fn cashier<'a>(
    owner: &'a str,
    service: &str,
    saved: Option<&'a str>,
    restoring: bool,
) -> io::Result<&'a str> {
    let denied = || io::Error::new(io::ErrorKind::PermissionDenied, "unverified station owner");
    if restoring && saved.is_none() {
        return Err(denied());
    }
    let sid = saved.unwrap_or(owner);
    let valid = sid.strip_prefix("S-1-5-21-").is_some_and(|sub| {
        sub.split('-').count() == 4 && sub.split('-').all(|s| s.parse::<u32>().is_ok())
    });
    if !valid || (owner != sid && owner != service) {
        return Err(denied());
    }
    Ok(sid)
}

#[cfg(windows)]
pub(super) const SERVICE_ACCOUNT: &str = r"NT SERVICE\GourmelyPrint";

#[cfg(windows)]
pub(crate) fn service_sid() -> io::Result<String> {
    let sid = super::account_sid(SERVICE_ACCOUNT)?;
    if !sid.starts_with("S-1-5-80-") {
        return Err(super::ambiguous_acl());
    }
    Ok(sid)
}

// An elevating caller can supply a bogus PROGRAMDATA. Only operate on the
// fixed machine folder returned by Windows, never a caller-selected path.
#[cfg(windows)]
fn machine_dir() -> io::Result<std::path::PathBuf> {
    use std::os::windows::ffi::OsStringExt;
    use windows_sys::Win32::{
        System::Com::CoTaskMemFree,
        UI::Shell::{FOLDERID_ProgramData, SHGetKnownFolderPath},
    };
    let mut raw = std::ptr::null_mut();
    // SAFETY: Windows returns a CoTaskMem-allocated, NUL-terminated wide path.
    let status =
        unsafe { SHGetKnownFolderPath(&FOLDERID_ProgramData, 0, std::ptr::null_mut(), &mut raw) };
    if status < 0 || raw.is_null() {
        return Err(super::ambiguous_acl());
    }
    let folder = unsafe {
        let mut len = 0;
        while *raw.add(len) != 0 {
            len += 1;
        }
        let value = std::ffi::OsString::from_wide(std::slice::from_raw_parts(raw, len));
        CoTaskMemFree(raw.cast());
        value
    };
    let dir = std::path::PathBuf::from(folder).join("GourmelyPrint");
    if crate::config::data_dir().as_ref() != Some(&dir) {
        return Err(super::ambiguous_acl());
    }
    Ok(dir)
}

#[cfg(windows)]
pub(crate) fn verify_service_dir() -> io::Result<String> {
    let dir = machine_dir()?;
    let service = service_sid()?;
    if !super::exists_or_error(&dir)?
        || super::managed_user_sid(&dir)?.as_deref() != Some(&service)
        || !super::exists_or_error(&dir.join("config.json"))?
    {
        return Err(super::ambiguous_acl());
    }
    // Recheck existing protected files before a read. Newly created ledgers
    // inherit the directory ACL; protect_data_dir_for_user pins it on disk.
    super::protect_data_dir_for_user(&dir, &service)?;
    Ok(service)
}

// Use handles, not a second path lookup, for the elevated write. No delete
// sharing, no junctions, no multiply-linked files, no recursive ACL change.
#[cfg(windows)]
fn pin(path: &std::path::Path, directory: bool) -> io::Result<std::fs::File> {
    use windows_sys::Win32::{
        Storage::FileSystem::FILE_SHARE_READ, System::SystemServices::MAXIMUM_ALLOWED,
    };
    // The elevated ACL transaction must exclude prior and new writers.
    open_checked(path, directory, MAXIMUM_ALLOWED, FILE_SHARE_READ)
}

// Not for migration. The supervisor pins the directory for its entire
// lifetime, including atomic publication of children. Keep a real read
// access (not attributes alone), never share DELETE or request ACL writes.
#[cfg(all(windows, any(test, not(debug_assertions))))]
fn pin_runtime(path: &std::path::Path) -> io::Result<std::fs::File> {
    use windows_sys::Win32::Storage::FileSystem::*;
    open_checked(
        path,
        true,
        FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
    )
}

#[cfg(windows)]
fn open_checked(
    path: &std::path::Path,
    directory: bool,
    access: u32,
    sharing: u32,
) -> io::Result<std::fs::File> {
    use std::os::windows::{fs::OpenOptionsExt, io::AsRawHandle};
    use windows_sys::Win32::Storage::FileSystem::*;
    let file = std::fs::OpenOptions::new()
        .access_mode(access)
        .share_mode(sharing)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS)
        .open(path)?;
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    // SAFETY: the handle remains open, info is a writable fixed-size structure.
    if unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } == 0 {
        return Err(io::Error::last_os_error());
    }
    if info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0
        || (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0) != directory
        || (!directory && info.nNumberOfLinks != 1)
    {
        return Err(super::ambiguous_acl());
    }
    Ok(file)
}

#[cfg(windows)]
pub(crate) fn transfer(restore: bool, allow_new: bool) -> io::Result<()> {
    use super::{ambiguous_acl, exists_or_error, managed_user_sid};
    use windows_sys::Win32::System::Registry::RegFlushKey;
    use winreg::{
        enums::{HKEY_LOCAL_MACHINE, KEY_READ, KEY_WOW64_64KEY, KEY_WRITE},
        RegKey,
    };

    if !super::is_elevated()? {
        return Err(ambiguous_acl());
    }
    let dir = machine_dir()?;
    let (key, _) = RegKey::predef(HKEY_LOCAL_MACHINE).create_subkey_with_flags(
        r"SOFTWARE\GourmelyPrint\Migration",
        KEY_READ | KEY_WRITE | KEY_WOW64_64KEY,
    )?;
    const ORIGINAL: &str = "PreviousPrincipal";
    let saved = match key.get_value::<String, _>(ORIGINAL) {
        Ok(value) => Some(value),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => return Err(e),
    };
    const FRESH: &str = "ProvisionedDirectory";
    let flush = || {
        // SAFETY: the local key remains open through this synchronous flush.
        let code = unsafe { RegFlushKey(key.raw_handle().cast()) };
        if code != 0 {
            return Err(super::win_error(code));
        }
        Ok(())
    };
    let service = service_sid()?;
    if !restore {
        let updates = dir.with_file_name("GourmelyPrint.Updates");
        if !exists_or_error(&updates)? {
            publish_private(&updates, &service, |stage| {
                key.set_value("UpdateDirectory", &directory_id(&pin(stage, true)?)?)?;
                flush()
            })?;
        }
        // Do not adopt a directory that existed before the elevated installation.
        flush()?;
        check_update_dir(&key, &updates, pin(&updates, true)?)?;
    }
    if plan(
        exists_or_error(&dir)?,
        saved.is_some(),
        allow_new && !restore,
    )? == Setup::Provision
    {
        return provision(&dir, &service, |file| {
            key.set_value(FRESH, &directory_id(file)?)?;
            flush()
        });
    }
    let root = pin(&dir, true)?;
    let owner = managed_user_sid(&dir)?.ok_or_else(ambiguous_acl)?;
    if saved.is_none() && owner == service {
        // Only the exact directory created at first install can lack a cashier.
        let marker = key.get_value::<String, _>(FRESH)?;
        require_fresh_marker(Some(&marker), &directory_id(&root)?)?;
        // Reinstall a previously provisioned service without inventing a cashier.
        crate::config::read_for_service(&dir.join("config.json"))?;
        return Ok(());
    }
    let previous = cashier(&owner, &service, saved.as_deref(), restore)?;
    let target = if restore { previous } else { &service };
    if !exists_or_error(&dir.join("config.json"))? {
        return Err(ambiguous_acl());
    }
    let mut files = Vec::new();
    for name in super::SENSITIVE_FILES
        .into_iter()
        .chain(["local-print-intents.lock.owner", "print-jobs.lock.owner"])
    {
        let path = dir.join(name);
        if !exists_or_error(&path)? {
            continue;
        }
        let file = pin(&path, false)?;
        if name.ends_with(".lock") {
            file.try_lock()
                .map_err(|_| io::Error::other("stop the existing bridge before handover"))?;
        }
        if managed_user_sid(&path)?.is_some_and(|sid| sid != previous && sid != service) {
            return Err(ambiguous_acl());
        }
        files.push((path, file));
    }
    match key.delete_value(FRESH) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    checkpoint(
        saved.is_some(),
        || key.set_value(ORIGINAL, &previous),
        flush,
    )?;
    // Root first: stop new files from being created by the previous user.
    // Registry checkpoint survives a power loss across any partial transfer.
    super::apply_private_dacl(&dir, target, true, Some(&root))?;
    for (path, file) in &files {
        super::apply_private_dacl(path, target, false, Some(file))?;
    }
    for path in std::iter::once(&dir).chain(files.iter().map(|(p, _)| p)) {
        if managed_user_sid(path)?.as_deref() != Some(target) {
            return Err(ambiguous_acl());
        }
    }
    if restore {
        key.delete_value(ORIGINAL)?;
    }
    Ok(())
}

#[cfg(windows)]
fn check_update_dir(
    key: &winreg::RegKey,
    path: &std::path::Path,
    dir: std::fs::File,
) -> io::Result<std::fs::File> {
    let expected: String = key
        .get_value("UpdateDirectory")
        .inspect_err(|e| Stage::Marker.failed(e))?;
    if directory_id(&dir)? != expected
        || super::managed_user_sid(path)?.as_deref() != Some(&service_sid()?)
    {
        return Err(super::ambiguous_acl());
    }
    Ok(dir)
}

#[cfg(all(windows, not(debug_assertions)))]
pub(crate) fn station_for_update() -> Option<String> {
    // The engine has already verified the directory and currently owns the
    // ledgers. Polling must not re-run startup ACL repair on those files.
    let dir = machine_dir()
        .inspect_err(|e| Stage::Folder.failed(e))
        .ok()?;
    let service = service_sid()
        .inspect_err(|e| Stage::Permissions.failed(e))
        .ok()?;
    let config = dir.join("config.json");
    for path in [&dir, &config] {
        if !super::exists_or_error(path)
            .inspect_err(|e| Stage::Permissions.failed(e))
            .ok()?
            || super::managed_user_sid(path)
                .inspect_err(|e| Stage::Permissions.failed(e))
                .ok()?
                .as_deref()
                != Some(service.as_str())
        {
            Stage::Permissions.mark();
            return None;
        }
    }
    crate::config::read_for_service(&config)
        .inspect_err(|e| Stage::Config.failed(e))
        .ok()?
        .station_id
}

// Never repair or create anything for a log. Without a private folder that
// already belongs to the service there is no log.
#[cfg(all(windows, not(debug_assertions)))]
pub(crate) fn log_dir() -> Option<std::path::PathBuf> {
    let dir = machine_dir().ok()?;
    let owner = super::managed_user_sid(&dir).ok()??;
    (super::exists_or_error(&dir).ok()? && owner == service_sid().ok()?).then_some(dir)
}

#[cfg(all(windows, not(debug_assertions)))]
pub(crate) fn update_dir() -> io::Result<(std::path::PathBuf, std::fs::File)> {
    use winreg::{
        enums::{HKEY_LOCAL_MACHINE, KEY_READ, KEY_WOW64_64KEY},
        RegKey,
    };
    let key = RegKey::predef(HKEY_LOCAL_MACHINE)
        .open_subkey_with_flags(
            r"SOFTWARE\GourmelyPrint\Migration",
            KEY_READ | KEY_WOW64_64KEY,
        )
        .inspect_err(|e| Stage::Registry.failed(e))?;
    let path = machine_dir()
        .inspect_err(|e| Stage::Folder.failed(e))?
        .with_file_name("GourmelyPrint.Updates");
    let pin = pin_runtime(&path).inspect_err(|e| Stage::Pin.failed(e))?;
    let handle = check_update_dir(&key, &path, pin)?;
    Ok((path, handle))
}

#[derive(Debug, Eq, PartialEq)]
enum Setup {
    Provision,
    Inspect,
}

fn plan(exists: bool, checkpointed: bool, allow_new: bool) -> io::Result<Setup> {
    match (exists, checkpointed, allow_new) {
        (true, _, _) => Ok(Setup::Inspect),
        (false, false, true) => Ok(Setup::Provision),
        _ => Err(io::Error::other(
            "missing station directory during migration",
        )),
    }
}

fn require_fresh_marker(marker: Option<&str>, id: &str) -> io::Result<()> {
    if marker == Some(id) {
        Ok(())
    } else {
        Err(io::Error::other("missing migration checkpoint"))
    }
}

#[cfg(windows)]
fn directory_id(file: &std::fs::File) -> io::Result<String> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Storage::FileSystem::{
        GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION,
    };
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    // SAFETY: the live directory handle is pinned throughout the call.
    if unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(format!(
        "{}:{}:{}",
        info.dwVolumeSerialNumber, info.nFileIndexHigh, info.nFileIndexLow
    ))
}

// Never create credentials under the default ProgramData DACL, even briefly.
// CreateDirectoryW fails if an unrelated user raced us to the fixed name.
#[cfg(windows)]
fn provision(
    dir: &std::path::Path,
    service: &str,
    remember: impl FnOnce(&std::fs::File) -> io::Result<()>,
) -> io::Result<()> {
    publish_private(dir, service, |path| {
        crate::config::provision_service_settings(path)?;
        crate::config::read_for_service(&path.join("config.json"))?;
        remember(&pin(path, true)?)
    })
}

// Publish only after the registry identity for this exact directory is durable.
// A crash before publication can leave private staging, never a live orphan.
#[cfg(windows)]
fn publish_private(
    dir: &std::path::Path,
    service: &str,
    prepare: impl FnOnce(&std::path::Path) -> io::Result<()>,
) -> io::Result<()> {
    use windows_sys::Win32::Storage::FileSystem::{MoveFileExW, MOVEFILE_WRITE_THROUGH};
    let staging = dir.with_file_name(format!("GourmelyPrint.setup-{}", uuid::Uuid::new_v4()));
    checkpoint_directory(
        dir,
        &staging,
        |path| create_private_directory(path, service),
        prepare,
        |from, to| {
            let source = super::wide(from.as_os_str());
            let target = super::wide(to.as_os_str());
            // SAFETY: both strings outlive the synchronous move. Same parent;
            // never replace an existing destination, even if empty.
            if unsafe { MoveFileExW(source.as_ptr(), target.as_ptr(), MOVEFILE_WRITE_THROUGH) } == 0
            {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        },
    )
}

fn checkpoint_directory(
    live: &std::path::Path,
    stage: &std::path::Path,
    create: impl FnOnce(&std::path::Path) -> io::Result<()>,
    fill: impl FnOnce(&std::path::Path) -> io::Result<()>,
    publish: impl FnOnce(&std::path::Path, &std::path::Path) -> io::Result<()>,
) -> io::Result<()> {
    create(stage)?;
    let result = fill(stage).and_then(|_| publish(stage, live));
    if result.is_err() {
        // Only our unpublished fixture. Never traverse or remove the live path.
        let _ = std::fs::remove_file(stage.join("config.json"));
        let _ = std::fs::remove_dir(stage);
    }
    result
}

#[cfg(windows)]
fn create_private_directory(dir: &std::path::Path, service: &str) -> io::Result<()> {
    use windows_sys::Win32::{
        Foundation::LocalFree,
        Security::{
            Authorization::{
                ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
            },
            SECURITY_ATTRIBUTES,
        },
        Storage::FileSystem::CreateDirectoryW,
    };
    let name = super::wide(dir.as_os_str());
    let sddl = super::private_sddl(service, true)?;
    let text = super::wide(std::ffi::OsStr::new(&sddl));
    let mut attrs = SECURITY_ATTRIBUTES {
        nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
        ..Default::default()
    };
    // SAFETY: input strings are NUL terminated, attrs owns the returned
    // descriptor through directory creation and releases it on both paths.
    unsafe {
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            text.as_ptr(),
            SDDL_REVISION_1,
            &mut attrs.lpSecurityDescriptor,
            std::ptr::null_mut(),
        ) == 0
        {
            return Err(io::Error::last_os_error());
        }
        let made = CreateDirectoryW(name.as_ptr(), &attrs);
        let err = io::Error::last_os_error();
        LocalFree(attrs.lpSecurityDescriptor);
        if made == 0 {
            return Err(err);
        }
    }
    if super::managed_user_sid(dir)?.as_deref() != Some(service) {
        return Err(super::ambiguous_acl());
    }
    Ok(())
}
