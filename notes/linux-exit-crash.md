# Linux exit crash: verified fixed on the NVIDIA laptop (17 December)

## Outcome

The halt shutdown (4ac2f80) fixes it. Measured on the x86_64 Pop!_OS laptop: NVIDIA
GeForce RTX 3050 Ti Laptop GPU, driver 580.178.04, Xvfb, Vulkan on the NVIDIA ICD
(`VK_LOADER_DEBUG=driver`: `Using "NVIDIA GeForce RTX 3050 Ti Laptop GPU" with driver:
"libGLX_nvidia.so.0"`), the `linux_env/0` environment without the Lavapipe and software-GL
variables, as step 2 below says.

| Build | Runs | Exit 0 | Exit 139 (SIGSEGV) | Exit 134 (SIGABRT) | Kernel `gpui-application` faults |
| --- | --- | --- | --- | --- | --- |
| a926a29, before the fix: `ui_scale_test.exs` | 30 | 8 | 14 | 8 | 22, in `libnvidia-glcore.so`, `libGLX_nvidia.so` and at small addresses (`ip 0x24`, `0xb1`, `0x0`) |
| 1e1dadb: `ui_scale_test.exs` | 30 | 30 | 0 | 0 | 0 |
| 1e1dadb: `lifecycle_test.exs` | 30 | 30 | 0 | 0 | 0 |
| 1e1dadb: `halt_test.exs` | 30 | 30 | 0 | 0 | 0 |
| 1e1dadb: whole `mix gpui.test.e2e` (Lavapipe, as CI) | 3 | 3 | 0 | 0 | 0 |

Every `ui_scale_test` and `lifecycle_test` run on 1e1dadb printed `gpui: the application
stopped and its thread finished N ms after the VM began halting`, with N between 3 and
22 ms; none printed `still running`. (`halt_test`'s own VM never starts GPUI, so it prints
no line itself; its child VMs do, and the test checks them.) Each build started with
`Compiling crate gpui_nif` after `_build/e2e/lib/gpui_native` was deleted.

The kernel log also shows how often this hit everyday work here before the fix: about a
hundred `gpui-application` faults since 15 December, from CaraScan's own test runs on the
older GPUI. CaraScan's end-to-end suite on 1e1dadb, run twice: 10 of 10 passed each time
and no fault in the kernel log.

---

The original note follows.

# Linux exit crash: verify on the NVIDIA laptop

For the agent picking this up on the x86_64 Linux laptop with an NVIDIA GPU. Nobody has
reproduced this crash on the macOS host or in the arm64 Linux container. Your job is to
confirm whether the halt shutdown fixes it on the hardware where it happened.

## The crash

From PR GenericJam/gpui#1 (`gh pr view 1 -R GenericJam/gpui`):

- `mix test` printed every test as passed, then exited with 139 or 134.
- On the NVIDIA ICD, the kernel log showed a segfault inside `libnvidia-glcore.so`'s exit
  handlers, on the `gpui-application` thread.
- After `mix gpui.test.e2e` was switched to Lavapipe for Vulkan
  (`dev/mix/tasks/gpui/test/e2e.ex`, `lavapipe_vulkan_env/0`), it still happened in 1 of 20
  runs of `ui_scale_test.exs`: `segfault at 64 ip 0000000000000064` in `gpui-application`.

Cause: GPUI's application thread was still rendering while `exit()` ran the C exit
handlers.

## The fix to verify (commit 4ac2f80, branch `carascan-agent-tools`)

The NIF registers an `ERL_NIF_OPT_ON_HALT` callback when it loads
(`apps/gpui_native/native/src/runtime.rs`, `stop_gpui_on_halt`). On a halt with flushing,
the callback:

1. sends `WindowCommand::Quit`, which closes every window and ends GPUI's loop;
2. waits for the loop to end and joins the `gpui-application` thread (`host.rs`), within
   5 s in all.

`System.stop/1`, `System.halt/1` and the end of `mix test`/`mix run` all halt with flushing.
`:erlang.halt(n, flush: false)` and VM crashes skip the callback.

With `GPUI_TRACE_HALT=1` it prints
`gpui: the application stopped and its thread finished N ms after the VM began halting`, or
on timeout `...still running 5 s after the VM began halting`.

`apps/gpui_native/test/e2e/gpui/native/halt_test.exs` checks the ordering on any machine.
It runs `test/support/desktop/halt_app.exs` in child VMs and expects the "stopped" line,
plus the right exit status, for halt, stop and the end of the script.

## What to run

Do this from the repository root on `carascan-agent-tools`.

1. Make sure the new NIF is the one being tested.
   - Check that `git log -1` shows 4ac2f80 or later.
   - The run's output must contain `Compiling crate gpui_nif`; if it doesn't, delete
     `_build/e2e/lib/gpui_native` first.
2. Baseline on the real GPU, with the hardware ICD and not Lavapipe.
   - The e2e task forces Lavapipe, so call `mix test` directly. Use the env from
     `linux_env/0` in `dev/mix/tasks/gpui/test/e2e.ex`, but without `VK_DRIVER_FILES`,
     `VK_ICD_FILENAMES`, `LIBGL_ALWAYS_SOFTWARE` and `GALLIUM_DRIVER`:
     ```sh
     for i in $(seq 1 30); do
       GPUI_TRACE_HALT=1 xvfb-run -a dbus-run-session -- env MIX_ENV=e2e RUST_FONTCONFIG_DLOPEN=1 \
         mix test --only e2e apps/gpui_native/test/e2e/gpui/native/ui_scale_test.exs \
         > /tmp/exit-$i.log 2>&1
       echo "run $i exit $?"
     done
     ```
   - Expect exit 0 in every run, with the "stopped and its thread finished" line in each log.
   - Also check `journalctl -k` (or `dmesg`) for new `segfault ... gpui-application` lines.
3. Repeat step 2 with `lifecycle_test.exs` and `halt_test.exs`, then run the whole
   `mix gpui.test.e2e` (with Lavapipe, as CI runs it) a few times.
4. To confirm the fix is what made the difference, check out the commit before it
   (`git checkout a926a29`), rebuild, and repeat step 2. It should crash at the old rate.
   Then return to `carascan-agent-tools`.

## If it still crashes

- Look at the trace line first. If it reports `still running 5 s after the VM began
  halting`, the quit didn't reach GPUI's loop, or the thread is stuck in a destructor.
  Get a backtrace of all threads with gdb:
  ```sh
  gdb -batch -ex run -ex 'thread apply all bt' --args <the beam command line>
  ```
  `ps -o args` while the test runs shows the beam command line.
- If the trace line says GPUI stopped but the process still segfaults, the crash comes
  from something other than GPUI's thread, such as a driver thread NVIDIA started. Find
  out which thread crashed from the core dump (`coredumpctl gdb`) before changing code.
- Don't paper over it: no retries, sleeps or skipped tests. Fix the shutdown ordering, add
  or extend a test that would have caught it, and record the before/after counts.

## Report back

Record the exit counts before and after, kernel log lines, trace lines, and what changed.
Update this note with the outcome, or delete it once the crash is confirmed fixed.
