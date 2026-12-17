# gpui (patched copy)

Zed's `crates/gpui` at revision
[`1662f5f3f6497c5f80830ccdca1edfd1fc0c6c6a`](https://github.com/zed-industries/zed/tree/1662f5f3f6497c5f80830ccdca1edfd1fc0c6c6a/crates/gpui),
the revision `Cargo.lock` pins for every Zed crate, substituted for the git crate through
`[patch."https://github.com/zed-industries/zed"]`. Apache-2.0, as upstream. `README.md` is
upstream's (the crate's docs include it); these are the patch notes. Re-syncing:
`../README.md`.

It exists for `GPUI.Inspector.clock`: animation time that a test or an agent can pause,
step and finish, so screenshots are stable and animations can be checked frame by frame.

Changes from upstream (each marked `// GPUI-ELIXIR PATCH:`):

- `src/animation_clock.rs` (new, `gpui::animation_clock`): a process-global clock.
  Running, it is real time minus the time spent paused (one atomic load until anything
  changes it); paused, time stands still and `advance` moves it; finished, time stands
  still and `is_finished()` tells animations to draw their end state. `now()` /
  `now_at(real)` read it; `transition_timer` and `timer` are timers on clock time: each
  races the executor's timer against the next clock change and looks again when either
  comes, so pausing, advancing past the deadline or finishing takes effect at once (the
  first completes at once when finished; the second stands still with the clock);
  `caret()` says whether text carets blink, stay steady or are hidden; `step_frames`
  steps an animated image through every frame whose delay passed.
  `AnimationClock` is the state as a value, unit-tested in `gpui_nif` (`src/clock.rs`).
- `src/gpui.rs`: `pub mod animation_clock`.
- `src/elements/animation.rs`: `AnimationElement` and `SpringAnimationElement` take their
  time from the clock (synced animations through `now_at(executor.now())`). Finished, an
  animation element draws what reduced motion draws (the last animation's end, a
  repeating one's start) and a running spring settles on its target. While time stands
  still, neither requests animation frames.
- `src/elements/img.rs`: animated images step frames on clock time, through every frame
  whose delay passed (`step_frames`: an advance of 350 ms over 100 ms frames moves three
  frames; a redraw without time moving moves none), show their first frame while
  finished, and request no frames while time stands still.
- `src/app/entity_map.rs`: the leak detector reports leaked entity handles (by panicking
  as the App drops) only with `GPUI_LEAK_DETECTION=1`. Development builds turn on
  test-support, and with it leak detection, for window capture; since the VM-halt hook
  ends GPUI and drops the App, every exit of such a build panicked otherwise.
- `Cargo.toml`: workspace inheritance replaced by the values Zed's workspace gave
  (`edition`, its `[workspace.lints]`, dependency versions and features; Zed crates as
  `git = "https://github.com/zed-industries/zed"`, the source ID the rest of the build
  uses); examples and dev-dependencies dropped; `publish = false`.
- `LICENSE-APACHE`: a copy of Zed's root `LICENSE-APACHE` in place of upstream's symlink.

Not routed through the clock: input timing (gesture momentum, the input-rate tracker,
double-click detection) and executor timers in general.
