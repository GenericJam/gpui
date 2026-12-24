defmodule GPUI.Inspector.Trace do
  @moduledoc """
  Records what is done to a running application, step by step, as Playwright's traces
  do: each inspector command (`GPUI.Inspector.Server`'s protocol) with its arguments,
  result or error, duration and the action's verdict; for acting and asserting commands
  a screenshot before and after (development builds; otherwise the step says capture was
  unavailable) and the accessibility outline after; and the `Logger` warnings and errors
  emitted while it ran.

  The endpoint's `trace_start` / `trace_stop` commands record everything sent to it in
  between. From Elixir:

      {:ok, trace} = GPUI.Inspector.Trace.start(runtime, path: "tmp/trace")
      GPUI.Inspector.Trace.run(trace, "fill", %{"target" => "display-name", "text" => "Ada"})
      GPUI.Inspector.Trace.run(trace, "expect", %{"target" => "display-name", "value" => "Ada"})
      %{dir: dir} = GPUI.Inspector.Trace.stop(trace)

  A trace directory holds:

    * `trace.jsonl` — a `{"type": "trace", ...}` header, then one `{"type": "step", ...}`
      line per command, appended as each finishes, so a crash keeps every finished step;
      `{"type": "end", ...}` when the trace stops;
    * `shots/NNNN-before.png`, `shots/NNNN-after.png` — the window around each acting or
      asserting step (and a `screenshot` command's own image);
    * `shots/NNNN/<name>-expected.png`, `-actual.png`, `-diff.png` — a screenshot
      expectation's baseline, capture and difference when they didn't match
      (`GPUI.Inspector.Screenshot`);
    * `video.png` — with `video: true`, the window recorded continuously as an animated
      PNG (development builds), shown next to the steps;
    * `index.html` — a viewer that needs no server and loads nothing from the network:
      open it in a browser; the trace's coverage comes first, then the steps;
    * `flow.json` — the replayable steps that succeeded, as a `GPUI.Inspector.Flow`
      (`eval` steps too with `keep_eval: true`). A target by an id that looks generated
      (`GPUI.Inspector.Locator.generated_id?/1`) is kept as sent and the summary's `notes`
      suggest a steadier one in case it changes between runs; with `stable_targets: true`
      flow.json uses that one. The notes also say what was left out.
    * `coverage.json` — what the trace exercised: the `phx-*` events the rendered views
      bound and those handled, elements never acted on and views never rendered
      (`GPUI.Inspector.Coverage`), written when the trace stops.

  `index.html` and `flow.json` are written when the trace stops, also when the runtime
  or the process that started the trace goes away; `write_report/1` writes them again
  from `trace.jsonl` (a trace cut short by a crash, say), and encodes the video frames a
  crash left behind.

  A step line has `index` (from 1), `time`, `cmd`, `args`, `window`, `ok` with `result`
  or `error`, `verdict` (an action's `effect.verdict`, an assertion's pass),
  `duration_ms`, `screenshots` (`{"before": file, "after": file}` and a failed screenshot
  comparison's `expected`, `actual` and `diff`, or why there are none),
  `aria_snapshot` (after the step), `logs` (warnings and errors logged meanwhile),
  `steady` (for a target by a generated id, `{arg: the target flow.json uses instead, or
  null}`) and `perf`: the frames each window drew during the step (`window`, `frames`, `avg_ms`,
  `p95_ms`, `max_ms`, `slow`, see `GPUI.Inspector.Perf`) and `memory` (`beam_mb`, `rss_mb`
  and their growth during the step). The header line notes the recording `os_pid`, the
  end line the `video`.
  """

  use GenServer
  require Logger

  alias GPUI.Inspector
  alias GPUI.Inspector.{Coverage, Flow, Log, Perf, Server}
  alias GPUI.Inspector.Trace.{Video, Viewer}

  @version 1
  @stop_wait_ms 30_000

  @typedoc "A running trace."
  @type t :: pid()

  @typedoc "What `stop/1` reports."
  @type summary :: %{
          dir: Path.t(),
          steps: non_neg_integer(),
          failed: non_neg_integer(),
          screenshots: non_neg_integer(),
          files: [String.t()],
          index: Path.t(),
          flow: Path.t(),
          video: Path.t() | nil,
          coverage: Path.t() | nil,
          notes: [String.t()]
        }

  @doc "Where traces go unless told otherwise: `<user cache>/gpui/traces`."
  @spec root() :: Path.t()
  def root, do: Path.join(:filename.basedir(:user_cache, "gpui"), "traces")

  @doc """
  Starts recording steps for `runtime`. Options:

    * `:path` — the trace directory (created; default a new one under `root/0` named by
      the time);
    * `:screenshots` — capture the window around acting and asserting steps (default
      `true`; builds without window capture record that it was unavailable);
    * `:video` — `true` or `[fps: 10, max_s: 120]`: also record the (first) window
      continuously, `fps` frames a second for at most `max_s` seconds, into `video.png`
      when the trace stops (frames that don't change are not repeated; frames go to disk
      as they are captured);
    * `:app` — the application's name for the viewer;
    * `:keep_eval` — keep the `eval` steps that succeeded in `flow.json` (default
      `false`: they are left out, and the summary's `notes` count them);
    * `:stable_targets` — in `flow.json`, name an element a step targeted by an id that
      looks generated by its role and name, text or their `nth` instead (default `false`:
      targets are kept as sent, and the summary's `notes` suggest the steadier one);
    * `:cover` — also run the application's compiled modules under Erlang's `:cover` for
      `coverage.json` (`GPUI.Inspector.Coverage`).

  The trace stops by itself, writing its report, when `runtime` or the calling process
  exits.
  """
  @spec start(GenServer.server(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def start(runtime, opts \\ []) do
    case GenServer.whereis(runtime) do
      pid when is_pid(pid) ->
        GenServer.start(__MODULE__, Keyword.merge(opts, runtime: pid, owner: self()))

      _ ->
        {:error, "no such runtime: #{inspect(runtime)}"}
    end
  end

  @doc """
  Runs inspector command `cmd` with `args` (string keys, as on the wire) as the endpoint
  (`GPUI.Inspector.Server`) runs it, and records it as a step. Returns the result or
  raises the command's error, as the command would untraced. While the trace is stopping the
  command runs unrecorded; when the trace has already ended it exits with
  `:trace_ended` before running anything. `context` is passed on to the command
  (`update_screenshots: true` from a flow in update mode).
  """
  @spec run(t(), String.t(), map(), keyword()) :: term()
  def run(trace, cmd, args \\ %{}, context \\ []) do
    args = normalize(args)

    case begin(trace) do
      # Stopping: commands that arrive now run unrecorded.
      {:untraced, runtime} -> Server.run(runtime, cmd, args, context)
      step -> run_step(trace, step, cmd, args, context)
    end
  end

  defp begin(trace) do
    GenServer.call(trace, :begin)
  catch
    :exit, _ended -> exit(:trace_ended)
  end

  defp run_step(trace, step, cmd, args, context) do
    captured? = Flow.captured?(cmd, args)
    window = args["window"]
    mark = Log.mark()
    time = DateTime.utc_now()
    # Before the step: an action may remove the element its generated id names.
    steady = steady_targets(step.runtime, cmd, args)
    {before, step} = if captured?, do: shoot(step, window, "before"), else: {nil, step}
    perf_before = perf_snapshot(step.runtime)
    started = System.monotonic_time(:microsecond)

    # A failed screenshot expectation leaves its images in the step's own folder.
    results = Path.join(step.dir, shot_folder(step.index))
    secret_values = Keyword.get(context, :secret_values, [])
    run_context = Keyword.drop(context, [:recorded_args, :secret_values])

    {outcome, stacktrace} =
      try do
        {{:ok, Server.run(step.runtime, cmd, args, [results_dir: results] ++ run_context)}, nil}
      catch
        kind, reason -> {{kind, reason}, __STACKTRACE__}
      end

    duration_ms = div(System.monotonic_time(:microsecond) - started, 1_000)
    perf = perf_since(step.runtime, perf_before)
    {after_shot, step} = if captured?, do: shoot(step, window, "after"), else: {nil, step}
    recorded_args = recorded_args(step.runtime, cmd, args, context, outcome)

    record =
      %{
        type: "step",
        index: step.index,
        time: DateTime.to_iso8601(time),
        cmd: cmd,
        args: recorded_args,
        window: window,
        duration_ms: duration_ms,
        logs: Enum.map(Log.since(mark, :warning), &Map.take(&1, [:time, :level, :message]))
      }
      |> then(&if(perf, do: Map.put(&1, :perf, perf), else: &1))
      |> then(&if(steady == %{}, do: &1, else: Map.put(&1, :steady, steady)))
      |> Map.merge(outcome_fields(cmd, outcome, stacktrace, step))
      |> Map.merge(
        capture_fields(captured?, step, window, {before, after_shot}, compared(step, results))
      )
      |> scrub_secret_values(secret_values)

    try do
      GenServer.call(trace, {:record, step.ref, record, step.capture})
    catch
      # The trace ended meanwhile (its runtime or owner went away, or a stop gave up
      # waiting): the step can't be kept, the command's answer still can.
      :exit, _gone -> :ok
    end

    case outcome do
      {:ok, result} -> result
      {kind, reason} -> :erlang.raise(kind, reason, stacktrace)
    end
  end

  # Decides argument redaction AFTER the step ran, from what the action actually resolved
  # (or a post-step lookup for `expect` and failed steps), and redacts any `"secrets"` maps
  # at any depth. Never writes `"[masked]"` as replayable text or expected value: redacted
  # steps become `"secret"` placeholders so replay refuses them unless supplied.
  defp recorded_args(runtime, cmd, args, context, outcome) do
    base =
      case Keyword.fetch(context, :recorded_args) do
        {:ok, recorded} ->
          recorded

        :error ->
          redact_after_step(runtime, cmd, args, outcome)
      end

    Flow.redact_secrets(base)
  end

  defp redact_after_step(runtime, cmd, args, {:ok, %{masked: true} = result})
       when cmd in ~w(fill type compose press) do
    key = masked_secret_key(runtime, cmd, args, result)
    placeholder_args(cmd, args, key)
  end

  defp redact_after_step(_runtime, cmd, args, {:ok, _result})
       when cmd in ~w(fill type compose press),
       do: args

  defp redact_after_step(runtime, "expect", %{"value" => value} = args, _outcome)
       when not is_nil(value) do
    case Inspector.target_masking(runtime, "expect", args) do
      :plain -> args
      {:masked, key} -> placeholder_args("expect", args, key)
      :unknown -> placeholder_args("expect", args, fallback_secret_key(args))
    end
  end

  defp redact_after_step(runtime, cmd, args, {_kind, _reason})
       when cmd in ~w(fill type compose press) do
    case Inspector.target_masking(runtime, cmd, args) do
      :plain -> args
      {:masked, key} -> placeholder_args(cmd, args, key)
      :unknown -> placeholder_args(cmd, args, fallback_secret_key(args))
    end
  end

  defp redact_after_step(_runtime, _cmd, args, _outcome), do: args

  defp masked_secret_key(runtime, cmd, args, result) do
    case Inspector.target_masking(runtime, cmd, args) do
      {:masked, key} -> key
      _other -> result_secret_key(result) || fallback_secret_key(args)
    end
  end

  defp result_secret_key(%{target: described}) when is_binary(described) do
    case Regex.run(~r/#([^\s]+)\z/, described) do
      [_, id] -> id
      _none -> nil
    end
  end

  defp result_secret_key(_result), do: nil

  defp fallback_secret_key(args) do
    target = args["target"] || args["into"]

    cond do
      is_binary(target) and String.trim_leading(target, "#") != "" ->
        String.trim_leading(target, "#")

      is_map(target) and is_binary(target["test_id"]) and target["test_id"] != "" ->
        String.trim_leading(target["test_id"], "#")

      is_map(target) and is_binary(target["name"]) and target["name"] != "" ->
        target["name"]

      true ->
        "secret"
    end
  end

  defp placeholder_args("press", %{"key" => _key} = args, key) do
    if Inspector.text_producing_key?(args["key"], args["modifiers"] || []),
      do: args |> Map.delete("key") |> Map.delete("modifiers") |> Map.put("secret", key),
      else: args
  end

  defp placeholder_args("expect", %{"value" => value} = args, key) when not is_nil(value),
    do: args |> Map.delete("value") |> Map.put("secret", key)

  defp placeholder_args(cmd, %{"text" => text} = args, key)
       when cmd in ~w(fill type compose) and is_binary(text),
       do: args |> Map.delete("text") |> Map.put("secret", key)

  defp placeholder_args(_cmd, args, _key), do: args

  defp scrub_secret_values(term, []), do: term

  defp scrub_secret_values(value, secrets) when is_binary(value) do
    Enum.reduce(secrets, value, &String.replace(&2, &1, "[masked]"))
  end

  defp scrub_secret_values(map, secrets) when is_map(map) do
    Map.new(map, fn {k, v} -> {k, scrub_secret_values(v, secrets)} end)
  end

  defp scrub_secret_values(list, secrets) when is_list(list),
    do: Enum.map(list, &scrub_secret_values(&1, secrets))

  defp scrub_secret_values(value, _secrets), do: value

  # For each of a replayable step's targets naming an element by a generated-looking id:
  # what names that element without it now, or nil. A `count` assertion counts every
  # match, so its replacement must match the very same elements (`same_set`).
  defp steady_targets(runtime, cmd, args) do
    if Flow.replayable?(cmd, args) do
      opts = if args["window"], do: [window: args["window"]], else: []
      opts = if Map.has_key?(args, "count"), do: [same_set: true] ++ opts, else: opts

      Map.new(
        Flow.generated_targets(args),
        &{&1, Inspector.steady_target(runtime, args[&1], opts)}
      )
    else
      %{}
    end
  end

  @doc "The trace's directory."
  @spec dir(t()) :: Path.t()
  def dir(trace), do: GenServer.call(trace, :dir)

  @doc """
  Stops recording and writes `index.html` and `flow.json`. Returns the directory, the
  number of steps, how many failed, how many screenshots were taken and the files written.

  Steps still running when it is called are waited for (up to #{div(@stop_wait_ms, 1_000)}
  s) and recorded; commands that start meanwhile run unrecorded.
  """
  @spec stop(t()) :: summary()
  def stop(trace), do: GenServer.call(trace, :stop, @stop_wait_ms + 30_000)

  @doc """
  What `stop/1` reports, read from a trace directory: for a trace that already ended
  (its runtime or owner went away) or one cut short.
  """
  @spec summary(Path.t()) :: {:ok, summary()} | {:error, String.t()}
  def summary(dir) do
    with {:ok, %{steps: steps, trace: header}} <- read(dir) do
      video = File.regular?(Path.join(dir, "video.png"))
      coverage = File.regular?(Path.join(dir, "coverage.json"))

      shots =
        Enum.reduce(steps, 0, fn
          %{"screenshots" => %{} = files}, sum -> sum + map_size(files)
          _step, sum -> sum
        end)

      {:ok,
       %{
         dir: dir,
         steps: length(steps),
         failed: Enum.count(steps, &(&1["ok"] != true)),
         screenshots: shots,
         files:
           ["trace.jsonl", "index.html", "flow.json"] ++
             if(shots > 0, do: ["shots/"], else: []) ++
             if(video, do: ["video.png"], else: []) ++
             if(coverage, do: ["coverage.json"], else: []),
         index: Path.join(dir, "index.html"),
         flow: Path.join(dir, "flow.json"),
         video: video && Path.join(dir, "video.png"),
         coverage: coverage && Path.join(dir, "coverage.json"),
         notes: Flow.notes(steps, flow_opts(header))
       }}
    end
  end

  @doc """
  Reads a trace directory: `%{trace: header, steps: [step], ended: end_line | nil,
  coverage: report | nil}`, steps in index order, `coverage` its `coverage.json`. A line
  cut short by a crash is skipped.
  """
  @spec read(Path.t()) :: {:ok, map()} | {:error, String.t()}
  def read(dir) do
    case File.read(Path.join(dir, "trace.jsonl")) do
      {:ok, body} ->
        lines =
          for line <- String.split(body, "\n", trim: true),
              {:ok, %{"type" => _} = decoded} <- [JSON.decode(line)],
              do: decoded

        {:ok,
         %{
           trace: Enum.find(lines, %{}, &(&1["type"] == "trace")),
           steps: lines |> Enum.filter(&(&1["type"] == "step")) |> Enum.sort_by(& &1["index"]),
           ended: Enum.find(lines, &(&1["type"] == "end")),
           coverage: read_coverage(dir)
         }}

      {:error, reason} ->
        {:error, "no trace in #{dir}: #{:file.format_error(reason)}"}
    end
  end

  defp read_coverage(dir) do
    with {:ok, body} <- File.read(Path.join(dir, "coverage.json")),
         {:ok, %{} = report} <- JSON.decode(body) do
      report
    else
      _none -> nil
    end
  end

  @doc """
  (Re)writes `index.html` and `flow.json` from the directory's `trace.jsonl`. Returns
  their paths.
  """
  @spec write_report(Path.t()) :: {:ok, %{index: Path.t(), flow: Path.t()}} | {:error, String.t()}
  def write_report(dir) do
    with {:ok, trace} <- read(dir) do
      index = Path.join(dir, "index.html")
      flow = Path.join(dir, "flow.json")
      trace = end_with_left_video(trace, dir)
      File.write!(index, Viewer.render(trace))

      flow_steps =
        Flow.from_steps(trace.steps, flow_name(dir, trace.trace), flow_opts(trace.trace))

      Flow.write!(flow, flow_steps)
      {:ok, %{index: index, flow: flow}}
    end
  end

  # A trace whose app crashed before it stopped (not one this process is still recording)
  # that left video frames: they become `video.png`, and an end line notes it, so the
  # trace reads as ended with its video from now on.
  defp end_with_left_video(%{ended: nil, trace: %{"os_pid" => os_pid}} = trace, dir)
       when os_pid != nil do
    if os_pid != System.pid() and File.dir?(Path.join(dir, "video")) do
      ended =
        normalize_result(%{
          type: "end",
          reason: "cut short: its app stopped before the trace did",
          stopped_at: DateTime.to_iso8601(DateTime.utc_now()),
          steps: length(trace.steps),
          video: Video.encode(dir)
        })

      append!(dir, ended)
      %{trace | ended: ended}
    else
      trace
    end
  end

  defp end_with_left_video(trace, _dir), do: trace

  @doc """
  The viewer page for a trace directory as its `trace.jsonl` is now (also while it is
  still recording), without writing it.
  """
  @spec render_html(Path.t()) :: {:ok, iodata()} | {:error, String.t()}
  def render_html(dir) do
    with {:ok, trace} <- read(dir), do: {:ok, Viewer.render(trace)}
  end

  defp flow_name(dir, header), do: header["name"] || Path.basename(dir)

  defp flow_opts(header),
    do: [keep_eval: header["keep_eval"] == true, stable_targets: header["stable_targets"] == true]

  ## The recorder

  @impl GenServer
  def init(opts) do
    runtime = Keyword.fetch!(opts, :runtime)
    dir = Path.expand(opts[:path] || default_dir())
    video_opts = video_opts(opts[:video])

    with :ok <- File.mkdir_p(dir),
         :ok <- clean(dir),
         {:ok, video} <- start_video(runtime, dir, video_opts) do
      runtime_ref = Process.monitor(runtime)
      owner_ref = Process.monitor(Keyword.fetch!(opts, :owner))

      capture =
        if Keyword.get(opts, :screenshots, true), do: :on, else: {:off, "screenshots: false"}

      header = %{
        type: "trace",
        version: @version,
        name: opts[:name],
        app: opts[:app],
        started_at: DateTime.to_iso8601(DateTime.utc_now()),
        os: :os.type() |> Tuple.to_list() |> Enum.map_join("/", &to_string/1),
        os_pid: System.pid(),
        screenshots: capture == :on,
        video: video_opts && Video.settings(video_opts),
        keep_eval: Keyword.get(opts, :keep_eval, false) == true,
        stable_targets: Keyword.get(opts, :stable_targets, false) == true
      }

      append!(dir, header)
      Log.install()
      coverage = start_coverage(runtime, dir, opts[:cover] == true)

      {:ok,
       %{
         runtime: runtime,
         dir: dir,
         next: 1,
         steps: 0,
         capture: capture,
         ends: %{runtime_ref => "the runtime stopped", owner_ref => "its owner stopped"},
         running: %{},
         stopping: nil,
         video: video,
         coverage: coverage
       }}
    else
      {:video_error, reason} -> {:stop, reason}
      {:error, reason} -> {:stop, "can't write a trace to #{dir}: #{format_error(reason)}"}
    end
  end

  # A reused directory starts empty of an earlier trace's files.
  defp clean(dir) do
    for name <- ~w(trace.jsonl index.html flow.json video.png coverage.json),
        do: File.rm(Path.join(dir, name))

    File.rm_rf(Path.join(dir, "shots"))
    File.rm_rf(Path.join(dir, "video"))
    :ok
  end

  defp video_opts(nil), do: nil
  defp video_opts(false), do: nil
  defp video_opts(true), do: []
  defp video_opts(opts) when is_list(opts), do: opts

  defp start_video(_runtime, _dir, nil), do: {:ok, nil}

  defp start_video(runtime, dir, opts) do
    case Video.start(runtime, dir, opts) do
      {:ok, recorder} -> {:ok, recorder}
      {:error, reason} when is_binary(reason) -> {:video_error, reason}
      {:error, reason} -> {:video_error, "the video recorder didn't start: #{inspect(reason)}"}
    end
  end

  defp format_error(reason) when is_atom(reason), do: :file.format_error(reason)
  defp format_error(reason), do: inspect(reason)

  defp default_dir do
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d-%H%M%S")
    Path.join(root(), "#{stamp}-#{System.unique_integer([:positive])}")
  end

  # Each running step is watched through its caller, so a stop waits for it to be
  # recorded, or for its caller to exit.
  @impl GenServer
  def handle_call(:begin, _from, %{stopping: %{}} = state),
    do: {:reply, {:untraced, state.runtime}, state}

  def handle_call(:begin, {caller, _tag}, state) do
    ref = Process.monitor(caller)

    step = %{
      index: state.next,
      ref: ref,
      runtime: state.runtime,
      dir: state.dir,
      capture: state.capture
    }

    {:reply, step,
     %{state | next: state.next + 1, running: Map.put(state.running, ref, step.index)}}
  end

  def handle_call({:record, ref, record, capture}, _from, state) do
    Process.demonitor(ref, [:flush])
    append!(state.dir, record)

    state = %{
      state
      | steps: state.steps + 1,
        capture: if(state.capture == :on, do: capture, else: state.capture),
        running: Map.delete(state.running, ref)
    }

    {:reply, :ok, state, {:continue, :maybe_finish}}
  end

  def handle_call(:dir, _from, state), do: {:reply, state.dir, state}

  def handle_call(:stop, from, %{stopping: %{waiters: waiters}} = state),
    do: {:noreply, put_in(state.stopping.waiters, [from | waiters])}

  def handle_call(:stop, from, state) do
    timer = Process.send_after(self(), :stop_timeout, @stop_wait_ms)
    state = %{state | stopping: %{waiters: [from], timer: timer}}
    {:noreply, state, {:continue, :maybe_finish}}
  end

  @impl GenServer
  def handle_continue(:maybe_finish, %{stopping: %{}, running: running} = state)
      when map_size(running) == 0,
      do: finish(state, "stopped")

  def handle_continue(:maybe_finish, state), do: {:noreply, state}

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case state.ends do
      %{^ref => reason} ->
        finish(state, reason)

      _step_caller ->
        {:noreply, %{state | running: Map.delete(state.running, ref)}, {:continue, :maybe_finish}}
    end
  end

  def handle_info(:stop_timeout, state) do
    n = map_size(state.running)
    finish(state, "stopped; #{n} step(s) still running were not recorded")
  end

  defp finish(state, reason) do
    append!(state.dir, %{
      type: "end",
      reason: reason,
      stopped_at: DateTime.to_iso8601(DateTime.utc_now()),
      steps: state.steps,
      video: stop_video(state.video)
    })

    stop_coverage(state)
    {:ok, _report} = write_report(state.dir)
    {:ok, summary} = summary(state.dir)

    with %{waiters: waiters, timer: timer} <- state.stopping do
      Process.cancel_timer(timer)
      Enum.each(waiters, &GenServer.reply(&1, summary))
    end

    {:stop, :normal, state}
  end

  defp stop_video(nil), do: nil
  defp stop_video(recorder), do: Video.stop(recorder)

  # Coverage is collected as long as the trace records, under a name of its own; a trace
  # that can't collect it (a `cover` already in use, say) records without it.
  defp start_coverage(runtime, dir, cover?) do
    name = "trace:" <> dir
    Coverage.start(runtime, name: name, owner: self(), cover: cover?)
    name
  rescue
    error in ArgumentError ->
      Logger.warning("GPUI trace records no coverage: #{Exception.message(error)}")
      nil
  end

  defp stop_coverage(%{coverage: nil}), do: :ok

  defp stop_coverage(state) do
    Coverage.stop(state.runtime, state.coverage, path: Path.join(state.dir, "coverage.json"))
    :ok
  rescue
    error in ArgumentError ->
      Logger.warning("GPUI trace wrote no coverage: #{Exception.message(error)}")
  end

  defp append!(dir, record),
    do: File.write!(Path.join(dir, "trace.jsonl"), [JSON.encode!(record), "\n"], [:append])

  # What a step cost: frames each window drew and memory, from a snapshot taken before
  # it. A runtime without frame timing still has memory; a dead one has neither.
  defp perf_snapshot(runtime) do
    Perf.snapshot(runtime)
  catch
    :exit, _gone -> nil
  end

  defp perf_since(_runtime, nil), do: nil

  defp perf_since(runtime, before) do
    runtime
    |> Perf.measure(before, drawn_only: true)
    |> Map.take([:windows, :memory])
  catch
    :exit, _gone -> nil
  end

  ## Steps

  defp normalize(args) when is_map(args), do: args |> JSON.encode!() |> JSON.decode!()

  defp normalize_result(result), do: result |> Server.jsonable() |> normalize()

  defp outcome_fields(cmd, {:ok, result}, _stacktrace, step) do
    result = keep_png(cmd, result, step)
    json = result |> Server.jsonable() |> Flow.redact_secrets()
    %{ok: true, result: json, verdict: verdict(json)}
  end

  defp outcome_fields(_cmd, {kind, reason}, stacktrace, _step),
    do: %{ok: false, error: Server.error_message(kind, reason, stacktrace)}

  # A screenshot's own image is kept as a file, not as base64 in the step line.
  defp keep_png("screenshot", %{png: png} = shot, step) when is_binary(png) do
    name = shot_name(step.index, "screenshot")
    File.mkdir_p!(Path.join(step.dir, "shots"))
    File.write!(Path.join(step.dir, name), Base.decode64!(png))
    shot |> Map.delete(:png) |> Map.put(:file, name)
  end

  defp keep_png(_cmd, result, _step), do: result

  defp verdict(%{effect: %{verdict: verdict}}), do: verdict
  defp verdict(%{pass: true}), do: "pass"
  defp verdict(_result), do: nil

  defp capture_fields(false, _step, _window, _shots, _compared), do: %{}

  defp capture_fields(true, step, window, {before, after_shot}, compared) do
    screenshots =
      case {step.capture, before, after_shot, map_size(compared)} do
        {{:off, reason}, nil, nil, 0} ->
          "unavailable: #{reason}"

        _taken ->
          %{before: before, after: after_shot}
          |> Map.reject(&is_nil(elem(&1, 1)))
          |> Map.merge(compared)
      end

    %{screenshots: screenshots, aria_snapshot: aria(step, window)}
  end

  # A failed screenshot comparison's images in the step's folder: `%{expected:, actual:,
  # diff:}` (those there are), as paths inside the trace.
  defp compared(step, results) do
    case File.ls(results) do
      {:ok, files} ->
        for file <- files,
            [_, kind] <- [Regex.run(~r/-(expected|actual|diff)\.png\z/, file)],
            into: %{},
            do: {String.to_existing_atom(kind), Path.join(shot_folder(step.index), file)}

      {:error, _none} ->
        %{}
    end
  end

  defp shot_folder(index), do: "shots/" <> String.pad_leading(Integer.to_string(index), 4, "0")

  defp aria(step, window) do
    opts = if window, do: [window: window], else: []
    Inspector.aria_snapshot(step.runtime, opts).snapshot
  rescue
    error in ArgumentError -> "unavailable: #{Exception.message(error)}"
  catch
    :exit, reason -> "unavailable: #{inspect(reason)}"
  end

  # A capture that fails because this build or display has none turns capture off for the
  # rest of the trace; another failure (the window just closed) costs only that shot.
  defp shoot(%{capture: :on} = step, window, moment) do
    name = shot_name(step.index, moment)
    opts = if window, do: [window: window], else: []

    try do
      Inspector.screenshot(step.runtime, Path.join(step.dir, name), opts)
      {name, step}
    rescue
      error in ArgumentError ->
        message = Exception.message(error)

        if message =~ ~r/development build|can't take screenshots/,
          do: {nil, %{step | capture: {:off, message}}},
          else: {nil, step}
    catch
      :exit, _reason -> {nil, step}
    end
  end

  defp shoot(step, _window, _moment), do: {nil, step}

  defp shot_name(index, moment), do: "#{shot_folder(index)}-#{moment}.png"
end
