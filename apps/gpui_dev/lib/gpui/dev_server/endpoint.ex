defmodule GPUI.DevServer.Endpoint do
  @moduledoc false

  use Phoenix.Endpoint, otp_app: :gpui_dev

  socket("/live", GPUI.DevServer.LiveSocket,
    websocket: [connect_info: [session: {__MODULE__, :session_options, []}]]
  )

  # The MCP endpoint authenticates with its bearer token and reads its own body.
  plug(GPUI.DevServer.MCP.Plug)

  plug(Plug.RequestId)
  plug(:session)

  # Everything below, static assets included, needs the run's access token.
  plug(GPUI.DevServer.Auth)

  plug(Plug.Static, at: "/assets/phoenix", from: {:phoenix, "priv/static"}, gzip: false)
  plug(Plug.Static, at: "/assets/plv", from: {:phoenix_live_view, "priv/static"}, gzip: false)

  plug(GPUI.DevServer.Router)

  @doc false
  # The cookie is signed with the per-run `secret_key_base`. Browsers share cookies
  # across ports, so the key carries the port.
  @spec session_options() :: keyword()
  def session_options do
    [store: :cookie, key: "_gpui_dev_#{config(:http)[:port]}", signing_salt: "gpui_dev"]
  end

  defp session(conn, _opts), do: Plug.Session.call(conn, Plug.Session.init(session_options()))
end
