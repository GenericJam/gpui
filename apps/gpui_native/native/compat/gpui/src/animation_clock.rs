//! GPUI-ELIXIR PATCH: a process-global clock for animation time.
//!
//! Animation code reads the time from here instead of `Instant::now()`, so a test or an
//! agent can pause animations, step them, or show their end state (`GPUI.Inspector.clock`).
//! Until something changes the mode, the clock is real time and costs one atomic load.
//!
//! * running: real time, minus the time spent paused (resuming continues where it stopped);
//! * paused: time stands still; [`advance`] moves it forward;
//! * finished: time stands still and finite animations draw their end, repeating ones
//!   their start ([`is_finished`]); transition timers complete at once.
//!
//! The caret of text inputs follows the clock too ([`caret`]). Nothing redraws here:
//! whoever changes the clock refreshes the windows.

use crate::BackgroundExecutor;
use futures::channel::oneshot;
use futures::future::{self, Either};
pub use scheduler::Instant;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

/// How animation time moves.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ClockMode {
    /// Real time.
    Running,
    /// Time stands still until advanced or resumed.
    Paused,
    /// Time stands still; animations show their end state.
    Finished,
}

/// Whether text carets are drawn while the clock runs, is paused or finished.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CaretMode {
    /// Never drawn.
    Hide,
    /// Blinks as usual while running; drawn steadily while paused or finished.
    Initial,
}

/// What a text caret does now.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Caret {
    /// Blinks as usual.
    Blink,
    /// Drawn, without blinking.
    Steady,
    /// Not drawn.
    Hidden,
}

/// The clock's state: a value type so it can be tested with explicit instants.
#[derive(Clone, Copy, Debug)]
pub struct AnimationClock {
    mode: ClockMode,
    caret: CaretMode,
    /// While running: clock time minus real time, in nanoseconds.
    offset_nanos: i128,
    /// While paused or finished: the clock's time.
    frozen: Option<Instant>,
    /// The first instant the clock saw: `elapsed` counts from it.
    epoch: Option<Instant>,
    /// Bumped by every change, so a waiting timer can tell time jumped under it.
    generation: u64,
}

impl Default for AnimationClock {
    fn default() -> Self {
        Self::new()
    }
}

impl AnimationClock {
    /// A running clock showing real time.
    pub const fn new() -> Self {
        Self {
            mode: ClockMode::Running,
            caret: CaretMode::Initial,
            offset_nanos: 0,
            frozen: None,
            epoch: None,
            generation: 0,
        }
    }

    /// The mode.
    pub fn mode(&self) -> ClockMode {
        self.mode
    }

    /// The caret mode.
    pub fn caret_mode(&self) -> CaretMode {
        self.caret
    }

    /// Bumped by every change.
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// The clock's time when real time is `real`.
    pub fn now(&self, real: Instant) -> Instant {
        match (self.mode, self.frozen) {
            (ClockMode::Running, _) | (_, None) => shift(real, self.offset_nanos),
            (_, Some(frozen)) => frozen,
        }
    }

    /// Clock time since the first instant the clock saw.
    pub fn elapsed(&self, real: Instant) -> Duration {
        let epoch = self.epoch.unwrap_or(real);
        self.now(real).saturating_duration_since(epoch)
    }

    /// Stops time where it is (from finished, keeps the time it stopped at).
    pub fn pause(&mut self, real: Instant, caret: CaretMode) {
        self.freeze(real);
        self.mode = ClockMode::Paused;
        self.changed(caret);
    }

    /// Stops time and shows every animation's end state.
    pub fn finish(&mut self, real: Instant, caret: CaretMode) {
        self.freeze(real);
        self.mode = ClockMode::Finished;
        self.changed(caret);
    }

    /// Moves time forward by `by`, leaving the clock paused.
    pub fn advance(&mut self, real: Instant, by: Duration, caret: CaretMode) {
        self.freeze(real);
        self.frozen = self.frozen.map(|frozen| frozen + by);
        self.mode = ClockMode::Paused;
        self.changed(caret);
    }

    /// Lets time run again from where it stopped.
    pub fn resume(&mut self, real: Instant, caret: CaretMode) {
        self.see(real);
        if let Some(frozen) = self.frozen.take() {
            self.offset_nanos = signed_nanos(frozen, real);
        }
        self.mode = ClockMode::Running;
        self.changed(caret);
    }

    /// What text carets do now.
    pub fn caret(&self) -> Caret {
        match (self.caret, self.mode) {
            (CaretMode::Hide, _) => Caret::Hidden,
            (CaretMode::Initial, ClockMode::Running) => Caret::Blink,
            (CaretMode::Initial, _) => Caret::Steady,
        }
    }

    fn see(&mut self, real: Instant) {
        if self.epoch.is_none() {
            self.epoch = Some(real);
        }
    }

    fn freeze(&mut self, real: Instant) {
        self.see(real);
        if self.mode == ClockMode::Running || self.frozen.is_none() {
            self.frozen = Some(shift(real, self.offset_nanos));
        }
    }

    fn changed(&mut self, caret: CaretMode) {
        self.caret = caret;
        self.generation += 1;
    }
}

/// `real` moved by `offset` nanoseconds (clock time never precedes the instants it was
/// derived from, so the subtraction stays in range).
fn shift(real: Instant, offset: i128) -> Instant {
    let magnitude = Duration::from_nanos(offset.unsigned_abs().min(u64::MAX as u128) as u64);
    if offset >= 0 {
        real + magnitude
    } else {
        real.checked_sub(magnitude).unwrap_or(real)
    }
}

/// `a - b` in nanoseconds, signed.
fn signed_nanos(a: Instant, b: Instant) -> i128 {
    if a >= b {
        a.duration_since(b).as_nanos() as i128
    } else {
        -(b.duration_since(a).as_nanos() as i128)
    }
}

static CLOCK: Mutex<AnimationClock> = Mutex::new(AnimationClock::new());
/// Whether the clock was ever changed: until then reading it is reading real time.
static CONTROLLED: AtomicBool = AtomicBool::new(false);
/// Timers waiting for time to move while it stands still.
static WAITERS: Mutex<Vec<oneshot::Sender<()>>> = Mutex::new(Vec::new());

fn with_clock<T>(f: impl FnOnce(&mut AnimationClock) -> T) -> T {
    let mut clock = CLOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    f(&mut clock)
}

fn change(f: impl FnOnce(&mut AnimationClock, Instant)) -> AnimationClock {
    let clock = with_clock(|clock| {
        f(clock, Instant::now());
        *clock
    });
    CONTROLLED.store(true, Ordering::Release);
    let waiters = std::mem::take(&mut *WAITERS.lock().unwrap_or_else(|p| p.into_inner()));
    for waiter in waiters {
        let _ = waiter.send(());
    }
    clock
}

/// The clock's state now.
pub fn snapshot() -> AnimationClock {
    with_clock(|clock| *clock)
}

/// Animation time since the clock was first looked at or changed.
pub fn elapsed() -> Duration {
    with_clock(|clock| {
        let real = Instant::now();
        clock.see(real);
        clock.elapsed(real)
    })
}

/// Animation time now.
pub fn now() -> Instant {
    now_at(Instant::now())
}

/// Animation time when real time (from any clock, such as an executor's) is `real`.
pub fn now_at(real: Instant) -> Instant {
    if !CONTROLLED.load(Ordering::Acquire) {
        return real;
    }
    with_clock(|clock| clock.now(real))
}

/// Whether time stands still (paused or finished): animations need no more frames.
pub fn is_frozen() -> bool {
    CONTROLLED.load(Ordering::Acquire) && with_clock(|clock| clock.mode != ClockMode::Running)
}

/// Whether animations show their end state.
pub fn is_finished() -> bool {
    CONTROLLED.load(Ordering::Acquire) && with_clock(|clock| clock.mode == ClockMode::Finished)
}

/// What text carets do now.
pub fn caret() -> Caret {
    if !CONTROLLED.load(Ordering::Acquire) {
        return Caret::Blink;
    }
    with_clock(|clock| clock.caret())
}

/// Stops animation time. Returns the new state.
pub fn pause(caret: CaretMode) -> AnimationClock {
    change(|clock, real| clock.pause(real, caret))
}

/// Stops animation time and shows every animation's end state.
pub fn finish(caret: CaretMode) -> AnimationClock {
    change(|clock, real| clock.finish(real, caret))
}

/// Moves animation time forward, leaving it paused.
pub fn advance(by: Duration, caret: CaretMode) -> AnimationClock {
    change(|clock, real| clock.advance(real, by, caret))
}

/// Lets animation time run again from where it stopped.
pub fn resume(caret: CaretMode) -> AnimationClock {
    change(|clock, real| clock.resume(real, caret))
}

/// Waits until `duration` of animation time has passed: the end of a transition that an
/// animation element draws. While the clock stands still it waits for it to move; when
/// it is finished it returns at once. An unchanged clock is the executor's timer.
pub async fn transition_timer(executor: &BackgroundExecutor, duration: Duration) {
    wait(executor, duration, true).await
}

/// Waits until `duration` of animation time has passed, standing still with the clock
/// (also while finished): a delay that belongs to the animation's timeline, such as an
/// automatic dismissal.
pub async fn timer(executor: &BackgroundExecutor, duration: Duration) {
    wait(executor, duration, false).await
}

async fn wait(executor: &BackgroundExecutor, duration: Duration, ends_on_finish: bool) {
    let mut deadline: Option<Instant> = None;
    loop {
        // Registered before looking at the clock, so a change made after the look wakes
        // this timer: every change takes all the registered senders.
        let changed = register_waiter();
        let clock = snapshot();
        if ends_on_finish && clock.mode == ClockMode::Finished {
            return;
        }
        let now = clock.now(Instant::now());
        let deadline = *deadline.get_or_insert(now + duration);
        if now >= deadline {
            return;
        }
        if clock.mode == ClockMode::Running {
            // Real time runs at the clock's pace, so the executor's timer (virtual in
            // tests) covers the rest unless the clock changes first; then look again.
            let timer = executor.timer(deadline - now);
            if let Either::Left(_) = future::select(std::pin::pin!(timer), changed).await
                && snapshot().generation == clock.generation
            {
                return;
            }
        } else {
            let _ = changed.await;
        }
    }
}

/// A receiver the next clock change completes. Senders of timers that are gone are
/// dropped on the way, so the list holds only waiting timers.
fn register_waiter() -> oneshot::Receiver<()> {
    let (sender, receiver) = oneshot::channel();
    let mut waiters = WAITERS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    waiters.retain(|waiter| !waiter.is_canceled());
    waiters.push(sender);
    receiver
}

/// Steps an animated image from frame `index` through `elapsed` time: every frame whose
/// delay (`delay(frame)`) has passed in full is skipped, whole loops of the animation at
/// once. Returns the frame to show and the time already spent on it. An animation whose
/// frames all have no delay moves one frame, as without the clock.
pub fn step_frames(
    index: usize,
    frame_count: usize,
    elapsed: Duration,
    delay: impl Fn(usize) -> Duration,
) -> (usize, Duration) {
    if frame_count < 2 {
        return (index, elapsed);
    }
    let (start, mut index, mut elapsed) = (index, index, elapsed);
    let (mut cycle, mut steps) = (Duration::ZERO, 0);
    while elapsed >= delay(index) {
        let frame_delay = delay(index);
        elapsed -= frame_delay;
        cycle += frame_delay;
        index = (index + 1) % frame_count;
        steps += 1;
        if steps == frame_count {
            if cycle.is_zero() {
                return ((start + 1) % frame_count, Duration::ZERO);
            }
            // Back at the start after a whole loop: skip the remaining whole loops.
            elapsed = Duration::from_nanos((elapsed.as_nanos() % cycle.as_nanos()) as u64);
            (cycle, steps) = (Duration::ZERO, 0);
        }
    }
    (index, elapsed)
}
