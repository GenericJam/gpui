//! Crash reports. When native code panics, or the process gets a fatal signal (SIGSEGV,
//! SIGBUS, SIGILL, SIGABRT, SIGFPE; an unhandled exception on Windows), what happened, on
//! which thread, and a backtrace go to stderr and to a file in `GPUI_CRASH_DIR` (default
//! `<temp dir>/gpui-crashes`) named `gpui-crash-<os pid>-...txt`, so a process that dies
//! leaves a report its launcher can show. A fatal signal is then raised again with the
//! handler that was there before, so the process still dies of it.
//!
//! A report starts with a `GPUI panic in thread 'NAME' at FILE:LINE:COLUMN:` or `GPUI
//! fatal signal SIGNAME (N) in thread 'NAME'` line; on stderr it ends with `crash report:
//! PATH`.
//!
//! A panic inside a NIF call is no crash: the NIF wrapper catches it and the call raises
//! an Elixir error. Rust runs on a BEAM scheduler thread only inside a NIF call (or the
//! library's load, caught the same way), so a panic there that can still unwind is
//! recovered from: it gets Rust's usual message (its backtrace with `RUST_BACKTRACE`),
//! and no report. If unwinding then can't go on (it reaches a frame that can't unwind,
//! and the process aborts), the report that follows includes it.

use std::cell::RefCell;
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::OnceLock;

static DIR: OnceLock<PathBuf> = OnceLock::new();
static SEQUENCE: AtomicU32 = AtomicU32::new(0);

type Hook = Box<dyn Fn(&std::panic::PanicHookInfo<'_>) + Sync + Send + 'static>;

/// Rust's own hook, for panics a NIF call recovers from.
static RUST_HOOK: OnceLock<Hook> = OnceLock::new();

/// What std panics with when unwinding can't go on: the process aborts next.
const CANNOT_UNWIND: [&str; 2] = [
    "panic in a function that cannot unwind",
    "panic in a destructor during cleanup",
];

thread_local! {
    /// This thread's last panic thought recovered from, for the report of an abort it
    /// turns into.
    static RECOVERED: RefCell<Option<String>> = const { RefCell::new(None) };
}

/// Installs the panic hook and the fatal-signal handlers, once per process.
pub(crate) fn install() {
    static INSTALLED: std::sync::Once = std::sync::Once::new();
    INSTALLED.call_once(|| {
        let dir = std::env::var_os("GPUI_CRASH_DIR")
            .filter(|dir| !dir.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| std::env::temp_dir().join("gpui-crashes"));
        fatal::install(&dir);
        let _ = DIR.set(dir);
        let _ = RUST_HOOK.set(std::panic::take_hook());
        std::panic::set_hook(Box::new(report_panic));
    });
}

fn report_panic(info: &std::panic::PanicHookInfo) {
    let thread = std::thread::current();
    let name = thread.name().unwrap_or("<unnamed>");
    let message = info
        .payload()
        .downcast_ref::<&str>()
        .copied()
        .or_else(|| info.payload().downcast_ref::<String>().map(String::as_str))
        .unwrap_or("<non-string panic payload>");
    let location = info
        .location()
        .map(|at| format!("{}:{}:{}", at.file(), at.line(), at.column()))
        .unwrap_or_else(|| "<unknown>".to_string());
    let header = format!("GPUI panic in thread '{name}' at {location}:\n{message}\n");
    let cannot_unwind = CANNOT_UNWIND.iter().any(|known| message.starts_with(known));

    if !cannot_unwind && rustler::thread::is_scheduler_thread() {
        RECOVERED.with(|recovered| *recovered.borrow_mut() = Some(header));
        if let Some(rust_hook) = RUST_HOOK.get() {
            rust_hook(info);
        }
        return;
    }

    let backtrace = std::backtrace::Backtrace::force_capture();
    let earlier = RECOVERED
        .with(|recovered| recovered.borrow_mut().take())
        .filter(|_| cannot_unwind)
        .map(|earlier| format!("{earlier}\n"))
        .unwrap_or_default();
    let mut report = format!("{earlier}{header}\nbacktrace:\n{backtrace}\n");
    if let Some(path) = write_report(&report) {
        report.push_str(&format!("crash report: {}\n", path.display()));
    }
    let _ = std::io::stderr().lock().write_all(report.as_bytes());
}

/// Writes `report` to a new file in the crash directory; returns its path.
fn write_report(report: &str) -> Option<PathBuf> {
    let dir = DIR.get()?;
    std::fs::create_dir_all(dir).ok()?;
    let millis = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_millis());
    let sequence = SEQUENCE.fetch_add(1, Ordering::Relaxed);
    let path = dir.join(format!(
        "gpui-crash-{}-{millis}-{sequence}.txt",
        std::process::id()
    ));
    std::fs::write(&path, report).ok()?;
    Some(path)
}

/// Fatal signals. The handler first does only async-signal-safe work: it puts the previous
/// handler back (so a fault while reporting ends the process), arms a watchdog (`alarm`,
/// SIGALRM at its default: the process ends within `WATCHDOG_S` seconds whatever happens
/// next) and writes the signal line and the report file's path with `write(2)`, from a
/// stack buffer to a file whose path was prepared at install. The backtrace after that is
/// best effort: `backtrace(3)` isn't async-signal-safe (a fault inside malloc or the
/// loader's locks can deadlock it, which the watchdog cuts short, and the process then
/// dies of SIGALRM). The operating system's crash report (macOS DiagnosticReports, Linux
/// core dumps) has the authoritative stack. `backtrace` is primed at install: glibc loads
/// its unwinder on first use.
#[cfg(unix)]
mod fatal {
    use std::ffi::{c_int, c_void, CString};
    use std::mem::MaybeUninit;
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::OnceLock;

    const SIGNALS: [(c_int, &str); 5] = [
        (libc::SIGSEGV, "SIGSEGV"),
        (libc::SIGBUS, "SIGBUS"),
        (libc::SIGILL, "SIGILL"),
        (libc::SIGABRT, "SIGABRT"),
        (libc::SIGFPE, "SIGFPE"),
    ];
    const FRAMES: usize = 128;
    /// How long reporting may take before the watchdog ends the process.
    const WATCHDOG_S: libc::c_uint = 5;

    struct Paths {
        dir: CString,
        file: CString,
    }

    static PATHS: OnceLock<Paths> = OnceLock::new();
    static REPORTED: AtomicBool = AtomicBool::new(false);
    /// The handlers these replaced, by `SIGNALS` index; written before ours are installed.
    static mut PREVIOUS: [MaybeUninit<libc::sigaction>; SIGNALS.len()] =
        [const { MaybeUninit::uninit() }; SIGNALS.len()];

    pub(super) fn install(dir: &Path) {
        let file = dir.join(format!("gpui-crash-{}-fatal.txt", std::process::id()));
        let (Ok(dir), Ok(file)) = (
            CString::new(dir.as_os_str().as_bytes()),
            CString::new(file.as_os_str().as_bytes()),
        ) else {
            return;
        };
        let _ = PATHS.set(Paths { dir, file });
        prime_backtrace();

        for (index, (signal, _name)) in SIGNALS.iter().enumerate() {
            unsafe {
                let mut action: libc::sigaction = std::mem::zeroed();
                action.sa_sigaction = handler as *const () as usize;
                action.sa_flags = libc::SA_SIGINFO | libc::SA_ONSTACK;
                libc::sigemptyset(&mut action.sa_mask);
                let previous = (&raw mut PREVIOUS[index]).cast::<libc::sigaction>();
                libc::sigaction(*signal, &action, previous);
            }
        }
    }

    extern "C" fn handler(signal: c_int, info: *mut libc::siginfo_t, _context: *mut c_void) {
        let Some(index) = SIGNALS.iter().position(|(known, _)| *known == signal) else {
            return;
        };
        // Async-signal-safe work first: the handler from before ours back, so a fault
        // while reporting ends the process as this one would have.
        unsafe {
            let previous = (&raw const PREVIOUS[index]).cast::<libc::sigaction>();
            libc::sigaction(signal, previous, std::ptr::null_mut());
        }
        if !REPORTED.swap(true, Ordering::SeqCst) {
            arm_watchdog();
            report(signal, SIGNALS[index].1, unsafe { sender(info) });
        }
        // The previous handler takes the signal (the default one ends the process): raised
        // again it is delivered when this returns; a fault would recur anyway.
        unsafe { libc::raise(signal) };
    }

    /// Ends the process with SIGALRM if reporting hangs (`backtrace(3)` isn't
    /// async-signal-safe: a fault inside malloc or the loader's locks can deadlock it).
    fn arm_watchdog() {
        unsafe {
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_sigaction = libc::SIG_DFL;
            libc::sigemptyset(&mut action.sa_mask);
            libc::sigaction(libc::SIGALRM, &action, std::ptr::null_mut());
            libc::alarm(WATCHDOG_S);
        }
    }

    /// The process that sent the signal with `kill(2)` or `sigqueue(3)`, when another one
    /// did: the signal then says nothing about this process's own code. `None` for a
    /// fault (whose `si_code` says which, and whose `si_pid` isn't set) or a signal this
    /// process raised itself (`abort`).
    #[cfg(any(target_os = "macos", all(target_os = "linux", target_env = "gnu")))]
    unsafe fn sender(info: *const libc::siginfo_t) -> Option<(libc::pid_t, c_int)> {
        if info.is_null() {
            return None;
        }
        let code = (*info).si_code;
        // Linux: SI_USER (0) and the other codes of signals sent by a process are <= 0.
        // macOS: 0 from kill(2) (its headers say SI_USER 0x10001, SI_QUEUE 0x10002). It
        // reports a SIGSEGV or SIGBUS another process sent as a fault, without the sender.
        let sent = if cfg!(target_os = "macos") {
            matches!(code, 0 | 0x10001 | 0x10002)
        } else {
            code <= 0
        };
        let pid = if sent { (*info).si_pid() } else { 0 };
        (pid > 0 && pid != libc::getpid()).then_some((pid, code))
    }

    #[cfg(not(any(target_os = "macos", all(target_os = "linux", target_env = "gnu"))))]
    unsafe fn sender(_info: *const libc::siginfo_t) -> Option<(libc::pid_t, c_int)> {
        None
    }

    /// The signal line (and who sent the signal, when another process did) and the report
    /// file's path with `write(2)` alone, then the backtrace, best effort.
    fn report(signal: c_int, name: &str, sender: Option<(libc::pid_t, c_int)>) {
        let mut header = Buffer::new();
        header.push(b"\nGPUI fatal signal ");
        header.push(name.as_bytes());
        header.push(b" (");
        header.number(signal as u64);
        header.push(b") in thread '");
        thread_name(&mut header);
        header.push(b"'\n");
        if let Some((pid, code)) = sender {
            header.push(b"sent by process ");
            header.number(pid as u64);
            header.push(b" (si_code ");
            if code < 0 {
                header.push(b"-");
            }
            header.number(code.unsigned_abs() as u64);
            header.push(b"): not a fault in this process\n");
        }

        let file = match PATHS.get() {
            Some(paths) => unsafe {
                libc::mkdir(paths.dir.as_ptr(), 0o755);
                libc::open(
                    paths.file.as_ptr(),
                    libc::O_WRONLY | libc::O_CREAT | libc::O_APPEND | libc::O_CLOEXEC,
                    0o644 as libc::c_uint,
                )
            },
            None => -1,
        };
        let fds: &[c_int] = if file >= 0 { &[2, file] } else { &[2] };

        for fd in fds {
            write_all(*fd, header.bytes());
        }
        if let (true, Some(paths)) = (file >= 0, PATHS.get()) {
            write_all(2, b"crash report: ");
            write_all(2, paths.file.as_bytes());
            write_all(2, b"\n");
        }
        for fd in fds {
            write_all(*fd, b"backtrace:\n");
        }
        write_backtrace(fds);
        if file >= 0 {
            unsafe { libc::close(file) };
        }
    }

    #[cfg(any(target_os = "macos", all(target_os = "linux", target_env = "gnu")))]
    fn prime_backtrace() {
        let mut frames = [std::ptr::null_mut::<c_void>(); 1];
        unsafe { libc::backtrace(frames.as_mut_ptr(), 1) };
    }

    #[cfg(not(any(target_os = "macos", all(target_os = "linux", target_env = "gnu"))))]
    fn prime_backtrace() {}

    #[cfg(any(target_os = "macos", all(target_os = "linux", target_env = "gnu")))]
    fn write_backtrace(fds: &[c_int]) {
        let mut frames = [std::ptr::null_mut::<c_void>(); FRAMES];
        let count = unsafe { libc::backtrace(frames.as_mut_ptr(), FRAMES as c_int) };
        for fd in fds {
            unsafe { libc::backtrace_symbols_fd(frames.as_ptr(), count, *fd) };
        }
    }

    #[cfg(not(any(target_os = "macos", all(target_os = "linux", target_env = "gnu"))))]
    fn write_backtrace(fds: &[c_int]) {
        let _ = FRAMES;
        for fd in fds {
            write_all(*fd, b"(no backtrace on this platform)\n");
        }
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    fn thread_name(buffer: &mut Buffer) {
        let mut name = [0 as libc::c_char; 64];
        let found = unsafe {
            libc::pthread_getname_np(libc::pthread_self(), name.as_mut_ptr(), name.len())
        } == 0;
        // `c_char` is i8 on x86_64 and macOS but already u8 on aarch64 Linux.
        #[allow(clippy::unnecessary_cast)]
        let name = name.map(|byte| byte as u8);
        let length = name.iter().position(|byte| *byte == 0).unwrap_or(0);
        if found && length > 0 {
            buffer.push(&name[..length]);
        } else {
            buffer.push(b"<unnamed>");
        }
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    fn thread_name(buffer: &mut Buffer) {
        buffer.push(b"<unnamed>");
    }

    fn write_all(fd: c_int, mut bytes: &[u8]) {
        while !bytes.is_empty() {
            let written = unsafe { libc::write(fd, bytes.as_ptr().cast(), bytes.len()) };
            if written <= 0 {
                return;
            }
            bytes = &bytes[written as usize..];
        }
    }

    /// Text built without allocating.
    struct Buffer {
        bytes: [u8; 256],
        length: usize,
    }

    impl Buffer {
        fn new() -> Self {
            Self {
                bytes: [0; 256],
                length: 0,
            }
        }

        fn push(&mut self, bytes: &[u8]) {
            let room = (self.bytes.len() - self.length).min(bytes.len());
            self.bytes[self.length..self.length + room].copy_from_slice(&bytes[..room]);
            self.length += room;
        }

        fn number(&mut self, mut value: u64) {
            let mut digits = [0u8; 20];
            let mut at = digits.len();
            loop {
                at -= 1;
                digits[at] = b'0' + (value % 10) as u8;
                value /= 10;
                if value == 0 {
                    break;
                }
            }
            self.push(&digits[at..]);
        }

        fn bytes(&self) -> &[u8] {
            &self.bytes[..self.length]
        }
    }

    /// Raises `name` ("segv", "abort") in this process, for `test_crash`.
    #[cfg(feature = "inspect")]
    pub(super) fn raise(name: &str) {
        match name {
            "segv" => unsafe { libc::raise(libc::SIGSEGV) },
            _ => std::process::abort(),
        };
    }
}

/// An unhandled exception (an access violation, say): reported, then passed on to the
/// filter from before, if any, so Windows ends the process as it would have.
#[cfg(windows)]
mod fatal {
    use std::path::Path;
    use std::sync::OnceLock;
    use windows::Win32::System::Diagnostics::Debug::{
        SetUnhandledExceptionFilter, EXCEPTION_POINTERS, LPTOP_LEVEL_EXCEPTION_FILTER,
    };

    /// `EXCEPTION_CONTINUE_SEARCH`.
    const CONTINUE_SEARCH: i32 = 0;

    static PREVIOUS: OnceLock<LPTOP_LEVEL_EXCEPTION_FILTER> = OnceLock::new();

    pub(super) fn install(_dir: &Path) {
        let previous = unsafe { SetUnhandledExceptionFilter(Some(filter)) };
        let _ = PREVIOUS.set(previous);
    }

    unsafe extern "system" fn filter(pointers: *const EXCEPTION_POINTERS) -> i32 {
        let record = unsafe {
            pointers
                .as_ref()
                .and_then(|pointers| pointers.ExceptionRecord.as_ref())
        };
        let (code, address) = record.map_or((0, std::ptr::null_mut()), |record| {
            (record.ExceptionCode.0 as u32, record.ExceptionAddress)
        });
        let thread = std::thread::current();
        let name = thread.name().unwrap_or("<unnamed>");
        let mut report = format!(
            "\nGPUI fatal exception 0x{code:08X} ({}) at {address:?} in thread '{name}'\nbacktrace:\n{}\n",
            exception_name(code),
            std::backtrace::Backtrace::force_capture()
        );
        if let Some(path) = super::write_report(&report) {
            report.push_str(&format!("crash report: {}\n", path.display()));
        }
        eprint!("{report}");

        match PREVIOUS.get().copied().flatten() {
            Some(previous) => unsafe { previous(pointers) },
            None => CONTINUE_SEARCH,
        }
    }

    fn exception_name(code: u32) -> &'static str {
        match code {
            0xC000_0005 => "access violation",
            0xC000_00FD => "stack overflow",
            0xC000_001D => "illegal instruction",
            0xC000_0094 => "integer divide by zero",
            0xC000_008E => "float divide by zero",
            0xC000_0006 => "in-page error",
            0x8000_0003 => "breakpoint",
            _ => "exception",
        }
    }

    /// Raises an access violation ("segv") or aborts, for `test_crash`.
    #[cfg(feature = "inspect")]
    pub(super) fn raise(name: &str) {
        use windows::Win32::System::Diagnostics::Debug::RaiseException;
        match name {
            "segv" => unsafe { RaiseException(0xC000_0005, 0, None) },
            _ => std::process::abort(),
        }
    }
}

#[cfg(not(any(unix, windows)))]
mod fatal {
    pub(super) fn install(_dir: &std::path::Path) {}

    #[cfg(feature = "inspect")]
    pub(super) fn raise(_name: &str) {
        std::process::abort();
    }
}

/// Crashes this process on purpose, on a thread named `gpui-test-crash`, so tests can see
/// what a crash reports: `"panic"` panics where it can't unwind (the process aborts),
/// `"segv"` raises a segmentation fault (an access violation on Windows), `"abort"`
/// aborts. `"caught"` panics in the NIF call instead, which recovers from it: no crash.
/// Only in development builds (the `inspect` feature).
#[cfg(feature = "inspect")]
pub(crate) fn test_crash(kind: &str) -> Result<(), String> {
    let kind = match kind {
        // In the NIF call itself: it raises an Elixir error and the process lives on.
        "caught" => panic!("GPUI test crash: a panic its NIF call recovers from (test_crash)"),
        "panic" | "segv" | "abort" => kind.to_string(),
        other => {
            return Err(format!(
                "unknown_crash: {other} (panic, segv, abort or caught)"
            ))
        }
    };
    std::thread::Builder::new()
        .name("gpui-test-crash".to_string())
        .spawn(move || match kind.as_str() {
            "panic" => panic_without_unwinding(),
            other => fatal::raise(other),
        })
        .map(|_thread| ())
        .map_err(|error| format!("spawn_failed: {error}"))
}

#[cfg(feature = "inspect")]
extern "C" fn panic_without_unwinding() {
    panic!("GPUI test crash: a deliberate panic (test_crash)");
}

#[cfg(all(feature = "real-gpui", not(feature = "inspect")))]
pub(crate) fn test_crash(_kind: &str) -> Result<(), String> {
    Err("test_crash_not_built: test_crash is only in development builds".to_string())
}

#[cfg(feature = "real-gpui")]
pub(crate) fn test_crash_impl<'a>(
    env: rustler::Env<'a>,
    kind: String,
) -> rustler::NifResult<rustler::Term<'a>> {
    crate::nif::encode_command_result(env, test_crash(&kind).map(|()| kind))
}
