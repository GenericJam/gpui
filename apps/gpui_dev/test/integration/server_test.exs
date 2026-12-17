defmodule GPUI.DevServer.ServerTest do
  use ExUnit.Case, async: false

  @moduletag :capture_log

  setup do
    {:ok, _} = Application.ensure_all_started(:inets)

    file =
      Path.join(System.tmp_dir!(), "gpui-dev-server-#{System.unique_integer([:positive])}.json")

    on_exit(fn -> File.rm(file) end)
    {:ok, sup, info} = GPUI.DevServer.start(port: 0, token: "server-test-token", file: file)
    Process.unlink(sup)
    on_exit(fn -> Supervisor.stop(sup) end)
    %{info: info, connection_file: file}
  end

  test "writes how to reach it to the connection file", %{info: info, connection_file: file} do
    details = file |> File.read!() |> JSON.decode!()

    assert details["mcp_url"] == "http://127.0.0.1:#{info.port}/mcp"
    assert details["token"] == "server-test-token"
    assert details["os_pid"] == System.pid()

    assert GPUI.DevServer.instructions(info) =~
             ~s(claude mcp add --transport http gpui #{info.mcp_url} --header "Authorization: Bearer server-test-token")
  end

  test "answers MCP over HTTP with the bearer token", %{info: info} do
    body =
      JSON.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{protocolVersion: "2025-06-18"}
      })

    {:ok, {{_, 200, _}, _headers, reply}} =
      :httpc.request(
        :post,
        {~c"#{info.mcp_url}", [{~c"authorization", ~c"Bearer server-test-token"}],
         ~c"application/json", body},
        [],
        body_format: :binary
      )

    assert JSON.decode!(reply)["result"]["protocolVersion"] == "2025-06-18"

    {:ok, {{_, 401, _}, _headers, _body}} =
      :httpc.request(:post, {~c"#{info.mcp_url}", [], ~c"application/json", body}, [], [])
  end

  test "streams a window's frames as multipart PNG parts", %{info: info} do
    png = <<137, 80, 78, 71, 13, 10, 26, 10, "frame">>

    fake =
      GPUI.TestSupport.DevServer.FakeInspector.start(fn "screenshot", %{"window" => 3} ->
        {:ok, %{png: Base.encode64(png), mime: "image/png", width: 1, height: 1}}
      end)

    on_exit(fn -> GPUI.TestSupport.DevServer.FakeInspector.stop(fake) end)

    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", info.port, [:binary, active: false])

    :ok =
      :gen_tcp.send(socket, [
        "GET /stream?app=#{fake.app}&window=3&fps=10 HTTP/1.1\r\n",
        "host: 127.0.0.1\r\nauthorization: Bearer server-test-token\r\n\r\n"
      ])

    received =
      receive_until(socket, "", fn data -> match?([_, _ | _], :binary.matches(data, "frame")) end)

    :gen_tcp.close(socket)

    assert received =~ "HTTP/1.1 200"
    assert received =~ "multipart/x-mixed-replace; boundary=gpui-frame"

    assert received =~
             "--gpui-frame\r\nContent-Type: image/png\r\nContent-Length: 13\r\n\r\n" <> png
  end

  test "the dashboard needs the run's token, then a session", %{info: info} do
    {:ok, {{_, 401, _}, _, _}} = :httpc.request(:get, {~c"#{info.url}/", []}, [], [])

    {:ok, {{_, 302, _}, headers, _}} =
      :httpc.request(:get, {~c"#{info.dashboard_url}", []}, [autoredirect: false], [])

    cookie =
      headers
      |> List.keyfind(~c"set-cookie", 0)
      |> elem(1)
      |> to_string()
      |> String.split(";")
      |> hd()

    {:ok, {{_, 200, _}, _, page}} =
      :httpc.request(:get, {~c"#{info.url}/", [{~c"cookie", ~c"#{cookie}"}]}, [],
        body_format: :binary
      )

    assert page =~ "GPUI Dev"
    assert page =~ "Launch"
  end

  defp receive_until(socket, acc, done?) do
    if done?.(acc) do
      acc
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
      receive_until(socket, acc <> data, done?)
    end
  end
end
