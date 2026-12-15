defmodule GPUI.Inspector.Server do
  @moduledoc """
  A local endpoint that lets tools outside the running application (an agent, a shell,
  `mix gpui.inspect`) use `GPUI.Inspector` on it.

  Started with each `GPUI.Runtime` when the application runs with `GPUI_INSPECT=1` (or
  `config :gpui, inspect: true`); never otherwise. It listens on 127.0.0.1 on a free
  port and writes `<user cache>/gpui/inspect/<os pid>-<n>.json` (owner-only) with the
  `port`, a random `token`, the `app`, `os_pid` and `cwd`; the file is removed when the
  runtime stops.

  The protocol is one JSON object per line each way:

      {"token": "...", "cmd": "drag", "args": {"from": "grip-1", "to": "row-2"}}
      {"ok": true, "result": {...}}            or  {"ok": false, "error": "..."}

  Commands (see `commands/0`), each taking `window`; a target is an element id, an
  accessibility label, a text run's text, or `[x, y]`:

    * looking: `windows`, `layout`, `tree` (`all`), `find` (`query`), `at` (`x`, `y`),
      `dialogs`, `assigns`, `events` (`limit`), `screenshot` (`path`);
    * acting: `click` (`target`, `modifiers`, `button`), `drag` (`from`, `to`, `steps`),
      `move` / `down` / `up` (`target`, `button`), `scroll` (`target`, `dx`, `dy`),
      `scroll_to` (`target`), `key` (`key`), `type` (`text`, `into`);
    * waiting: `settle`, `wait_for` (`query`, `gone`, `timeout`);
    * the application: `logs` (`since`, `level`), `mark`, `health`, `attest`, `reload`,
      `eval` (`code`), `capabilities`.

  The endpoint also keeps a buffer of recent `Logger` messages (`GPUI.Inspector.Log`).
  """

  use GenServer
  require Logger

  alias GPUI.Inspector

  @doc "Starts an endpoint for `runtime` when inspection is turned on; otherwise nothing."
  @spec maybe_start(pid(), module()) :: :ok
  def maybe_start(runtime, app) do
    if enabled?() do
      case GenServer.start(__MODULE__, runtime: runtime, app: app) do
        {:ok, _pid} -> :ok
        {:error, reason} -> Logger.warning("GPUI inspector not started: #{inspect(reason)}")
      end
    end

    :ok
  end

  @doc "Whether `GPUI_INSPECT=1` or `config :gpui, inspect: true` turns inspection on."
  @spec enabled?() :: boolean()
  def enabled?,
    do: System.get_env("GPUI_INSPECT") == "1" or Application.get_env(:gpui, :inspect, false)

  @doc "Where endpoint files are written."
  @spec directory() :: Path.t()
  def directory, do: Path.join(:filename.basedir(:user_cache, "gpui"), "inspect")

  @impl GenServer
  def init(opts) do
    runtime = Keyword.fetch!(opts, :runtime)
    Process.flag(:trap_exit, true)
    Process.monitor(runtime)

    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :line,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(socket)
    token = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
    file = write_endpoint(port, token, Keyword.fetch!(opts, :app))
    server = self()
    acceptor = spawn_link(fn -> accept(socket, runtime, token, server) end)
    GPUI.Inspector.Log.install()
    Logger.info("GPUI inspector listening on 127.0.0.1:#{port} (#{file})")
    {:ok, %{socket: socket, file: file, acceptor: acceptor}}
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, _runtime, _reason}, state), do: {:stop, :normal, state}
  def handle_info({:EXIT, _pid, _reason}, state), do: {:stop, :normal, state}

  @impl GenServer
  def terminate(_reason, state) do
    File.rm(state.file)
    :gen_tcp.close(state.socket)
    :ok
  end

  # `GPUI_INSPECT_FILE` names the file instead (a test harness that started the app reads
  # it from there); else one per runtime in `directory/0`.
  defp write_endpoint(port, token, app) do
    file =
      case System.get_env("GPUI_INSPECT_FILE") do
        path when path not in [nil, ""] ->
          File.mkdir_p!(Path.dirname(path))
          path

        _ ->
          dir = directory()
          File.mkdir_p!(dir)
          File.chmod(dir, 0o700)
          Path.join(dir, "#{System.pid()}-#{System.unique_integer([:positive])}.json")
      end

    body =
      JSON.encode!(%{
        port: port,
        token: token,
        app: inspect(app),
        os_pid: System.pid(),
        cwd: File.cwd!(),
        started_at: DateTime.utc_now() |> DateTime.to_iso8601()
      })

    File.write!(file, body)
    File.chmod(file, 0o600)
    file
  end

  defp accept(socket, runtime, token, server) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        pid = spawn(fn -> serve(client, runtime, token) end)
        :gen_tcp.controlling_process(client, pid)
        accept(socket, runtime, token, server)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        accept(socket, runtime, token, server)
    end
  end

  defp serve(client, runtime, token) do
    case :gen_tcp.recv(client, 0) do
      {:ok, line} ->
        reply = line |> handle_line(runtime, token) |> JSON.encode!()
        :gen_tcp.send(client, [reply, "\n"])
        serve(client, runtime, token)

      {:error, _closed} ->
        :gen_tcp.close(client)
    end
  end

  defp handle_line(line, runtime, token) do
    with {:ok, %{} = request} <- JSON.decode(line),
         ^token <- request["token"] do
      %{ok: true, result: jsonable(run(runtime, request["cmd"], request["args"] || %{}))}
    else
      {:error, _decode} -> %{ok: false, error: "the request is not a JSON object"}
      {:ok, _not_an_object} -> %{ok: false, error: "the request is not a JSON object"}
      _wrong_token -> %{ok: false, error: "wrong token"}
    end
  catch
    # Any failure is the client's answer, whatever raised it.
    :error, reason ->
      %{ok: false, error: Exception.message(Exception.normalize(:error, reason, __STACKTRACE__))}

    :exit, reason ->
      %{ok: false, error: "the application didn't answer: #{inspect(reason)}"}
  end

  @commands ~w(windows layout tree find at dialogs assigns events screenshot click drag move
               down up scroll scroll_to key type settle wait_for logs mark health attest
               reload eval capabilities)

  @doc "The commands the endpoint serves."
  @spec commands() :: [String.t()]
  def commands, do: @commands

  @doc false
  def run(runtime, cmd, args) do
    opts = if args["window"], do: [window: args["window"]], else: []
    diagnostics = GPUI.Inspector.Diagnostics

    case cmd do
      "windows" ->
        Inspector.windows(runtime)

      "layout" ->
        Inspector.layout(runtime, opts)

      "tree" ->
        Inspector.tree(runtime, [all: args["all"] == true] ++ opts)

      "find" ->
        Inspector.find(runtime, fetch!(args, "query"), opts)

      "at" ->
        Inspector.at(runtime, {fetch!(args, "x"), fetch!(args, "y")}, opts)

      "dialogs" ->
        Inspector.dialogs(runtime, opts)

      "assigns" ->
        Inspector.assigns(runtime, opts)

      "events" ->
        Inspector.events(runtime, args["limit"] || 50)

      "screenshot" ->
        Inspector.screenshot(runtime, fetch!(args, "path"), opts)

      "click" ->
        Inspector.click(runtime, target(fetch!(args, "target")), press(args) ++ opts)

      "drag" ->
        drag(runtime, args, opts)

      "move" ->
        Inspector.move(runtime, target(fetch!(args, "target")), press(args) ++ opts)

      "down" ->
        Inspector.down(runtime, target(fetch!(args, "target")), press(args) ++ opts)

      "up" ->
        Inspector.up(runtime, target(fetch!(args, "target")), press(args) ++ opts)

      "scroll" ->
        scroll(runtime, args, opts)

      "scroll_to" ->
        Inspector.scroll_to(runtime, fetch!(args, "target"), opts)

      "key" ->
        Inspector.key(runtime, fetch!(args, "key"), opts)

      "type" ->
        type(runtime, args, opts)

      "settle" ->
        Inspector.settle(runtime, opts)

      "wait_for" ->
        wait_for(runtime, args, opts)

      "logs" ->
        logs(args)

      "mark" ->
        %{mark: GPUI.Inspector.Log.mark()}

      "health" ->
        diagnostics.health(runtime)

      "attest" ->
        diagnostics.attest()

      "reload" ->
        diagnostics.reload(runtime)

      "eval" ->
        diagnostics.eval(runtime, fetch!(args, "code"))

      "capabilities" ->
        diagnostics.capabilities(runtime)

      other ->
        raise ArgumentError,
              "unknown command #{inspect(other)} (commands: #{Enum.join(@commands, ", ")})"
    end
  end

  defp type(runtime, args, opts) do
    into = if args["into"], do: [into: target(args["into"])], else: []
    Inspector.type(runtime, fetch!(args, "text"), into ++ opts)
  end

  defp wait_for(runtime, args, opts) do
    extra =
      [gone: args["gone"] == true, timeout: args["timeout"]]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    Inspector.wait_for(runtime, fetch!(args, "query"), extra ++ opts)
  end

  defp logs(args) do
    level = String.to_existing_atom(args["level"] || "debug")
    GPUI.Inspector.Log.since(args["since"] || 0, level)
  end

  defp drag(runtime, args, opts) do
    steps = if args["steps"], do: [steps: args["steps"]], else: []

    Inspector.drag(
      runtime,
      target(fetch!(args, "from")),
      target(fetch!(args, "to")),
      steps ++ opts
    )
  end

  defp scroll(runtime, args, opts) do
    delta = {args["dx"] || 0, args["dy"] || 0}
    Inspector.scroll(runtime, target(fetch!(args, "target")), delta, opts)
  end

  defp press(args) do
    [modifiers: args["modifiers"], button: args["button"]]
    |> Enum.reject(fn {_key, value} -> value in [nil, []] end)
  end

  defp target([x, y]) when is_number(x) and is_number(y), do: {x, y}
  defp target(id) when is_binary(id), do: id

  defp target(other),
    do: raise(ArgumentError, "a target is an id, a label or [x, y], not #{inspect(other)}")

  defp fetch!(args, key),
    do: Map.get(args, key) || raise(ArgumentError, "#{key} is required")

  @doc false
  def jsonable(%_{} = struct), do: struct |> Map.from_struct() |> jsonable()
  def jsonable(map) when is_map(map), do: Map.new(map, fn {k, v} -> {key(k), jsonable(v)} end)
  def jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  def jsonable(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonable()

  def jsonable(value)
      when is_pid(value) or is_reference(value) or is_function(value) or is_port(value),
      do: inspect(value)

  def jsonable(text) when is_binary(text) do
    if String.valid?(text) and byte_size(text) <= 4_096,
      do: text,
      else: "<#{byte_size(text)} bytes>"
  end

  def jsonable(value), do: value

  defp key(k) when is_atom(k) or is_binary(k) or is_number(k), do: k
  defp key(k), do: inspect(k)
end
