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
      and fails the flow, the error saying how long it was given;
    * `:secrets` — `%{field => value}` supplying values for masked input placeholder steps
      (`%{"target" => ..., "secret" => field}`). Replaying a flow containing a secret step
      without a matching entry raises `ArgumentError` naming the field.

  Returns a report: `passed`, `steps` and `executed`, the `failed` step (`index` from 1,
  `cmd`, `args`, `error`) when one failed, `health` (`checked` and `findings`), the
  `trace` summary when traced and `duration_ms`.
  """
  @spec run(GenServer.server(), t(), keyword()) :: report()
  def run(runtime, %{name: name, steps: steps}, opts \\ []) do
    secrets = normalize_secrets(Keyword.get(opts, :secrets, %{}))
    validate_secrets!(name, steps, secrets)
    started = System.monotonic_time(:millisecond)
    health? = Keyword.get(opts, :health, true)
    Log.install()
    mark = Log.mark()
    before = if health?, do: health(runtime)

    trace = start_trace(runtime, name, opts)
    secret_values = secrets |> Map.values() |> Enum.filter(&(is_binary(&1) and &1 != ""))

    context =
      []
      |> then(
        &if(opts[:update_screenshots], do: Keyword.put(&1, :update_screenshots, true), else: &1)
      )
      |> then(
        &if(secret_values != [], do: Keyword.put(&1, :secret_values, secret_values), else: &1)
      )

    limit = opts[:step_timeout]
    _ = GPUI.Stub.reset_all()

    {executed, failed} =
      try do
        replay(runtime, trace && elem(trace, 0), steps, context, limit, secrets)
      after
        _ = GPUI.Stub.reset_all()
      end

    trace_summary = if trace, do: stop_trace(trace)

    # The application may quote what a step entered in an error or a log entry.
    failed = scrub_values(failed, secret_values)

    findings =
      if health?,
        do:
          before
          |> findings(health(runtime), Log.since(mark, :warning))
          |> scrub_values(secret_values),
        else: []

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

  defp replay(runtime, trace, steps, context, limit, secrets) do
    steps
    |> Enum.with_index(1)
    |> Enum.reduce_while({0, nil}, fn {%{cmd: cmd, args: args}, index}, {executed, nil} ->
      {exec_args, step_context} =
        case resolve_secret(cmd, args, secrets) do
          {:secret, resolved} ->
            {resolved, context |> Keyword.put(:recorded_args, args) |> Keyword.put(:masked, true)}

          :plain ->
            {args, context}
        end

      try do
        run_step(runtime, trace, cmd, exec_args, step_limit(step_context, limit, exec_args))
        {:cont, {executed + 1, nil}}
      catch
        kind, reason ->
          error = Server.error_message(kind, reason, __STACKTRACE__)

          {:halt,
           {executed + 1, %{index: index, cmd: cmd, args: redact_secrets(args), error: error}}}
      end
    end)
  end

  @doc """
  The environment variable name for a masked field secret (`GPUI_SECRET_<FIELD>`).
  """
  @spec secret_env_var(String.t()) :: String.t()
  def secret_env_var(name) when is_binary(name) do
    suffix =
      name
      |> String.upcase()
      |> String.replace(~r/[^A-Z0-9]+/, "_")
      |> String.trim("_")
      |> then(&if(&1 == "", do: "VALUE", else: &1))

    "GPUI_SECRET_" <> suffix
  end

  @doc """
  Parses a CLI `--secret` option: `FIELD` reads `GPUI_SECRET_<FIELD>` from the
  environment (raising naming the variable when unset), while `FIELD=VALUE` supplies
  `VALUE` directly. Errors never echo secret values or raw option text.
  """
  @spec parse_secret_option!(String.t()) :: {String.t(), String.t()}
  def parse_secret_option!(entry) when is_binary(entry) do
    case String.split(entry, "=", parts: 2) do
      ["", _value] ->
        raise ArgumentError,
              "--secret takes FIELD (reading GPUI_SECRET_<FIELD>) or FIELD=VALUE"

      [field, value] ->
        {field, value}

      [""] ->
        raise ArgumentError,
              "--secret takes FIELD (reading GPUI_SECRET_<FIELD>) or FIELD=VALUE"

      [field] ->
        var = secret_env_var(field)

        case System.fetch_env(var) do
          {:ok, value} -> {field, value}
          :error -> raise ArgumentError, "missing environment variable #{var} for --secret"
        end
    end
  end

  def parse_secret_option!(_other) do
    raise ArgumentError, "--secret takes FIELD (reading GPUI_SECRET_<FIELD>) or FIELD=VALUE"
  end

  @doc false
  # Recursively replaces values under any `"secrets"` / `:secrets` key at any depth.
  @spec redact_secrets(term()) :: term()
  def redact_secrets(map) when is_map(map) do
    Map.new(map, fn
      {key, value} when key in ["secrets", :secrets] ->
        {key, redact_secret_values(value)}

      {key, value} ->
        {key, redact_secrets(value)}
    end)
  end

  def redact_secrets(list) when is_list(list), do: Enum.map(list, &redact_secrets/1)
  def redact_secrets(value), do: value

  defp redact_secret_values(map) when is_map(map),
    do: Map.new(map, fn {key, _value} -> {key, "[masked]"} end)

  defp redact_secret_values(_other), do: "[masked]"

  @doc false
  # Replaces the secrets a flow was given wherever `term`'s text holds one.
  @spec scrub_values(term(), [String.t()]) :: term()
  def scrub_values(term, []), do: term

  def scrub_values(text, secrets) when is_binary(text),
    do: Enum.reduce(secrets, text, &String.replace(&2, &1, "[masked]"))

  def scrub_values(map, secrets) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, scrub_values(value, secrets)} end)

  def scrub_values(list, secrets) when is_list(list),
    do: Enum.map(list, &scrub_values(&1, secrets))

  def scrub_values(value, _secrets), do: value

  defp normalize_secrets(secrets) when is_map(secrets),
    do: Map.new(secrets, fn {k, v} -> {to_string(k), v} end)

  defp normalize_secrets(nil), do: %{}

  defp normalize_secrets(_other),
    do: raise(ArgumentError, "secrets must be a map of %{field => value}")

  defp validate_secrets!(name, steps, secrets) do
    steps
    |> Enum.with_index(1)
    |> Enum.each(fn {%{cmd: cmd, args: args}, index} ->
      if secret_placeholder?(cmd, args),
        do: validate_secret!("#{name}: step #{index} (#{cmd})", cmd, args["secret"], secrets)
    end)
  end

  defp validate_secret!(step, "press", key, _secrets),
    do: raise(ArgumentError, "#{step} #{masked_press_message(key)}")

  defp validate_secret!(step, _cmd, key, secrets) do
    unless is_binary(Map.get(secrets, key)) do
      raise ArgumentError,
            "#{step} needs a secret for masked field #{inspect(key)}; " <>
              "pass secrets: %{#{inspect(key)} => value}"
    end
  end

  @doc false
  # Why a recorded key press into a masked field can't run again: its secret is the
  # field's whole text, not the key.
  @spec masked_press_message(String.t()) :: String.t()
  def masked_press_message(key) do
    "is a key pressed in masked field #{inspect(key)}, which was not recorded; " <>
      "replace it with a fill step taking that field's secret"
  end

  defp secret_placeholder?("press", %{"secret" => key} = args)
       when is_binary(key) and not is_map_key(args, "key"),
       do: true

  defp secret_placeholder?("expect", %{"secret" => key} = args)
       when is_binary(key) and not is_map_key(args, "value"),
       do: true

  defp secret_placeholder?(_cmd, %{"secret" => key} = args)
       when is_binary(key) and not is_map_key(args, "text"),
       do: true

  defp secret_placeholder?(_cmd, _args), do: false

  defp resolve_secret("expect", %{"secret" => key} = args, secrets)
       when is_binary(key) and not is_map_key(args, "value"),
       do: {:secret, args |> Map.delete("secret") |> Map.put("value", Map.fetch!(secrets, key))}

  defp resolve_secret(_cmd, %{"secret" => key} = args, secrets)
       when is_binary(key) and not is_map_key(args, "text"),
       do: {:secret, args |> Map.delete("secret") |> Map.put("text", Map.fetch!(secrets, key))}

  defp resolve_secret(_cmd, _args, _secrets), do: :plain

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
