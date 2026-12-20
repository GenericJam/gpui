defmodule GPUI.Inspector.Flow do
  @moduledoc """
  Recorded interactions to replay against a running application: smoke tests an agent
  (or a person) records once by driving the app, and `mix gpui.smoke` or the endpoint's
  `run_flow` command replays.

  A flow is JSON whose steps are exactly `GPUI.Inspector.Server`'s commands and arguments:

  ```json
  {
    "name": "save profile",
    "steps": [
      {"cmd": "fill", "args": {"target": "display-name", "text": "Grace Hopper"}},
      {"cmd": "click", "args": {"target": {"role": "button", "name": "Save"}}},
      {"cmd": "expect", "args": {"target": {"text": "Saved"}, "visible": true}}
    ]
  }
  ```

  A trace (`GPUI.Inspector.Trace`) writes one, `flow.json`, from the steps it recorded
  that change or check the app and succeeded: actions, `expect`, `settle`, `wait_for`,
  `menu` and `file_chooser` answers, `clock` changes, `perf` marks and changes of the app's
  environment (`ui_scale`, `text_scale`, `appearance`, `clipboard`). Looking (`aria_snapshot`,
  `find`, `layout`, `screenshot`, ...) and `reload` are left out, and so is `eval` unless
  the trace was started with `keep_eval: true`: it runs whatever it is given, so keep it
  (or add it by hand) when it puts test data in place. A target naming an element by an
  id that looks generated (`GPUI.Inspector.Locator.generated_id?/1`, `draft-9f3c…`) is
  kept as sent, since only the app knows whether it changes between runs; `notes/2`
  suggests the element's role and name (or text, ...) as it was when the step ran, and
  with `stable_targets: true` the flow uses that instead. `notes/2` also says what was
  left out.

  `run/3` replays a flow, stopping at the first step that fails, and checks the app's
  health around it (`GPUI.Inspector.Diagnostics.health/1`): the run fails when the
  runtime, its session or its display died or was replaced, or when errors were logged
  while the flow ran; logged warnings are reported without failing it. When the health
  before the flow can't be read the flow is reported as not checked rather than passed
  as healthy.
  """

  alias GPUI.Inspector.{Diagnostics, Locator, Log, Server, Trace}

  @typedoc "A flow: its name and steps (`cmd` and string-keyed `args`)."
  @type t :: %{name: String.t(), steps: [%{cmd: String.t(), args: map()}]}

  @typedoc "One health finding: `failure` fails the run, `warning` and `note` don't."
  @type finding :: %{level: String.t(), message: String.t()}

  @typedoc "What `run/3` reports."
  @type report :: %{
          name: String.t(),
          passed: boolean(),
          steps: non_neg_integer(),
          executed: non_neg_integer(),
          failed: nil | %{index: pos_integer(), cmd: String.t(), args: map(), error: String.t()},
          health: %{checked: boolean(), findings: [finding()]},
          trace: map() | nil,
          duration_ms: non_neg_integer()
        }

  @acting ~w(click dblclick hover fill clear check uncheck select_option press type compose
             focus blur drag drop_files move down up scroll pinch swipe long_press touch
             scroll_to resize activate close minimize restore maximize unmaximize fullscreen
             move_window menu)
  @asserting ~w(expect wait_for)
  @endpoint_only ~w(trace_start trace_stop record_start record_stop run_flow)

  @doc """
  Whether a trace captures screenshots and the accessibility outline around this step:
  actions, assertions, `stub` emits and changes of the UI scale, text size or appearance.
  """
  @spec captured?(String.t(), map()) :: boolean()
  def captured?(cmd, args) when cmd in ~w(ui_scale text_scale appearance),
    do: environment_change?(cmd, args)

  def captured?("stub", args), do: args["emit"] != nil

  def captured?(cmd, _args), do: cmd in @acting or cmd in @asserting

  @doc """
  Whether a recorded step belongs in a flow: actions, assertions, waits, `stub` commands,
  `stubs` clears, file dialog answers (queued, cancelled or cleared), clock changes,
  clearing announcements, changes of the UI scale, text size, appearance or clipboard;
  not looking, `eval` or `reload`.
  """
  @spec replayable?(String.t(), map()) :: boolean()
  def replayable?("stub", _args), do: true
  def replayable?("stubs", args), do: args["clear"] == true

  def replayable?("file_chooser", args),
    do: args["cancel"] == true or args["clear"] == true or is_list(args["paths"])

  # Forgetting announcements, so a later `expect announced` sees only newer ones.
  def replayable?("announcements", args), do: args["clear"] == true

  # Pausing, advancing, finishing or resuming animation time; reading it is looking.
  def replayable?("clock", args),
    do: Enum.any?(~w(pause resume finish advance), &(args[&1] not in [nil, false]))

  # Taking a perf mark, so a later `expect perf` measures from the same point.
  def replayable?("perf", args), do: args["mark"] not in [nil, false]

  # Changing the app's UI scale, the system text size it sees, its appearance or its
  # clipboard; reading them is looking.
  def replayable?(cmd, args) when cmd in ~w(ui_scale text_scale appearance clipboard),
    do: environment_change?(cmd, args)

  def replayable?(cmd, _args), do: cmd in @acting or cmd in @asserting or cmd == "settle"

  defp environment_change?("appearance", args), do: args["mode"] != nil
  defp environment_change?("clipboard", args), do: args["clear"] == true or args["set"] != nil
  defp environment_change?(_scale, args), do: args["scale"] != nil

  @target_keys ~w(target from to)

  @doc """
  A flow named `name` from a trace's recorded steps: the replayable ones that succeeded,
  with `eval` steps too when `keep_eval: true`. With `stable_targets: true`, a step's
  targets by generated-looking ids are replaced by the steadier ones the trace found for
  them (its `steady` field); otherwise they are kept as sent.
  """
  @spec from_steps([map()], String.t(), keyword()) :: map()
  def from_steps(steps, name, opts \\ []) do
    keep_eval? = Keyword.get(opts, :keep_eval, false)
    stable? = Keyword.get(opts, :stable_targets, false)

    %{
      "name" => name,
      "steps" =>
        for %{"ok" => true, "cmd" => cmd} = step <- steps,
            args <- [Map.get(step, "args") || %{}],
            is_map(args) and (replayable?(cmd, args) or (keep_eval? and cmd == "eval")) do
          args = if stable?, do: steady_args(args, step["steady"]), else: args
          %{"cmd" => cmd, "args" => args}
        end
    }
  end

  defp steady_args(args, %{} = steady) do
    Enum.reduce(steady, args, fn
      {_key, nil}, args -> args
      {key, target}, args -> Map.put(args, key, target)
    end)
  end

  defp steady_args(args, _none), do: args

  @doc """
  What a reader of the flow `from_steps/3` makes of `steps` should know, as sentences:
  `eval` steps left out (unless `keep_eval: true`), and each target by an id that looks
  generated, with the steadier target to use if it changes between runs (already used
  with `stable_targets: true`) or that there is none.
  """
  @spec notes([map()], keyword()) :: [String.t()]
  def notes(steps, opts \\ []) do
    ok = Enum.filter(steps, &(&1["ok"] == true))
    evals = for %{"cmd" => "eval", "index" => index} <- ok, do: index

    eval_note =
      if evals != [] and not Keyword.get(opts, :keep_eval, false) do
        n = length(evals)

        [
          "#{n} eval step#{if n == 1, do: "", else: "s"} (#{Enum.map_join(evals, ", ", &"step #{&1}")}) " <>
            "left out of flow.json: add #{if n == 1, do: "it", else: "them"} back if " <>
            "#{if n == 1, do: "it puts", else: "they put"} test data in place, or trace_start " <>
            "with keep_eval: true"
        ]
      else
        []
      end

    stable? = Keyword.get(opts, :stable_targets, false)

    target_notes =
      for %{"steady" => %{} = steady, "index" => index, "cmd" => cmd, "args" => args} <- ok,
          {key, steadier} <- Enum.sort(steady) do
        looks = "step #{index} (#{cmd}): #{key} #{JSON.encode!(args[key])} looks generated"

        case {steadier, stable?} do
          {nil, _stable} ->
            looks <>
              "; if it changes between runs, nothing else names that element alone: give it " <>
              "a stable id"

          {steadier, false} ->
            looks <>
              "; if it changes between runs, replace the target with " <>
              "#{JSON.encode!(steadier)} (or trace_start with stable_targets: true)"

          {steadier, true} ->
            looks <> "; flow.json names it #{JSON.encode!(steadier)} instead"
        end
      end

    eval_note ++ target_notes
  end

  @doc """
  The keys of a step's `args` (`target`, `from`, `to`) whose target names an element by an
  id that looks generated (`GPUI.Inspector.Locator.generated_id?/1`): the string itself, a
  selector's `test_id`, or either in its `within`.
  """
  @spec generated_targets(map()) :: [String.t()]
  def generated_targets(args) when is_map(args),
    do: for(key <- @target_keys, generated_target?(args[key]), do: key)

  defp generated_target?(id) when is_binary(id), do: Locator.generated_id?(id)

  defp generated_target?(%{} = selector) do
    Locator.generated_id?(selector["test_id"] || selector[:test_id]) or
      generated_target?(selector["within"] || selector[:within])
  end

  defp generated_target?(_other), do: false

  @doc """
  Writes a flow as `from_steps/2` returns it (string keys) as JSON, one step per line.
  """
  @spec write!(Path.t(), map()) :: :ok
  def write!(path, flow) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, [encode_pretty(flow), "\n"])
  end

  # One step per line: diffs of an edited flow stay readable.
  defp encode_pretty(%{"name" => name, "steps" => steps}) do
    lines =
      Enum.map(steps, fn step ->
        ~s(    {"cmd": #{JSON.encode!(step["cmd"])}, "args": #{JSON.encode!(step["args"] || %{})}})
      end)

    steps = if lines == [], do: "[]", else: ["[\n", Enum.intersperse(lines, ",\n"), "\n  ]"]
    ["{\n  \"name\": ", JSON.encode!(name), ",\n  \"steps\": ", steps, "\n}"]
  end

  @doc "Reads and checks a flow file; its name defaults to the file's."
  @spec load(Path.t()) :: {:ok, t()} | {:error, String.t()}
  def load(path) do
    with {:ok, body} <- read_file(path),
         {:ok, decoded} <- decode(body, path) do
      parse(decoded, Path.basename(path, ".json"))
    end
  end

  defp read_file(path) do
    case File.read(path) do
      {:ok, body} -> {:ok, body}
      {:error, reason} -> {:error, "can't read flow #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp decode(body, path) do
    case JSON.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, reason} -> {:error, "#{path} is not JSON: #{inspect(reason)}"}
    end
  end

  @doc """
  Checks a decoded flow (`%{"name" => ..., "steps" => [...]}`, or a bare list of steps)
  and returns it with atom keys. Every step needs a known `cmd`; `args` is an object.
  """
  @spec parse(map() | list(), String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(steps, name) when is_list(steps), do: parse(%{"steps" => steps}, name)

  def parse(%{"steps" => [_ | _] = steps} = flow, name) do
    name = flow["name"] || name

    steps
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {step, index}, {:ok, acc} ->
      case parse_step(step) do
        {:ok, step} -> {:cont, {:ok, [step | acc]}}
        {:error, message} -> {:halt, {:error, "#{name}: step #{index}: #{message}"}}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, %{name: to_string(name), steps: Enum.reverse(parsed)}}
      error -> error
    end
  end

  def parse(%{"steps" => []}, name), do: {:error, "#{name}: the flow has no steps"}
  def parse(_other, name), do: {:error, "#{name}: a flow is an object with a steps list"}

  defp parse_step(%{"cmd" => cmd} = step) when is_binary(cmd) do
    args = Map.get(step, "args") || %{}

    cond do
      cmd in @endpoint_only -> {:error, "#{cmd} can't run inside a flow"}
      cmd not in Server.commands() -> {:error, "unknown command #{inspect(cmd)}"}
      not is_map(args) -> {:error, "args must be an object"}
      true -> {:ok, %{cmd: cmd, args: args}}
    end
  end

  defp parse_step(_other), do: {:error, ~s(a step is {"cmd": ..., "args": {...}})}

  @doc """
  Replays `flow` (from `parse/2` or `load/1`) on `runtime`. Options:

    * `:health` — check the app's health before and after (default `true`);
    * `:trace` — a directory to record the replay into (`GPUI.Inspector.Trace`), with
      `:screenshots` (default `true`);
    * `:update_screenshots` — screenshot expectations write the capture as their baseline
      where it doesn't match (`GPUI.Inspector.Screenshot`), as `GPUI_UPDATE_SCREENSHOTS=1`
      does;
    * `:step_timeout` — milliseconds a step may take (default: no limit); a step whose
      own `timeout` is longer gets that plus 5000. A step still running then is stopped
      and fails the flow, the error saying how long it was given.

  Returns a report: `passed`, `steps` and `executed`, the `failed` step (`index` from 1,
  `cmd`, `args`, `error`) when one failed, `health` (`checked` and `findings`), the
  `trace` summary when traced and `duration_ms`.
  """
  @spec run(GenServer.server(), t(), keyword()) :: report()
  def run(runtime, %{name: name, steps: steps}, opts \\ []) do
    started = System.monotonic_time(:millisecond)
    health? = Keyword.get(opts, :health, true)
    Log.install()
    mark = Log.mark()
    before = if health?, do: health(runtime)

    trace = start_trace(runtime, name, opts)
    context = if opts[:update_screenshots], do: [update_screenshots: true], else: []
    limit = opts[:step_timeout]
    _ = GPUI.Stub.reset_all()

    {executed, failed} =
      try do
        replay(runtime, trace && elem(trace, 0), steps, context, limit)
      after
        _ = GPUI.Stub.reset_all()
      end

    trace_summary = if trace, do: stop_trace(trace)

    findings =
      if health?, do: findings(before, health(runtime), Log.since(mark, :warning)), else: []

    %{
      name: name,
      passed: failed == nil and not Enum.any?(findings, &(&1.level == "failure")),
      steps: length(steps),
      executed: executed,
      failed: failed,
      health: %{checked: health? and match?({:ok, _}, before), findings: findings},
      trace: trace_summary,
      duration_ms: System.monotonic_time(:millisecond) - started
    }
  end

  defp start_trace(runtime, name, opts) do
    if dir = opts[:trace] do
      trace_opts = [path: dir, name: name, screenshots: Keyword.get(opts, :screenshots, true)]

      case Trace.start(runtime, trace_opts) do
        {:ok, trace} -> {trace, Trace.dir(trace)}
        {:error, message} -> raise ArgumentError, message
      end
    end
  end

  # A trace whose runtime died during the flow has already finished on its own; its
  # summary is on disk.
  defp stop_trace({trace, dir}) do
    Trace.stop(trace)
  catch
    :exit, _finished ->
      case Trace.summary(dir) do
        {:ok, summary} -> summary
        {:error, _unreadable} -> nil
      end
  end

  defp replay(runtime, trace, steps, context, limit) do
    steps
    |> Enum.with_index(1)
    |> Enum.reduce_while({0, nil}, fn {%{cmd: cmd, args: args}, index}, {executed, nil} ->
      try do
        run_step(runtime, trace, cmd, args, step_limit(context, limit, args))
        {:cont, {executed + 1, nil}}
      catch
        kind, reason ->
          error = Server.error_message(kind, reason, __STACKTRACE__)
          {:halt, {executed + 1, %{index: index, cmd: cmd, args: args, error: error}}}
      end
    end)
  end

  @step_margin_ms 5_000

  # The command itself is bounded (`Server.run/4`'s `step_timeout`), inside the trace's
  # bookkeeping, so a trace records a step that ran out of time as failed.
  defp step_limit(context, nil, _args), do: context

  defp step_limit(context, limit, args) do
    case args["timeout"] do
      own when is_integer(own) -> [step_timeout: max(limit, own + @step_margin_ms)] ++ context
      _none -> [step_timeout: limit] ++ context
    end
  end

  defp run_step(runtime, nil, cmd, args, context), do: Server.run(runtime, cmd, args, context)

  # Once the trace has ended (its runtime went away) the step runs, and fails, untraced.
  defp run_step(runtime, trace, cmd, args, context) do
    Trace.run(trace, cmd, args, context)
  catch
    :exit, :trace_ended -> Server.run(runtime, cmd, args, context)
  end

  ## Health

  defp health(runtime) do
    pid = GenServer.whereis(runtime) || raise ArgumentError, "the runtime is not running"
    state = :sys.get_state(pid)
    {:ok, %{report: Diagnostics.health(pid), pids: {pid, state.session, state.display}}}
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, "the runtime didn't answer: #{inspect(reason)}"}
  end

  defp findings(nil, _after, _logs), do: []

  defp findings({:error, reason}, _after, _logs),
    do: [%{level: "note", message: "health not checked: #{reason}"}]

  defp findings({:ok, _before}, {:error, reason}, logs),
    do:
      [
        %{
          level: "failure",
          message: "the runtime died or stopped answering during the flow: #{reason}"
        }
      ] ++
        log_findings(logs)

  defp findings({:ok, before}, {:ok, now}, logs),
    do: process_findings(before, now) ++ log_findings(logs)

  defp process_findings(before, now) do
    {_runtime, session, display} = before.pids
    {_, session_now, display_now} = now.pids

    dead =
      for name <- [:runtime, :session, :display],
          not match?(%{alive: true}, now.report[name]),
          do: %{level: "failure", message: "the #{name} process is not alive"}

    replaced =
      for {name, was, is} <- [{:session, session, session_now}, {:display, display, display_now}],
          is_pid(was) and is_pid(is) and was != is,
          do: %{level: "failure", message: "the #{name} process was restarted during the flow"}

    dead ++ replaced
  end

  defp log_findings(logs) do
    {errors, warnings} =
      Enum.split_with(logs, &(Logger.compare_levels(&1.level, :error) != :lt))

    count(errors, "failure", "error") ++ count(warnings, "warning", "warning")
  end

  defp count([], _level, _what), do: []

  defp count([first | _] = entries, level, what) do
    n = length(entries)
    plural = if n == 1, do: what, else: what <> "s"
    [%{level: level, message: "#{n} #{plural} logged during the flow, first: #{first.message}"}]
  end
end
