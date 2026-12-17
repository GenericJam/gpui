defmodule Mix.Tasks.Gpui.Smoke do
  @shortdoc "Replays recorded UI flows against a GPUI app and checks it held up"
  @moduledoc """
  Launches the app with inspection on, replays each recorded flow
  (`GPUI.Inspector.Flow`) through its inspector endpoint, checks the app's health around
  each, stops the app and fails when any flow did.

      mix gpui.smoke                                  # smoke/*.json against `mix run --no-halt`
      mix gpui.smoke smoke/save_profile.json --headless
      mix gpui.smoke --command "mix run --no-halt priv/app.exs" --junit _build/smoke.xml
      mix gpui.smoke flows/ --endpoint /tmp/app.json  # an app that is already running

  Flows are JSON files of inspector commands; a trace's `flow.json` is one
  (`mix gpui.inspect trace_start`, drive the app, `trace_stop`; or the dev server's
  `trace_start` / `trace_stop` tools). Keep them in `smoke/` and run them all.

  ## What is checked

  1. **The flow passes.** Its steps run in order; the first that fails (an action whose
     target never became actionable, an `expect` that never held, ...) fails the flow,
     reported with its step number (from 1), command and error.
  2. **The app held up** (unless `--no-health`). The app's health is read before and
     after each flow: a runtime, session or display process that died or was restarted,
     or an error logged while the flow ran, fails it. Logged warnings are reported.
     Health that couldn't be read before a flow is reported as not checked.

  ## Options

    * `--command CMD` — how to start the app (default `mix run --no-halt`), split like a
      shell would; `--cwd DIR` where (default: here); `--env K=V` (repeatable)
    * `--headless` — start it with `GPUI_HEADLESS=1`
    * `--timeout MS` — how long to wait for the app to be drivable (default 120000)
    * `--endpoint FILE` / `--app NAME` — drive an app that is already running (started
      with `GPUI_INSPECT=1`) instead of launching one; it is left running
    * `--retries N` — run a failed flow up to N more times (default 0)
    * `--artifacts-dir DIR` — where each flow is traced (default `_build/gpui_smoke`):
      `DIR/<flow>-<hash of its file>/index.html` with screenshots of every step. Traces
      of passing runs are removed; failures keep theirs
    * `--update-screenshots` — screenshot expectations (`expect` with `screenshot`,
      `GPUI.Inspector.Screenshot`) write the capture as their baseline where it doesn't
      match or is missing, and pass; commit the baselines that changed
    * `--junit PATH` — a JUnit XML report
    * `--fail-fast` — stop at the first flow that fails
    * `--no-health` — skip the health check

  Paths given are flow files or directories of them (`*.json`); without any,
  `smoke/*.json`.

  ## Exit status

  Non-zero when a flow failed, wasn't run, or the app couldn't be started or reached.
  """

  use Mix.Task

  alias GPUI.DevServer.{Launcher, Smoke}
  alias GPUI.Inspector.{Client, Flow}

  @switches [
    command: :string,
    cwd: :string,
    env: :keep,
    headless: :boolean,
    timeout: :integer,
    endpoint: :string,
    app: :string,
    retries: :integer,
    artifacts_dir: :string,
    junit: :string,
    fail_fast: :boolean,
    health: :boolean,
    update_screenshots: :boolean
  ]

  @handle "smoke"
  @default_artifacts "_build/gpui_smoke"
  @flow_timeout 600_000

  @impl Mix.Task
  def run(args) do
    {opts, paths} = parse!(args)

    flows =
      case Smoke.flow_files(paths, "smoke") do
        {:ok, files} -> Enum.map(files, &load!/1)
        {:error, message} -> Mix.raise(message)
      end

    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)

    {:ok, sup} =
      Supervisor.start_link([{Phoenix.PubSub, name: GPUI.DevServer.PubSub}, Launcher],
        strategy: :one_for_one
      )

    try do
      target = target!(opts)
      results = run_flows(flows, target, opts)
      if target.launched, do: Launcher.stop(@handle)
      report(results, opts)
    after
      Supervisor.stop(sup)
    end
  end

  defp parse!(args) do
    {opts, paths, invalid} = OptionParser.parse(args, strict: @switches)

    unless invalid == [],
      do: Mix.raise("unknown option(s): #{Enum.map_join(invalid, ", ", &elem(&1, 0))}")

    if Keyword.get(opts, :retries, 0) < 0, do: Mix.raise("--retries must be 0 or more")
    {opts, paths}
  end

  defp load!(file) do
    case Flow.load(file) do
      {:ok, flow} -> Map.put(flow, :file, file)
      {:error, message} -> Mix.raise(message)
    end
  end

  ## The app

  defp target!(opts) do
    cond do
      opts[:endpoint] -> attach!(file: Path.expand(opts[:endpoint]))
      opts[:app] -> attach!(app: opts[:app])
      true -> launch!(opts)
    end
  end

  defp attach!(how) do
    case Client.endpoint(how) do
      {:ok, endpoint} ->
        info("Driving #{endpoint["app"]} (os pid #{endpoint["os_pid"]})")
        %{endpoint: endpoint, launched: false}

      {:error, message} ->
        Mix.raise(message)
    end
  end

  defp launch!(opts) do
    spec = %{
      "command" => opts[:command] || Launcher.default_command(),
      "cwd" => opts[:cwd],
      "env" => Map.new(Keyword.get_values(opts, :env), &env_pair!/1),
      "headless" => opts[:headless] == true,
      "name" => @handle,
      "timeout" => opts[:timeout] || 120_000
    }

    info("Launching #{spec["command"]}#{if opts[:headless], do: " (headless)", else: ""}")

    case Launcher.launch(spec) do
      {:ok, %{status: :running}} ->
        %{endpoint: endpoint!(), launched: true, timeout: spec["timeout"]}

      {:ok, %{status: status}} ->
        Launcher.stop(@handle)
        Mix.raise("the app is still #{status} after #{spec["timeout"]} ms:\n" <> output_tail())

      {:error, message} ->
        Mix.raise("the app didn't start: " <> message)
    end
  end

  defp env_pair!(pair) do
    case String.split(pair, "=", parts: 2) do
      [key, value] when key != "" -> {key, value}
      _ -> Mix.raise("--env takes KEY=VALUE, not #{inspect(pair)}")
    end
  end

  defp endpoint! do
    {:ok, %{endpoint_file: file}} = Launcher.info(@handle)
    {:ok, endpoint} = Client.endpoint(file: file)
    endpoint
  end

  defp output_tail do
    case Launcher.output(@handle, nil, 40) do
      {:ok, %{lines: lines}} -> Enum.join(lines, "\n")
      {:error, _} -> ""
    end
  end

  # A launched app that died during a flow is started again for the next one.
  defp revive(%{launched: true} = target) do
    case Launcher.info(@handle) do
      {:ok, %{status: :running}} ->
        target

      {:ok, %{status: status}} ->
        info("  the app #{status}; its last output:\n" <> indent(output_tail(), "    "))
        info("  restarting it")

        case Launcher.restart(@handle, target.timeout) do
          {:ok, %{status: :running}} -> %{target | endpoint: endpoint!()}
          _failed -> target
        end
    end
  end

  defp revive(target), do: target

  ## Flows

  defp run_flows(flows, target, opts) do
    artifacts = Path.expand(opts[:artifacts_dir] || @default_artifacts)
    ctx = %{opts: opts, artifacts: artifacts, retries: Keyword.get(opts, :retries, 0)}
    info("#{length(flows)} flow(s); traces under #{artifacts}")

    {results, _target} =
      Enum.reduce(flows, {[], target}, fn flow, {results, target} ->
        if opts[:fail_fast] && Enum.any?(results, &(&1.status != :passed)) do
          {[%{name: flow.name, file: flow.file, status: :not_run} | results], target}
        else
          {result, target} = run_flow(flow, target, ctx, 1)
          {[result | results], target}
        end
      end)

    Enum.reverse(results)
  end

  defp run_flow(flow, target, ctx, attempt) do
    trace = Smoke.trace_dir(ctx.artifacts, flow.file, flow.name, attempt)
    Smoke.remove_inside!(ctx.artifacts, trace)

    args = %{
      "name" => flow.name,
      "steps" => Enum.map(flow.steps, &%{"cmd" => &1.cmd, "args" => &1.args}),
      "trace" => trace,
      "health" => Keyword.get(ctx.opts, :health, true),
      "update_screenshots" => ctx.opts[:update_screenshots] == true
    }

    result =
      target.endpoint
      |> Client.request("run_flow", args, @flow_timeout, trace: false)
      |> flow_result(flow, attempt, trace)

    print(result, attempt, ctx.retries)

    cond do
      result.status == :passed ->
        Smoke.remove_inside!(ctx.artifacts, trace)
        {result, target}

      attempt <= ctx.retries ->
        run_flow(flow, revive(target), ctx, attempt + 1)

      true ->
        {result, revive(target)}
    end
  end

  defp flow_result(reply, flow, attempt, trace) do
    {report, error} =
      case reply do
        {:ok, report} -> {report, nil}
        {:error, message} -> {nil, message}
      end

    status = if Smoke.passed?(report), do: :passed, else: :failed

    %{
      name: flow.name,
      file: flow.file,
      status: status,
      attempts: attempt,
      report: report,
      error: error,
      trace: if(status == :failed and File.dir?(trace), do: trace)
    }
  end

  defp print(%{status: :passed, report: report} = result, _attempt, _retries) do
    info("  ✓ #{result.name}  #{report["executed"]} steps, #{report["duration_ms"]} ms")
    Enum.each(Smoke.notes(result), &info("    " <> &1))
  end

  defp print(result, attempt, retries) do
    tries = if retries > 0, do: " (attempt #{attempt}/#{retries + 1})", else: ""
    info("  ✗ #{result.name}#{tries}")
    Enum.each(Smoke.failure_lines(result) ++ Smoke.notes(result), &info("    " <> &1))
    if result.trace, do: info("    trace: #{Path.join(result.trace, "index.html")}")
  end

  ## Report

  defp report(results, opts) do
    if path = opts[:junit] do
      path = Path.expand(path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Smoke.junit(results))
      info("JUnit report: #{path}")
    end

    info("\nSummary")
    Enum.each(Smoke.summary_lines(results), &info("  " <> &1))

    case Smoke.verdict(results) do
      :ok ->
        info("\n" <> passed_line(results))

      {:error, failures} ->
        Mix.raise(
          IO.iodata_to_binary(["gpui.smoke failed:\n  ", Enum.intersperse(failures, "\n  ")])
        )
    end
  end

  # Claims the app held up only when every flow's health was compared.
  defp passed_line(results) do
    unchecked = for %{report: %{"health" => %{"checked" => false}}} = r <- results, do: r.name

    case unchecked do
      [] ->
        "All #{length(results)} flow(s) passed and the app held up."

      names ->
        "All #{length(results)} flow(s) passed; app health not checked for: #{Enum.join(names, ", ")}"
    end
  end

  defp indent(text, prefix),
    do: text |> String.split("\n") |> Enum.map_join("\n", &(prefix <> &1))

  defp info(message), do: Mix.shell().info(message)
end
