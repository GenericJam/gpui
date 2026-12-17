defmodule GPUI.DevServer.LiveSocket do
  @moduledoc false
  # The dashboard's LiveView socket; refuses a connect whose session lacks the current
  # run's token (see `GPUI.DevServer.Auth`). Phoenix loads the session only when the
  # connect params carry a CSRF token matching the cookie.

  use Phoenix.LiveView.Socket

  alias GPUI.DevServer.Auth

  @impl Phoenix.Socket
  def connect(_params, socket, connect_info) do
    if Auth.authorized_session?(connect_info[:session]), do: {:ok, socket}, else: :error
  end

  @impl Phoenix.Socket
  def id(socket), do: Phoenix.LiveView.Socket.id(socket)
end
