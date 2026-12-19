defmodule Mix.Tasks.Gpui.Monkey do
  @shortdoc "Drives a GPUI app with seeded random input until something breaks"
  @moduledoc """
  Monkey testing: launches the app headless and, until the time is up, picks a random
  element that takes input from its accessibility tree and does something random to it
  (click, double or right click, fill or type random text — unicode, right-to-left,
  emoji, very long and empty included —, keys such as Tab, Escape and Enter, scroll,
  drag, resize the window), checking the app's health after every step. It stops at the
  first problem:

    * an error logged by the app,
    * the app exiting (the crash the launcher saw is printed),
    * a runtime, session or display process that died,
    * a command the app never answered (hung).

  Actions that can't be done (a target that moved or is covered) are skipped, not
  problems.

      mix gpui.monkey                                 # this directory's app, 5 minutes
      mix gpui.monkey examples/notes --duration 30s --seed 42
      mix gpui.monkey --jobs 4 --exclude "Delete" --exclude "/^danger-/"

  Every run writes, under `--out` (default `_build/gpui_monkey/seed-<seed>/`), a trace
  of every step (`trace/index.html`) and `flow.json`: the `--setup` flows' steps, then
  the steps that did something, up to the failing one, replayable with
  `mix gpui.smoke flow.json --headless` or `run_flow`. The run is seeded: the same seed
  picks the same actions against the same screens, so `--seed` reproduces a run. The
  seed and the failing step are printed, with the commands that reproduce it (with the
  run's `--command`, `--env`, `--setup`, `--exclude` and `--window`).
  The trace's `coverage.json` (`GPUI.Inspector.Coverage`) says what the run exercised
  and what it never touched: per view, the `phx-*` events bound and those handled, the
  elements with handlers never acted on and the views never rendered; its summary line
  is printed with the run's.

  ## Options

    * `--duration D` — how long: `90` (seconds), `30s`, `5m`, `1h` (default 5m)
    * `--seed N` — the random seed (default: a new one, printed)
    * `--max-steps N` — stop after N steps
    * `--jobs N` — N instances at once, each with its own seed (derived from `--seed`),
      data directories (as `mix gpui.smoke --jobs`) and output under `job-<n>/`; all stop
      at the first problem any of them finds. As with `mix gpui.smoke --jobs`, the first
      instance is launched alone (it compiles what the others then load) and the rest
      once it is up; every instance starts acting once all are up
    * `--window ID` — act only in this window
    * `--exclude PATTERN` (repeatable) — never act on elements whose id or name contains
      PATTERN (case-insensitive) or matches `/regex/`: destructive buttons, quit, logout.
      A select's options are excluded by value or label: the run never chooses them, and
      types and presses no keys into a select that has one (it chooses its other options
      with `select_option`); a key with no target never goes to an excluded element that
      has keyboard focus
    * `--setup FLOW.json` (repeatable) — replays these flows (`GPUI.Inspector.Flow`) on
      each instance once it is up, in order, before the first random step: `eval` steps
      that put test data in place, a sign-in, a screen to start from. A setup flow that
      fails (a step, or the app's health, as `mix gpui.smoke` checks it) is the run's
      problem, named with its failing step; nothing random is done then
    * `--command CMD` (default `mix run --no-halt`), `--env K=V` (repeatable),
      `--timeout MS` (to start, default 120000), `--step-timeout MS` (a step not answered
      in this long is hung, default 15000)
    * `--screenshots` — screenshots before and after each step in the trace (slower)
    * `--cover` — also run the app's compiled modules under Erlang's `:cover` for the
      coverage report (slower)
    * `--out DIR` — where the trace and flow go

  ## Exit status

  Non-zero when a problem was found or the app couldn't be started.
  """

  use Mix.Task

  alias GPUI.DevServer.{Monkey, Smoke, Targets}
  alias GPUI.DevServer.Monkey.Finding
  alias GPUI.Inspector.{Client, Flow}

  @switches [
    duration: :string,
    seed: :integer,
    max_steps: :integer,
    jobs: :integer,
    window: :integer,
    exclude: :keep,
    setup: :keep,
    command: :string,
    env: :keep,
    timeout: :integer,
    step_timeout: :integer,
    screenshots: :boolean,
    out: :string,
    cover: :boolean
  ]

  @no_effect "no effect: nothing handled"
  @action_wait_ms 1_000
  @step_timeout 15_000
  @setup_timeout 600_000

  @impl Mix.Task
  def run(args) do
    {opts, app_dir} = parse!(args)
    seed = opts[:seed] || :rand.uniform(1_000_000_000)
    out = Path.expand(opts[:out] || "_build/gpui_monkey/seed-#{seed}")
    jobs = Keyword.get(opts, :jobs, 1)
    {:ok, duration} = Monkey.parse_duration(opts[:duration] || "5m")
    clear_artifacts!(out)

    info("Monkey: seed #{seed}, #{format_ms(duration)}#{if jobs > 1, do: ", #{jobs} jobs"}")

    run = %{
      opts: opts,
      app_dir: app_dir,
      seed: seed,
      out: out,
      jobs: jobs,
      duration: duration,
      setups: Enum.map(Keyword.get_values(opts, :setup), &load_setup!/1),
      stop: :atomics.new(1, [])
    }

    sup = Targets.start_launcher()

    results =
      try do
        Monkey.run_jobs(jobs, &launch(run, &1), &job(run, &1))
      after
        Supervisor.stop(sup)
      end

    report(results, run)
  end

  defp parse!(args) do
    {opts, rest, invalid} = OptionParser.parse(args, strict: @switches)

    unless invalid == [],
      do: Mix.raise("unknown option(s): #{Enum.map_join(invalid, ", ", &elem(&1, 0))}")

    app_dir =
      case rest do
        [] -> File.cwd!()
        [dir] -> Path.expand(dir)
        _more -> Mix.raise("mix gpui.monkey takes one app directory")
      end

    unless File.dir?(app_dir), do: Mix.raise("no such directory: #{app_dir}")
    if Keyword.get(opts, :jobs, 1) < 1, do: Mix.raise("--jobs must be 1 or more")

    with duration when is_binary(duration) <- opts[:duration],
         {:error, message} <- Monkey.parse_duration(duration),
         do: Mix.raise(message)

    # Absolute, as the app loads them and the reproduce command names them.
    opts =
      Enum.map(opts, fn
        {:setup, path} -> {:setup, Path.expand(path)}
        other -> other
      end)

    {opts, app_dir}
  end

  defp load_setup!(path) do
    case Flow.load(path) do
      {:ok, flow} -> Map.put(flow, :file, path)
      {:error, message} -> Mix.raise("--setup: #{message}")
    end
  end

  # What an earlier run with this output left (never the directory itself, which may be
  # anything the user named). Listed rather than globbed: `Path.wildcard` reads the `\` in
  # a Windows path as an escape.
  defp clear_artifacts!(out) do
    File.mkdir_p!(out)
    jobs = out |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "job-"))

    for name <- ["trace", "flow.json", "jobs" | jobs],
        path = Path.join(out, name),
        File.exists?(path),
        do: Smoke.remove_inside!(out, path)
  end

  ## One instance

  # Every launch ends before any job takes a step, so one that failed stops the others
  # before they begin.
  defp launch(run, job) do
    seed = Monkey.job_seed(run.seed, job)
    dir = if run.jobs == 1, do: run.out, else: Path.join(run.out, "job-#{job}")
    tag = if run.jobs == 1, do: "", else: "[#{job}] "
    env = Map.new(Keyword.get_values(run.opts, :env), &Targets.env_pair!/1)
    env = if run.jobs == 1, do: env, else: Map.merge(env, Smoke.job_env(run.out, job))

    launch = [
      command: run.opts[:command],
      cwd: run.app_dir,
      env: env,
      headless: true,
      timeout: run.opts[:timeout]
    ]

    base = %{job: job, seed: seed, dir: dir, tag: tag, steps: 0, flow: nil, trace: nil}
    launched = Targets.launch("monkey-#{job}", launch)
    if match?({:error, _message}, launched), do: :atomics.put(run.stop, 1, 1)
    {base, launched}
  end

  defp job(run, {base, launched}) do
    case launched do
      {:ok, target} ->
        try do
          case set_up(run, target) do
            nil ->
              drive(run, target, base)

            finding ->
              :atomics.put(run.stop, 1, 1)
              Map.put(base, :finding, finding)
          end
        after
          Targets.stop(target)
        end

      {:error, message} ->
        Map.put(base, :finding, %Finding{problem: message})
    end
  end

  # The setup flows, in order; the first that fails is the run's problem.
  defp set_up(run, target) do
    Enum.find_value(run.setups, fn flow ->
      args = %{"path" => flow.file, "step_timeout" => step_timeout(run)}

      case Client.request(target.endpoint, "run_flow", args, @setup_timeout, trace: false) do
        {:ok, report} ->
          if not Smoke.passed?(report),
            do: setup_failed(flow, %{status: :failed, report: report})

        {:error, message} ->
          setup_failed(flow, %{status: :failed, error: message})
      end
    end)
  end

  defp setup_failed(flow, result),
    do: %Finding{problem: "setup #{flow.file} failed", details: Smoke.failure_lines(result)}

  defp step_timeout(run), do: run.opts[:step_timeout] || @step_timeout

  defp drive(run, target, result) do
    timeout = step_timeout(run)
    ep = target.endpoint
    File.mkdir_p!(result.dir)

    trace_args = %{
      "path" => Path.join(result.dir, "trace"),
      "name" => "monkey seed #{result.seed}",
      "screenshots" => run.opts[:screenshots] == true,
      "cover" => run.opts[:cover] == true
    }

    {:ok, _} = Client.request(ep, "trace_start", trace_args, timeout)
    {:ok, %{"mark" => mark}} = Client.request(ep, "mark", %{}, timeout, trace: false)
    info("#{result.tag}launched (seed #{result.seed}); tracing into #{trace_args["path"]}")

    # The time starts once the app can be driven.
    loop = %{
      run: run,
      deadline: System.monotonic_time(:millisecond) + run.duration,
      target: target,
      trace_dir: trace_args["path"],
      ep: ep,
      timeout: timeout,
      mark: mark,
      rng: Monkey.seed(result.seed),
      kept: [],
      count: 0,
      tag: result.tag,
      window: run.opts[:window],
      exclude: Keyword.get_values(run.opts, :exclude)
    }

    {loop, finding} = steps(loop)
    trace = finish_trace(loop)
    flow = Path.join(result.dir, "flow.json")

    setup_steps =
      for setup <- run.setups, step <- setup.steps, do: %{"cmd" => step.cmd, "args" => step.args}

    Flow.write!(flow, %{
      "name" => "monkey seed #{result.seed}",
      "steps" => setup_steps ++ Enum.reverse(loop.kept)
    })

    Map.merge(result, %{steps: loop.count, flow: flow, trace: trace, finding: finding})
  end

  defp steps(loop) do
    cond do
      :atomics.get(loop.run.stop, 1) == 1 -> {loop, %Finding{}}
      System.monotonic_time(:millisecond) >= loop.deadline -> {loop, %Finding{}}
      loop.count >= (loop.run.opts[:max_steps] || :infinity) -> {loop, %Finding{}}
      true -> step(loop)
    end
  end

  defp step(loop) do
    look = %{"format" => "tree", "window" => loop.window}

    case Client.request(loop.ep, "aria_snapshot", look, loop.timeout, trace: false) do
      {:ok, %{"nodes" => nodes}} ->
        {action, rng} = Monkey.next(loop.rng, nodes, exclude: loop.exclude, window: loop.window)
        loop = %{loop | rng: rng, count: loop.count + 1}
        # A target that isn't actionable soon is skipped rather than waited for.
        args = Map.put_new(action["args"], "timeout", @action_wait_ms)
        reply = Client.request(loop.ep, action["cmd"], args, loop.timeout)
        checked = check(loop, action["cmd"], reply)
        loop = if keep?(reply, checked), do: %{loop | kept: [action | loop.kept]}, else: loop
        if rem(loop.count, 50) == 0, do: info("#{loop.tag}#{loop.count} steps")

        case Monkey.problem(checked) do
          nil ->
            steps(loop)

          problem ->
            :atomics.put(loop.run.stop, 1, 1)
            failing = %{index: loop.count, step: action, reply: reply}
            {loop, %Finding{problem: problem, failing: failing, details: details(checked)}}
        end

      {:error, message} ->
        checked = check(loop, "aria_snapshot", {:error, message})

        case Monkey.problem(checked) do
          nil ->
            {loop, %Finding{ended: "can't read the window: #{message}"}}

          problem ->
            :atomics.put(loop.run.stop, 1, 1)
            {loop, %Finding{problem: problem, details: details(checked)}}
        end
    end
  end

  # What the app looks like after a step: exited, its health and errors logged since the
  # run began.
  defp check(loop, cmd, reply) do
    if Targets.running?(loop.target) do
      health = Client.request(loop.ep, "health", %{}, loop.timeout, trace: false)
      logs = %{"since" => loop.mark, "level" => "error"}

      errors =
        case Client.request(loop.ep, "logs", logs, loop.timeout, trace: false) do
          {:ok, entries} when is_list(entries) -> entries
          _unreadable -> []
        end

      health = with {:ok, health} <- health, do: health

      # An app that can't be reached may be exiting: give the launcher a moment to see it.
      if match?({:error, _}, health) and exited_within?(loop.target, 3_000),
        do: exited(loop, cmd, reply),
        else: %{cmd: cmd, reply: reply, health: health, errors: errors, exited: nil}
    else
      exited(loop, cmd, reply)
    end
  end

  defp exited_within?(target, ms) do
    cond do
      not Targets.running?(target) -> true
      ms <= 0 -> false
      true -> then(Process.sleep(100), fn :ok -> exited_within?(target, ms - 100) end)
    end
  end

  defp exited(loop, cmd, reply) do
    [how | details] = Targets.exit_report(loop.target.handle)
    %{cmd: cmd, reply: reply, exited: how, details: details, health: nil, errors: []}
  end

  # A step goes into the replay flow when it did something, or is the one that broke it.
  defp keep?({:ok, %{"effect" => %{"verdict" => @no_effect}}}, checked),
    do: Monkey.problem(checked) != nil

  defp keep?({:ok, _done}, _checked), do: true
  defp keep?({:error, _skipped}, checked), do: Monkey.problem(checked) != nil

  defp details(%{details: details}), do: details
  defp details(_checked), do: []

  # The app writes the viewer when the trace stops; for an app that died, the steps it
  # wrote as they finished are made into one here.
  defp finish_trace(loop) do
    stopped =
      Targets.running?(loop.target) and
        match?({:ok, _}, Client.request(loop.ep, "trace_stop", %{}, 120_000))

    unless stopped, do: GPUI.Inspector.Trace.write_report(loop.trace_dir)
    index = Path.join(loop.trace_dir, "index.html")
    if File.exists?(index), do: index
  end

  ## Report

  defp report(results, run) do
    for result <- results do
      ended = result.finding.ended

      info(
        "#{result.tag}#{result.steps} steps (seed #{result.seed})#{if ended, do: "; " <> ended}"
      )

      if result.trace, do: info("#{result.tag}  trace: #{result.trace}")

      if line = GPUI.DevServer.Coverage.line(Path.join([result.dir, "trace", "coverage.json"])),
        do: info("#{result.tag}  #{line}")

      if result.flow, do: info("#{result.tag}  flow:  #{result.flow}")
    end

    case {Enum.find(results, & &1.finding.problem), Enum.sum_by(results, & &1.steps)} do
      {nil, 0} ->
        Mix.raise("gpui.monkey took no action: the time was up before the first step")

      {nil, steps} ->
        info("\nNo problem found in #{steps} steps.")

      {failed, _steps} ->
        Mix.raise(failure(failed, run))
    end
  end

  defp failure(result, run) do
    step =
      case result.finding.failing do
        %{index: index, step: step, reply: reply} ->
          [
            "failing step #{index}: #{step["cmd"]} #{JSON.encode!(step["args"])}",
            "  it answered: #{answer(reply)}"
          ]

        nil ->
          []
      end

    reproduce =
      run.opts
      |> Monkey.reproduce(run.app_dir, run.seed, result.flow)
      |> Enum.with_index(&if(&2 == 0, do: "reproduce: " <> &1, else: "      or: " <> &1))

    [
      "gpui.monkey found a problem (seed #{result.seed}#{job_note(result, run)}): #{result.finding.problem}"
    ]
    |> Kernel.++(step)
    |> Kernel.++(Enum.map(result.finding.details, &("  " <> &1)))
    |> Kernel.++(reproduce)
    |> Enum.join("\n")
  end

  defp job_note(_result, %{jobs: 1}), do: ""
  defp job_note(result, _run), do: ", job #{result.job}"

  defp answer({:ok, %{"effect" => %{"verdict" => verdict}}}), do: verdict
  defp answer({:ok, _result}), do: "ok"
  defp answer({:error, message}), do: message

  defp format_ms(ms) when ms >= 60_000 and rem(ms, 60_000) == 0, do: "#{div(ms, 60_000)}m"
  defp format_ms(ms), do: "#{Float.round(ms / 1_000, 1)}s"

  defp info(message), do: Mix.shell().info(message)
end
