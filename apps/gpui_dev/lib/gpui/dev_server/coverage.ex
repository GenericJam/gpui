defmodule GPUI.DevServer.Coverage do
  @moduledoc false
  # Coverage for `mix gpui.smoke` and `mix gpui.monkey` (`GPUI.Inspector.Coverage`): a
  # collection started on each app instance before the run and stopped after it, the
  # instances' reports merged into one `coverage.json`, and its summary line.

  alias GPUI.Inspector.{Client, Coverage}

  @name "gpui.run"
  @timeout 120_000

  @doc """
  Starts the run's collection on each target (with Erlang's `:cover` when `cover?`).
  Returns the targets it started on, and why it couldn't on the others.
  """
  @spec start([map()], boolean()) :: {[map()], [String.t()]}
  def start(targets, cover?) do
    args = %{"start" => @name, "cover" => cover?}

    Enum.reduce(targets, {[], []}, fn target, {started, failed} ->
      case Client.request(target.endpoint, "coverage", args, @timeout, trace: false) do
        {:ok, _started} -> {[target | started], failed}
        {:error, message} -> {started, [message | failed]}
      end
    end)
    |> then(fn {started, failed} -> {Enum.reverse(started), Enum.reverse(failed)} end)
  end

  @doc """
  Stops the run's collection on each target and writes their merged report to `path`.
  Returns the line to print: the summary, where the report is, and how many instances it
  covers when some couldn't be read (an instance that died or was restarted).
  """
  @spec finish([map()], non_neg_integer(), Path.t()) :: String.t() | nil
  def finish([], _launched, _path), do: nil

  def finish(targets, launched, path) do
    reports =
      for target <- targets,
          {:ok, report} <-
            [
              Client.request(target.endpoint, "coverage", %{"stop" => @name}, @timeout,
                trace: false
              )
            ],
          do: report

    case Coverage.merge(reports) do
      nil ->
        "Coverage: not read (the app instances stopped before the end of the run)"

      merged ->
        Coverage.write!(path, merged)

        partial =
          if length(reports) < launched,
            do: " (#{length(reports)} of #{launched} instances)",
            else: ""

        "#{merged["summary_line"]}#{partial}\n  #{path}"
    end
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
