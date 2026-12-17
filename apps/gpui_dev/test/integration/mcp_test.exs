defmodule GPUI.DevServer.MCPTest do
  use GPUI.TestSupport.DevServer.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias GPUI.DevServer.MCP
  alias GPUI.TestSupport.DevServer.FakeInspector

  @token "test-token"

  @specs [
    %{
      name: "find",
      description: "Elements whose id, label or text contains query.",
      args: %{
        "type" => "object",
        "properties" => %{"query" => %{"type" => "string"}, "window" => %{"type" => "integer"}},
        "required" => ["query"]
      }
    },
    %{
      name: "screenshot",
      description: "PNG of the window.",
      args: %{"type" => "object", "properties" => %{"path" => %{"type" => "string"}}}
    }
  ]

  @png Base.encode64(<<137, 80, 78, 71, 13, 10, 26, 10>>)

  setup do
    previous = Application.get_env(:gpui_dev, :token)
    Application.put_env(:gpui_dev, :token, @token)

    fake =
      FakeInspector.start(fn
        "specs", _args -> {:ok, @specs}
        "find", %{"query" => query} -> {:ok, [%{id: "save", text: query}]}
        "screenshot", %{"path" => path} -> {:ok, %{path: path, width: 10, height: 8}}
        "screenshot", _args -> {:ok, %{png: @png, mime: "image/png", width: 10, height: 8}}
        cmd, _args -> {:error, "unknown command #{inspect(cmd)}"}
      end)

    on_exit(fn ->
      FakeInspector.stop(fake)
      Application.put_env(:gpui_dev, :token, previous)
    end)

    %{fake: fake}
  end

  test "initialize negotiates the protocol version" do
    reply = rpc!("initialize", %{"protocolVersion" => "2025-06-18", "capabilities" => %{}})
    assert reply["result"]["protocolVersion"] == "2025-06-18"
    assert reply["result"]["capabilities"]["tools"]
    assert reply["result"]["serverInfo"]["name"] == "gpui_dev"

    reply = rpc!("initialize", %{"protocolVersion" => "1999-01-01"})
    assert reply["result"]["protocolVersion"] == hd(MCP.versions())
  end

  test "notifications are accepted without a body" do
    conn = post_mcp(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
    assert conn.status == 202
    assert conn.resp_body == ""
  end

  test "ping and unknown methods" do
    assert rpc!("ping", %{})["result"] == %{}
    assert rpc!("resources/list", %{})["error"]["code"] == -32_601
  end

  test "requests without the run's bearer token are refused" do
    message = %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}

    conn = conn(:post, "/mcp", JSON.encode!(message)) |> MCP.Plug.call([])
    assert conn.status == 401
    assert get_resp_header(conn, "www-authenticate") == [~s(Bearer realm="gpui_dev")]

    assert post_mcp(message, token: "wrong").status == 401
  end

  test "browser requests from another origin are refused" do
    conn =
      conn(:post, "/mcp", JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}))
      |> put_req_header("origin", "http://evil.example")
      |> authorize(@token)
      |> MCP.Plug.call([])

    assert conn.status == 403
  end

  test "there is no server-initiated stream" do
    conn = conn(:get, "/mcp") |> authorize(@token) |> MCP.Plug.call([])
    assert conn.status == 405
  end

  test "an unsupported MCP-Protocol-Version header is a bad request" do
    conn =
      conn(:post, "/mcp", JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}))
      |> put_req_header("mcp-protocol-version", "1999-01-01")
      |> authorize(@token)
      |> MCP.Plug.call([])

    assert conn.status == 400
  end

  test "malformed JSON is a JSON-RPC parse error" do
    conn = conn(:post, "/mcp", "{nope") |> authorize(@token) |> MCP.Plug.call([])
    assert conn.status == 400
    assert JSON.decode!(conn.resp_body)["error"]["code"] == -32_700
  end

  test "tools/list has the host tools and one tool per app command" do
    tools = rpc!("tools/list", %{})["result"]["tools"]
    names = Enum.map(tools, & &1["name"])

    assert ~w(apps launch stop restart output find screenshot) -- names == []

    find = Enum.find(tools, &(&1["name"] == "find"))
    assert find["description"] =~ "contains query"
    assert find["inputSchema"]["required"] == ["query"]
    assert find["inputSchema"]["properties"]["query"] == %{"type" => "string"}
    assert find["inputSchema"]["properties"]["app"]["type"] == "string"
    assert_received {:inspector_request, "specs", _}
  end

  test "tools/call routes to the selected app without the app argument", %{fake: fake} do
    result = call!("find", %{"query" => "Save", "app" => fake.app})

    assert result["isError"] == false
    assert [%{"type" => "text", "text" => text}] = result["content"]
    assert JSON.decode!(text) == [%{"id" => "save", "text" => "Save"}]
    assert_received {:inspector_request, "find", %{"query" => "Save"} = args}
    refute Map.has_key?(args, "app")
  end

  test "a screenshot without a path is image content", %{fake: fake} do
    result = call!("screenshot", %{"app" => fake.app})

    assert [image, text] = result["content"]
    assert image == %{"type" => "image", "data" => @png, "mimeType" => "image/png"}
    assert JSON.decode!(text["text"]) == %{"width" => 10, "height" => 8}

    result = call!("screenshot", %{"app" => fake.app, "path" => "/tmp/shot.png"})
    assert [%{"type" => "text", "text" => text}] = result["content"]
    assert JSON.decode!(text)["path"] == "/tmp/shot.png"
  end

  test "an app's error is a tool error carrying its message", %{fake: fake} do
    message = %{"jsonrpc" => "2.0", "id" => 7, "method" => "tools/call"}
    params = %{"name" => "settle", "arguments" => %{"app" => fake.app}}

    FakeInspector.stop(fake)

    failing =
      FakeInspector.start(fn _cmd, _args -> {:error, "settle timed out"} end, app: fake.app)

    on_exit(fn -> FakeInspector.stop(failing) end)

    reply = post_mcp(Map.put(message, "params", params)).resp_body |> JSON.decode!()
    assert reply["result"]["isError"] == true
    assert [%{"type" => "text", "text" => "settle timed out"}] = reply["result"]["content"]
  end

  test "an unknown tool is an invalid-params error", %{fake: fake} do
    reply = rpc!("tools/call", %{"name" => "no_such_tool", "arguments" => %{"app" => fake.app}})
    assert reply["error"]["code"] == -32_602
  end

  test "a tool call for an app that isn't running is a tool error" do
    result = call!("find", %{"query" => "x", "app" => "NoSuchApp#{System.unique_integer()}"})
    assert result["isError"] == true
    assert [%{"text" => text}] = result["content"]
    assert text =~ "no running GPUI app"
  end

  test "host tools: apps lists the inspectable app", %{fake: fake} do
    [%{"text" => text}] = call!("apps", %{})["content"]
    assert Enum.any?(JSON.decode!(text), &(&1["app"] == fake.app and &1["launched"] == false))
  end

  test "batches answer every request" do
    replies =
      post_mcp([
        %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"},
        %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
        %{"jsonrpc" => "2.0", "id" => 2, "method" => "ping"}
      ]).resp_body
      |> JSON.decode!()

    assert Enum.map(replies, & &1["id"]) == [1, 2]
  end

  defp call!(name, arguments),
    do: rpc!("tools/call", %{"name" => name, "arguments" => arguments})["result"]

  defp rpc!(method, params) do
    conn = post_mcp(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    assert conn.status == 200
    assert get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]
    JSON.decode!(conn.resp_body)
  end

  defp post_mcp(message, opts \\ []) do
    conn(:post, "/mcp", JSON.encode!(message))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
    |> authorize(Keyword.get(opts, :token, @token))
    |> MCP.Plug.call([])
  end

  defp authorize(conn, token), do: put_req_header(conn, "authorization", "Bearer #{token}")
end
