defmodule GPUI.Inspector.ClientTest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector.{Client, Server}

  test "endpoints lists applications that answer and removes the files of ones that died" do
    {:ok, live} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, live_port} = :inet.port(live)
    # A port nothing listens on any more, as an application that died leaves it.
    {:ok, dead} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, dead_port} = :inet.port(dead)
    :gen_tcp.close(dead)

    id = System.unique_integer([:positive])
    live_file = endpoint_file!("client-test-live-#{id}.json", live_port, id)
    dead_file = endpoint_file!("client-test-dead-#{id}.json", dead_port, id)

    on_exit(fn ->
      :gen_tcp.close(live)
      File.rm(live_file)
      File.rm(dead_file)
    end)

    files = Enum.map(Client.endpoints(), & &1["file"])

    assert live_file in files
    refute dead_file in files
    refute File.exists?(dead_file)
  end

  defp endpoint_file!(name, port, id) do
    File.mkdir_p!(Server.directory())
    file = Path.join(Server.directory(), name)

    File.write!(
      file,
      JSON.encode!(%{
        port: port,
        token: "client-test",
        app: "ClientTest#{id}",
        os_pid: System.pid(),
        cwd: File.cwd!(),
        started_at: DateTime.utc_now()
      })
    )

    file
  end
end
