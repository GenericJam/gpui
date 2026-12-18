defmodule GPUI.DevServer.CrashTest do
  use ExUnit.Case, async: true

  alias GPUI.DevServer.Launcher.Crash

  @moduletag :tmp_dir

  # What a crashing app prints: the panic that started it, the panic Rust reports when
  # it can't unwind, the abort that follows and the launcher's own line.
  @output """
  app ready
  GPUI panic in thread 'gpui-test-crash' at src/crash.rs:382:5:
  GPUI test crash: a deliberate panic (test_crash)

  backtrace:
     0: gpui_nif::crash::report_panic
               at ./src/crash.rs:47:21
     1: std::panicking::rust_panic_with_hook

  crash report: /tmp/gpui-crashes/gpui-crash-4242-1-0.txt
  GPUI panic in thread 'gpui-test-crash' at library/core/src/panicking.rs:225:5:
  panic in a function that cannot unwind

  backtrace:
     0: core::panicking::panic_nounwind_fmt
  crash report: /tmp/gpui-crashes/gpui-crash-4242-1-1.txt
  thread caused non-unwinding panic. aborting.

  GPUI fatal signal SIGABRT (6) in thread 'gpui-test-crash'
  backtrace:
  0   gpui_nif.so                         0x0000000104d7c2a8 gpui_nif + 1234
  1   libsystem_c.dylib                   0x000000018c2b1a40 abort + 124
  crash report: /tmp/gpui-crashes/gpui-crash-4242-fatal.txt
  --- exited with status 134 (SIGABRT) ---
  """

  test "how a process ended, from its port exit status" do
    assert Crash.exit_reason(0) == nil

    assert %{exit: "signal SIGABRT (6)", signal: "SIGABRT"} =
             Crash.exit_reason(134, {:unix, :darwin})

    assert %{signal: "SIGSEGV"} = Crash.exit_reason(139, {:unix, :linux})
    assert %{signal: "SIGBUS"} = Crash.exit_reason(138, {:unix, :darwin})
    assert %{signal: "SIGBUS"} = Crash.exit_reason(135, {:unix, :linux})
    assert %{exit: "status 3"} = Crash.exit_reason(3, {:unix, :linux})

    assert %{exit: "exception 0xC0000005 (access violation)"} =
             Crash.exit_reason(0xC0000005, {:win32, :nt})

    assert %{exception: "0xC0000409"} = Crash.exit_reason(-1_073_740_791, {:win32, :nt})
  end

  test "reports in an app's output: panics with their message and backtrace, fatal signals" do
    assert [panic, nounwind, signal] = Crash.parse(String.split(@output, "\n"))

    assert %{
             kind: "panic",
             thread: "gpui-test-crash",
             location: "src/crash.rs:382:5",
             message: "GPUI test crash: a deliberate panic (test_crash)",
             file: "/tmp/gpui-crashes/gpui-crash-4242-1-0.txt"
           } = panic

    assert [
             "   0: gpui_nif::crash::report_panic",
             "             at ./src/crash.rs:47:21",
             "   1: std::panicking::rust_panic_with_hook"
           ] = panic.backtrace

    assert nounwind.message == "panic in a function that cannot unwind"

    assert %{kind: "signal", signal: "SIGABRT", number: 6, thread: "gpui-test-crash"} = signal
    assert [_, "1   libsystem_c.dylib" <> _] = signal.backtrace
    assert signal.file =~ "fatal.txt"

    assert Crash.summary(panic) ==
             "panic in thread 'gpui-test-crash' at src/crash.rs:382:5: " <>
               "GPUI test crash: a deliberate panic (test_crash)"
  end

  test "a fatal signal another process sent says so, rather than reading as a fault" do
    lines = [
      "GPUI fatal signal SIGSEGV (11) in thread 'main'",
      "sent by process 31337 (si_code 0): not a fault in this process",
      "crash report: /tmp/gpui-crashes/gpui-crash-4242-fatal.txt",
      "backtrace:",
      "0   gpui_nif.so  0x1 gpui_nif::crash::fatal::handler"
    ]

    assert [%{kind: "signal", signal: "SIGSEGV", sent_by: 31_337} = sent] =
             Crash.parse(lines)

    assert Crash.summary(sent) ==
             "signal SIGSEGV sent by process 31337 (thread 'main' got it): " <>
               "not a crash in the app's code"

    # A real fault has no sender.
    [fault] = Crash.parse(List.delete_at(lines, 1))
    refute Map.has_key?(fault, :sent_by)
    assert Crash.summary(fault) == "fatal signal SIGSEGV in thread 'main'"
  end

  test "a panic a NIF call recovered from (Rust's own message) is no report" do
    lines = [
      "thread '<unnamed>' panicked at src/crash.rs:414:20:",
      "GPUI test crash: a panic its NIF call recovers from (test_crash)",
      "note: run with `RUST_BACKTRACE=1` environment variable to display a backtrace",
      "--- exited with status 0 ---"
    ]

    assert Crash.parse(lines) == []
  end

  test "a panic that turned into an abort is reported before the abort's own" do
    text = """
    GPUI panic in thread '1_dirty_io_scheduler' at src/a.rs:3:9:
    index out of bounds

    GPUI panic in thread '1_dirty_io_scheduler' at library/core/src/panicking.rs:225:5:
    panic in a function that cannot unwind

    backtrace:
       0: core::panicking::panic_nounwind_fmt
    """

    lines = String.split(text, "\n")

    assert [%{message: "index out of bounds", backtrace: []}, second] = Crash.parse(lines)
    assert second.message == "panic in a function that cannot unwind"

    exit = Crash.exit_reason(134, {:unix, :linux})
    crash = Crash.report(%{exit: exit, output: lines, files: [], system: nil, trace: nil})

    assert crash.summary ==
             "panic in thread '1_dirty_io_scheduler' at src/a.rs:3:9: index out of bounds"
  end

  test "crash files are the app's own, written since it started", %{tmp_dir: dir} do
    mine = Path.join(dir, "gpui-crash-4242-1-0.txt")
    fatal = Path.join(dir, "gpui-crash-4242-fatal.txt")
    File.write!(mine, "GPUI panic in thread 'main' at a.rs:1:1:\nboom\n\nbacktrace:\n   0: f\n")
    File.write!(fatal, "\nGPUI fatal signal SIGSEGV (11) in thread 'main'\nbacktrace:\n0 x\n")
    File.write!(Path.join(dir, "gpui-crash-42-1-0.txt"), "another app's")
    File.write!(Path.join(dir, "notes.txt"), "")
    old = Path.join(dir, "gpui-crash-4242-0-0.txt")
    File.write!(old, "")
    File.touch!(old, System.os_time(:second) - 3600)

    since = System.os_time(:second) - 60
    assert Crash.files(dir, [4242], since) == [mine, fatal]
    assert Crash.files(Path.join(dir, "none"), [4242], since) == []

    crash =
      Crash.report(%{
        exit: Crash.exit_reason(139, {:unix, :linux}),
        output: String.split(@output, "\n"),
        files: [mine, fatal],
        system: {:hint, "coredumpctl info 4242"},
        trace: nil
      })

    # The files hold the reports; the output only says where they are.
    assert [%{message: "boom", file: ^mine}, %{signal: "SIGSEGV", file: ^fatal}] = crash.reports

    assert %{exit: "signal SIGSEGV (11)", summary: "panic in thread 'main' at a.rs:1:1: boom"} =
             crash

    assert crash.hint == "coredumpctl info 4242"

    assert [
             "--- crash: panic in thread 'main' at a.rs:1:1: boom",
             "--- crash report: " <> _,
             "--- coredumpctl info 4242"
           ] = Crash.lines(crash)
  end

  test "without crash files the output's reports are used, the first real panic summarized" do
    crash =
      Crash.report(%{
        exit: Crash.exit_reason(134, {:unix, :darwin}),
        output: String.split(@output, "\n"),
        files: [],
        system: nil,
        trace: nil
      })

    assert [%{kind: "panic"}, %{kind: "panic"}, %{kind: "signal"}] = crash.reports
    assert crash.summary =~ "GPUI test crash: a deliberate panic"
    refute Map.has_key?(crash, :system_report)
  end

  test "the last step of a trace the app was recording", %{tmp_dir: dir} do
    trace = Path.join(dir, "trace")
    File.mkdir_p!(trace)

    File.write!(Path.join(trace, "trace.jsonl"), [
      ~s({"type":"trace","name":"crash","os_pid":"4242","started_at":"2026-12-17T10:00:00Z"}\n),
      ~s({"type":"step","index":1,"cmd":"fill","args":{"target":"name","text":"Ada"},"ok":true,"duration_ms":5}\n),
      ~s({"type":"step","index":2,"cmd":"click","args":{"target":"save"},"ok":false,"error":"boom","duration_ms":7}\n)
    ])

    traces = [
      %{dir: Path.join(dir, "other"), recording: true, os_pid: "1"},
      %{dir: Path.join(dir, "done"), recording: false, os_pid: "4242"},
      %{dir: trace, recording: true, os_pid: "4242"}
    ]

    assert %{dir: ^trace, steps: 2, index: index, last_step: step} = Crash.trace(traces, [4242])
    assert %{index: 2, cmd: "click", args: %{"target" => "save"}, ok: false, error: "boom"} = step
    assert File.read!(index) =~ "click"
    assert Crash.trace(traces, [7]) == nil

    assert [~s<--- last trace step: #2 click {"target":"save"} (failed: boom); trace: > <> _] =
             Crash.lines(%{files: [], trace: Crash.trace(traces, [4242])})
  end
end
