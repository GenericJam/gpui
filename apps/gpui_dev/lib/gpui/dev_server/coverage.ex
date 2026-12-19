defmodule GPUI.DevServer.Coverage do
  @moduledoc false
  # Coverage for `mix gpui.smoke` and `mix gpui.monkey` (`GPUI.Inspector.Coverage`): a
  # collection started on each app instance before the run (and on an instance started
  # again after it died) and stopped after it, the instances' reports merged into one
  # `coverage.json`, and its summary line.
  #
  # An instance that dies takes what it collected with it: its restarted copy collects
  # from its start on.

  alias GPUI.DevServer.Targets
  alias GPUI.Inspector.{Client, Coverage}

  @name "gpui.run"
  @timeout 120_000

  @doc """
  Starts the run's collection on each target (with Erlang's `:cover` when `cover?`),
  removing a report a previous run left at `path`. Returns why it couldn't on some.
  """
  @spec start([map()], boolean(), Path.t()) :: [String.t()]
  def start(targets, cover?, path) do
    File.rm(path)
    for target <- targets, {:error, message} <- [start_on(target, cover?)], do: message
  end

  @doc "Starts the run's collection on one target (one started again, say)."
  @spec start_on(map(), boolean()) :: :ok | {:error, String.t()}
  def start_on(target, cover?) do
    args = %{"start" => @name, "cover" => cover?}

    with {:ok, _started} <-
           Client.request(target.endpoint, "coverage", args, @timeout, trace: false),
         do: :ok
  end

  @doc """
  Stops the run's collection on each target as it runs now (a launched app restarted
  during the run: its new instance) and writes their merged report to `path`.
  `failed` is why the collection couldn't start on some (`start/3`). Returns the line to
  print: the summary, where the report is, and how many instances it covers when some
  couldn't be read (an instance that died, or never collected).
  """
  @spec finish([map()], [String.t()], Path.t()) :: String.t()
  def finish(targets, failed, path) do
    reports = for target <- targets, {:ok, report} <- [stop_on(target)], do: report

    case {Coverage.merge(reports), failed} do
      {nil, [error | _]} ->
        "Coverage: not collected (#{error})"

      {nil, []} ->
        "Coverage: not read (the app instances stopped before the end of the run)"

      {merged, _failed} ->
        Coverage.write!(path, merged)

        partial =
          if length(reports) < length(targets),
            do: " (#{length(reports)} of #{length(targets)} instances)",
            else: ""

        "#{merged["summary_line"]}#{partial}\n  #{path}"
    end
  end

  defp stop_on(target) do
    Client.request(Targets.current(target).endpoint, "coverage", %{"stop" => @name}, @timeout,
      trace: false
    )
  end

  @doc "The summary line of the report at `path` (a trace's `coverage.json`), if there is one."
  @spec line(Path.t()) :: String.t() | nil
  def line(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{"summary_line" => line}} <- JSON.decode(body) do
      line
    else
      _none -> nil
    end
  end
end
