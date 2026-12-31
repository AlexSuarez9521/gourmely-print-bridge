//! Read-only Windows service snapshot. Never open configuration or printers.
use crate::service_mode::{startup_needs_notice, ServiceState};
use std::{
    ptr::{null, null_mut},
    time::Duration,
};
use windows_sys::{
    core::w,
    Win32::{
        System::Services::*,
        UI::WindowsAndMessaging::{MessageBoxW, MB_ICONINFORMATION, MB_OK},
    },
};

fn state() -> Option<u32> {
    // SAFETY: local SCM, static name, initialized output. Close each owned
    // handle once, including when OpenServiceW or QueryServiceStatus fails.
    unsafe {
        let manager = OpenSCManagerW(null(), null(), SC_MANAGER_CONNECT);
        if manager.is_null() {
            return None;
        }
        let service = OpenServiceW(manager, crate::service::NAME, SERVICE_QUERY_STATUS);
        CloseServiceHandle(manager);
        if service.is_null() {
            return None;
        }
        let mut status = SERVICE_STATUS::default();
        let ok = QueryServiceStatus(service, &mut status);
        CloseServiceHandle(service);
        (ok != 0).then_some(status.dwCurrentState)
    }
}

// A window nobody closes would keep the installed image in use, block the next
// installer and stay in front of the point of sale.
fn close_after(limit: Duration) {
    let _ = std::thread::Builder::new().spawn(move || {
        std::thread::sleep(limit);
        std::process::exit(0);
    });
}

fn message(text: windows_sys::core::PCWSTR, limit: Duration) {
    close_after(limit);
    // SAFETY: no parent window; both wide strings have static lifetime.
    unsafe {
        MessageBoxW(
            null_mut(),
            text,
            w!("GourmelyPrint"),
            MB_OK | MB_ICONINFORMATION,
        );
    }
}

/// The logon entry left by the desktop version. Silent when printing works.
pub fn startup() {
    let read = || match state() {
        Some(SERVICE_RUNNING) => ServiceState::Running,
        Some(_) => ServiceState::Down,
        None => ServiceState::Missing,
    };
    if startup_needs_notice(read, || std::thread::sleep(Duration::from_secs(1))) {
        message(
            w!("El programa de impresión no arrancó. Las comandas no van a salir en papel. Reinicia el computador y, si sigue igual, comunícate con soporte."),
            Duration::from_secs(600),
        );
    }
}

pub fn show() {
    let text = match state() {
        Some(SERVICE_RUNNING) => w!("El programa de impresión está funcionando. No hace falta abrir nada.\n\nPara conectar este computador a una estación, o cambiarla, abre «Conectar GourmelyPrint» en el menú Inicio."),
        Some(SERVICE_START_PENDING) => w!("El servicio de impresión está iniciando. Vuelve a consultar en unos segundos."),
        Some(SERVICE_STOP_PENDING) => w!("El servicio de impresión se está deteniendo."),
        Some(SERVICE_STOPPED) => w!("El servicio de impresión está detenido. Comunícate con soporte."),
        _ => w!("No se pudo consultar el estado del servicio de impresión. Comunícate con soporte."),
    };
    message(text, Duration::from_secs(60));
}
