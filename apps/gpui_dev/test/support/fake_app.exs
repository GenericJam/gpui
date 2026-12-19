# A tiny stand-in for a GPUI application started with GPUI_INSPECT=1: prints a line,
# serves the inspector protocol on 127.0.0.1 and announces it in GPUI_INSPECT_FILE.
# `eval` stops the VM (what the dev server asks for to stop an app); with
# FAKE_APP_SIGNAL_GROUP=1 it first sends SIGTERM to its whole process group, as some
# teardown code does. `echo` returns its arguments; `getenv` an environment variable.
# `coverage` start/stop collects the names of the flows run in between: each a handled
# event of a view "Fake.View" in the report.

{:ok, socket} =
  :gen_tcp.listen(0, [:binary, packet: :line, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

{:ok, port} = :inet.port(socket)
token = "fake-token"

IO.puts("fake app booting")

File.write!(
  System.fetch_env!("GPUI_INSPECT_FILE"),
  JSON.encode!(%{
    port: port,
    token: token,
    app: "FakeLaunchedApp",
    os_pid: System.pid(),
    cwd: File.cwd!(),
    started_at: DateTime.utc_now()
  })
)

IO.puts("fake app ready")

defmodule FakeApp do
  def serve(client, token) do
    case :gen_tcp.recv(client, 0) do
      {:ok, line} ->
        reply = line |> JSON.decode!() |> reply(token)
        :gen_tcp.send(client, [JSON.encode!(reply), "\n"])
        serve(client, token)

      {:error, _closed} ->
        :ok
    end
  end

  def reply(%{"token" => token, "cmd" => "eval"}, token) do
    IO.puts("fake app stopping")
    if System.get_env("FAKE_APP_SIGNAL_GROUP") == "1", do: signal_own_group()
    System.stop()
    %{ok: true, result: %{result: ":ok"}}
  end

  def reply(%{"token" => token, "cmd" => "echo", "args" => args}, token),
    do: %{ok: true, result: args}

  def reply(%{"token" => token, "cmd" => "getenv", "args" => %{"name" => name}}, token),
    do: %{ok: true, result: %{value: System.get_env(name)}}

  def reply(%{"token" => token, "cmd" => "coverage", "args" => %{"start" => name}}, token) do
    :persistent_term.put(:fake_coverage, [])
    %{ok: true, result: %{name: name, cover: false}}
  end

  def reply(%{"token" => token, "cmd" => "coverage", "args" => %{"stop" => name}}, token) do
    case :persistent_term.get(:fake_coverage, nil) do
      nil ->
        %{ok: false, error: "no coverage collection #{inspect(name)}"}

      flows ->
        :persistent_term.erase(:fake_coverage)
        %{ok: true, result: coverage_report(name, Enum.reverse(flows))}
    end
  end

  # `run_flow` as GPUI.Inspector.Server answers it. A step fails when its args carry
  # "fake_error" (always) or "fake_error_once" (the first time this app sees it), or
  # "fake_headless" while GPUI_HEADLESS isn't 1; "fake_log_error" fails the health check;
  # "fake_crash" stops the app before it answers. A trace directory gets a trace.jsonl.
  def reply(%{"token" => token, "cmd" => "run_flow", "args" => args}, token) do
    steps = args["steps"]
    if Enum.any?(steps, &(&1["args"]["fake_crash"] == true)), do: System.halt(3)

    case :persistent_term.get(:fake_coverage, nil) do
      nil -> :ok
      flows -> :persistent_term.put(:fake_coverage, [args["name"] | flows])
    end

    if dir = args["trace"] do
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "trace.jsonl"), ~s({"type": "trace"}\n))
    end

    failed =
      steps
      |> Enum.with_index(1)
      |> Enum.find_value(fn {step, index} ->
        case fake_error(step["args"] || %{}) do
          nil -> nil
          error -> %{index: index, cmd: step["cmd"], args: step["args"], error: error}
        end
      end)

    findings =
      if Enum.any?(steps, &(&1["args"]["fake_log_error"] == true)),
        do: [%{level: "failure", message: "1 error logged during the flow, first: boom"}],
        else: []

    %{
      ok: true,
      result: %{
        name: args["name"],
        passed: failed == nil and findings == [],
        steps: length(steps),
        executed: if(failed, do: failed.index, else: length(steps)),
        failed: failed,
        health: %{checked: args["health"] != false, findings: findings},
        trace: args["trace"] && %{dir: args["trace"]},
        duration_ms: 5
      }
    }
  end

  def reply(_request, _token), do: %{ok: false, error: "unknown command"}

  def coverage_report(name, flows) do
    %{
      name: name,
      started_at: DateTime.to_iso8601(DateTime.utc_now()),
      elapsed_ms: 1,
      ended: nil,
      instances: 1,
      known_views: ["Fake.View"],
      views: [
        %{
          module: "Fake.View",
          windows: [],
          elements: [],
          events:
            for flow <- flows do
              %{event: flow, bindings: ["click"], handled: 1, types: ["click"], errors: 0}
            end
        }
      ]
    }
  end

  def fake_error(%{"fake_error" => error}), do: error

  def fake_error(%{"fake_error_once" => error}) do
    if :persistent_term.get({:seen, error}, false) do
      nil
    else
      :persistent_term.put({:seen, error}, true)
      error
    end
  end

  def fake_error(%{"fake_headless" => true}),
    do: if(System.get_env("GPUI_HEADLESS") != "1", do: "not headless")

  # A parallel smoke job's instance has its own data directory and number.
  def fake_error(%{"fake_job" => true}) do
    dir = System.get_env("GPUI_SMOKE_DATA_DIR")

    cond do
      System.get_env("GPUI_SMOKE_JOB") in [nil, ""] -> "no GPUI_SMOKE_JOB"
      dir in [nil, ""] or not File.dir?(dir) -> "no GPUI_SMOKE_DATA_DIR"
      true -> nil
    end
  end

  def fake_error(_args), do: nil

  # Only the group this app leads (a launched app does: Erlang starts port programs with
  # setsid), and `--` before the negative operand: without it, Ubuntu 24.04's procps
  # `kill` (4.0.4) reads `-TERM -1443247` as kill(-1, SIGTERM), every process the user
  # owns, the test VM and CI's runner included.
  def signal_own_group do
    {pgid, 0} = System.cmd("ps", ["-o", "pgid=", "-p", System.pid()])

    if String.trim(pgid) == System.pid(),
      do: System.cmd("kill", ["-s", "TERM", "--", "-" <> System.pid()])
  end

  def accept(socket, token) do
    {:ok, client} = :gen_tcp.accept(socket)
    spawn(fn -> serve(client, token) end) |> then(&:gen_tcp.controlling_process(client, &1))
    accept(socket, token)
  end
end

FakeApp.accept(socket, token)
