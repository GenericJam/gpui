//! The animation clock (`GPUI.Inspector.clock`): pauses, steps or finishes the animations
//! of every window, through the process-global clock in the patched gpui
//! (`compat/gpui/src/animation_clock.rs`) that gpui's animation elements, gpui-component's
//! transitions and caret, and this crate's spinners and motion read.

use crate::gpui;
use crate::nif::{encode_command_result, execute_window_command_with_timeout};
use crate::runtime::RuntimeResource;
use crate::window::WindowCommand;
use gpui::animation_clock::{self, AnimationClock, CaretMode, ClockMode};
use rustler::{Env, NifMap, NifResult, ResourceArc, Term};

/// What to do with the clock.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ClockRequest {
    Status,
    Pause(CaretMode),
    Resume(CaretMode),
    Finish(CaretMode),
    Advance(std::time::Duration, CaretMode),
}

/// The clock after a request, as `GPUI.Inspector.clock/3` returns it.
#[derive(NifMap, Debug, PartialEq)]
pub(crate) struct ClockStatus {
    state: String,
    now_ms: u64,
    caret: String,
}

/// Reads `action` ("status", "pause", "resume", "finish", "advance" by `milliseconds`) and
/// `caret` ("hide", "initial", or "" for the action's default: hidden while paused or
/// finished, as it was when resuming).
fn request(action: &str, milliseconds: u64, caret: &str) -> Result<ClockRequest, String> {
    let caret = |default| match caret {
        "" => Ok(default),
        "hide" => Ok(CaretMode::Hide),
        "initial" => Ok(CaretMode::Initial),
        other => Err(format!("invalid_caret: {other} (hide or initial)")),
    };
    match action {
        "status" => Ok(ClockRequest::Status),
        "pause" => caret(CaretMode::Hide).map(ClockRequest::Pause),
        "finish" => caret(CaretMode::Hide).map(ClockRequest::Finish),
        "resume" => caret(CaretMode::Initial).map(ClockRequest::Resume),
        "advance" => caret(CaretMode::Hide).map(|caret| {
            ClockRequest::Advance(std::time::Duration::from_millis(milliseconds), caret)
        }),
        other => Err(format!(
            "invalid_action: {other} (status, pause, resume, finish or advance)"
        )),
    }
}

fn status(clock: AnimationClock, elapsed: std::time::Duration) -> ClockStatus {
    ClockStatus {
        state: match clock.mode() {
            ClockMode::Running => "running",
            ClockMode::Paused => "paused",
            ClockMode::Finished => "finished",
        }
        .to_string(),
        now_ms: elapsed.as_millis() as u64,
        caret: match clock.caret_mode() {
            CaretMode::Hide => "hide",
            CaretMode::Initial => "initial",
        }
        .to_string(),
    }
}

/// The clock after a change, and a receiver per window that completes when the window
/// has drawn a frame at the new time.
pub(crate) struct ClockChange {
    pub(crate) status: ClockStatus,
    pub(crate) frames: Vec<std::sync::mpsc::Receiver<Result<(), String>>>,
}

/// How long a change waits for every window to draw at the new time (software rendering
/// can be slow).
pub(crate) const FRAME_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

/// Applies `request` to the global clock and redraws every window so they show it. Runs
/// on the GPUI thread.
pub(crate) fn apply(request: ClockRequest, cx: &mut gpui::App) -> ClockStatus {
    let clock = match request {
        ClockRequest::Status => {
            return status(animation_clock::snapshot(), animation_clock::elapsed())
        }
        ClockRequest::Pause(caret) => animation_clock::pause(caret),
        ClockRequest::Resume(caret) => animation_clock::resume(caret),
        ClockRequest::Finish(caret) => animation_clock::finish(caret),
        ClockRequest::Advance(by, caret) => animation_clock::advance(by, caret),
    };
    // Every view renders again: animation elements read the new time, carets their mode.
    cx.refresh_windows();
    status(clock, animation_clock::elapsed())
}

/// The `clock` NIF: changes the animation clock (or reads it, for "status"), redraws
/// every window and returns once runtime's windows have drawn a frame at the new time.
pub(crate) fn clock_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    action: String,
    milliseconds: u64,
    caret: String,
) -> NifResult<Term<'a>> {
    let request = match request(&action, milliseconds, &caret) {
        Ok(request) => request,
        Err(reason) => return encode_command_result::<()>(env, Err(reason)),
    };
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    let command = WindowCommand::Clock {
        runtime_id: runtime.id,
        request,
        reply,
    };
    let result = execute_window_command_with_timeout(
        &runtime,
        command,
        receiver,
        std::time::Duration::from_secs(5),
    )
    .and_then(|change| {
        let deadline = std::time::Instant::now() + FRAME_TIMEOUT;
        for frame in change.frames {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            match frame.recv_timeout(left) {
                // A window closed meanwhile has no frame to wait for.
                Ok(_) | Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {}
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                    return Err("frame_timeout: a window drew no frame at the new time".into())
                }
            }
        }
        Ok(change.status)
    });
    encode_command_result(env, result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use gpui::animation_clock::{Caret, Instant};
    use std::time::Duration;

    const MS: Duration = Duration::from_millis(1);

    #[test]
    fn a_running_clock_is_real_time() {
        let clock = AnimationClock::new();
        let real = Instant::now();
        assert_eq!(clock.now(real), real);
        assert_eq!(clock.mode(), ClockMode::Running);
        assert_eq!(clock.caret(), Caret::Blink);
    }

    #[test]
    fn paused_time_stands_still_and_advances_exactly() {
        let start = Instant::now();
        let mut clock = AnimationClock::new();
        clock.pause(start + 10 * MS, CaretMode::Hide);

        assert_eq!(clock.now(start + 5_000 * MS), start + 10 * MS);
        assert_eq!(clock.caret(), Caret::Hidden);

        clock.advance(start + 9_000 * MS, 250 * MS, CaretMode::Hide);
        assert_eq!(clock.mode(), ClockMode::Paused);
        assert_eq!(clock.now(start + 20_000 * MS), start + 260 * MS);
        assert_eq!(clock.elapsed(start + 20_000 * MS), 250 * MS);
    }

    #[test]
    fn resuming_continues_from_the_paused_time() {
        let start = Instant::now();
        let mut clock = AnimationClock::new();
        clock.pause(start + 100 * MS, CaretMode::Hide);
        clock.advance(start + 200 * MS, 50 * MS, CaretMode::Hide);
        // Resumed 2 s later (real), the clock carries on from 150 ms.
        clock.resume(start + 2_100 * MS, CaretMode::Initial);

        assert_eq!(clock.mode(), ClockMode::Running);
        assert_eq!(clock.now(start + 2_100 * MS), start + 150 * MS);
        assert_eq!(clock.now(start + 2_400 * MS), start + 450 * MS);
        assert_eq!(clock.caret(), Caret::Blink);
    }

    #[test]
    fn advancing_a_running_clock_pauses_it_first() {
        let start = Instant::now();
        let mut clock = AnimationClock::new();
        clock.advance(start + 40 * MS, 250 * MS, CaretMode::Hide);
        assert_eq!(clock.mode(), ClockMode::Paused);
        assert_eq!(clock.now(start + 9_000 * MS), start + 290 * MS);
    }

    #[test]
    fn finishing_freezes_time_and_pausing_after_keeps_it() {
        let start = Instant::now();
        let mut clock = AnimationClock::new();
        clock.pause(start + 30 * MS, CaretMode::Hide);
        clock.finish(start + 900 * MS, CaretMode::Initial);

        assert_eq!(clock.mode(), ClockMode::Finished);
        assert_eq!(clock.now(start + 5_000 * MS), start + 30 * MS);
        assert_eq!(clock.caret(), Caret::Steady);

        clock.pause(start + 7_000 * MS, CaretMode::Hide);
        assert_eq!(clock.mode(), ClockMode::Paused);
        assert_eq!(clock.now(start + 7_000 * MS), start + 30 * MS);
    }

    #[test]
    fn every_change_moves_the_generation() {
        let start = Instant::now();
        let mut clock = AnimationClock::new();
        let before = clock.generation();
        clock.pause(start, CaretMode::Hide);
        clock.resume(start, CaretMode::Initial);
        assert_eq!(clock.generation(), before + 2);
    }

    #[test]
    fn requests_take_the_action_defaults_and_refuse_unknown_values() {
        assert_eq!(
            request("pause", 0, ""),
            Ok(ClockRequest::Pause(CaretMode::Hide))
        );
        assert_eq!(
            request("resume", 0, ""),
            Ok(ClockRequest::Resume(CaretMode::Initial))
        );
        assert_eq!(
            request("finish", 0, "initial"),
            Ok(ClockRequest::Finish(CaretMode::Initial))
        );
        assert_eq!(
            request("advance", 250, ""),
            Ok(ClockRequest::Advance(250 * MS, CaretMode::Hide))
        );
        assert!(request("rewind", 0, "").is_err());
        assert!(request("pause", 0, "blink").is_err());
    }

    #[test]
    fn an_image_steps_through_every_frame_whose_delay_passed() {
        let delays = [100 * MS, 100 * MS, 300 * MS];
        let delay = |frame: usize| delays[frame];

        // Within a frame: no step, the time spent on it kept.
        assert_eq!(
            animation_clock::step_frames(0, 3, 60 * MS, delay),
            (0, 60 * MS)
        );
        // 350 ms from frame 0: past frames 0 and 1, 150 ms into frame 2.
        assert_eq!(
            animation_clock::step_frames(0, 3, 350 * MS, delay),
            (2, 150 * MS)
        );
        // Whole loops (500 ms each) are skipped: 10 loops and 120 ms later is frame 1.
        assert_eq!(
            animation_clock::step_frames(0, 3, 5_120 * MS, delay),
            (1, 20 * MS)
        );
        // Rendering again without time moving steps nothing more.
        assert_eq!(
            animation_clock::step_frames(1, 3, 20 * MS, delay),
            (1, 20 * MS)
        );
        // Frames without delays move one frame, as without the clock.
        assert_eq!(
            animation_clock::step_frames(1, 3, 50 * MS, |_| Duration::ZERO),
            (2, Duration::ZERO)
        );
    }

    fn spawn_timer(
        cx: &gpui::TestAppContext,
        duration: Duration,
        transition: bool,
    ) -> std::sync::Arc<std::sync::atomic::AtomicBool> {
        let done = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let executor = cx.executor();
        let flag = done.clone();
        cx.executor()
            .spawn(async move {
                if transition {
                    animation_clock::transition_timer(&executor, duration).await;
                } else {
                    animation_clock::timer(&executor, duration).await;
                }
                flag.store(true, std::sync::atomic::Ordering::SeqCst);
            })
            .detach();
        cx.run_until_parked();
        done
    }

    #[gpui::test]
    fn a_running_timer_ends_when_the_clock_is_advanced_past_it(cx: &mut gpui::TestAppContext) {
        use std::sync::atomic::Ordering::SeqCst;
        // The only test that changes the process's clock; it leaves it running.

        // Started while running; the executor's own time never moves here.
        let delay = spawn_timer(cx, 5_000 * MS, false);
        let transition = spawn_timer(cx, 150 * MS, true);
        assert!(!delay.load(SeqCst) && !transition.load(SeqCst));

        animation_clock::pause(CaretMode::Hide);
        cx.run_until_parked();
        assert!(!delay.load(SeqCst) && !transition.load(SeqCst));

        // A transition ends at once when the clock finishes; a delay stands still.
        animation_clock::finish(CaretMode::Hide);
        cx.run_until_parked();
        assert!(transition.load(SeqCst));
        assert!(!delay.load(SeqCst));

        animation_clock::advance(6_000 * MS, CaretMode::Hide);
        cx.run_until_parked();
        assert!(delay.load(SeqCst));

        animation_clock::resume(CaretMode::Initial);
    }

    #[test]
    fn status_names_the_state_and_caret() {
        let mut clock = AnimationClock::new();
        clock.finish(Instant::now(), CaretMode::Hide);
        assert_eq!(
            status(clock, 1_500 * MS),
            ClockStatus {
                state: "finished".into(),
                now_ms: 1_500,
                caret: "hide".into()
            }
        );
    }
}
