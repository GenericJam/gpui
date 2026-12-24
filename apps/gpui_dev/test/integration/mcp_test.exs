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

  describe "masked inputs through MCP" do
    defmodule MaskedDisplay do
      @behaviour GPUI.Display

      @impl GPUI.Display
      defdelegate start_link(opts), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate sync(display, snapshot), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate drain_events(display), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate inject_event(display, event), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate presentation_capabilities(display), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate frame_token(display, window_id), to: GPUI.Test.Display

      @impl GPUI.Display
      def inspect_layout(_display, window_id) do
        {:ok,
         %{
           window_id: window_id,
           frame: System.unique_integer([:positive, :monotonic]),
           newly_enabled: false,
           width: 400.0,
           height: 200.0,
           elements: [
             %{
               id: nil,
               index: 1,
               tag: "div",
               x: 0.0,
               y: 0.0,
               width: 400.0,
               height: 200.0,
               order: 0,
               features: []
             },
             %{
               id: "password",
               index: 2,
               tag: "ui_input",
               x: 10.0,
               y: 10.0,
               width: 200.0,
               height: 30.0,
               order: 1,
               features: ["focus"],
               focused: true
             }
           ]
         }}
      end

      @impl GPUI.Display
      def inject_input(_display, _window_id, input) do
        runtime = :persistent_term.get({__MODULE__, :runtime})

        case input do
          %{kind: "key", key: "secondary-a"} ->
            :persistent_term.put({__MODULE__, :selected}, true)

          %{kind: "text", key: char} ->
            selected = :persistent_term.get({__MODULE__, :selected}, false)
            :persistent_term.put({__MODULE__, :selected}, false)
            current = if selected, do: "", else: GPUI.Inspector.assigns(runtime).password

            GPUI.Runtime.dispatch_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_changed",
              value: current <> char,
              masked: true
            })

          _other ->
            :ok
        end

        :ok
      end
    end

    defmodule MaskedView do
      use GPUI.View

      @impl GPUI.View
      def render(assigns) do
        %GPUI.Element{
          type: :div,
          attrs: [],
          children: [
            %GPUI.Element{
              type: :ui_input,
              attrs: [
                id: "password",
                label: "Password",
                value: assigns.password,
                masked: true,
                "phx-change": "pw_changed"
              ]
            }
          ]
        }
      end

      @impl GPUI.View
      def handle_event("pw_changed", %{value: value}, assigns),
        do: {:noreply, %{assigns | password: value}}
    end

    defmodule MaskedApp do
      use GPUI.Application

      @impl GPUI.Application
      def mount(_args), do: {:ok, [window("Secret", do: root(MaskedView, password: "init-pw"))]}
    end

    test "MCP replies never leak masked input values and run_flow enforces secrets" do
      :persistent_term.put({MaskedDisplay, :selected}, false)

      runtime =
        start_supervised!({GPUI.Runtime, app: MaskedApp, display: MaskedDisplay, name: nil})

      :persistent_term.put({MaskedDisplay, :runtime}, runtime)
      app_name = inspect(MaskedApp)

      {:ok, server} = GenServer.start(GPUI.Inspector.Server, runtime: runtime, app: MaskedApp)

      on_exit(fn ->
        try do
          if Process.alive?(server), do: GenServer.stop(server)
        catch
          :exit, _ -> :ok
        end
      end)

      assert is_pid(server)

      for {tool, args} <- [
            {"layout", %{"app" => app_name}},
            {"find", %{"query" => "password", "app" => app_name}},
            {"tree", %{"app" => app_name}},
            {"aria_snapshot", %{"app" => app_name}}
          ] do
        reply = call!(tool, args)
        assert reply["isError"] == false
        refute inspect(reply) =~ "init-pw"
      end

      fill_reply =
        call!("fill", %{"target" => "password", "text" => "mcp-secret", "app" => app_name})

      assert fill_reply["isError"] == false
      refute inspect(fill_reply) =~ "mcp-secret"
      assert GPUI.Inspector.assigns(runtime).password == "mcp-secret"

      events_reply = call!("events", %{"app" => app_name})
      assert events_reply["isError"] == false
      refute inspect(events_reply) =~ "mcp-secret"
      assert inspect(events_reply) =~ "[masked]"

      expect_reply =
        call!("expect", %{
          "target" => "password",
          "value" => "mcp-secret",
          "timeout" => 50,
          "app" => app_name
        })

      assert expect_reply["isError"] == true
      refute inspect(expect_reply) =~ "mcp-secret"

      placeholder_steps = [
        %{"cmd" => "fill", "args" => %{"target" => "password", "secret" => "password"}}
      ]

      missing_secret =
        call!("run_flow", %{"steps" => placeholder_steps, "health" => false, "app" => app_name})

      assert missing_secret["isError"] == true
      assert inspect(missing_secret) =~ "password"

      supplied_secret =
        call!("run_flow", %{
          "steps" => placeholder_steps,
          "health" => false,
          "secrets" => %{"password" => "replayed-pw"},
          "app" => app_name
        })

      assert supplied_secret["isError"] == false
      refute inspect(supplied_secret) =~ "replayed-pw"
      assert GPUI.Inspector.assigns(runtime).password == "replayed-pw"
    end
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
