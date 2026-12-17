defmodule GPUI.DevServer.TraceFiles do
  @moduledoc false
  # Serves trace directories (`GPUI.DevServer.Traces`): `GET /traces/ID/index.html` is
  # the trace's viewer (rendered from trace.jsonl while it is still recording), and the
  # screenshots, trace.jsonl and flow.json next to it are served as they are.

  @behaviour Plug

  import Plug.Conn

  alias GPUI.DevServer.Traces
  alias GPUI.Inspector.Trace

  @types %{
    ".html" => "text/html",
    ".png" => "image/png",
    ".json" => "application/json",
    ".jsonl" => "text/plain"
  }

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{method: "GET", path_info: [id | rest]} = conn, _opts) do
    with {:ok, dir} <- Traces.lookup(id),
         {:ok, rest} <- safe(rest) do
      serve(conn, id, dir, rest)
    else
      _ -> not_found(conn)
    end
  end

  def call(conn, _opts), do: not_found(conn)

  defp serve(conn, id, _dir, []),
    do: conn |> put_resp_header("location", "/traces/#{id}/index.html") |> send_resp(302, "")

  defp serve(conn, _id, dir, ["index.html"] = rest) do
    path = Path.join([dir | rest])

    if File.regular?(path) do
      send_path(conn, path)
    else
      case Trace.render_html(dir) do
        {:ok, html} -> conn |> put_resp_content_type("text/html") |> send_resp(200, html)
        {:error, _} -> not_found(conn)
      end
    end
  end

  defp serve(conn, _id, dir, rest) do
    path = Path.join([dir | rest])
    if File.regular?(path), do: send_path(conn, path), else: not_found(conn)
  end

  defp send_path(conn, path) do
    type = Map.get(@types, Path.extname(path), "application/octet-stream")

    conn
    |> put_resp_content_type(type)
    |> put_resp_header("cache-control", "no-cache")
    |> send_file(200, path)
  end

  # Path segments that stay inside the trace directory.
  defp safe(segments) do
    if Enum.all?(
         segments,
         &(&1 not in ["", ".", ".."] and not String.contains?(&1, ["/", "\\", <<0>>]))
       ),
       do: {:ok, segments},
       else: :error
  end

  defp not_found(conn),
    do: conn |> put_resp_content_type("text/plain") |> send_resp(404, "no such trace file\n")
end
