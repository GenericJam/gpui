defmodule GPUI.DevServer.Router do
  @moduledoc false

  use Phoenix.Router, helpers: false
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
    plug(:put_root_layout, html: {GPUI.DevServer.Layouts, :root})
  end

  forward("/stream", GPUI.DevServer.FrameStream)
  forward("/traces", GPUI.DevServer.TraceFiles)

  scope "/" do
    pipe_through(:browser)
    live("/", GPUI.DevServer.DashboardLive)
  end
end
