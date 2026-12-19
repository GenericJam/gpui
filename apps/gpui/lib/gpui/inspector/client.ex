defmodule GPUI.Inspector.Client do
  @moduledoc """
  The client side of `GPUI.Inspector.Server`: finds running inspectable applications by
  their endpoint files and sends them commands. `mix gpui.inspect` and development tools
  that drive an application from outside it use this.

      {:ok, endpoint} = GPUI.Inspector.Client.endpoint(app: "MyApp")
      {:ok, found} = GPUI.Inspector.Client.request(endpoint, "find", %{"query" => "Save"})

  An endpoint is the decoded endpoint file (string keys `port`, `token`, `app`, `os_pid`,
  `cwd`, `started_at`) plus the `file` it was read from.
  """

  alias GPUI.Inspector.Server

  @type endpoint :: %{optional(String.t()) => term()}

  @doc """
  Endpoints of running applications that still answer, from `GPUI.Inspector.Server.directory/0`
  and `GPUI_INSPECT_FILE` when set. Files left by applications that died are removed.
  """
  @spec endpoints() :: [endpoint()]
  def endpoints do
    dir = Server.directory()

    listed =
      case File.ls(dir) do
        {:ok, names} ->
          for name <- names, String.ends_with?(name, ".json"), do: Path.join(dir, name)

        {:error, _} ->
          []
      end

    env =
      case System.get_env("GPUI_INSPECT_FILE") do
        path when path not in [nil, ""] -> [path]
        _ -> []
      end

    paths = Enum.uniq(env ++ listed)

    # Checked together: Windows takes about 2 s to report a refused connection.
    paths
    |> Task.async_stream(
      fn path ->
        with {:ok, endpoint} <- read(path), true <- alive?(endpoint, path), do: endpoint
      end,
      max_concurrency: max(length(paths), 1),
      timeout: :infinity
    )
    |> Enum.flat_map(fn
      {:ok, %{} = endpoint} -> [endpoint]
      _dead_or_unreadable -> []
    end)
  end

  @doc """
  The endpoint to talk to. Options: `:file` (an endpoint file to read), `:app` (part of
  the application module's name), `:pid` (its OS pid). The most recently started match
  wins.
  """
  @spec endpoint(keyword()) :: {:ok, endpoint()} | {:error, String.t()}
  def endpoint(opts \\ []) do
    if file = opts[:file] do
      case read(file) do
        {:ok, endpoint} -> {:ok, endpoint}
        {:error, reason} -> {:error, "can't read endpoint file #{file}: #{reason}"}
      end
    else
      app = opts[:app]
      pid = opts[:pid] && to_string(opts[:pid])

      endpoints()
      |> Enum.filter(&matches?(&1, app, pid))
      |> case do
        [] ->
          {:error,
           "no running GPUI app to inspect#{filter_note(app, pid)}: start it with GPUI_INSPECT=1"}

        found ->
          {:ok, Enum.max_by(found, & &1["started_at"])}
      end
    end
  end

  defp matches?(endpoint, app, pid) do
    (is_nil(app) or String.contains?(endpoint["app"] || "", app)) and
      (is_nil(pid) or to_string(endpoint["os_pid"]) == pid)
  end

  defp filter_note(nil, nil), do: ""

  defp filter_note(app, pid),
    do: " matching #{Enum.reject([app, pid], &is_nil/1) |> Enum.join(", ")}"

  @doc """
  Sends `cmd` with `args` (a map; `nil` values are dropped) and returns the result, or the
  application's error message. `timeout` bounds the whole reply in ms. Options:
  `trace: false` keeps the request out of a trace the application is recording (for
  tools that poll it).
  """
  @spec request(endpoint(), String.t(), map(), timeout(), keyword()) ::
          {:ok, term()} | {:error, String.t()}
  def request(endpoint, cmd, args \\ %{}, timeout \\ 120_000, opts \\ []) do
    args = Map.reject(args, fn {_key, value} -> is_nil(value) end)
    request = %{token: endpoint["token"], cmd: cmd, args: args}
    request = if opts[:trace] == false, do: Map.put(request, :trace, false), else: request
    line = JSON.encode!(request)

    case :gen_tcp.connect(
           ~c"127.0.0.1",
           endpoint["port"],
           [:binary, packet: :line, active: false],
           5_000
         ) do
      {:ok, socket} ->
        try do
          with :ok <- :gen_tcp.send(socket, [line, "\n"]),
               {:ok, body} <- recv_line(socket, [], deadline(timeout)) do
            case JSON.decode(body) do
              {:ok, %{"ok" => true, "result" => result}} -> {:ok, result}
              {:ok, %{"error" => error}} -> {:error, error}
              _ -> {:error, "unreadable answer from the app"}
            end
          else
            {:error, reason} -> {:error, "no answer from the app: #{inspect(reason)}"}
          end
        after
          :gen_tcp.close(socket)
        end

      {:error, reason} ->
        {:error, "can't reach the app on port #{endpoint["port"]}: #{inspect(reason)}"}
    end
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # Long replies arrive in several line-mode chunks (the receive buffer is bounded).
  defp recv_line(socket, acc, deadline) do
    case :gen_tcp.recv(socket, 0, remaining(deadline)) do
      {:ok, data} ->
        if String.ends_with?(data, "\n"),
          do: {:ok, IO.iodata_to_binary([acc, data])},
          else: recv_line(socket, [acc, data], deadline)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{"port" => _} = endpoint} <- JSON.decode(body) do
      {:ok, Map.put(endpoint, "file", path)}
    else
      {:error, reason} -> {:error, inspect(reason)}
      {:ok, _other} -> {:error, "not an endpoint file"}
    end
  end

  # Long enough for a refused connection to be reported as one on Windows (about 2 s; it
  # retries), so a dead application's endpoint file is removed rather than kept.
  defp alive?(%{"port" => port} = endpoint, path) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary], 5_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, :econnrefused} ->
        forget(endpoint, path)
        false

      {:error, _other} ->
        false
    end
  end

  # Removes a dead application's endpoint file unless an application started since (with
  # the same GPUI_INSPECT_FILE) has written its own endpoint there.
  defp forget(endpoint, path) do
    case read(path) do
      {:ok, current} ->
        if Map.take(current, ["port", "token"]) == Map.take(endpoint, ["port", "token"]),
          do: File.rm(path)

      {:error, _gone} ->
        :ok
    end
  end
end
