defmodule Mix.Tasks.Gpui.Inspect do
  @shortdoc "Inspects and drives a running GPUI app (started with GPUI_INSPECT=1)"
  @moduledoc """
  Talks to a running GPUI application's inspector endpoint (`GPUI.Inspector.Server`):
  where its elements are, what is under a point, and real clicks, drags, scrolls and keys
  dispatched into its window whether or not it has focus. Prints JSON.

  Start the application with `GPUI_INSPECT=1`, e.g. `GPUI_INSPECT=1 mix run --no-halt`.

      mix gpui.inspect list                      # running inspectable apps
      mix gpui.inspect windows
      mix gpui.inspect tree [--all]              # rendered tree with bounds
      mix gpui.inspect layout                    # every identified element's bounds
      mix gpui.inspect find QUERY                # elements whose id or label contains QUERY
      mix gpui.inspect at X Y                    # what is under a point
      mix gpui.inspect click TARGET [--modifiers shift,primary]
      mix gpui.inspect drag FROM TO [--steps 12] # reports where it dropped, or why not
      mix gpui.inspect move TARGET
      mix gpui.inspect scroll TARGET DY [DX]
      mix gpui.inspect key KEYSTROKE             # enter, down, shift-tab, ctrl-s, cmd-s
      mix gpui.inspect events [N]
      mix gpui.inspect assigns

  A TARGET is an element id, an accessibility label, or `X,Y` in window points.
  Options: `--window ID`; `--app NAME` or `--pid OS_PID` to pick among several running
  apps (the most recently started one otherwise).
  """

  use Mix.Task

  @switches [
    window: :integer,
    app: :string,
    pid: :string,
    all: :boolean,
    steps: :integer,
    modifiers: :string
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, args, _invalid} = OptionParser.parse(argv, strict: @switches)

    case args do
      ["list"] -> print(Enum.map(endpoints(), &Map.drop(&1, ["token"])))
      [] -> Mix.shell().info(@moduledoc)
      [cmd | rest] -> print(request(endpoint!(opts), cmd, command_args(cmd, rest, opts)))
    end
  end

  defp command_args("tree", [], opts), do: %{all: opts[:all] == true}
  defp command_args("find", [query], _opts), do: %{query: query}
  defp command_args("at", [x, y], _opts), do: %{x: number(x), y: number(y)}

  defp command_args("click", [target], opts) do
    mods = if opts[:modifiers], do: String.split(opts[:modifiers], ","), else: []
    %{target: target(target), modifiers: mods}
  end

  defp command_args("drag", [from, to], opts),
    do: %{from: target(from), to: target(to), steps: opts[:steps]}

  defp command_args("move", [target], _opts), do: %{target: target(target)}

  defp command_args("scroll", [target, dy | dx], _opts),
    do: %{target: target(target), dy: number(dy), dx: number(List.first(dx) || "0")}

  defp command_args("key", [key], _opts), do: %{key: key}
  defp command_args("events", [], _opts), do: %{}
  defp command_args("events", [n], _opts), do: %{limit: String.to_integer(n)}
  defp command_args(cmd, [], _opts) when cmd in ~w(windows layout assigns), do: %{}

  defp command_args(cmd, args, _opts),
    do:
      Mix.raise(
        "unexpected arguments for #{cmd}: #{Enum.join(args, " ")} (mix help gpui.inspect)"
      )

  defp target(text) do
    case String.split(text, ",") do
      [x, y] ->
        case {Float.parse(x), Float.parse(y)} do
          {{x, ""}, {y, ""}} -> [x, y]
          _ -> text
        end

      _ ->
        text
    end
  end

  defp number(text) do
    case Float.parse(text) do
      {value, ""} -> value
      _ -> Mix.raise("not a number: #{text}")
    end
  end

  defp request(endpoint, cmd, args) do
    args = args |> Map.reject(fn {_k, v} -> is_nil(v) end)
    args = if endpoint["window"], do: Map.put(args, :window, endpoint["window"]), else: args

    {:ok, socket} =
      :gen_tcp.connect(
        ~c"127.0.0.1",
        endpoint["port"],
        [:binary, packet: :line, active: false],
        5_000
      )

    line = JSON.encode!(%{token: endpoint["token"], cmd: cmd, args: args})
    :ok = :gen_tcp.send(socket, [line, "\n"])

    reply =
      case recv_line(socket, "") do
        {:ok, body} -> JSON.decode!(body)
        {:error, reason} -> Mix.raise("no answer from the app: #{inspect(reason)}")
      end

    :gen_tcp.close(socket)

    case reply do
      %{"ok" => true, "result" => result} -> result
      %{"error" => error} -> Mix.raise(error)
    end
  end

  # Long replies arrive in several line-mode chunks (the receive buffer is bounded).
  defp recv_line(socket, acc) do
    case :gen_tcp.recv(socket, 0, 120_000) do
      {:ok, data} ->
        acc = acc <> data
        if String.ends_with?(acc, "\n"), do: {:ok, acc}, else: recv_line(socket, acc)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp endpoint!(opts) do
    candidates =
      endpoints()
      |> Enum.filter(fn e -> is_nil(opts[:app]) or String.contains?(e["app"], opts[:app]) end)
      |> Enum.filter(fn e -> is_nil(opts[:pid]) or e["os_pid"] == opts[:pid] end)

    case candidates do
      [] ->
        Mix.raise(
          "no running GPUI app to inspect: start it with GPUI_INSPECT=1 (mix help gpui.inspect)"
        )

      found ->
        found |> Enum.max_by(& &1["started_at"]) |> Map.put("window", opts[:window])
    end
  end

  # Endpoint files of apps that still answer; files left by apps that died are removed.
  defp endpoints do
    dir = Path.join(:filename.basedir(:user_cache, "gpui"), "inspect")

    for name <- File.ls!(dir) |> Enum.filter(&String.ends_with?(&1, ".json")),
        path = Path.join(dir, name),
        {:ok, body} <- [File.read(path)],
        {:ok, endpoint} <- [JSON.decode(body)],
        alive?(endpoint, path),
        do: endpoint
  rescue
    File.Error -> []
  end

  defp alive?(%{"port" => port}, path) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary], 1_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, :econnrefused} ->
        File.rm(path)
        false

      {:error, _other} ->
        false
    end
  end

  defp print(value), do: Mix.shell().info(JSON.encode!(value) |> pretty())

  defp pretty(json) do
    if function_exported?(:json, :format, 1),
      do: json |> :json.decode() |> :json.format() |> IO.iodata_to_binary(),
      else: json
  end
end
