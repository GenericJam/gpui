defmodule GPUI.DevServer.Smoke do
  @moduledoc false
  # The decisions and reports behind `mix gpui.smoke`, free of I/O: which flow files to
  # run, what passed, the summary table and the JUnit report.
  #
  # A result is one flow: `name`, `file`, `status` (:passed, :failed or :not_run),
  # `attempts`, `report` (the app's `run_flow` reply, string keys) or `error` (the app
  # couldn't be asked), and `trace` (the kept trace directory, if any).

  @type result :: %{
          required(:name) => String.t(),
          required(:file) => Path.t(),
          required(:status) => :passed | :failed | :not_run,
          optional(:attempts) => non_neg_integer(),
          optional(:report) => map() | nil,
          optional(:error) => String.t() | nil,
          optional(:trace) => Path.t() | nil,
          optional(:job) => pos_integer() | nil
        }

  @doc "How to record a flow, for the message when there are none."
  @spec recording_recipe(Path.t()) :: String.t()
  def recording_recipe(dir) do
    """
    Record one by driving the app with a trace on (mix gpui.server's MCP tools, or):

        GPUI_INSPECT=1 mix run --no-halt &
        mix gpui.inspect trace_start /tmp/trace
        mix gpui.inspect fill display-name "Grace Hopper"
        mix gpui.inspect click save
        mix gpui.inspect expect '{"text": "Saved"}' visible
        mix gpui.inspect trace_stop
        cp /tmp/trace/flow.json #{dir}/save_profile.json

    A flow is {"name": ..., "steps": [{"cmd": ..., "args": {...}}]} with the inspector
    endpoint's commands (GPUI.Inspector.Flow).
    """
  end

  @doc """
  The flow files to run: each path given (a `.json` file, or a directory's `*.json`), else
  `default_dir`'s. Sorted within a directory.
  """
  @spec flow_files([Path.t()], Path.t()) :: {:ok, [Path.t()]} | {:error, String.t()}
  def flow_files([], default_dir) do
    case json_files(default_dir) do
      [] ->
        {:error,
         "No smoke flows (*.json) in #{default_dir}/.\n\n" <> recording_recipe(default_dir)}

      files ->
        {:ok, files}
    end
  end

  def flow_files(paths, _default_dir) do
    paths
    |> Enum.reduce_while({:ok, []}, fn path, {:ok, acc} ->
      case files_at(path) do
        {:ok, files} -> {:cont, {:ok, Enum.reverse(files, acc)}}
        error -> {:halt, error}
      end
    end)
    |> case do
      # A file named as well as found in a directory given runs once.
      {:ok, reversed} -> {:ok, reversed |> Enum.reverse() |> Enum.uniq_by(&Path.expand/1)}
      error -> error
    end
  end

  defp files_at(path) do
    cond do
      File.regular?(path) -> {:ok, [path]}
      not File.dir?(path) -> {:error, "no such flow file or directory: #{path}"}
      (files = json_files(path)) != [] -> {:ok, files}
      true -> {:error, "no flows (*.json) in #{path}"}
    end
  end

  # Listed rather than globbed: `Path.wildcard` reads the `\` in a Windows path as an escape.
  defp json_files(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&(Path.extname(&1) == ".json" and not String.starts_with?(&1, ".")))
        |> Enum.map(&Path.join(dir, &1))
        |> Enum.sort()

      {:error, _missing} ->
        []
    end
  end

  @doc """
  A file-system-safe name for a flow's artifacts: lowercase letters, digits, `_` and `-`
  only, so never `.`, `..` or a path.
  """
  @spec slug(String.t()) :: String.t()
  def slug(name) do
    case name
         |> String.downcase()
         |> String.replace(~r/[^a-z0-9_-]+/, "-")
         |> String.trim("-") do
      "" -> "flow"
      slug -> slug
    end
  end

  @doc """
  The directory one attempt of a flow is traced into, inside `root`: the flow's name and
  a short hash of its file, so flows whose names read alike never share one.
  """
  @spec trace_dir(Path.t(), Path.t(), String.t(), pos_integer()) :: Path.t()
  def trace_dir(root, flow_file, name, attempt) do
    hash = :crypto.hash(:sha256, Path.expand(flow_file)) |> Base.encode16(case: :lower)
    suffix = if attempt == 1, do: "", else: "-attempt-#{attempt}"
    Path.join(Path.expand(root), "#{slug(name)}-#{binary_part(hash, 0, 8)}#{suffix}")
  end

  @doc """
  The environment parallel job `job` runs its app with, so instances share no data: its
  own `GPUI_SMOKE_DATA_DIR`, XDG data/config/cache/state directories and `TMPDIR` under
  `root/jobs/<job>/`, and `GPUI_SMOKE_JOB`. The directories are created.
  """
  @spec job_env(Path.t(), pos_integer()) :: %{String.t() => String.t()}
  def job_env(root, job) do
    dir = Path.join([Path.expand(root), "jobs", to_string(job)])

    dirs =
      for {name, sub} <- [
            {"GPUI_SMOKE_DATA_DIR", "data"},
            {"XDG_DATA_HOME", "data"},
            {"XDG_CONFIG_HOME", "config"},
            {"XDG_CACHE_HOME", "cache"},
            {"XDG_STATE_HOME", "state"},
            {"TMPDIR", "tmp"}
          ],
          into: %{},
          do: {name, Path.join(dir, sub)}

    Enum.each(Map.values(dirs), &File.mkdir_p!/1)
    Map.put(dirs, "GPUI_SMOKE_JOB", to_string(job))
  end

  @doc """
  Runs `items` on `workers`, each worker one item at a time from a shared queue (the next
  free worker takes the next item), and returns the results in the items' order.
  `run.(item, worker)` returns `{result, worker}`: the worker the next item gets (an app
  restarted, say). Options:

    * `:failed?` — whether a result failed (default never);
    * `:fail_fast` — after a failure no item starts; those left get `:not_run.(item)`;
    * `:crashed` — `fn item, message -> result end` for an item whose run raised;
    * `:on_message` — called, in the calling process, with each `message` a run sends
      with `say/1` (output stays with the caller, in order).
  """
  @spec parallel([item], [worker], (item, worker -> {result, worker}), keyword()) :: [result]
        when item: term(), worker: term(), result: term()
  def parallel(items, workers, run, opts \\ []) do
    failed? = Keyword.get(opts, :failed?, fn _result -> false end)
    crashed = Keyword.get(opts, :crashed, fn _item, message -> {:crashed, message} end)
    coordinator = self()
    ref = make_ref()

    pids =
      for worker <- workers do
        spawn_link(fn -> work(coordinator, ref, worker, run, crashed) end)
      end

    queue = items |> Enum.with_index() |> :queue.from_list()

    state = %{
      queue: queue,
      results: %{},
      halted: false,
      busy: length(pids),
      on_message: Keyword.get(opts, :on_message, fn _message -> :ok end)
    }

    state = coordinate(ref, state, failed?, opts[:fail_fast] == true)
    not_run = Keyword.get(opts, :not_run, fn _item -> :not_run end)

    results =
      Enum.reduce(:queue.to_list(state.queue), state.results, fn {item, index}, results ->
        Map.put(results, index, not_run.(item))
      end)

    for index <- 0..(length(items) - 1)//1, do: results[index]
  end

  defp coordinate(_ref, %{busy: 0} = state, _failed?, _fail_fast), do: state

  defp coordinate(ref, state, failed?, fail_fast) do
    receive do
      {^ref, :next, pid} ->
        case state.halted || :queue.out(state.queue) do
          {{:value, {item, index}}, queue} ->
            send(pid, {ref, :item, item, index})
            coordinate(ref, %{state | queue: queue}, failed?, fail_fast)

          _empty_or_halted ->
            send(pid, {ref, :done})
            coordinate(ref, %{state | busy: state.busy - 1}, failed?, fail_fast)
        end

      {^ref, :result, index, result} ->
        halted = state.halted or (fail_fast and failed?.(result))
        state = %{state | results: Map.put(state.results, index, result), halted: halted}
        coordinate(ref, state, failed?, fail_fast)

      {:smoke_say, ^ref, message} ->
        state.on_message.(message)
        coordinate(ref, state, failed?, fail_fast)
    end
  end

  @doc "From a run inside `parallel/4`: hands `message` to its `:on_message`."
  @spec say(term()) :: :ok
  def say(message) do
    {coordinator, ref} = Process.get(:smoke_coordinator)
    send(coordinator, {:smoke_say, ref, message})
    :ok
  end

  defp work(coordinator, ref, worker, run, crashed) do
    Process.put(:smoke_coordinator, {coordinator, ref})
    send(coordinator, {ref, :next, self()})

    receive do
      {^ref, :item, item, index} ->
        {result, worker} =
          try do
            run.(item, worker)
          catch
            # Whatever a run raised is that item's result; the job goes on.
            kind, reason ->
              {crashed.(item, failure_message(kind, reason, __STACKTRACE__)), worker}
          end

        send(coordinator, {ref, :result, index, result})
        work(coordinator, ref, worker, run, crashed)

      {^ref, :done} ->
        :ok
    end
  end

  defp failure_message(:error, reason, stacktrace),
    do: Exception.message(Exception.normalize(:error, reason, stacktrace))

  defp failure_message(kind, reason, stacktrace),
    do: Exception.format_banner(kind, reason, stacktrace)

  @doc "Deletes `dir` when it lies strictly inside `root`; refuses anything else."
  @spec remove_inside!(Path.t(), Path.t()) :: :ok
  def remove_inside!(root, dir) do
    root = Path.expand(root)
    dir = Path.expand(dir)

    case Path.relative_to(dir, root) do
      relative when relative in [".", dir] ->
        raise ArgumentError, "refusing to delete #{dir}: not inside #{root}"

      _inside ->
        File.rm_rf!(dir)
        :ok
    end
  end

  @doc "Whether the app's `run_flow` reply is a pass."
  @spec passed?(map() | nil) :: boolean()
  def passed?(%{"passed" => true}), do: true
  def passed?(_report), do: false

  @doc "Why one flow failed, as lines, or `[]`."
  @spec failure_lines(result()) :: [String.t()]
  def failure_lines(%{status: :passed}), do: []
  def failure_lines(%{status: :not_run}), do: ["not run (--fail-fast)"]

  def failure_lines(%{error: error}) when is_binary(error),
    do: ["the app couldn't run it: #{error}"]

  def failure_lines(%{report: report}) do
    step =
      case report["failed"] do
        %{"index" => index, "cmd" => cmd, "error" => error} ->
          [
            "step #{index} (#{cmd} #{JSON.encode!(report["failed"]["args"] || %{})}) failed: #{error}"
          ]

        _none ->
          []
      end

    health =
      for %{"level" => "failure", "message" => message} <-
            get_in(report, ["health", "findings"]) || [],
          do: "health: #{message}"

    case step ++ health do
      [] -> ["failed"]
      lines -> lines
    end
  end

  @doc "Health findings that don't fail the run, as lines."
  @spec notes(result()) :: [String.t()]
  def notes(%{report: %{"health" => %{"findings" => findings}}}),
    do:
      for(
        %{"level" => level, "message" => message} <- findings,
        level != "failure",
        do: "#{level}: #{message}"
      )

  def notes(_result), do: []

  @doc """
  How reports name a flow: its name, with its file (relative to here) when another flow
  of the run (`shared_names/1`) has that name too, so they are told apart.
  """
  @spec label(%{name: String.t(), file: Path.t()}, MapSet.t()) :: String.t()
  def label(%{name: name, file: file}, shared) do
    if MapSet.member?(shared, name),
      do: "#{name} (#{Path.relative_to_cwd(file)})",
      else: name
  end

  @doc "The names more than one of `flows` (flows or results) have."
  @spec shared_names([%{name: String.t()}]) :: MapSet.t()
  def shared_names(flows) do
    flows
    |> Enum.frequencies_by(& &1.name)
    |> Enum.filter(fn {_name, n} -> n > 1 end)
    |> MapSet.new(&elem(&1, 0))
  end

  @doc "`:ok`, or the failure lines of every flow that didn't pass."
  @spec verdict([result()]) :: :ok | {:error, [String.t()]}
  def verdict([]), do: {:error, ["no flow was run"]}

  def verdict(results) do
    shared = shared_names(results)

    case for(
           result <- results,
           result.status != :passed,
           line <- failure_lines(result),
           do: "#{label(result, shared)}: #{line}"
         ) do
      [] -> :ok
      failures -> {:error, failures}
    end
  end

  @doc "The summary table: one row per flow (with the job that ran it, run in parallel)."
  @spec summary_lines([result()]) :: [String.t()]
  def summary_lines(results) do
    jobs? = Enum.any?(results, &is_integer(&1[:job]))
    shared = shared_names(results)

    rows =
      for result <- results do
        report = result[:report] || %{}
        job = if jobs?, do: [if(result[:job], do: to_string(result.job), else: "-")], else: []

        job ++
          [
            label(result, shared),
            to_string(result.status),
            steps_cell(result.status, report),
            to_string(result[:attempts] || 0),
            health_cell(result.status, report),
            if(is_integer(report["duration_ms"]), do: "#{report["duration_ms"]} ms", else: "-"),
            result[:trace] || ""
          ]
      end

    header = ["flow", "status", "steps", "attempts", "health", "time", "trace"]
    table = [if(jobs?, do: ["job" | header], else: header) | rows]

    widths =
      Enum.zip_with(table, fn column -> column |> Enum.map(&String.length/1) |> Enum.max() end)

    Enum.map(table, fn row ->
      row
      |> Enum.zip(widths)
      |> Enum.map_join("  ", fn {cell, width} -> String.pad_trailing(cell, width) end)
      |> String.trim_trailing()
    end)
  end

  defp steps_cell(:not_run, _report), do: "-"

  defp steps_cell(_status, %{"executed" => executed, "steps" => steps}),
    do: "#{executed}/#{steps}"

  defp steps_cell(_status, _report), do: "-"

  defp health_cell(:not_run, _report), do: "-"

  defp health_cell(_status, %{"health" => %{"checked" => checked, "findings" => findings}}) do
    failures = Enum.count(findings, &(&1["level"] == "failure"))
    warnings = Enum.count(findings, &(&1["level"] == "warning"))

    cond do
      not checked -> "not checked"
      failures + warnings == 0 -> "ok"
      true -> "#{failures} failure(s), #{warnings} warning(s)"
    end
  end

  defp health_cell(_status, _report), do: "-"

  @doc "A JUnit XML report: one test suite, one test case per flow."
  @spec junit([result()]) :: String.t()
  def junit(results) do
    failures = Enum.count(results, &(&1.status == :failed))
    skipped = Enum.count(results, &(&1.status == :not_run))
    total_s = Enum.reduce(results, 0.0, &(seconds(&1) + &2))

    counts =
      ~s(tests="#{length(results)}" failures="#{failures}" errors="0" skipped="#{skipped}" time="#{format_s(total_s)}")

    cases =
      for result <- results do
        attrs =
          ~s(name="#{xml(result.name)}" classname="gpui.smoke.#{xml(Path.basename(result.file, ".json"))}" time="#{format_s(seconds(result))}")

        case result.status do
          :passed ->
            "    <testcase #{attrs}/>\n"

          :not_run ->
            "    <testcase #{attrs}>\n      <skipped message=\"not run (--fail-fast)\"/>\n    </testcase>\n"

          :failed ->
            lines = failure_lines(result)
            detail = Enum.join(lines ++ trace_line(result) ++ notes(result), "\n")

            "    <testcase #{attrs}>\n      <failure message=\"#{xml(hd(lines))}\" type=\"flow\">#{xml(detail)}</failure>\n    </testcase>\n"
        end
      end

    [
      ~s(<?xml version="1.0" encoding="UTF-8"?>\n),
      ~s(<testsuites name="gpui.smoke" #{counts}>\n),
      ~s(  <testsuite name="gpui.smoke" #{counts}>\n),
      cases,
      "  </testsuite>\n</testsuites>\n"
    ]
    |> IO.iodata_to_binary()
  end

  defp trace_line(%{trace: trace}) when is_binary(trace), do: ["trace: #{trace}"]
  defp trace_line(_result), do: []

  defp seconds(%{report: %{"duration_ms" => ms}}) when is_integer(ms), do: ms / 1_000
  defp seconds(_result), do: 0.0

  defp format_s(seconds), do: :erlang.float_to_binary(seconds / 1, decimals: 3)

  defp xml(text) do
    text
    |> to_string()
    |> String.replace(~r/[\x00-\x08\x0B\x0C\x0E-\x1F]/, "")
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end
end
