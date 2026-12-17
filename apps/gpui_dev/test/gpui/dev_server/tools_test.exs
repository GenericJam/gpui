defmodule GPUI.DevServer.ToolsTest do
  use ExUnit.Case, async: true

  alias GPUI.DevServer.Tools

  test "an inspector command spec becomes an MCP tool with an app argument" do
    spec = %{
      "name" => "click",
      "description" => "Click a target.",
      "args" => %{
        "type" => "object",
        "properties" => %{"target" => %{"type" => ["string", "array"]}},
        "required" => ["target"]
      }
    }

    assert %{
             "name" => "click",
             "description" => "Click a target.",
             "inputSchema" => %{
               "type" => "object",
               "properties" => %{"target" => %{"type" => ["string", "array"]}, "app" => app},
               "required" => ["target"]
             }
           } = Tools.app_tool(spec)

    assert app["type"] == "string"
  end

  test "a command without arguments still gets an object schema" do
    assert %{"inputSchema" => %{"type" => "object", "properties" => %{"app" => _}}} =
             Tools.app_tool(%{"name" => "settle", "description" => "Wait.", "args" => %{}})
  end

  test "the server's own inspector specs all map to valid tools" do
    for spec <- GPUI.Inspector.Server.specs() |> JSON.encode!() |> JSON.decode!() do
      tool = Tools.app_tool(spec)
      assert is_binary(tool["name"]) and tool["description"] not in [nil, ""]
      assert tool["inputSchema"]["type"] == "object"
    end
  end
end
