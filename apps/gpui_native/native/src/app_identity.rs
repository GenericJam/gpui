//! The application identity (`GPUI.Application.Identity`) as the platform applied it, for
//! `GPUI.Inspector`'s `windows`. `App::set_app_identity` applies it: on Windows the
//! process's explicit AppUserModelID (taskbar grouping and pinning, notifications), on
//! Linux the X11 `WM_CLASS` / Wayland `app_id` every window opens with. macOS takes an
//! application's identity from its bundle instead.

/// The id the platform knows the application by: Windows reads the process's explicit
/// AppUserModelID back (`None` when nothing set one), Linux gives the identity's id its
/// windows carry, macOS the main bundle's identifier (`None` for an unbundled BEAM).
#[cfg(target_os = "windows")]
pub(crate) fn app_id(_identity: Option<&str>) -> Option<String> {
    use windows::Win32::{
        System::Com::CoTaskMemFree, UI::Shell::GetCurrentProcessExplicitAppUserModelID,
    };

    // SAFETY: on success the string is the caller's, freed with CoTaskMemFree below.
    let id = unsafe { GetCurrentProcessExplicitAppUserModelID() }.ok()?;
    if id.is_null() {
        return None;
    }
    // SAFETY: `id` is a NUL-terminated UTF-16 string until it is freed.
    let text = unsafe { id.to_string() }.ok();
    unsafe { CoTaskMemFree(Some(id.0 as *const std::ffi::c_void)) };
    text
}

#[cfg(target_os = "linux")]
pub(crate) fn app_id(identity: Option<&str>) -> Option<String> {
    identity.map(str::to_string)
}

#[cfg(target_os = "macos")]
pub(crate) fn app_id(_identity: Option<&str>) -> Option<String> {
    use objc::{class, msg_send, runtime::Object, sel, sel_impl};

    // SAFETY: NSBundle's main bundle and its identifier are autoreleased objects read on
    // the GPUI (main) thread; the UTF-8 copy is taken before they can be released.
    unsafe {
        let bundle: *mut Object = msg_send![class!(NSBundle), mainBundle];
        if bundle.is_null() {
            return None;
        }
        let identifier: *mut Object = msg_send![bundle, bundleIdentifier];
        if identifier.is_null() {
            return None;
        }
        let utf8: *const std::os::raw::c_char = msg_send![identifier, UTF8String];
        if utf8.is_null() {
            return None;
        }
        Some(
            std::ffi::CStr::from_ptr(utf8)
                .to_string_lossy()
                .into_owned(),
        )
    }
}

#[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
pub(crate) fn app_id(identity: Option<&str>) -> Option<String> {
    identity.map(str::to_string)
}

#[cfg(all(test, target_os = "windows"))]
mod tests {
    use super::*;

    #[test]
    fn reads_back_the_process_app_user_model_id() {
        let id = "dev.gpui.app-identity-test";
        let wide = windows::core::HSTRING::from(id);
        // SAFETY: `wide` outlives the call and is NUL-terminated.
        unsafe {
            windows::Win32::UI::Shell::SetCurrentProcessExplicitAppUserModelID(
                windows::core::PCWSTR(wide.as_ptr()),
            )
        }
        .expect("set the AppUserModelID");
        // Windows reports the process's id whatever identity the caller holds.
        assert_eq!(app_id(None).as_deref(), Some(id));
    }
}
