//! Which native library a running application loaded (`GPUI.Inspector`'s `health`): the
//! build variant, the cargo features and profile it was compiled with, the checkout and
//! commit it was built from, and the file the operating system mapped it from. With a main
//! checkout and a worktree both built and running, this tells them apart.

use crate::*;

/// The loaded library's build, as the `native_build` NIF returns it.
#[derive(Clone, Debug, NifMap)]
pub(crate) struct NativeBuild {
    /// `GPUI.Native.NIF`'s name for the build (`gpui-component-inspect`, `vanilla`, ...),
    /// passed in by `GPUI.Native.NIF` or the precompiled-NIF workflow; `nil` for a library
    /// cargo built without it (`cargo test`).
    pub(crate) variant: Option<String>,
    /// The cargo features it was compiled with.
    pub(crate) features: Vec<String>,
    /// `debug` or `release`.
    pub(crate) profile: String,
    /// The crate's directory when it was built: which checkout it came from.
    pub(crate) source: String,
    /// The checkout's `git describe --always --dirty` when `GPUI.Native.NIF` built it, or
    /// the release commit for a precompiled artifact; `nil` when unknown (no git, a
    /// repository that doesn't track the crate, built without it).
    pub(crate) commit: Option<String>,
    /// The file the library was loaded from, as the operating system reported it then.
    pub(crate) path: Option<String>,
    /// That file's modification time when the library loaded (seconds since the Unix
    /// epoch): when the build wrote it.
    pub(crate) modified: Option<u64>,
}

const FEATURES: [(&str, bool); 7] = [
    ("real-gpui", cfg!(feature = "real-gpui")),
    ("desktop", cfg!(feature = "desktop")),
    ("components", cfg!(feature = "components")),
    ("vanilla-host", cfg!(feature = "vanilla-host")),
    ("gpui-component-host", cfg!(feature = "gpui-component-host")),
    ("inspect", cfg!(feature = "inspect")),
    ("native-test", cfg!(feature = "native-test")),
];

/// The file the library was loaded from and its modification time, read once when it
/// loads: a rebuild renames a new file over that path while the app keeps the one it
/// mapped, and must not be reported as the loaded one.
static LOADED_FILE: std::sync::LazyLock<(Option<String>, Option<u64>)> =
    std::sync::LazyLock::new(|| {
        let path = library_path();
        let modified = path
            .as_ref()
            .and_then(|path| std::fs::metadata(path).ok())
            .and_then(|metadata| metadata.modified().ok())
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|elapsed| elapsed.as_secs());
        (
            path.map(|path| path.to_string_lossy().into_owned()),
            modified,
        )
    });

/// Notes the loaded file. Called from the NIF's `load`.
pub(crate) fn record_loaded_file() {
    std::sync::LazyLock::force(&LOADED_FILE);
}

pub(crate) fn native_build() -> NativeBuild {
    let (path, modified) = LOADED_FILE.clone();

    NativeBuild {
        variant: option_env!("GPUI_NIF_VARIANT").map(str::to_string),
        features: FEATURES
            .iter()
            .filter(|(_name, on)| *on)
            .map(|(name, _on)| name.to_string())
            .collect(),
        profile: if cfg!(debug_assertions) {
            "debug"
        } else {
            "release"
        }
        .to_string(),
        source: env!("CARGO_MANIFEST_DIR").to_string(),
        commit: option_env!("GPUI_NIF_COMMIT")
            .filter(|commit| !commit.is_empty())
            .map(str::to_string),
        path,
        modified,
    }
}

/// The `native_build` NIF.
pub(crate) fn native_build_impl(env: Env<'_>) -> NifResult<Term<'_>> {
    Ok((atoms::ok(), native_build()).encode(env))
}

/// The file of the module (library or executable) this code is in.
#[cfg(target_os = "windows")]
fn library_path() -> Option<std::path::PathBuf> {
    use std::os::windows::ffi::OsStringExt;
    use windows::{
        core::PCWSTR,
        Win32::{
            Foundation::HMODULE,
            System::LibraryLoader::{
                GetModuleFileNameW, GetModuleHandleExW, GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
                GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            },
        },
    };

    let mut module = HMODULE::default();
    // SAFETY: with FROM_ADDRESS the "name" is an address inside the module: this function.
    unsafe {
        GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            PCWSTR(library_path as *const () as *const u16),
            &mut module,
        )
    }
    .ok()?;
    let mut buffer = vec![0u16; 1024];
    loop {
        // SAFETY: `module` is this module, which stays loaded while its code runs.
        let length = unsafe { GetModuleFileNameW(Some(module), &mut buffer) } as usize;
        if length == 0 {
            return None;
        }
        if length < buffer.len() {
            buffer.truncate(length);
            return Some(std::ffi::OsString::from_wide(&buffer).into());
        }
        // Truncated: the path is longer than the buffer.
        buffer.resize(buffer.len() * 2, 0);
    }
}

/// The file of the module (library or executable) this code is in.
#[cfg(unix)]
fn library_path() -> Option<std::path::PathBuf> {
    use std::os::unix::ffi::OsStrExt;

    let mut info: libc::Dl_info = unsafe { std::mem::zeroed() };
    // SAFETY: `dladdr` only reads the address, an address inside this module.
    let found = unsafe { libc::dladdr(library_path as *const libc::c_void, &mut info) };
    if found == 0 || info.dli_fname.is_null() {
        return None;
    }
    // SAFETY: `dli_fname` is a NUL-terminated string owned by the dynamic loader.
    let name = unsafe { std::ffi::CStr::from_ptr(info.dli_fname) };
    Some(std::ffi::OsStr::from_bytes(name.to_bytes()).into())
}

#[cfg(not(any(target_os = "windows", unix)))]
fn library_path() -> Option<std::path::PathBuf> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_path_is_the_module_the_code_is_in() {
        // In a test the code is linked into the test executable.
        let reported = library_path().expect("a path");
        let executable = std::env::current_exe().expect("current exe");
        assert_eq!(
            std::fs::canonicalize(reported).expect("reported path exists"),
            std::fs::canonicalize(executable).expect("executable exists")
        );
    }

    #[test]
    fn the_build_names_its_file_profile_and_features() {
        let build = native_build();
        assert!(build.modified.is_some());
        assert_eq!(build.profile == "debug", cfg!(debug_assertions));
        assert_eq!(
            build.features.iter().any(|feature| feature == "real-gpui"),
            cfg!(feature = "real-gpui")
        );
        assert!(std::path::Path::new(&build.source)
            .join("Cargo.toml")
            .is_file());
    }
}
