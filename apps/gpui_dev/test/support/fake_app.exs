# A tiny stand-in for a GPUI application started with GPUI_INSPECT=1: prints a line,
# serves the inspector protocol on 127.0.0.1 and announces it in GPUI_INSPECT_FILE.
# `eval` stops the VM (what the dev server asks for to stop an app); with
# FAKE_APP_SIGNAL_GROUP=1 it first sends SIGTERM to its whole process group, as some
# teardown code does. `echo` returns its arguments.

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

  def reply(_request, _token), do: %{ok: false, error: "unknown command"}

  def signal_own_group do
    {pgid, 0} = System.cmd("ps", ["-o", "pgid=", "-p", System.pid()])
    System.cmd("kill", ["-TERM", "-" <> String.trim(pgid)])
  end

  def accept(socket, token) do
    {:ok, client} = :gen_tcp.accept(socket)
    spawn(fn -> serve(client, token) end) |> then(&:gen_tcp.controlling_process(client, &1))
    accept(socket, token)
  end
end

FakeApp.accept(socket, token)
