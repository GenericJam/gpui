defmodule GPUI.DevServer.Launcher.App do
  @moduledoc false
  # One launched application process: owns its port, keeps its output, and watches for
  # the inspector endpoint file it was told to write (`GPUI_INSPECT_FILE`). When the
  # application dies (a non-zero exit it wasn't asked for), it gathers what is known about
  # the crash (`GPUI.DevServer.Launcher.Crash`) into `crash` and the output.

  use GenServer, restart: :temporary

  alias GPUI.DevServer.Launcher.Crash
  alias GPUI.Inspector.Client

  @max_lines 10_000
  @poll_ms 200
  @stop_grace_ms 5_000
  @kill_grace_ms 3_000
  @ansi ~r/\e\[[0-9;?]*[ -\/]*[@-~]/

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @spec info(pid()) :: map()
  def info(pid), do: GenServer.call(pid, :info)

  @doc "Replies once the endpoint answers, the process exits, or `timeout` ms pass."
  @spec await_ready(pid(), timeout()) :: {:ok, map()} | {:error, String.t()}
  def await_ready(pid, timeout), do: GenServer.call(pid, {:await_ready, timeout}, :infinity)

  @spec stop(pid()) :: {:ok, map()}
  def stop(pid), do: GenServer.call(pid, :stop, :infinity)

  @spec start_again(pid()) :: :ok | {:error, String.t()}
  def start_again(pid), do: GenServer.call(pid, :start_again)

  @spec output(pid(), non_neg_integer() | nil, pos_integer()) :: {:ok, map()}
  def output(pid, since, limit), do: GenServer.call(pid, {:output, since, limit})

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    handle = Keyword.fetch!(opts, :handle)

    state = %{
      handle: handle,
      run: Keyword.fetch!(opts, :run),
      launched_at: DateTime.utc_now(),
      started_at: nil,
      port: nil,
      os_pid: nil,
      status: :starting,
      exit_status: nil,
      crash: nil,
      handoff: nil,
      start_seq: 0,
      endpoint: nil,
      file: endpoint_file(handle),
      lines: :queue.new(),
      count: 0,
      seq: 0,
      partial: "",
      ready_waiters: [],
      stop_waiters: [],
      stopping: false
    }

    case open(state) do
      {:ok, state} -> {:ok, state}
      {:error, message} -> {:stop, message}
    end
  end

  @impl GenServer
  def handle_call(:info, _from, state) do
    state = refresh_crash(state)
    {:reply, describe(state), state}
  end

  def handle_call({:await_ready, timeout}, from, %{status: :starting} = state),
    do: wait_for_ready(timeout, from, state)

  def handle_call({:await_ready, timeout}, from, %{handoff: :checking} = state),
    do: wait_for_ready(timeout, from, state)

  def handle_call({:await_ready, _timeout}, _from, state), do: {:reply, ready_reply(state), state}

  def handle_call(:stop, from, %{port: port} = state) when is_port(port) do
    state = if state.stopping, do: state, else: begin_stop(state)
    {:noreply, %{state | stop_waiters: [from | state.stop_waiters]}}
  end

  def handle_call(:stop, _from, state), do: {:reply, {:ok, describe(state)}, state}

  def handle_call(:start_again, _from, %{port: nil} = state) do
    state = append(state, "--- restarting #{Enum.join(state.run.argv, " ")} ---")

    case open(%{
           state
           | status: :starting,
             exit_status: nil,
             crash: nil,
             handoff: nil,
             endpoint: nil,
             stopping: false
         }) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  def handle_call(:start_again, _from, state),
    do: {:reply, {:error, "#{state.handle} is still running"}, state}

  def handle_call({:output, since, limit}, _from, state) do
    state = refresh_crash(state)
    lines = :queue.to_list(state.lines)

    picked =
      if since,
        do: lines |> Enum.drop_while(fn {seq, _} -> seq <= since end) |> Enum.take(limit),
        else: Enum.take(lines, -limit)

    next =
      case List.last(picked) do
        {seq, _text} -> seq
        nil -> since || state.seq
      end

    reply = %{
      lines: Enum.map(picked, &elem(&1, 1)),
      next: next,
      status: state.status,
      exit_status: state.exit_status,
      crash: state.crash
    }

    {:reply, {:ok, reply}, state}
  end

  @impl GenServer
  def handle_info({port, {:data, {kind, chunk}}}, %{port: port} = state) do
    text = state.partial <> chunk

    state =
      case kind do
        :eol -> append(%{state | partial: ""}, text)
        :noeol -> %{state | partial: text}
      end

    broadcast(state, :output)
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state),
    do: {:noreply, exited(state, code)}

  def handle_info({:handoff, seq, handoff}, %{handoff: :checking, start_seq: seq} = state) do
    state = %{state | handoff: handoff}
    broadcast(state, :changed)
    {:noreply, reply_ready(state)}
  end

  def handle_info(:poll, %{status: :starting, port: port} = state) when is_port(port) do
    case Client.endpoint(file: state.file) do
      {:ok, endpoint} ->
        state = %{state | status: :running, endpoint: endpoint}
        broadcast(state, :changed)
        {:noreply, reply_ready(state)}

      {:error, _not_yet} ->
        Process.send_after(self(), :poll, @poll_ms)
        {:noreply, state}
    end
  end

  def handle_info(:poll, state), do: {:noreply, state}

  def handle_info({:ready_timeout, from}, state) do
    case List.keytake(state.ready_waiters, from, 0) do
      {{^from, _timer}, rest} ->
        GenServer.reply(from, ready_reply(state))
        {:noreply, %{state | ready_waiters: rest}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:kill, port}, %{port: port} = state) do
    kill(state)
    Process.send_after(self(), {:abandon, port}, @kill_grace_ms)
    {:noreply, state}
  end

  def handle_info({:abandon, port}, %{port: port} = state) do
    Port.close(port)
    {:noreply, exited(state, nil)}
  end

  def handle_info(_stale, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, %{port: port} = state) when is_port(port) do
    kill(state)
    File.rm(state.file)
  end

  def terminate(_reason, state), do: File.rm(state.file)

  defp open(state) do
    %{executable: executable, args: args, cwd: cwd, env: env} = state.run
    File.mkdir_p!(Path.dirname(state.file))
    File.rm(state.file)

    env =
      env
      |> Map.put_new("GPUI_CRASH_DIR", Crash.default_dir())
      |> Map.merge(%{"GPUI_INSPECT" => "1", "GPUI_INSPECT_FILE" => state.file})
      |> Enum.map(fn {k, v} -> {String.to_charlist(k), v && String.to_charlist(v)} end)
      |> Enum.map(fn
        {k, nil} -> {k, false}
        pair -> pair
      end)

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        :hide,
        {:line, 16_384},
        args: args,
        cd: cwd,
        env: env
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    send(self(), :poll)

    state = %{
      state
      | port: port,
        os_pid: os_pid,
        started_at: DateTime.utc_now(),
        start_seq: state.seq
    }

    broadcast(state, :changed)
    {:ok, state}
  rescue
    error in ErlangError ->
      {:error, "can't start #{state.run.executable}: #{inspect(error.original)}"}
  end

  defp begin_stop(state) do
    # Ask the application to stop itself through its inspector (the same on every OS);
    # kill it only when that doesn't end it in time.
    case Client.endpoint(file: state.file) do
      {:ok, endpoint} ->
        Task.start(fn ->
          Client.request(endpoint, "eval", %{"code" => "System.stop()"}, 2_000)
        end)

      {:error, _not_running_yet} ->
        send(self(), {:kill, state.port})
    end

    Process.send_after(self(), {:kill, state.port}, @stop_grace_ms)
    %{state | stopping: true}
  end

  defp exited(state, code) do
    state = if state.partial == "", do: state, else: append(%{state | partial: ""}, state.partial)
    status = if state.stopping, do: :stopped, else: :exited
    exit = if status == :exited, do: Crash.exit_reason(code)
    state = %{state | port: nil, status: status, exit_status: code}

    state =
      append(
        state,
        "--- #{status}#{if code, do: " with status #{code}"}#{if exit[:signal] || exit[:exception], do: " (#{exit[:signal] || exit[:exception]})"} ---"
      )

    state = if exit, do: crashed(state, exit), else: state
    File.rm(state.file)
    Enum.each(state.stop_waiters, &GenServer.reply(&1, {:ok, describe(state)}))
    state = %{state | stop_waiters: []}
    broadcast(state, :changed)

    if handed_off?(state, code) do
      check_handoff(state)
    else
      reply_ready(state)
    end
  end

  # An application that allows one instance hands off to its running copy and exits
  # cleanly before it opens an endpoint; driving "the app" would then drive that copy. A
  # crash or a failed start is reported as such.
  defp handed_off?(state, code), do: state.status == :exited and code == 0 and !state.endpoint

  # Looks for the running copy off this process (probing endpoints can take seconds),
  # replying to those waiting for the launch once it is known.
  defp check_handoff(state) do
    owner = self()
    seq = state.start_seq
    Task.start(fn -> send(owner, {:handoff, seq, handoff(state)}) end)
    %{state | handoff: :checking}
  end

  # A running copy of the application started in the same directory.
  defp handoff(state) do
    own = state |> app_pids() |> Enum.map(&to_string/1)

    other =
      Client.endpoints()
      |> Enum.reject(&(to_string(&1["os_pid"]) in own))
      |> Enum.filter(&same_dir?(&1["cwd"], state.run.cwd))
      |> Enum.max_by(& &1["started_at"], fn -> nil end)

    if other do
      %{
        os_pid: other["os_pid"],
        app: other["app"],
        endpoint_file: other["file"],
        message:
          "the launched process #{state.os_pid} exited; endpoint #{other["file"]} belongs to " <>
            "pid #{other["os_pid"]} (#{other["app"]}), which is still running: an app that " <>
            "allows one instance hands off to its running copy and exits. Drive that copy, " <>
            "or stop it and launch again"
      }
    end
  end

  defp same_dir?(nil, _cwd), do: false
  defp same_dir?(dir, cwd), do: comparable_path(dir) == comparable_path(cwd)

  # Windows paths differ in case (`c:/` and `C:/`) and separators.
  defp comparable_path(path) do
    path = Path.expand(path)
    if match?({:win32, _}, :os.type()), do: String.downcase(path), else: path
  end

  defp crashed(state, exit) do
    output =
      state.lines
      |> :queue.to_list()
      |> Enum.drop_while(fn {seq, _line} -> seq <= state.start_seq end)
      |> Enum.map(&elem(&1, 1))

    since = DateTime.to_unix(state.started_at) - 1
    pids = app_pids(state)

    crash =
      Crash.report(%{
        exit: exit,
        output: output,
        files: Crash.files(crash_dir(state), pids, since),
        system: Crash.system_report(pids, since, exit),
        trace: crash_trace(pids)
      })

    crash |> Crash.lines() |> Enum.reduce(%{state | crash: crash}, &append(&2, &1))
  end

  # The operating system's report (macOS) appears a few seconds after the crash.
  defp refresh_crash(%{crash: %{system_report: _}} = state), do: state

  defp refresh_crash(%{crash: %{signal: _} = crash} = state) do
    since = DateTime.to_unix(state.started_at) - 1

    case Crash.system_report(app_pids(state), since, crash) do
      {:report, path} -> %{state | crash: Map.put(crash, :system_report, path)}
      _none -> state
    end
  end

  defp refresh_crash(state), do: state

  defp app_pids(state),
    do:
      Enum.uniq(
        Enum.reject([state.os_pid, state.endpoint && state.endpoint["os_pid"]], &is_nil/1)
      )

  defp crash_dir(state), do: state.run.env["GPUI_CRASH_DIR"] || Crash.default_dir()

  # A trace directory that can't be written again (gone, read-only) has no last step.
  defp crash_trace(pids) do
    Crash.trace(GPUI.DevServer.Traces.list(50), pids)
  rescue
    File.Error -> nil
  end

  defp wait_for_ready(timeout, from, state) do
    timer = Process.send_after(self(), {:ready_timeout, from}, timeout)
    {:noreply, %{state | ready_waiters: [{from, timer} | state.ready_waiters]}}
  end

  defp reply_ready(state) do
    for {from, timer} <- state.ready_waiters do
      Process.cancel_timer(timer)
      GenServer.reply(from, ready_reply(state))
    end

    %{state | ready_waiters: []}
  end

  defp ready_reply(%{status: status} = state) when status in [:running, :starting],
    do: {:ok, describe(state)}

  defp ready_reply(state) do
    tail = state.lines |> :queue.to_list() |> Enum.take(-30) |> Enum.map_join("\n", &elem(&1, 1))
    handoff = if is_map(state.handoff), do: "#{state.handoff.message}.\n", else: ""

    {:error,
     "#{handoff}#{state.handle} #{state.status} with status #{state.exit_status}:\n#{tail}"}
  end

  # Kills what the port started and the application process its endpoint names (they
  # differ when a wrapper script didn't exec). Only reached when asking it to stop failed.
  defp kill(state) do
    pids =
      Enum.uniq(
        Enum.reject([state.os_pid, state.endpoint && state.endpoint["os_pid"]], &is_nil/1)
      )

    for pid <- pids do
      case :os.type() do
        {:win32, _} ->
          System.cmd("taskkill", ["/F", "/T", "/PID", to_string(pid)], stderr_to_stdout: true)

        _unix ->
          System.cmd("kill", ["-KILL", to_string(pid)], stderr_to_stdout: true)
      end
    end
  end

  defp append(state, text) do
    seq = state.seq + 1
    lines = :queue.in({seq, String.replace(text, @ansi, "")}, state.lines)

    if state.count >= @max_lines,
      do: %{state | lines: :queue.drop(lines), seq: seq},
      else: %{state | lines: lines, seq: seq, count: state.count + 1}
  end

  defp describe(state) do
    endpoint = state.endpoint || %{}

    %{
      handle: state.handle,
      status: state.status,
      command: Enum.join(state.run.argv, " "),
      cwd: state.run.cwd,
      os_pid: endpoint["os_pid"] || state.os_pid,
      app: endpoint["app"],
      endpoint_file: state.file,
      launched_at: state.launched_at,
      started_at: state.started_at,
      exit_status: state.exit_status,
      crash: state.crash,
      handoff: if(is_map(state.handoff), do: state.handoff),
      output_mark: state.seq
    }
  end

  defp broadcast(state, what),
    do: Phoenix.PubSub.broadcast(GPUI.DevServer.PubSub, "apps", {:app, what, state.handle})

  defp endpoint_file(handle) do
    name =
      "dev-#{String.replace(handle, ~r/[^\w.-]/, "_")}-#{System.unique_integer([:positive])}.json"

    Path.join(GPUI.Inspector.Server.directory(), name)
  end
end
