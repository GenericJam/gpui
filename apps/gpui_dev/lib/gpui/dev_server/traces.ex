defmodule GPUI.DevServer.Traces do
  @moduledoc false
  # The traces the dashboard shows: those recorded through this server's tools
  # (`trace_start`, `trace_stop`, `run_flow` with `trace`) wherever they were written,
  # and any under `GPUI.Inspector.Trace.root/0`, the default location. A trace is
  # addressed by an id derived from its directory; only known traces are served.

  use Agent

  alias GPUI.Inspector.Trace

  @limit 20

  @spec start_link(term()) :: Agent.on_start()
  def start_link(_opts), do: Agent.start_link(fn -> [] end, name: __MODULE__)

  @doc "Remembers a trace directory written through this server; announces it."
  @spec register(Path.t()) :: :ok
  def register(dir) when is_binary(dir) do
    dir = Path.expand(dir)

    if Process.whereis(__MODULE__) do
      Agent.update(__MODULE__, &Enum.take([dir | List.delete(&1, dir)], 200))
    end

    if Process.whereis(GPUI.DevServer.PubSub),
      do: Phoenix.PubSub.broadcast(GPUI.DevServer.PubSub, "traces", {:traces, :changed})

    :ok
  end

  @doc """
  The most recent traces, newest first: id, dir, name, app, the recording app's os_pid,
  steps, failed, recording.
  """
  @spec list(pos_integer()) :: [map()]
  def list(limit \\ @limit) do
    (registered() ++ under_root())
    |> Enum.uniq()
    |> Enum.flat_map(fn dir ->
      case File.stat(Path.join(dir, "trace.jsonl"), time: :posix) do
        {:ok, %{mtime: mtime}} -> [{dir, mtime}]
        {:error, _} -> []
      end
    end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.take(limit)
    |> Enum.flat_map(fn {dir, _mtime} -> describe(dir) end)
  end

  defp describe(dir) do
    case Trace.read(dir) do
      {:ok, %{trace: header, steps: steps, ended: ended}} ->
        [
          %{
            id: id(dir),
            dir: dir,
            name: header["name"] || Path.basename(dir),
            app: header["app"],
            os_pid: header["os_pid"],
            started_at: header["started_at"],
            steps: length(steps),
            failed: Enum.count(steps, &(&1["ok"] != true)),
            recording: is_nil(ended)
          }
        ]

      {:error, _gone} ->
        []
    end
  end

  @doc "The id a trace directory is served under."
  @spec id(Path.t()) :: String.t()
  def id(dir), do: Base.url_encode64(Path.expand(dir), padding: false)

  @doc "The directory of a known trace with this id."
  @spec lookup(String.t()) :: {:ok, Path.t()} | :error
  def lookup(id) do
    with {:ok, dir} <- Base.url_decode64(id, padding: false),
         true <- known?(dir) do
      {:ok, dir}
    else
      _ -> :error
    end
  end

  defp known?(dir) do
    (dir in registered() or Path.dirname(dir) == Path.expand(Trace.root())) and
      File.regular?(Path.join(dir, "trace.jsonl"))
  end

  defp registered do
    if Process.whereis(__MODULE__), do: Agent.get(__MODULE__, & &1), else: []
  end

  defp under_root do
    root = Path.expand(Trace.root())

    case File.ls(root) do
      {:ok, names} -> Enum.map(names, &Path.join(root, &1))
      {:error, _} -> []
    end
  end
end
