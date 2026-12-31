// Prevents additional console window on Windows in release, DO NOT REMOVE!!
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use print_bridge_lib::{
    acl_repair,
    service_mode::{dispatch, Mode},
};

fn main() {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    #[cfg(all(windows, not(debug_assertions)))]
    if let [command] = args.as_slice() {
        use print_bridge_lib::service_mode::upgrade_guard;
        let result = match command.to_str() {
            Some("--check-service-upgrade") => Some(upgrade_guard::check()),
            Some("--resume-previous-service") => Some(upgrade_guard::resume()),
            _ => None,
        };
        if let Some(ok) = result {
            std::process::exit(if ok { 0 } else { 1 });
        }
    }
    let maintenance =
        acl_repair::parse_startup_action(&args).and_then(acl_repair::execute_startup_action);
    let result = dispatch(
        &args,
        maintenance,
        cfg!(all(windows, not(debug_assertions))),
    )
    .and_then(|mode| match mode {
        Mode::Exit => Ok(()),
        #[cfg(all(windows, not(debug_assertions)))]
        Mode::Engine => print_bridge_lib::service::engine().map_err(|e| e.to_string()),
        #[cfg(all(windows, not(debug_assertions)))]
        Mode::Service => print_bridge_lib::service::dispatch().map_err(|e| e.to_string()),
        #[cfg(all(windows, not(debug_assertions)))]
        Mode::Startup => {
            print_bridge_lib::service_viewer::startup();
            Ok(())
        }
        #[cfg(all(windows, not(debug_assertions)))]
        Mode::Viewer => {
            print_bridge_lib::service_viewer::show();
            Ok(())
        }
        #[cfg(all(windows, not(debug_assertions)))]
        Mode::Connect => {
            print_bridge_lib::service_window::show();
            Ok(())
        }
        #[cfg(not(all(windows, not(debug_assertions))))]
        Mode::Desktop => {
            print_bridge_lib::run();
            Ok(())
        }
        _ => Err("Unsupported startup mode".into()),
    });
    if let Err(error) = result {
        eprintln!("{error}");
        std::process::exit(1);
    }
}
