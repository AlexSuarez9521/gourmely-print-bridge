//! Read-only Windows service snapshot. Never open configuration or printers.
use std::ptr::{null, null_mut};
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

pub fn show() {
    let text = match state() {
        Some(SERVICE_RUNNING) => w!("El servicio de impresión está activo. Esta ventana no comprueba la conexión con las impresoras."),
        Some(SERVICE_START_PENDING) => w!("El servicio de impresión está iniciando. Vuelve a consultar en unos segundos."),
        Some(SERVICE_STOP_PENDING) => w!("El servicio de impresión se está deteniendo."),
        Some(SERVICE_STOPPED) => w!("El servicio de impresión está detenido. Comunícate con soporte."),
        _ => w!("No se pudo consultar el estado del servicio de impresión. Comunícate con soporte."),
    };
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
