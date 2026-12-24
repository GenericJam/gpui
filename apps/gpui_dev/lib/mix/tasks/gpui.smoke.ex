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
      mix gpui.smoke --jobs 4                         # four headless instances at once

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
    * `--step-timeout MS` — how long one step may take (default 60000; a step whose own
      `timeout` is longer gets that plus 5000). A step still running then is stopped
      and fails its flow, named as any failing step is
    * `--endpoint FILE` / `--app NAME` — drive an app that is already running (started
      with `GPUI_INSPECT=1`) instead of launching one; it is left running
    * `--jobs N` — run the flows on N headless instances of the app at once, each with
      its own data: `GPUI_SMOKE_DATA_DIR`, XDG data/config/cache/state directories and
      `TMPDIR` under `ARTIFACTS/jobs/<n>/`, and `GPUI_SMOKE_JOB` (point the app's files
      there through these). Each line names the job that ran the flow; the summary covers
      them all and the run fails when any flow failed
    * `--retries N` — run a failed flow up to N more times (default 0)
    * `--artifacts-dir DIR` — where each flow is traced (default `_build/gpui_smoke`):
      `DIR/<flow>-<hash of its file>/index.html` with screenshots of every step. Traces
      of passing runs are removed; failures keep theirs
    * `--update-screenshots` — screenshot expectations (`expect` with `screenshot`,
      `GPUI.Inspector.Screenshot`) write the capture as their baseline where it doesn't
      match or is missing, and pass; commit the baselines that changed
    * `--cover` — also run the app's compiled modules under Erlang's `:cover` for the
      coverage report (slower)
    * `--junit PATH` — a JUnit XML report
    * `--fail-fast` — stop at the first flow that fails
    * `--secret FIELD` / `--secret FIELD=VALUE` (repeatable) — supply a value for a
      masked input placeholder step in a flow (`secrets: %{field => value}`). `FIELD`
      reads `GPUI_SECRET_<FIELD>` from the environment (preferred); `FIELD=VALUE` passes
      the value on the command line, where it is visible in the process list
    * `--no-health` — skip the health check

  Paths given are flow files or directories of them (`*.json`); without any,
  `smoke/*.json`.

  ## Coverage

  What the flows exercised is collected on each app instance for the whole run
  (`GPUI.Inspector.Coverage`) and written to `ARTIFACTS/coverage.json`: per view, the
  `phx-*` events its rendered templates bound and those handled, the elements with
  handlers never acted on and the app's views never rendered (`--cover` adds the lines
  that ran). Its summary line is printed after the flows. An instance that dies loses
  what it collected; the instance started in its place collects from then on. A run
  that collects nothing leaves no `coverage.json` (a previous run's is removed).

  ## Exit status

  Non-zero when a flow failed, wasn't run, or the app couldn't be started or reached.
  """

  use Mix.Task

  alias GPUI.DevServer.{Smoke, Targets}
  alias GPUI.Inspector.{Client, Flow}

  @switches [
    command: :string,
    cwd: :string,
    env: :keep,
    headless: :boolean,
    timeout: :integer,
    step_timeout: :integer,
    endpoint: :string,
    app: :string,
    jobs: :integer,
    retries: :integer,
    artifacts_dir: :string,
    junit: :string,
    fail_fast: :boolean,
    health: :boolean,
    update_screenshots: :boolean,
    cover: :boolean,
    secret: :keep
  ]

  @handle "smoke"
  @default_artifacts "_build/gpui_smoke"
  @flow_timeout 600_000
  @step_timeout 60_000

  @impl Mix.Task
  def run(args) do
    {opts, paths} = parse!(args)

    flows =
      case Smoke.flow_files(paths, "smoke") do
        {:ok, files} -> Enum.map(files, &load!/1)
        {:error, message} -> Mix.raise(message)
      end

    sup = Targets.start_launcher()
    artifacts = Path.expand(opts[:artifacts_dir] || @default_artifacts)

    try do
      targets = targets!(opts, artifacts)
      coverage = Path.join(artifacts, "coverage.json")
      failed = GPUI.DevServer.Coverage.start(targets, opts[:cover] == true, coverage)

      results =
        try do
          run_flows(flows, targets, opts, artifacts)
        after
          info(GPUI.DevServer.Coverage.finish(targets, failed, coverage))
          Enum.each(targets, &Targets.stop/1)
        end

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
    if Keyword.get(opts, :step_timeout, 1) < 1, do: Mix.raise("--step-timeout must be 1 or more")
    if Keyword.get(opts, :jobs, 1) < 1, do: Mix.raise("--jobs must be 1 or more")

    if Keyword.get(opts, :jobs, 1) > 1 and (opts[:endpoint] || opts[:app]),
      do: Mix.raise("--jobs launches its own instances; it can't drive --endpoint or --app")

    secrets =
      try do
        Map.new(Keyword.get_values(opts, :secret), &Flow.parse_secret_option!/1)
      rescue
        error in ArgumentError -> Mix.raise(Exception.message(error))
      end

    {Keyword.put(opts, :parsed_secrets, secrets), paths}
  end

  defp load!(file) do
    case Flow.load(file) do
      {:ok, flow} -> Map.put(flow, :file, file)
      {:error, message} -> Mix.raise(message)
    end
  end

  ## The apps

  defp targets!(opts, artifacts) do
    cond do
      opts[:endpoint] -> [attach!(file: Path.expand(opts[:endpoint]))]
      opts[:app] -> [attach!(app: opts[:app])]
      Keyword.get(opts, :jobs, 1) == 1 -> [launch!(@handle, opts, %{})]
      true -> launch_jobs!(opts, artifacts)
    end
  end

  defp attach!(how) do
    case Targets.attach(how) do
      {:ok, target} ->
        info("Driving #{target.endpoint["app"]} (os pid #{target.endpoint["os_pid"]})")
        target

      {:error, message} ->
        Mix.raise(message)
    end
  end

  defp launch_opts(opts, env) do
    [
      command: opts[:command],
      cwd: opts[:cwd],
      env: Map.merge(Map.new(Keyword.get_values(opts, :env), &Targets.env_pair!/1), env),
      headless: opts[:headless] == true or map_size(env) > 0,
      timeout: opts[:timeout]
    ]
  end

  defp launch!(handle, opts, env) do
    launch = launch_opts(opts, env)
    command = opts[:command] || GPUI.DevServer.Launcher.default_command()
    info("Launching #{command}#{if launch[:headless], do: " (headless)", else: ""}")

    case Targets.launch(handle, launch) do
      {:ok, target} -> target
      {:error, message} -> Mix.raise(message)
    end
  end

  # The first instance alone (it compiles what the others then load), the rest at once.
  defp launch_jobs!(opts, artifacts) do
    jobs = Keyword.fetch!(opts, :jobs)
    info("Launching #{jobs} headless instances")
    first = launch_job(opts, artifacts, 1)

    rest =
      2..jobs//1
      |> Task.async_stream(&launch_job(opts, artifacts, &1), timeout: :infinity, ordered: true)
      |> Enum.map(fn {:ok, launched} -> launched end)

    case Enum.split_with([first | rest], &match?({:ok, _}, &1)) do
      {launched, []} ->
        Enum.map(launched, fn {:ok, target} -> target end)

      {launched, [{:error, message} | _]} ->
        Enum.each(launched, fn {:ok, target} -> Targets.stop(target) end)
        Mix.raise(message)
    end
  end

  defp launch_job(opts, artifacts, job) do
    case Targets.launch("#{@handle}-#{job}", launch_opts(opts, Smoke.job_env(artifacts, job))) do
      {:ok, target} -> {:ok, Map.put(target, :job, job)}
      {:error, message} -> {:error, "job #{job}: #{message}"}
    end
  end

  # A launched app that died during a flow is started again for the next one, collecting
  # the run's coverage again. One that didn't answer may be exiting: the launcher is
  # given a moment to see it.
  defp revive(%{launched: true} = target, result, ctx) do
    if Targets.exited_within?(target, if(result.report, do: 0, else: 3_000)),
      do: restart(target, ctx),
      else: target
  end

  defp revive(target, _result, _ctx), do: target

  defp restart(target, ctx) do
    tag = job_tag(target)
    lines = ["#{tag}the app stopped:" | Targets.exit_report(target.handle)]
    emit(Enum.join(lines ++ ["#{tag}restarting it"], "\n  "))

    case Targets.restart(target) do
      {:ok, restarted} ->
        with {:error, message} <- GPUI.DevServer.Coverage.start_on(restarted, ctx.cover),
             do: emit("#{tag}coverage not collected after restarting: #{message}")

        restarted

      {:error, _failed} ->
        target
    end
  end

  ## Flows

  defp run_flows(flows, [target], opts, artifacts) do
    ctx = context(flows, opts, artifacts)
    info("#{length(flows)} flow(s); traces under #{artifacts}")

    {results, _target} =
      Enum.reduce(flows, {[], target}, fn flow, {results, target} ->
        if opts[:fail_fast] && Enum.any?(results, &(&1.status != :passed)) do
          {[not_run(flow) | results], target}
        else
          {result, target} = run_flow(flow, target, ctx, 1)
          {[result | results], target}
        end
      end)

    Enum.reverse(results)
  end

  defp run_flows(flows, targets, opts, artifacts) do
    ctx = context(flows, opts, artifacts)
    info("#{length(flows)} flow(s) on #{length(targets)} jobs; traces under #{artifacts}")

    Smoke.parallel(flows, targets, &run_flow(&1, &2, ctx, 1),
      fail_fast: opts[:fail_fast] == true,
      failed?: &(&1.status != :passed),
      not_run: &not_run/1,
      on_message: &info/1,
      crashed: fn flow, message ->
        %{name: flow.name, file: flow.file, status: :failed, attempts: 1, error: message}
      end
    )
  end

  defp context(flows, opts, artifacts) do
    %{
      opts: opts,
      artifacts: artifacts,
      retries: Keyword.get(opts, :retries, 0),
      shared: Smoke.shared_names(flows),
      cover: opts[:cover] == true
    }
  end

  defp not_run(flow), do: %{name: flow.name, file: flow.file, status: :not_run}

  defp run_flow(flow, target, ctx, attempt) do
    trace = Smoke.trace_dir(ctx.artifacts, flow.file, flow.name, attempt)
    Smoke.remove_inside!(ctx.artifacts, trace)

    args = %{
      "name" => flow.name,
      "steps" => Enum.map(flow.steps, &%{"cmd" => &1.cmd, "args" => &1.args}),
      "trace" => trace,
      "health" => Keyword.get(ctx.opts, :health, true),
      "update_screenshots" => ctx.opts[:update_screenshots] == true,
      "step_timeout" => Keyword.get(ctx.opts, :step_timeout, @step_timeout),
      "secrets" => Keyword.get(ctx.opts, :parsed_secrets, %{})
    }

    result =
      target.endpoint
      |> Client.request("run_flow", args, @flow_timeout, trace: false)
      |> flow_result(flow, attempt, trace)
      |> Map.put(:job, target[:job])

    print(result, attempt, ctx)

    cond do
      result.status == :passed ->
        Smoke.remove_inside!(ctx.artifacts, trace)
        {result, target}

      attempt <= ctx.retries ->
        run_flow(flow, revive(target, result, ctx), ctx, attempt + 1)

      true ->
        {result, revive(target, result, ctx)}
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

  # One message per flow, so parallel jobs' lines never interleave within one.
  defp print(%{status: :passed, report: report} = result, _attempt, ctx) do
    lines = [
      "  ✓ #{job_tag(result)}#{Smoke.label(result, ctx.shared)}  #{report["executed"]} steps, " <>
        "#{report["duration_ms"]} ms"
    ]

    emit(Enum.join(lines ++ Enum.map(Smoke.notes(result), &("    " <> &1)), "\n"))
  end

  defp print(result, attempt, ctx) do
    tries = if ctx.retries > 0, do: " (attempt #{attempt}/#{ctx.retries + 1})", else: ""
    details = Smoke.failure_lines(result) ++ Smoke.notes(result)
    trace = if result.trace, do: ["trace: #{Path.join(result.trace, "index.html")}"], else: []

    lines = [
      "  ✗ #{job_tag(result)}#{Smoke.label(result, ctx.shared)}#{tries}"
      | Enum.map(details ++ trace, &("    " <> &1))
    ]

    emit(Enum.join(lines, "\n"))
  end

  defp job_tag(%{job: job}) when is_integer(job), do: "[#{job}] "
  defp job_tag(_single), do: ""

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
    shared = Smoke.shared_names(results)

    unchecked =
      for %{report: %{"health" => %{"checked" => false}}} = r <- results,
          do: Smoke.label(r, shared)

    case unchecked do
      [] ->
        "All #{length(results)} flow(s) passed and the app held up."

      names ->
        "All #{length(results)} flow(s) passed; app health not checked for: #{Enum.join(names, ", ")}"
    end
  end

  defp info(message), do: Mix.shell().info(message)

  # From a parallel job, through the run's own process, so lines reach its shell whole.
  defp emit(message) do
    if Process.get(:smoke_coordinator), do: Smoke.say(message), else: info(message)
  end
end
