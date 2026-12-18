defmodule GPUI.DevServer do
  @moduledoc """
  The development server for GPUI applications that `mix gpui.server` starts.

  It listens on `127.0.0.1` and serves:

    * `/mcp` — a [Model Context Protocol](https://modelcontextprotocol.io) endpoint
      (Streamable HTTP, JSON-RPC 2.0) that lets an agent launch, stop and restart GPUI
      applications, read their output, and drive and inspect their windows with every
      `GPUI.Inspector` command (`find`, `click`, `type`, `screenshot`, ...). It needs
      `Authorization: Bearer <token>`.
    * `/` — a dashboard (Phoenix LiveView) with the running applications, their windows'
      screenshots or a live view, recent events, logs and process output.
    * `/stream?app=HANDLE&window=ID&fps=4` — a window's frames as a
      `multipart/x-mixed-replace` PNG stream.
    * `/traces/ID/index.html` — a trace's viewer (`GPUI.Inspector.Trace`) and its
      screenshots, for the traces the dashboard lists.

  Applications are reached through their inspector endpoints (`GPUI.Inspector.Server`,
  turned on by `GPUI_INSPECT=1`), so everything works the same on macOS, Windows and
  Linux. Applications the server launches get that environment automatically; any other
  application started with `GPUI_INSPECT=1` is found too.

  On start the server writes its URL and token to `connection_file/0` (owner-only), so an
  agent on the same machine can find it.

  It serves HTTP with [Bandit](https://hex.pm/packages/bandit), an optional dependency of
  `gpui_dev` (the other `gpui_dev` tasks don't need it): an application that depends on
  `gpui_dev` and runs the server adds `{:bandit, "~> 1.5", only: :dev}` to its own deps.
  """

  alias GPUI.DevServer.{Auth, Endpoint}

  @default_port 4050

  @type info :: %{
          port: :inet.port_number(),
          token: String.t(),
          url: String.t(),
          mcp_url: String.t(),
          dashboard_url: String.t(),
          file: Path.t()
        }

  @doc "The port `mix gpui.server` listens on unless told otherwise."
  @spec default_port() :: :inet.port_number()
  def default_port, do: @default_port

  @doc """
  Where the running server's connection details are written: `GPUI_DEV_SERVER_FILE`, or
  `server.json` under the user cache directory's `gpui/dev`.
  """
  @spec connection_file() :: Path.t()
  def connection_file do
    case System.get_env("GPUI_DEV_SERVER_FILE") do
      path when path not in [nil, ""] -> path
      _ -> Path.join([:filename.basedir(:user_cache, "gpui"), "dev", "server.json"])
    end
  end

  @doc """
  Starts the server under a supervisor linked to the caller.

  Options: `:port` (`0` picks a free one; default #{@default_port}), `:token` (default:
  random), `:file` (default `connection_file/0`; `false` writes none).
  """
  @spec start(keyword()) :: {:ok, pid(), info()} | {:error, term()}
  def start(opts \\ []) do
    if Code.ensure_loaded?(Bandit.PhoenixAdapter),
      do: serve(opts),
      else: {:error, :bandit_missing}
  end

  defp serve(opts) do
    token = opts[:token] || Auth.generate_token()
    Application.put_env(:gpui_dev, :token, token)

    Application.put_env(
      :gpui_dev,
      Endpoint,
      endpoint_config(Keyword.get(opts, :port, @default_port))
    )

    unless Application.get_env(:phoenix, :json_library),
      do: Application.put_env(:phoenix, :json_library, JSON)

    with {:ok, _started} <- Application.ensure_all_started(:gpui_dev),
         {:ok, sup} <-
           Supervisor.start_link(children(),
             strategy: :rest_for_one,
             name: GPUI.DevServer.Supervisor
           ),
         {:ok, {_ip, port}} <- Endpoint.server_info(:http) do
      info = info(port, token, Keyword.get(opts, :file, connection_file()))
      if info.file, do: write_connection_file(info)
      {:ok, sup, info}
    end
  end

  @doc "How to connect an agent to the server described by `info`, for printing."
  @spec instructions(info()) :: String.t()
  def instructions(info) do
    config =
      JSON.encode!(%{
        mcpServers: %{
          gpui: %{
            type: "http",
            url: info.mcp_url,
            headers: %{Authorization: "Bearer #{info.token}"}
          }
        }
      })

    """
    GPUI dev server
      Dashboard: #{info.dashboard_url}
      MCP:       #{info.mcp_url}  (Authorization: Bearer #{info.token})

    Connect Claude Code:
      claude mcp add --transport http gpui #{info.mcp_url} --header "Authorization: Bearer #{info.token}"

    Other MCP clients (Streamable HTTP):
      #{config}
    #{if info.file, do: "\nConnection details: #{info.file}\n", else: ""}\
    """
  end

  defp children do
    [
      {Phoenix.PubSub, name: GPUI.DevServer.PubSub},
      GPUI.DevServer.Traces,
      GPUI.DevServer.Launcher,
      Endpoint
    ]
  end

  defp endpoint_config(port) do
    [
      adapter: Bandit.PhoenixAdapter,
      http: [ip: {127, 0, 0, 1}, port: port],
      url: [host: "127.0.0.1"],
      check_origin: ["//127.0.0.1", "//localhost"],
      server: true,
      log_access_url: false,
      pubsub_server: GPUI.DevServer.PubSub,
      render_errors: [formats: [html: GPUI.DevServer.ErrorView], layout: false],
      live_view: [signing_salt: "gpui_dev_live"],
      secret_key_base: Auth.generate_secret_key_base()
    ]
  end

  defp info(port, token, file) do
    base = "http://127.0.0.1:#{port}"

    %{
      port: port,
      token: token,
      url: base,
      mcp_url: base <> "/mcp",
      dashboard_url: Auth.url_with_token(base, token),
      file: file || nil
    }
  end

  defp write_connection_file(info) do
    File.mkdir_p!(Path.dirname(info.file))

    body =
      JSON.encode!(%{
        url: info.url,
        mcp_url: info.mcp_url,
        dashboard_url: info.dashboard_url,
        token: info.token,
        port: info.port,
        os_pid: System.pid(),
        cwd: File.cwd!(),
        started_at: DateTime.utc_now()
      })

    File.write!(info.file, body)
    File.chmod(info.file, 0o600)
  end
end
