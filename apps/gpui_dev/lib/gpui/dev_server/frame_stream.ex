defmodule GPUI.DevServer.FrameStream do
  @moduledoc false
  # Live window frames over HTTP: `GET /stream?app=HANDLE&window=ID&fps=4` answers a
  # `multipart/x-mixed-replace` stream of PNG frames (the MJPEG technique, which browsers
  # show in an `<img>`), captured with the application's `screenshot` command. Ends when
  # the client goes away or the application stops answering.

  @behaviour Plug

  import Plug.Conn

  alias GPUI.DevServer.Apps
  alias GPUI.Inspector.Client

  @boundary "gpui-frame"
  @max_fps 15

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn = fetch_query_params(conn)
    params = conn.query_params
    interval = div(1_000, fps(params["fps"]))

    case Apps.endpoint(params["app"]) do
      {:ok, endpoint} ->
        conn
        |> put_resp_header("cache-control", "no-cache, no-store")
        |> put_resp_content_type("multipart/x-mixed-replace; boundary=#{@boundary}", nil)
        |> send_chunked(200)
        |> frames(endpoint, window(params["window"]), interval)

      {:error, message} ->
        conn |> put_resp_content_type("text/plain") |> send_resp(404, message <> "\n")
    end
  end

  @doc "One PNG frame of `window` (nil: the app's main window) of the app at `endpoint`."
  @spec capture(Client.endpoint(), integer() | nil) :: {:ok, binary()} | {:error, String.t()}
  def capture(endpoint, window) do
    args = if window, do: %{"window" => window}, else: %{}

    with {:ok, %{"png" => png}} <-
           Client.request(endpoint, "screenshot", args, 10_000, trace: false),
         {:ok, bytes} <- Base.decode64(png) do
      {:ok, bytes}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _other -> {:error, "the app returned no image"}
    end
  end

  defp frames(conn, endpoint, window, interval) do
    started = System.monotonic_time(:millisecond)

    with {:ok, png} <- capture(endpoint, window),
         {:ok, conn} <- chunk(conn, part(png)) do
      elapsed = System.monotonic_time(:millisecond) - started
      Process.sleep(max(interval - elapsed, 0))
      frames(conn, endpoint, window, interval)
    else
      _closed_or_gone -> conn
    end
  end

  defp part(png) do
    [
      "--",
      @boundary,
      "\r\nContent-Type: image/png\r\nContent-Length: ",
      Integer.to_string(byte_size(png)),
      "\r\n\r\n",
      png,
      "\r\n"
    ]
  end

  defp fps(nil), do: 4

  defp fps(text) do
    case Integer.parse(text) do
      {n, ""} when n > 0 -> min(n, @max_fps)
      _ -> 4
    end
  end

  defp window(nil), do: nil

  defp window(text) do
    case Integer.parse(text) do
      {n, ""} -> n
      _ -> nil
    end
  end
end
