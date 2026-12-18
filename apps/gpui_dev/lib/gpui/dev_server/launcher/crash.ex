defmodule GPUI.DevServer.Launcher.Crash do
  @moduledoc false
  # What is known about a launched application that died: how it exited (status or
  # signal), the crash reports GPUI's native library wrote (a panic's message and
  # backtrace, a fatal signal's backtrace; to stderr and to files `gpui-crash-<os pid>-*`
  # in GPUI_CRASH_DIR), the operating system's own crash report (macOS DiagnosticReports)
  # or where to find it (Linux coredumpctl), and the last step of a trace it was recording.

  @backtrace_lines 120
  @headers [
    {:panic, ~r/^GPUI panic in thread '(.*)' at (.*):$/},
    {:signal, ~r/^GPUI fatal signal (\w+) \((\d+)\) in thread '(.*)'$/},
    {:exception, ~r/^GPUI fatal exception (0x[0-9A-Fa-f]+) \((.*)\) at (\S+) in thread '(.*)'$/}
  ]

  @doc "Where launched applications write crash reports unless their `env` says otherwise."
  @spec default_dir() :: Path.t()
  def default_dir, do: Path.join(:filename.basedir(:user_cache, "gpui"), "crashes")

  @doc """
  How a process ended, from its exit status as an Erlang port reports it: on Unix a
  process killed by signal N exits with 128 + N; on Windows a crash is an NTSTATUS code.
  `nil` for a normal exit.
  """
  @spec exit_reason(integer() | nil, {atom(), atom()}) :: map() | nil
  def exit_reason(status, os \\ :os.type())
  def exit_reason(0, _os), do: nil
  def exit_reason(nil, _os), do: %{exit: "unknown (the process didn't report a status)"}

  def exit_reason(status, {:unix, name}) when status > 128 and status < 160 do
    signal = signal_name(status - 128, name)
    %{exit: "signal #{signal} (#{status - 128})", signal: signal, status: status}
  end

  def exit_reason(status, {:win32, _}) when status >= 0xC0000000 or status < 0 do
    code = Bitwise.band(status, 0xFFFFFFFF)
    hex = "0x" <> String.pad_leading(Integer.to_string(code, 16), 8, "0")
    %{exit: "exception #{hex}#{exception_name(code)}", exception: hex, status: status}
  end

  def exit_reason(status, _os), do: %{exit: "status #{status}", status: status}

  @common_signals %{
    1 => "SIGHUP",
    2 => "SIGINT",
    3 => "SIGQUIT",
    4 => "SIGILL",
    5 => "SIGTRAP",
    6 => "SIGABRT",
    8 => "SIGFPE",
    9 => "SIGKILL",
    11 => "SIGSEGV",
    13 => "SIGPIPE",
    14 => "SIGALRM",
    15 => "SIGTERM"
  }

  defp signal_name(number, :darwin),
    do:
      Map.get(
        Map.merge(@common_signals, %{7 => "SIGEMT", 10 => "SIGBUS", 12 => "SIGSYS"}),
        number,
        "signal"
      )

  defp signal_name(number, _linux),
    do:
      Map.get(
        Map.merge(@common_signals, %{7 => "SIGBUS", 10 => "SIGUSR1", 12 => "SIGUSR2"}),
        number,
        "signal"
      )

  defp exception_name(0xC0000005), do: " (access violation)"
  defp exception_name(0xC00000FD), do: " (stack overflow)"
  defp exception_name(0xC0000409), do: " (fail fast: an abort or a security check)"
  defp exception_name(0xC000001D), do: " (illegal instruction)"
  defp exception_name(0xC0000094), do: " (integer divide by zero)"
  defp exception_name(_code), do: ""

  @doc """
  The crash reports in `lines` (an application's output, or a crash file's text), in
  order: each a map with `kind` (`"panic"`, `"signal"` or `"exception"`), `thread`, a
  panic's `location` and `message`, a signal's `signal` or an exception's `code`, the
  `backtrace` lines (at most #{@backtrace_lines}) and the `file` it was written to, when
  the lines say. A signal another process sent (`kill`) has that process's id in
  `sent_by` (on macOS only for signals other than SIGSEGV and SIGBUS).
  """
  @spec parse([String.t()]) :: [map()]
  def parse(lines) do
    lines
    |> Enum.reduce({[], nil}, fn line, {reports, current} ->
      case header(line) do
        nil -> {reports, current && add_line(current, line)}
        report -> {finish(current, reports), report}
      end
    end)
    |> then(fn {reports, current} -> Enum.reverse(finish(current, reports)) end)
  end

  defp header(line) do
    Enum.find_value(@headers, fn {kind, regex} ->
      case Regex.run(regex, line, capture: :all_but_first) do
        nil -> nil
        captures -> new(kind, captures)
      end
    end)
  end

  defp new(:panic, [thread, location]),
    do: %{
      kind: "panic",
      thread: thread,
      location: location,
      message: [],
      backtrace: [],
      part: :message
    }

  defp new(:signal, [signal, number, thread]),
    do: %{
      kind: "signal",
      signal: signal,
      number: String.to_integer(number),
      thread: thread,
      backtrace: [],
      part: :backtrace
    }

  defp new(:exception, [code, name, address, thread]),
    do: %{
      kind: "exception",
      code: code,
      name: name,
      address: address,
      thread: thread,
      backtrace: [],
      part: :backtrace
    }

  # A signal another process sent (kill -SEGV): no fault in the app's own code.
  defp add_line(%{kind: "signal", backtrace: []} = report, "sent by process " <> rest) do
    case Integer.parse(rest) do
      {pid, _rest} -> Map.put(report, :sent_by, pid)
      :error -> report
    end
  end

  defp add_line(report, "crash report: " <> file) when not is_map_key(report, :file),
    do: %{report | part: :done} |> Map.put(:file, file)

  defp add_line(%{part: :done} = report, _line), do: report

  # The launcher's own lines (`--- exited ... ---`) end whatever came before.
  defp add_line(report, "--- " <> _), do: %{report | part: :done}

  defp add_line(report, "backtrace:"), do: %{report | part: :backtrace}

  defp add_line(%{part: :message} = report, line) do
    if String.trim(line) == "" and report.message != [],
      do: %{report | part: :between},
      else: %{report | message: [line | report.message]}
  end

  defp add_line(%{part: :between} = report, _line), do: report

  defp add_line(%{part: :backtrace} = report, line) do
    if String.trim(line) == "" and report.backtrace != [],
      do: %{report | part: :done},
      else: %{report | backtrace: [line | report.backtrace]}
  end

  defp finish(nil, reports), do: reports

  defp finish(report, reports) do
    backtrace = report.backtrace |> Enum.reverse() |> Enum.reject(&(String.trim(&1) == ""))

    report =
      report
      |> Map.delete(:part)
      |> Map.put(:backtrace, Enum.take(backtrace, @backtrace_lines))
      |> then(
        &if(length(backtrace) > @backtrace_lines,
          do: Map.put(&1, :backtrace_truncated, true),
          else: &1
        )
      )

    report =
      if Map.has_key?(report, :message),
        do: %{
          report
          | message: report.message |> Enum.reverse() |> Enum.join("\n") |> String.trim()
        },
        else: report

    [report | reports]
  end

  @doc "One line describing a report."
  @spec summary(map()) :: String.t()
  def summary(%{kind: "panic"} = report),
    do: "panic in thread '#{report.thread}' at #{report.location}: #{report.message}"

  def summary(%{kind: "signal", sent_by: pid} = report),
    do:
      "signal #{report.signal} sent by process #{pid} (thread '#{report.thread}' got it): " <>
        "not a crash in the app's code"

  def summary(%{kind: "signal"} = report),
    do: "fatal signal #{report.signal} in thread '#{report.thread}'"

  def summary(%{kind: "exception"} = report),
    do: "fatal exception #{report.code} (#{report.name}) in thread '#{report.thread}'"

  @doc """
  The crash files written in `dir` by the processes `os_pids` since `since` (POSIX
  seconds), oldest first.
  """
  @spec files(Path.t(), [String.t() | integer()], integer()) :: [Path.t()]
  def files(dir, os_pids, since) do
    prefixes = Enum.map(os_pids, &"gpui-crash-#{&1}-")

    case File.ls(dir) do
      {:ok, names} ->
        for name <- Enum.sort(names),
            String.starts_with?(name, prefixes),
            path = Path.join(dir, name),
            match?({:ok, %{mtime: mtime}} when mtime >= since, File.stat(path, time: :posix)),
            do: path

      {:error, _none} ->
        []
    end
  end

  @doc "The reports in crash files, each with its `file`."
  @spec read_files([Path.t()]) :: [map()]
  def read_files(paths) do
    for path <- paths,
        {:ok, text} <- [File.read(path)],
        report <- parse(String.split(text, ~r/\r?\n/)),
        do: Map.put(report, :file, path)
  end

  @doc """
  The operating system's report of the crash of one of `os_pids` since `since` (POSIX
  seconds): `{:report, path}` (macOS writes one to ~/Library/Logs/DiagnosticReports a few
  seconds after the crash), `{:hint, text}` (Linux with systemd-coredump), or `nil`.
  """
  @spec system_report([String.t() | integer()], integer(), map() | nil, {atom(), atom()}) ::
          {:report, Path.t()} | {:hint, String.t()} | nil
  def system_report(os_pids, since, exit, os \\ :os.type())

  def system_report(os_pids, since, _exit, {:unix, :darwin}) do
    dir = Path.expand("~/Library/Logs/DiagnosticReports")

    with {:ok, names} <- File.ls(dir),
         path when is_binary(path) <-
           names
           |> Enum.sort(:desc)
           |> Enum.map(&Path.join(dir, &1))
           |> Enum.find(&process_report?(&1, os_pids, since)) do
      {:report, path}
    else
      _none -> nil
    end
  end

  def system_report([os_pid | _], _since, %{signal: _}, {:unix, _linux}) do
    if System.find_executable("coredumpctl"),
      do: {:hint, "the core dump, if systemd-coredump kept one: coredumpctl info #{os_pid}"},
      else: nil
  end

  def system_report(_os_pids, _since, _exit, _os), do: nil

  # A macOS crash report written since `since` about one of `os_pids`.
  defp process_report?(path, os_pids, since) do
    with true <- String.ends_with?(path, [".ips", ".crash"]),
         {:ok, %{mtime: mtime}} when mtime >= since <- File.stat(path, time: :posix),
         {:ok, text} <- File.read(path) do
      Enum.any?(os_pids, &(text =~ ~r/"pid"\s*:\s*#{&1}\b|^Process:.*\[#{&1}\]/m))
    else
      _ -> false
    end
  end

  @doc """
  The last recorded step of a trace one of `os_pids` was recording when it died (from the
  `traces`, as `GPUI.DevServer.Traces.list/1` describes them), its report written again
  so `index.html` shows what was recorded: `%{dir:, index:, steps:, last_step:}`.
  """
  @spec trace([map()], [String.t() | integer()]) :: map() | nil
  def trace(traces, os_pids) do
    pids = Enum.map(os_pids, &to_string/1)

    with %{dir: dir} <- Enum.find(traces, &(&1.recording and to_string(&1[:os_pid]) in pids)),
         {:ok, %{index: index}} <- GPUI.Inspector.Trace.write_report(dir),
         {:ok, %{steps: steps}} <- GPUI.Inspector.Trace.read(dir) do
      %{dir: dir, index: index, steps: length(steps), last_step: last_step(List.last(steps))}
    else
      _none -> nil
    end
  end

  defp last_step(nil), do: nil

  defp last_step(step) do
    %{
      index: step["index"],
      cmd: step["cmd"],
      args: step["args"],
      ok: step["ok"],
      verdict: step["verdict"],
      error: step["error"],
      time: step["time"],
      duration_ms: step["duration_ms"]
    }
  end

  @doc """
  Everything known about a crash: `exit` (and `signal` / `exception` / `status`), the
  `summary` of the first report, the `reports`, the crash `files`, `system_report` or
  `hint`, and the `trace`. `reports` come from the crash files when there are any, else
  from `output` lines.
  """
  @spec report(map()) :: map()
  def report(%{exit: exit, output: output, files: files, system: system, trace: trace}) do
    reports =
      case read_files(files) do
        [] -> parse(output)
        from_files -> from_files
      end

    # The panic that started it, rather than the "cannot unwind" panic or the abort after.
    first =
      Enum.find(
        reports,
        &(&1.kind == "panic" and &1.message != "panic in a function that cannot unwind")
      ) ||
        List.first(reports)

    (exit || %{exit: "status 0"})
    |> Map.merge(%{
      summary: first && summary(first),
      reports: reports,
      files: files,
      trace: trace
    })
    |> Map.merge(system_fields(system))
  end

  defp system_fields({:report, path}), do: %{system_report: path}
  defp system_fields({:hint, hint}), do: %{hint: hint}
  defp system_fields(nil), do: %{}

  @doc "The lines the launcher adds to the application's output about the crash."
  @spec lines(map()) :: [String.t()]
  def lines(crash) do
    [
      crash[:summary] && "--- crash: #{crash.summary}",
      crash[:files] != [] && "--- crash report: #{Enum.join(crash.files, ", ")}",
      crash[:system_report] && "--- system crash report: #{crash.system_report}",
      crash[:hint] && "--- #{crash.hint}",
      crash[:trace] && trace_line(crash.trace)
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp trace_line(%{last_step: nil, dir: dir}),
    do: "--- a trace was recording (no step finished): #{dir}"

  defp trace_line(%{last_step: step, index: index}) do
    outcome = if step[:ok], do: "ok", else: "failed: #{step[:error]}"

    "--- last trace step: ##{step[:index]} #{step[:cmd]} #{JSON.encode!(step[:args] || %{})} " <>
      "(#{outcome}); trace: #{index}"
  end
end
