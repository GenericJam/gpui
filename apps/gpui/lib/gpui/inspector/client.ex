defmodule GPUI.Inspector.Client do
  @moduledoc """
  The client side of `GPUI.Inspector.Server`: finds running inspectable applications by
  their endpoint files and sends them commands. `mix gpui.inspect` and development tools
  that drive an application from outside it use this.

      {:ok, endpoint} = GPUI.Inspector.Client.endpoint(app: "MyApp")
      {:ok, found} = GPUI.Inspector.Client.request(endpoint, "find", %{"query" => "Save"})

  An endpoint is the decoded endpoint file (string keys `port`, `token`, `app`, `os_pid`,
  `cwd`, `started_at`) plus the `file` it was read from, and a `notice` when choosing it
  passed over something the caller should know: a newer endpoint left by an app that
  exited (as an app that allows one instance does after handing off to its running copy).
  """

  alias GPUI.Inspector.Server

  @type endpoint :: %{optional(String.t()) => term()}

  @doc """
  Endpoints of running applications that still answer, from `GPUI.Inspector.Server.directory/0`
  and `GPUI_INSPECT_FILE` when set. Files left by applications that died are removed.
  """
  @spec endpoints() :: [endpoint()]
  def endpoints, do: elem(scan(), 0)

  # The endpoint files, as those whose app answers and those left by apps that exited
  # (whose files are removed).
  defp scan do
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
    found =
      paths
      |> Task.async_stream(
        fn path ->
          with {:ok, endpoint} <- read(path) do
            status = status(endpoint)
            if status == :exited, do: forget(endpoint, path)
            {status, endpoint}
          end
        end,
        max_concurrency: max(length(paths), 1),
        timeout: :infinity
      )
      |> Enum.flat_map(fn
        {:ok, {status, %{} = endpoint}} -> [{status, endpoint}]
        _unreadable -> []
      end)

    {for({:running, endpoint} <- found, do: endpoint),
     for({:exited, endpoint} <- found, do: endpoint)}
  end

  # Whether the endpoint's app runs: it accepts connections, or nothing listens on its port
  # any more. One that neither answers nor refuses (a hung app, or a dead one whose port
  # never reports refusal) has exited when its process is gone.
  defp status(endpoint) do
    case listening(endpoint) do
      :yes -> :running
      :refused -> :exited
      :unknown -> if os_process_alive?(endpoint["os_pid"]), do: :unknown, else: :exited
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

  @doc """
  The endpoint to talk to. Options: `:file` (an endpoint file to read), `:app` (part of
  the application module's name), `:pid` (its OS pid). The most recently started match
  wins.

  When the pid, or the application that wrote the file, has exited, the error says so and
  names the running copies of that application rather than driving one of them. When an
  application that exited left an endpoint newer than the one chosen, the endpoint's
  `notice` says so.
  """
  @spec endpoint(keyword()) :: {:ok, endpoint()} | {:error, String.t()}
  def endpoint(opts \\ []) do
    if file = opts[:file] do
      from_file(file)
    else
      {live, stale} = scan()
      select(live, stale, opts[:app], opts[:pid] && to_string(opts[:pid]))
    end
  end

  defp from_file(file) do
    case read(file) do
      {:ok, endpoint} ->
        if status(endpoint) == :exited do
          {live, _stale} = scan()

          {:error,
           "the app that wrote #{file} (pid #{endpoint["os_pid"]}) has exited" <>
             running_note(same_app(live, endpoint["app"]))}
        else
          {:ok, endpoint}
        end

      {:error, reason} ->
        {:error, "can't read endpoint file #{file}: #{reason}"}
    end
  end

  defp select(live, stale, app, pid) do
    case Enum.filter(live, &matches?(&1, app, pid)) do
      [] when is_binary(pid) ->
        {:error, missing_pid(pid, live, stale, app)}

      [] ->
        {:error,
         "no running GPUI app to inspect#{filter_note(app, pid)}: start it with GPUI_INSPECT=1" <>
           exited_note(Enum.filter(stale, &matches?(&1, app, nil)))}

      found ->
        chosen = Enum.max_by(found, & &1["started_at"])

        newer =
          Enum.filter(
            stale,
            &(matches?(&1, app, nil) and &1["started_at"] > chosen["started_at"])
          )

        {:ok, with_notice(chosen, newer)}
    end
  end

  # The app the pid ran when it left an endpoint, else any running app (matching `app`).
  defp missing_pid(pid, live, stale, app) do
    known = Enum.find(stale, &(to_string(&1["os_pid"]) == pid))
    running = same_app(live, if(known, do: known["app"], else: app))

    state =
      if known || not os_process_alive?(pid),
        do: "process #{pid} has exited",
        else: "process #{pid} has no inspector endpoint (start it with GPUI_INSPECT=1)"

    state <> running_note(running)
  end

  defp with_notice(endpoint, []), do: endpoint

  defp with_notice(endpoint, newer) do
    exited =
      Enum.map_join(newer, "; ", fn left ->
        "endpoint #{left["file"]} (pid #{left["os_pid"]}, started #{left["started_at"]}) " <>
          "was left by an app that exited"
      end)

    Map.put(
      endpoint,
      "notice",
      "#{exited}; driving pid #{endpoint["os_pid"]} (#{endpoint["file"]}) instead"
    )
  end

  defp same_app(endpoints, nil), do: endpoints
  defp same_app(endpoints, app), do: Enum.filter(endpoints, &matches?(&1, app, nil))

  defp running_note([]), do: ""

  defp running_note(running) do
    "; " <>
      Enum.map_join(running, "; ", fn endpoint ->
        "endpoint #{endpoint["file"]} belongs to pid #{endpoint["os_pid"]} " <>
          "(#{endpoint["app"]}), which is running"
      end)
  end

  defp exited_note([]), do: ""

  defp exited_note(stale) do
    exited = Enum.map_join(stale, "; ", &"pid #{&1["os_pid"]} (#{&1["app"]}) exited")
    " (#{exited})"
  end

  defp matches?(endpoint, app, pid) do
    (is_nil(app) or String.contains?(endpoint["app"] || "", app)) and
      (is_nil(pid) or to_string(endpoint["os_pid"]) == pid)
  end

  defp filter_note(nil, nil), do: ""

  defp filter_note(app, pid),
    do: " matching #{Enum.reject([app, pid], &is_nil/1) |> Enum.join(", ")}"

  # Whether the operating system process `os_pid` runs (`tasklist` on Windows, `kill -0`
  # elsewhere).
  defp os_process_alive?(nil), do: false

  defp os_process_alive?(os_pid) do
    os_pid = to_string(os_pid)

    case :os.type() do
      {:win32, _} ->
        {out, _status} =
          System.cmd("tasklist", ["/FI", "PID eq #{os_pid}", "/NH", "/FO", "CSV"],
            stderr_to_stdout: true
          )

        String.contains?(out, ~s("#{os_pid}"))

      _unix ->
        {_out, status} = System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true)
        status == 0
    end
  end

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

  # Whether the endpoint's app accepts connections: `:refused` when nothing listens on its
  # port any more (the app exited), `:unknown` when the attempt failed otherwise. Long
  # enough for Windows to report a refusal (about 2 s; it retries).
  defp listening(%{"port" => port}) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary], 5_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :yes

      {:error, :econnrefused} ->
        :refused

      {:error, _other} ->
        :unknown
    end
  end
end
