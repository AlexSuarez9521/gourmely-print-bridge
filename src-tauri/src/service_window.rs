//! «Conectar GourmelyPrint»: the one window a shop needs, and only once.
//!
//! Plain Win32 on purpose. The desktop needed WebView2 and a session; this has
//! to open on any till, also one where the browser component is broken.
use crate::{
    service_connect::{ask, Reply, Request},
    windows_acl,
};
use std::{
    cell::RefCell,
    ptr::{null, null_mut},
    thread,
};
use windows_sys::{
    core::{w, PCWSTR},
    Win32::{
        Foundation::{HWND, LPARAM, LRESULT, WPARAM},
        Graphics::Gdi::{
            CreateFontW, DeleteObject, GetSysColorBrush, CLEARTYPE_QUALITY, CLIP_DEFAULT_PRECIS,
            COLOR_BTNFACE, DEFAULT_CHARSET, FF_DONTCARE, FW_NORMAL, HFONT, OUT_DEFAULT_PRECIS,
        },
        System::LibraryLoader::GetModuleHandleW,
        UI::{
            HiDpi::{GetDpiForSystem, SetProcessDpiAwarenessContext},
            Input::KeyboardAndMouse::{EnableWindow, IsWindowEnabled, SetFocus},
            Shell::ShellExecuteW,
            WindowsAndMessaging::*,
        },
    },
};

const CODE: i32 = 10;
const CONNECT: i32 = IDOK;
const CLOSE: i32 = IDCANCEL;
const ANSWER: u32 = WM_APP + 1;
/// A forgotten window must not keep the image in use for the next installer.
const FORGOTTEN_MS: u32 = 15 * 60 * 1000;
const RETRY: usize = 2;
const NOT_ANSWERING: &str = "El programa de impresión no responde. Espera un minuto y vuelve a intentarlo. Si sigue igual, reinicia el computador.";

struct Controls {
    window: HWND,
    state: HWND,
    code: HWND,
    connect: HWND,
    result: HWND,
    station: Option<String>,
    known: bool,
}

thread_local! {
    static CONTROLS: RefCell<Option<Controls>> = const { RefCell::new(None) };
}

fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain([0]).collect()
}

/// Windows asks for permission first; without it nothing opens.
pub fn show() {
    if windows_acl::is_elevated().unwrap_or(false) {
        // SAFETY: single-threaded UI with handles owned by this thread.
        unsafe { run() };
        return;
    }
    let Ok(program) = std::env::current_exe() else {
        return;
    };
    let program = wide(&program.to_string_lossy());
    // SAFETY: NUL-terminated strings alive for the synchronous call.
    unsafe {
        ShellExecuteW(
            null_mut(),
            w!("runas"),
            program.as_ptr(),
            w!("--connect"),
            null(),
            SW_SHOWNORMAL,
        );
    }
}

fn send(request: Request) {
    let Some(window) = CONTROLS.with_borrow(|c| c.as_ref().map(|c| c.window as usize)) else {
        return;
    };
    let pairing = matches!(request, Request::Pair { .. });
    thread::spawn(move || {
        let answer: Box<Option<Reply>> = Box::new(ask(&request).ok());
        let raw = Box::into_raw(answer);
        // SAFETY: the window procedure takes the box back. If the window is
        // already gone the message is refused and the box is released here.
        unsafe {
            if PostMessageW(window as HWND, ANSWER, usize::from(pairing), raw as LPARAM) == 0 {
                drop(Box::from_raw(raw));
            }
        }
    });
}

unsafe fn set_text(window: HWND, text: &str) {
    unsafe { SetWindowTextW(window, wide(text).as_ptr()) };
}

unsafe fn busy(controls: &Controls, busy: bool) {
    unsafe {
        EnableWindow(controls.connect, i32::from(!busy));
        EnableWindow(controls.code, i32::from(!busy));
        if !busy {
            SetFocus(controls.code);
        }
    }
}

fn describe(reply: &Reply) -> String {
    let printers = match reply.printers {
        0 => "No se ven impresoras instaladas en este computador.".to_string(),
        1 => "Se ve 1 impresora instalada.".to_string(),
        n => format!("Se ven {n} impresoras instaladas."),
    };
    let station = match (&reply.label, reply.paired, reply.connected) {
        (Some(label), true, true) => format!("Conectado a la estación «{label}»."),
        (Some(label), true, false) => {
            format!("La estación es «{label}», pero ahora no hay conexión con GourmelyHub.")
        }
        (None, true, true) => "Conectado a GourmelyHub.".to_string(),
        (None, true, false) => "Ahora no hay conexión con GourmelyHub.".to_string(),
        (_, false, _) => "Este computador todavía no está conectado a una estación.".to_string(),
    };
    format!("{station}\r\n{printers}")
}

unsafe fn connect() {
    let Some((window, field, station)) = CONTROLS.with_borrow(|c| {
        // Enter also arrives here while the button is disabled.
        c.as_ref()
            .filter(|c| unsafe { IsWindowEnabled(c.connect) } != 0)
            .map(|c| (c.window, c.code, c.station.clone()))
    }) else {
        return;
    };
    let mut text = [0u16; 32];
    let length = unsafe { GetWindowTextW(field, text.as_mut_ptr(), text.len() as i32) };
    let code = String::from_utf16_lossy(&text[..length.max(0) as usize]);
    if let Some(label) = station.filter(|_| !code.trim().is_empty()) {
        let question = wide(&format!(
            "Este computador ya imprime para «{label}».\n\n¿Quieres cambiarlo a la estación del código nuevo?"
        ));
        let choice = unsafe {
            MessageBoxW(
                window,
                question.as_ptr(),
                w!("Conectar GourmelyPrint"),
                MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2,
            )
        };
        if choice != IDYES {
            return;
        }
    }
    CONTROLS.with_borrow(|c| {
        if let Some(c) = c {
            unsafe {
                busy(c, true);
                set_text(c.result, "Conectando… puede tardar medio minuto.");
            }
        }
    });
    send(Request::Pair { code });
}

unsafe fn answered(pairing: bool, answer: Option<Reply>) {
    CONTROLS.with_borrow_mut(|c| {
        let Some(c) = c else { return };
        unsafe {
            c.known |= answer.is_some();
            busy(c, !c.known);
            let Some(reply) = answer else {
                if !c.known {
                    SetTimer(c.window, RETRY, 3000, None);
                }
                // After sending a code its fate is unknown: do not suggest that
                // the same one can be used again.
                set_text(
                    c.result,
                    if pairing {
                        "No se pudo confirmar. Cierra esta ventana, ábrela de nuevo y mira si ya quedó conectado antes de pedir otro código."
                    } else {
                        NOT_ANSWERING
                    },
                );
                return;
            };
            set_text(c.state, &describe(&reply));
            set_text(c.result, &reply.message);
            if pairing && reply.ok {
                set_text(c.code, "");
            }
            c.station = reply
                .paired
                .then(|| reply.label.unwrap_or_else(|| "otra estación".into()));
        }
    });
}

unsafe extern "system" fn procedure(
    window: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match message {
        WM_COMMAND if (wparam & 0xffff) as i32 == CONNECT => unsafe { connect() },
        WM_COMMAND if (wparam & 0xffff) as i32 == CLOSE => unsafe {
            DestroyWindow(window);
        },
        WM_TIMER if wparam == RETRY => {
            unsafe { KillTimer(window, RETRY) };
            send(Request::Status {});
        }
        WM_TIMER => unsafe {
            DestroyWindow(window);
        },
        ANSWER => {
            // SAFETY: only `send` posts this private message, with one box.
            let answer = unsafe { Box::from_raw(lparam as *mut Option<Reply>) };
            unsafe { answered(wparam != 0, *answer) };
        }
        WM_DESTROY => unsafe { PostQuitMessage(0) },
        _ => return unsafe { DefWindowProcW(window, message, wparam, lparam) },
    }
    0
}

struct Layout {
    window: HWND,
    font: HFONT,
    dpi: i32,
}

impl Layout {
    fn scale(&self, value: i32) -> i32 {
        value * self.dpi / 96
    }

    unsafe fn add(
        &self,
        class: PCWSTR,
        text: &str,
        style: u32,
        id: i32,
        (x, y, width, height): (i32, i32, i32, i32),
    ) -> HWND {
        let text = wide(text);
        unsafe {
            let control = CreateWindowExW(
                0,
                class,
                text.as_ptr(),
                WS_CHILD | WS_VISIBLE | style,
                self.scale(x),
                self.scale(y),
                self.scale(width),
                self.scale(height),
                self.window,
                id as usize as HMENU,
                GetModuleHandleW(null()),
                null(),
            );
            SendMessageW(control, WM_SETFONT, self.font as usize, 1);
            control
        }
    }
}

unsafe fn run() {
    unsafe {
        SetProcessDpiAwarenessContext(
            windows_sys::Win32::UI::HiDpi::DPI_AWARENESS_CONTEXT_SYSTEM_AWARE,
        );
        let dpi = GetDpiForSystem().max(96) as i32;
        let class = WNDCLASSW {
            lpfnWndProc: Some(procedure),
            hInstance: GetModuleHandleW(null()),
            hCursor: LoadCursorW(null_mut(), IDC_ARROW),
            hbrBackground: GetSysColorBrush(COLOR_BTNFACE),
            lpszClassName: w!("GourmelyPrintConnect"),
            ..Default::default()
        };
        if RegisterClassW(&class) == 0 {
            return;
        }
        let style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX;
        let (width, height) = (480 * dpi / 96, 372 * dpi / 96);
        let window = CreateWindowExW(
            WS_EX_CONTROLPARENT,
            class.lpszClassName,
            w!("Conectar GourmelyPrint"),
            style,
            (GetSystemMetrics(SM_CXSCREEN) - width).max(0) / 2,
            (GetSystemMetrics(SM_CYSCREEN) - height).max(0) / 2,
            width,
            height,
            null_mut(),
            null_mut(),
            class.hInstance,
            null(),
        );
        if window.is_null() {
            return;
        }
        let font = CreateFontW(
            -(15 * dpi / 96),
            0,
            0,
            0,
            FW_NORMAL as i32,
            0,
            0,
            0,
            DEFAULT_CHARSET.into(),
            OUT_DEFAULT_PRECIS.into(),
            CLIP_DEFAULT_PRECIS.into(),
            CLEARTYPE_QUALITY.into(),
            FF_DONTCARE.into(),
            w!("Segoe UI"),
        );
        let layout = Layout { window, font, dpi };
        let state = layout.add(w!("STATIC"), "Consultando…", 0, 0, (20, 16, 430, 44));
        layout.add(
            w!("STATIC"),
            "Código de la estación. Está en GourmelyHub, en Configuración → Impresión → Estaciones, botón «Vincular estación».",
            0,
            0,
            (20, 70, 430, 44),
        );
        let code = layout.add(
            w!("EDIT"),
            "",
            WS_TABSTOP | WS_BORDER | (ES_UPPERCASE | ES_AUTOHSCROLL) as u32,
            CODE,
            (20, 122, 200, 28),
        );
        SendMessageW(
            code,
            windows_sys::Win32::UI::Controls::EM_SETLIMITTEXT,
            12,
            0,
        );
        let button = layout.add(
            w!("BUTTON"),
            "Conectar",
            WS_TABSTOP | BS_DEFPUSHBUTTON as u32,
            CONNECT,
            (232, 121, 110, 30),
        );
        let result = layout.add(w!("STATIC"), "", 0, 0, (20, 166, 430, 100));
        layout.add(
            w!("BUTTON"),
            "Cerrar",
            WS_TABSTOP,
            CLOSE,
            (340, 284, 110, 30),
        );
        CONTROLS.set(Some(Controls {
            window,
            state,
            code,
            connect: button,
            result,
            station: None,
            known: false,
        }));
        SetTimer(window, 1, FORGOTTEN_MS, None);
        ShowWindow(window, SW_SHOWNORMAL);
        SetForegroundWindow(window);
        SetFocus(code);
        // Until the program says which station it has, nobody can be asked
        // whether to replace it. The first answer enables the button.
        CONTROLS.with_borrow(|c| {
            if let Some(c) = c {
                busy(c, true);
            }
        });
        send(Request::Status {});
        let mut message = MSG::default();
        while GetMessageW(&mut message, null_mut(), 0, 0) > 0 {
            if IsDialogMessageW(window, &message) == 0 {
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        }
        CONTROLS.set(None);
        DeleteObject(font);
    }
}
