defmodule GPUI.DevServer.Tools do
  @moduledoc false
  # The MCP tools: host tools that manage application processes, and one tool per
  # inspector command, described by the application's own `specs` command.

  alias GPUI.DevServer.{Apps, Launcher, Traces}
  alias GPUI.Inspector.Client

  @app_arg %{
    "type" => "string",
    "description" =>
      "Which app: a handle from `apps` (e.g. \"app-1\"), an OS pid, or part of the app module's name. Default: the most recently started app."
  }

  @launched_arg %{
    "type" => "string",
    "description" =>
      "Handle of an app this server launched (from `launch` or `apps`). Default: the most recently launched app that is still running, else the most recently launched one."
  }

  @host_tools [
    %{
      "name" => "apps",
      "description" =>
        "List the GPUI apps this server can drive: the ones it launched (with status starting/running/exited/stopped) and any other app running with GPUI_INSPECT=1. Each has a `handle` to pass as `app` to the other tools.",
      "inputSchema" => %{"type" => "object", "properties" => %{}}
    },
    %{
      "name" => "launch",
      "description" =>
        "Start a GPUI app as a child process with inspection turned on (GPUI_INSPECT=1) and wait until it can be driven. Returns its handle and status; on failure returns its output. stdout/stderr are captured (see `output`). Example: {\"command\": \"mix run --no-halt priv/my_app.exs\"}.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "command" => %{
            "type" => "string",
            "description" =>
              "Command line, split like a shell would (no pipes or redirection). Default: \"mix run --no-halt\"."
          },
          "cwd" => %{
            "type" => "string",
            "description" => "Working directory. Default: the directory the server runs in."
          },
          "env" => %{
            "type" => "object",
            "additionalProperties" => %{"type" => "string"},
            "description" => "Extra environment variables, e.g. {\"MIX_ENV\": \"dev\"}."
          },
          "headless" => %{
            "type" => "boolean",
            "description" =>
              "Run the app headless (GPUI_HEADLESS=1): its windows never appear on the user's screen or take focus, and the user's mouse and keyboard can't reach them, while every inspector tool works as usual. Prefer it unless the user wants to watch. `restart` keeps it."
          },
          "name" => %{
            "type" => "string",
            "description" => "Handle for the app. Default: app-1, app-2, ..."
          },
          "timeout" => %{
            "type" => "integer",
            "description" =>
              "Milliseconds to wait for the app to become drivable (compiling can take minutes). Default 120000. On timeout it keeps starting; poll `apps`."
          }
        }
      }
    },
    %{
      "name" => "stop",
      "description" =>
        "Stop a launched app (asks it to shut down, then kills it after 5 s). Its output stays readable with `output`.",
      "inputSchema" => %{"type" => "object", "properties" => %{"app" => @launched_arg}}
    },
    %{
      "name" => "restart",
      "description" =>
        "Stop a launched app and start it again with the same command, waiting until it can be driven. Use after editing code that `reload` can't pick up.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "app" => @launched_arg,
          "timeout" => %{
            "type" => "integer",
            "description" => "Milliseconds to wait. Default 120000."
          }
        }
      }
    },
    %{
      "name" => "output",
      "description" =>
        "Read a launched app's captured stdout/stderr (compile errors, crashes, IO.puts). Without `since`: the last `limit` lines. With `since` (a `next` mark from an earlier call): the lines after it. Returns {lines, next, status, exit_status, crash}. When the app died (a non-zero exit it wasn't asked for), crash says how: exit (status or signal), summary (e.g. the native panic's message and where), reports (each panic or fatal signal with its thread and backtrace), files (GPUI's crash reports), system_report (macOS) or hint (Linux coredumpctl), and trace: the last step of a trace it was recording, with the trace's index.html.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "app" => @launched_arg,
          "since" => %{
            "type" => "integer",
            "description" => "Mark from a previous call's `next`."
          },
          "limit" => %{"type" => "integer", "description" => "Most lines to return. Default 200."}
        }
      }
    }
  ]

  # `specs` is how the tools below are described, not a tool itself.
  @not_app_tools ["specs" | Enum.map(@host_tools, & &1["name"])]

  @doc """
  The tool definitions: the host tools, then one per command of the running app (or,
  when no app runs, of the `GPUI.Inspector.Server` this server was built with).
  """
  @spec list() :: [map()]
  def list do
    app_tools = for spec <- specs(), spec["name"] not in @not_app_tools, do: app_tool(spec)
    @host_tools ++ app_tools
  end

  @doc "An MCP tool definition for one inspector command spec; adds the `app` argument."
  @spec app_tool(map()) :: map()
  def app_tool(spec) do
    schema = spec["args"] || %{"type" => "object"}
    properties = Map.put(schema["properties"] || %{}, "app", @app_arg)

    %{
      "name" => spec["name"],
      "description" => spec["description"],
      "inputSchema" => schema |> Map.put("type", "object") |> Map.put("properties", properties)
    }
  end

  defp specs do
    with {:ok, endpoint} <- Apps.endpoint(nil),
         {:ok, [_ | _] = specs} <-
           Client.request(endpoint, "specs", %{}, 10_000, trace: false) do
      specs
    else
      _no_app -> local_specs()
    end
  end

  defp local_specs,
    do: GPUI.Inspector.Server.specs() |> JSON.encode!() |> JSON.decode!()

  @doc """
  Calls tool `name`: `{:ok, content}` with MCP content blocks, or `{:error, message}`
  for a tool error. `:unknown` when no such tool exists.
  """
  @spec call(String.t(), map()) :: {:ok, [map()]} | {:error, String.t()} | :unknown
  def call("apps", _args), do: ok(Apps.list())

  def call("launch", args), do: args |> Launcher.launch() |> result()
  def call("stop", args), do: with_handle(args, &Launcher.stop/1)

  def call("restart", args),
    do: with_handle(args, &Launcher.restart(&1, args["timeout"]))

  def call("output", args),
    do: with_handle(args, &Launcher.output(&1, args["since"], args["limit"]))

  def call(name, args) when is_binary(name) do
    {app, args} = Map.pop(args, "app")

    with {:ok, endpoint} <- Apps.endpoint(app) do
      reply = Client.request(endpoint, name, args)
      remember_trace(name, reply)
      result(reply)
    end
    |> case do
      {:error, "unknown command" <> _} -> :unknown
      other -> other
    end
  end

  # Traces recorded through these tools show up on the dashboard wherever they were written.
  defp remember_trace(name, {:ok, %{"dir" => dir}})
       when name in ["trace_start", "trace_stop"] and is_binary(dir),
       do: Traces.register(dir)

  defp remember_trace("run_flow", {:ok, %{"trace" => %{"dir" => dir}}}) when is_binary(dir),
    do: Traces.register(dir)

  defp remember_trace(_name, _reply), do: :ok

  defp with_handle(%{"app" => handle}, fun) when is_binary(handle) and handle != "",
    do: handle |> fun.() |> result()

  defp with_handle(_args, fun) do
    case Launcher.latest() do
      {:ok, handle} -> with_handle(%{"app" => handle}, fun)
      {:error, message} -> {:error, message}
    end
  end

  defp result({:ok, value}), do: ok(value)
  defp result({:error, message}), do: {:error, message}

  # A PNG in a result (a screenshot without a path) becomes image content; the rest of
  # the result stays text.
  defp ok(%{"png" => png} = value) when is_binary(png) do
    rest = Map.drop(value, ["png", "mime"])

    {:ok,
     [
       %{"type" => "image", "data" => png, "mimeType" => value["mime"] || "image/png"},
       text(rest)
     ]}
  end

  defp ok(value), do: {:ok, [text(value)]}

  defp text(value), do: %{"type" => "text", "text" => GPUI.Inspector.Server.encode!(value)}
end
