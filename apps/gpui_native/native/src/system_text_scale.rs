//! The operating system's text size setting as a scale (`GPUI.Display.Native`'s
//! `system_text_scale/0` and `ui_scale: :system`): read per platform, watched for changes,
//! and simulated by `GPUI.Inspector.text_scale`.
//!
//! * Windows: Settings › Accessibility › Text size, `TextScaleFactor` (100–225 %) under
//!   `HKCU\Software\Microsoft\Accessibility`, watched with `RegNotifyChangeKeyValue`
//!   (the change Windows announces with `WM_SETTINGCHANGE`).
//! * macOS: System Settings › Accessibility › Display › Text size (macOS 14 and later), the
//!   `global` entry of `com.apple.universalaccess`'s `FontSizeCategory`, as its point size
//!   over the 13 pt default, watched with key-value observing of those defaults.
//! * Linux: GNOME's `org.gnome.desktop.interface text-scaling-factor`, else KDE's general
//!   font size over its 10 pt default, through the XDG desktop portal's Settings (whose
//!   `SettingChanged` signal reports changes); without a portal, `gsettings` or
//!   `~/.config/kdeglobals` are read and changes aren't seen. xdg-desktop-portal only
//!   offers Settings with a backend for the session: outside GNOME or KDE (or with
//!   `XDG_CURRENT_DESKTOP` unset) `portals.conf` has to name one (`[preferred]`
//!   `default=gnome;gtk`).
//!
//! Anything else (no setting, an unreadable one) reads as 1.0.
//!
//! Following displays (`follow`) are sent `{:gpui_system_text_scale, scale}` whenever the
//! UI scale they would take changes, whether the system's setting changed or a simulation
//! started or ended. That scale is the setting less what GPUI's window scale already holds
//! of it (`ui_scale`): under GNOME's X11 session, `Xft.dpi`, which GPUI's X11 window scale
//! follows (read once, when GPUI starts), is 96 × the text scaling factor × the session's
//! whole-number scale, so the factor the session had then is applied already.

use rustler::{Atom, Encoder, Env, LocalPid, NifResult, OwnedEnv, Term};
use std::sync::{LazyLock, Mutex, MutexGuard, Once, PoisonError};

use crate::atoms;

/// The `text_scale` NIF: `action` is "read", "follow" or "unfollow" (for the calling
/// process), or "simulate" with `scale` (0: the system's setting again). Replies
/// `{:ok, {scale, simulated}}`.
pub(crate) fn text_scale_impl<'a>(env: Env<'a>, action: String, scale: f64) -> NifResult<Term<'a>> {
    let result = match action.as_str() {
        "read" => Ok(current()),
        "follow" => Ok(follow(env.pid())),
        "unfollow" => {
            unfollow(&env.pid());
            Ok(current())
        }
        "simulate" => simulate(env, (scale != 0.0).then_some(scale)),
        _ => Err("unknown_text_scale_action"),
    };
    Ok(match result {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(reason) => (atoms::error(), reason).encode(env),
    })
}

/// The text size `simulate` put in the system's place, until it is given `None`.
static SIMULATED: Mutex<Option<f64>> = Mutex::new(None);
/// The processes following the setting, and the value they were last sent (or read).
static FOLLOWERS: Mutex<Followers> = Mutex::new(Followers {
    pids: Vec::new(),
    last: None,
});
static WATCH: Once = Once::new();

struct Followers {
    pids: Vec<LocalPid>,
    last: Option<f64>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The text size apps are told: a simulated one, else the system's.
pub(crate) fn current() -> (f64, bool) {
    match *lock(&SIMULATED) {
        Some(scale) => (scale, true),
        None => (platform::read(), false),
    }
}

/// `scale` when it can be a text size: finite and above zero.
fn valid(scale: f64) -> Option<f64> {
    (scale.is_finite() && scale > 0.0).then_some(scale)
}

/// The part of the text size GPUI's window scale already holds (1.0 but under GNOME's
/// X11 session), as the platform was when this was first asked: about when GPUI started.
static IN_WINDOW_SCALE: LazyLock<f64> = LazyLock::new(platform::text_scale_in_window_scale);

/// The UI scale that makes text `setting` times its default size on top of GPUI's window
/// scale.
fn ui_scale(setting: f64) -> f64 {
    setting / *IN_WINDOW_SCALE
}

/// Starts telling `pid` about changes (once however often it asks) and returns the
/// UI scale that follows the current setting.
pub(crate) fn follow(pid: LocalPid) -> (f64, bool) {
    WATCH.call_once(|| platform::watch(changed_from_watcher));
    let (setting, simulated) = current();
    let scale = ui_scale(setting);
    let mut followers = lock(&FOLLOWERS);
    if !followers.pids.contains(&pid) {
        followers.pids.push(pid);
    }
    followers.last = Some(scale);
    (scale, simulated)
}

/// Stops telling `pid` about changes.
pub(crate) fn unfollow(pid: &LocalPid) {
    lock(&FOLLOWERS).pids.retain(|follower| follower != pid);
}

/// Puts `scale` in the system setting's place (`None`: the system's again) and tells the
/// followers if what they read changed. Called from a NIF: `env` is the caller's.
pub(crate) fn simulate(env: Env, scale: Option<f64>) -> Result<(f64, bool), &'static str> {
    let scale = match scale {
        Some(scale) => Some(valid(scale).ok_or("invalid_text_scale")?),
        None => None,
    };
    *lock(&SIMULATED) = scale;
    let (setting, simulated) = current();
    let scale = ui_scale(setting);
    notify(scale, |pid| env.send(pid, message(env, scale)).is_ok());
    Ok((setting, simulated))
}

/// The system's setting changed (a platform watcher's thread, which the VM doesn't
/// manage): tells the followers unless a simulation hides it.
fn changed_from_watcher() {
    // One read-and-tell at a time, so the last change reported is the one read last.
    static READING: Mutex<()> = Mutex::new(());
    let _reading = lock(&READING);
    let scale = ui_scale(current().0);
    let mut owned = OwnedEnv::new();
    notify(scale, |pid| {
        owned.send_and_clear(pid, |env| message(env, scale)).is_ok()
    });
}

/// How much of GNOME's text scaling `factor` an X11 window scale of `xft_dpi` / 96 holds:
/// all of it when `xft_dpi` is 96 × the factor × a whole-number scale, as GNOME's X11
/// session sets it; otherwise (no `Xft.dpi`, one set by hand) none, 1.0.
#[cfg(any(target_os = "linux", test))]
fn text_scale_in_x11_scale(xft_dpi: Option<f64>, factor: f64) -> f64 {
    let Some(dpi) = xft_dpi.filter(|dpi| dpi.is_finite() && *dpi > 0.0) else {
        return 1.0;
    };
    let session_scale = dpi / 96.0 / factor;
    let whole = session_scale.round();
    if whole >= 1.0 && (session_scale - whole).abs() < 0.01 {
        factor
    } else {
        1.0
    }
}

/// Sends `scale` to every follower when it differs from what they were last sent,
/// forgetting followers that are gone.
fn notify(scale: f64, mut send: impl FnMut(&LocalPid) -> bool) {
    let mut followers = lock(&FOLLOWERS);
    if followers.last == Some(scale) {
        return;
    }
    followers.last = Some(scale);
    followers.pids.retain(|pid| send(pid));
}

fn message<'a>(env: Env<'a>, scale: f64) -> Term<'a> {
    let tag = Atom::from_str(env, "gpui_system_text_scale").expect("a short atom");
    (tag, scale).encode(env)
}

/// Windows' `TextScaleFactor`: a percentage from 100 to 225.
#[cfg(any(target_os = "windows", test))]
fn from_windows_percent(percent: u32) -> Option<f64> {
    (100..=225)
        .contains(&percent)
        .then(|| f64::from(percent) / 100.0)
}

/// The point size of a macOS `FontSizeCategory` over the 13 pt default text.
#[cfg(any(target_os = "macos", test))]
fn from_macos_category(category: &str) -> Option<f64> {
    let points = match category {
        "XXXS" => 9.0,
        "XXS" => 10.0,
        "XS" => 11.0,
        "S" => 12.0,
        "DEFAULT" | "M" => 13.0,
        "L" => 14.0,
        "XL" => 15.0,
        "XXL" => 16.0,
        "XXXL" => 17.0,
        "AX1" => 20.0,
        "AX2" => 24.0,
        "AX3" => 29.0,
        "AX4" => 35.0,
        "AX5" => 42.0,
        _ => return None,
    };
    Some(points / 13.0)
}

/// GNOME's `text-scaling-factor` as `gsettings get` prints it (`1.25`).
#[cfg(any(target_os = "linux", test))]
fn from_gnome(text: &str) -> Option<f64> {
    valid(text.trim().parse().ok()?)
}

/// A Qt font description from KDE's settings (`Noto Sans,11,-1,5,400,0,0,0,0,0,0,0,0,0,0,1`):
/// its point size over Plasma's 10 pt default. A size given in pixels (`-1` points) isn't one.
#[cfg(any(target_os = "linux", test))]
fn from_kde_font(font: &str) -> Option<f64> {
    let points: f64 = font.split(',').nth(1)?.trim().parse().ok()?;
    valid(points / 10.0)
}

/// The `font` of `kdeglobals`' `[General]` group.
#[cfg(any(target_os = "linux", test))]
fn from_kdeglobals(config: &str) -> Option<f64> {
    let mut general = false;
    for line in config.lines().map(str::trim) {
        if line.starts_with('[') {
            general = line == "[General]";
        } else if let Some(font) = line.strip_prefix("font=").filter(|_| general) {
            return from_kde_font(font);
        }
    }
    None
}

#[cfg(target_os = "windows")]
mod platform {
    use windows::core::{w, PCWSTR};
    use windows::Win32::Foundation::ERROR_SUCCESS;
    use windows::Win32::System::Registry::{
        RegGetValueW, RegNotifyChangeKeyValue, RegOpenKeyExW, HKEY, HKEY_CURRENT_USER, KEY_NOTIFY,
        REG_NOTIFY_CHANGE_LAST_SET, RRF_RT_REG_DWORD,
    };

    const KEY: PCWSTR = w!("Software\\Microsoft\\Accessibility");

    pub(super) fn read() -> f64 {
        let mut percent = 0u32;
        let mut size = std::mem::size_of::<u32>() as u32;
        let status = unsafe {
            RegGetValueW(
                HKEY_CURRENT_USER,
                KEY,
                w!("TextScaleFactor"),
                RRF_RT_REG_DWORD,
                None,
                Some(&mut percent as *mut u32 as *mut std::ffi::c_void),
                Some(&mut size),
            )
        };
        (status == ERROR_SUCCESS)
            .then(|| super::from_windows_percent(percent))
            .flatten()
            .unwrap_or(1.0)
    }

    /// The window scale is the display's: none of it is the text size.
    pub(super) fn text_scale_in_window_scale() -> f64 {
        1.0
    }

    /// Waits for writes to the Accessibility key; until the setting was first changed the
    /// key may not exist, so then for writes anywhere under its parent.
    pub(super) fn watch(changed: fn()) {
        let _ = std::thread::Builder::new()
            .name("gpui-text-scale".into())
            .spawn(move || {
                let (key, subtree) = match open(KEY) {
                    Some(key) => (key, false),
                    None => match open(w!("Software\\Microsoft")) {
                        Some(key) => (key, true),
                        None => return,
                    },
                };
                while unsafe {
                    RegNotifyChangeKeyValue(key, subtree, REG_NOTIFY_CHANGE_LAST_SET, None, false)
                } == ERROR_SUCCESS
                {
                    changed();
                }
            });
    }

    fn open(path: PCWSTR) -> Option<HKEY> {
        let mut key = HKEY::default();
        let status = unsafe { RegOpenKeyExW(HKEY_CURRENT_USER, path, None, KEY_NOTIFY, &mut key) };
        (status == ERROR_SUCCESS).then_some(key)
    }
}

#[cfg(target_os = "macos")]
mod platform {
    use objc::declare::ClassDecl;
    use objc::runtime::{Class, Object, Sel};
    use objc::{class, msg_send, sel, sel_impl};
    use std::ffi::{c_void, CStr};
    use std::sync::{LazyLock, OnceLock};

    /// `com.apple.universalaccess`'s defaults, kept for the life of the process (thread-safe).
    struct Defaults(*mut Object);
    unsafe impl Send for Defaults {}
    unsafe impl Sync for Defaults {}

    static DEFAULTS: LazyLock<Defaults> = LazyLock::new(|| unsafe {
        let defaults: *mut Object = msg_send![class!(NSUserDefaults), alloc];
        Defaults(msg_send![defaults, initWithSuiteName: string(c"com.apple.universalaccess")])
    });
    static CHANGED: OnceLock<fn()> = OnceLock::new();

    fn defaults() -> *mut Object {
        DEFAULTS.0
    }

    /// A retained `NSString` (the process keeps the few it makes).
    unsafe fn string(text: &CStr) -> *mut Object {
        let string: *mut Object = msg_send![class!(NSString), alloc];
        msg_send![string, initWithUTF8String: text.as_ptr()]
    }

    pub(super) fn read() -> f64 {
        objc::rc::autoreleasepool(|| unsafe {
            let defaults = defaults();
            if defaults.is_null() {
                return None;
            }
            let categories: *mut Object =
                msg_send![defaults, dictionaryForKey: string(c"FontSizeCategory")];
            if categories.is_null() {
                return None;
            }
            let global: *mut Object = msg_send![categories, objectForKey: string(c"global")];
            let is_string: bool =
                !global.is_null() && msg_send![global, isKindOfClass: class!(NSString)];
            if !is_string {
                return None;
            }
            let text: *const std::os::raw::c_char = msg_send![global, UTF8String];
            super::from_macos_category(CStr::from_ptr(text).to_str().ok()?)
        })
        .unwrap_or(1.0)
    }

    /// The window scale is the display's: none of it is the text size.
    pub(super) fn text_scale_in_window_scale() -> f64 {
        1.0
    }

    /// Observes the defaults' `FontSizeCategory` key: cfprefsd reports another process's
    /// change (System Settings') to observers of the suite.
    pub(super) fn watch(changed: fn()) {
        let _ = CHANGED.set(changed);
        unsafe {
            let defaults = defaults();
            if defaults.is_null() {
                return;
            }
            let Some(observer_class) = observer_class() else {
                return;
            };
            let observer: *mut Object = msg_send![observer_class, new];
            let _: () = msg_send![defaults, addObserver: observer
                                         forKeyPath: string(c"FontSizeCategory")
                                            options: 0u64
                                            context: std::ptr::null_mut::<c_void>()];
        }
    }

    fn observer_class() -> Option<&'static Class> {
        const NAME: &str = "GPUIElixirTextSizeObserver";
        if let Some(class) = Class::get(NAME) {
            return Some(class);
        }
        let mut decl = ClassDecl::new(NAME, class!(NSObject))?;
        unsafe {
            decl.add_method(
                sel!(observeValueForKeyPath:ofObject:change:context:),
                observed
                    as extern "C" fn(
                        &Object,
                        Sel,
                        *mut Object,
                        *mut Object,
                        *mut Object,
                        *mut c_void,
                    ),
            );
        }
        Some(decl.register())
    }

    /// Reads and reports on a thread of its own: the observation may arrive on any thread,
    /// one inside a call into the VM included.
    extern "C" fn observed(
        _this: &Object,
        _selector: Sel,
        _key_path: *mut Object,
        _object: *mut Object,
        _change: *mut Object,
        _context: *mut c_void,
    ) {
        if let Some(changed) = CHANGED.get().copied() {
            let _ = std::thread::Builder::new()
                .name("gpui-text-scale".into())
                .spawn(changed);
        }
    }
}

#[cfg(target_os = "linux")]
mod platform {
    use ashpd::desktop::settings::Settings;
    use futures::StreamExt;

    const GNOME: (&str, &str) = ("org.gnome.desktop.interface", "text-scaling-factor");
    const KDE: (&str, &str) = ("org.kde.kdeglobals.General", "font");

    pub(super) fn read() -> f64 {
        futures::executor::block_on(read_portal())
            .or_else(read_without_portal)
            .unwrap_or(1.0)
    }

    async fn read_portal() -> Option<f64> {
        let settings = Settings::new().await.ok()?;
        if let Some(factor) = read_gnome_portal(&settings).await {
            return Some(factor);
        }
        let font = settings.read::<String>(KDE.0, KDE.1).await.ok()?;
        super::from_kde_font(&font)
    }

    async fn read_gnome_portal(settings: &Settings) -> Option<f64> {
        super::valid(settings.read::<f64>(GNOME.0, GNOME.1).await.ok()?)
    }

    fn read_without_portal() -> Option<f64> {
        let kde = std::env::var("XDG_CURRENT_DESKTOP").is_ok_and(|desktop| desktop.contains("KDE"));
        if kde {
            let config = std::env::var_os("XDG_CONFIG_HOME")
                .map(std::path::PathBuf::from)
                .or_else(|| {
                    std::env::var_os("HOME").map(|home| std::path::Path::new(&home).join(".config"))
                })?;
            super::from_kdeglobals(&std::fs::read_to_string(config.join("kdeglobals")).ok()?)
        } else {
            read_gsettings()
        }
    }

    /// `gsettings get`'s answer. Its exit status counts only when it can be collected: the
    /// BEAM ignores `SIGCHLD`, so the kernel reaps the child as it exits and waiting for it
    /// fails (`ECHILD`). Its output, read to the end first, is the answer then; a failed
    /// `gsettings` prints none that parses.
    fn read_gsettings() -> Option<f64> {
        use std::io::Read;
        use std::process::{Command, Stdio};

        let mut child = Command::new("gsettings")
            .args(["get", GNOME.0, GNOME.1])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok()?;
        let mut stdout = String::new();
        let read = child.stdout.take()?.read_to_string(&mut stdout);
        let failed = child.wait().is_ok_and(|status| !status.success());
        if read.is_err() || failed {
            return None;
        }
        super::from_gnome(&stdout)
    }

    /// GPUI's X11 window scale is `Xft.dpi` / 96 unless `GPUI_X11_SCALE_FACTOR` sets it; on
    /// Wayland it holds none of the text size.
    pub(super) fn text_scale_in_window_scale() -> f64 {
        if crate::gpui::guess_compositor() != "X11"
            || std::env::var_os("GPUI_X11_SCALE_FACTOR").is_some()
        {
            return 1.0;
        }
        let gnome = futures::executor::block_on(async {
            read_gnome_portal(&Settings::new().await.ok()?).await
        })
        .or_else(read_gsettings);
        match gnome {
            Some(factor) => super::text_scale_in_x11_scale(xft_dpi(), factor),
            None => 1.0,
        }
    }

    /// `Xft.dpi` from the X server's resource database, as GPUI reads it.
    fn xft_dpi() -> Option<f64> {
        let (connection, _screen) = x11rb::connect(None).ok()?;
        let database = x11rb::resource_manager::new_from_default(&connection).ok()?;
        database
            .get_value::<f64>("Xft.dpi", "Xft.dpi")
            .ok()
            .flatten()
    }

    /// Listens for the portal's `SettingChanged` of either setting.
    pub(super) fn watch(changed: fn()) {
        let _ = std::thread::Builder::new()
            .name("gpui-text-scale".into())
            .spawn(move || {
                futures::executor::block_on(async {
                    let Ok(settings) = Settings::new().await else {
                        return;
                    };
                    let Ok(mut settings_changed) = settings.receive_setting_changed().await else {
                        return;
                    };
                    while let Some(setting) = settings_changed.next().await {
                        let setting = (setting.namespace(), setting.key());
                        // On a thread of its own: reading the new value blocks on the
                        // portal, which can't be done inside this executor.
                        if setting == GNOME || setting == KDE {
                            let _ = std::thread::Builder::new()
                                .name("gpui-text-scale".into())
                                .spawn(changed);
                        }
                    }
                });
            });
    }
}

#[cfg(not(any(target_os = "windows", target_os = "macos", target_os = "linux")))]
mod platform {
    pub(super) fn read() -> f64 {
        1.0
    }

    pub(super) fn text_scale_in_window_scale() -> f64 {
        1.0
    }

    pub(super) fn watch(_changed: fn()) {}
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_text_size_is_a_percentage_from_100_to_225() {
        assert_eq!(from_windows_percent(100), Some(1.0));
        assert_eq!(from_windows_percent(150), Some(1.5));
        assert_eq!(from_windows_percent(225), Some(2.25));
        assert_eq!(from_windows_percent(0), None);
        assert_eq!(from_windows_percent(99), None);
        assert_eq!(from_windows_percent(300), None);
    }

    #[test]
    fn macos_text_size_categories_scale_from_the_13_point_default() {
        assert_eq!(from_macos_category("DEFAULT"), Some(1.0));
        assert_eq!(from_macos_category("M"), Some(1.0));
        assert_eq!(from_macos_category("XL"), Some(15.0 / 13.0));
        assert_eq!(from_macos_category("AX2"), Some(24.0 / 13.0));
        assert_eq!(from_macos_category("XXXS"), Some(9.0 / 13.0));
        assert_eq!(from_macos_category("UseGlobal"), None);
        assert_eq!(from_macos_category(""), None);
    }

    #[test]
    fn gnome_text_scaling_factor_reads_as_gsettings_prints_it() {
        assert_eq!(from_gnome("1.25\n"), Some(1.25));
        assert_eq!(from_gnome("1.0"), Some(1.0));
        assert_eq!(from_gnome("0.0"), None);
        assert_eq!(from_gnome("-1.5"), None);
        assert_eq!(from_gnome("No such key"), None);
    }

    #[test]
    fn kde_text_size_is_the_general_font_over_10_points() {
        assert_eq!(
            from_kde_font("Noto Sans,12,-1,5,400,0,0,0,0,0,0,0,0,0,0,1"),
            Some(1.2)
        );
        assert_eq!(from_kde_font("Noto Sans,10,-1,5,50,0,0,0,0,0"), Some(1.0));
        assert_eq!(
            from_kde_font("Noto Sans,10.5,-1,5,50,0,0,0,0,0"),
            Some(1.05)
        );
        // A size in pixels: `-1` points.
        assert_eq!(from_kde_font("Noto Sans,-1,14,5,50,0,0,0,0,0"), None);
        assert_eq!(from_kde_font("Noto Sans"), None);
    }

    #[test]
    fn gnome_x11_window_scale_holds_the_text_size_its_xft_dpi_was_derived_from() {
        // GNOME's X11 session: Xft.dpi = 96 × text scaling × its whole-number scale.
        assert_eq!(text_scale_in_x11_scale(Some(120.0), 1.25), 1.25);
        assert_eq!(text_scale_in_x11_scale(Some(240.0), 1.25), 1.25);
        assert_eq!(text_scale_in_x11_scale(Some(110.0), 1.15), 1.15);
        // An Xft.dpi of its own (none, or set by hand) holds none of it.
        assert_eq!(text_scale_in_x11_scale(None, 1.25), 1.0);
        assert_eq!(text_scale_in_x11_scale(Some(96.0), 1.25), 1.0);
        assert_eq!(text_scale_in_x11_scale(Some(144.0), 1.25), 1.0);
        assert_eq!(text_scale_in_x11_scale(Some(0.0), 1.25), 1.0);
    }

    #[test]
    fn kdeglobals_font_is_read_from_the_general_group_only() {
        let config = "[WM]\nfont=Noto Sans,20,-1,5,400,0,0,0,0,0\n\n[General]\nColorScheme=BreezeDark\nfont=Noto Sans,11,-1,5,400,0,0,0,0,0\n";
        assert_eq!(from_kdeglobals(config), Some(1.1));
        assert_eq!(from_kdeglobals("[WM]\nfont=Noto Sans,20,-1,5,400\n"), None);
        assert_eq!(from_kdeglobals(""), None);
    }
}
