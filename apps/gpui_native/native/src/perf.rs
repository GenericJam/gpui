//! Frame timing and process memory for `GPUI.Inspector.perf`: how long each window took
//! to build and paint its recent frames (from its root view's render to the end of its
//! paint), and how much memory the process holds resident.

use crate::nif::encode_command_result;
use crate::runtime::RuntimeResource;
use rustler::{Env, NifMap, NifResult, ResourceArc, Term};
use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;
use std::time::Duration;

/// How many of a window's most recent frame times are kept.
const KEPT: usize = 4096;

#[derive(Default)]
struct WindowFrames {
    /// Milliseconds each, oldest first.
    recent: VecDeque<f32>,
    /// Frames drawn since the window opened.
    count: u64,
}

/// The frame times of a runtime's windows.
#[derive(Default)]
pub(crate) struct FrameTimes {
    windows: Mutex<HashMap<u64, WindowFrames>>,
}

/// Frames a window drew after a given count, as `frame_times` returns them.
#[derive(NifMap, Debug, PartialEq)]
pub(crate) struct FramesSince {
    /// Frames the window has drawn since it opened.
    frames: u64,
    /// Build-and-paint time of each frame after `since` still kept, oldest first.
    durations_ms: Vec<f64>,
    /// Frames after `since` no longer kept (all but the last `KEPT`).
    dropped: u64,
    /// The process's resident memory, where the platform reports it.
    resident_bytes: Option<u64>,
}

impl FrameTimes {
    pub(crate) fn record(&self, window_id: u64, took: Duration) {
        let Ok(mut windows) = self.windows.lock() else {
            return;
        };
        let window = windows.entry(window_id).or_default();
        if window.recent.len() == KEPT {
            window.recent.pop_front();
        }
        window.recent.push_back(took.as_secs_f32() * 1000.0);
        window.count += 1;
    }

    pub(crate) fn forget(&self, window_id: u64) {
        if let Ok(mut windows) = self.windows.lock() {
            windows.remove(&window_id);
        }
    }

    fn since(&self, window_id: u64, since: u64) -> FramesSince {
        let windows = self.windows.lock().unwrap_or_else(|e| e.into_inner());
        let (frames, durations_ms, dropped) = match windows.get(&window_id) {
            Some(window) => {
                let new = window.count.saturating_sub(since);
                let kept = (new as usize).min(window.recent.len());
                let skip = window.recent.len() - kept;
                let durations = window
                    .recent
                    .iter()
                    .skip(skip)
                    .map(|ms| (f64::from(*ms) * 1000.0).round() / 1000.0)
                    .collect();
                (window.count, durations, new - kept as u64)
            }
            None => (0, Vec::new(), 0),
        };
        FramesSince {
            frames,
            durations_ms,
            dropped,
            resident_bytes: None,
        }
    }
}

pub(crate) fn frame_times_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
    since: u64,
) -> NifResult<Term<'a>> {
    let mut frames = runtime.state.frame_times.since(window_id, since);
    frames.resident_bytes = resident_bytes();
    encode_command_result::<FramesSince>(env, Ok(frames))
}

#[cfg(target_os = "linux")]
fn resident_bytes() -> Option<u64> {
    let statm = std::fs::read_to_string("/proc/self/statm").ok()?;
    let pages: u64 = statm.split_whitespace().nth(1)?.parse().ok()?;
    let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
    (page > 0).then(|| pages * page as u64)
}

#[cfg(target_os = "macos")]
fn resident_bytes() -> Option<u64> {
    let mut info: libc::rusage_info_v2 = unsafe { std::mem::zeroed() };
    let result = unsafe {
        libc::proc_pid_rusage(
            std::process::id() as libc::c_int,
            libc::RUSAGE_INFO_V2,
            &mut info as *mut libc::rusage_info_v2 as *mut libc::rusage_info_t,
        )
    };
    (result == 0).then_some(info.ri_resident_size)
}

#[cfg(windows)]
fn resident_bytes() -> Option<u64> {
    use windows::Win32::System::{
        ProcessStatus::{GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS},
        Threading::GetCurrentProcess,
    };

    let size = std::mem::size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
    let mut counters = PROCESS_MEMORY_COUNTERS {
        cb: size,
        ..Default::default()
    };
    unsafe { GetProcessMemoryInfo(GetCurrentProcess(), &mut counters, size) }.ok()?;
    Some(counters.WorkingSetSize as u64)
}

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
fn resident_bytes() -> Option<u64> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    const MS: Duration = Duration::from_millis(1);

    #[test]
    fn frames_since_a_count_are_the_newer_ones() {
        let times = FrameTimes::default();
        for ms in [4, 8, 12] {
            times.record(7, ms * MS);
        }

        let all = times.since(7, 0);
        assert_eq!(
            (all.frames, all.durations_ms, all.dropped),
            (3, vec![4.0, 8.0, 12.0], 0)
        );
        assert_eq!(times.since(7, 2).durations_ms, vec![12.0]);
        assert_eq!(times.since(7, 3).durations_ms, Vec::<f64>::new());
        assert_eq!(times.since(8, 0).frames, 0);
    }

    #[test]
    fn only_the_most_recent_frames_are_kept() {
        let times = FrameTimes::default();
        for _ in 0..KEPT + 10 {
            times.record(1, MS);
        }

        let all = times.since(1, 0);
        assert_eq!(all.frames, KEPT as u64 + 10);
        assert_eq!(all.durations_ms.len(), KEPT);
        assert_eq!(all.dropped, 10);
    }

    #[test]
    fn a_forgotten_window_has_no_frames() {
        let times = FrameTimes::default();
        times.record(1, MS);
        times.forget(1);
        assert_eq!(times.since(1, 0).frames, 0);
    }

    #[test]
    fn this_process_has_resident_memory() {
        assert!(resident_bytes().is_some_and(|bytes| bytes > 0));
    }
}
