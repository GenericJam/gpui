defmodule GPUI.DevServer.MCP.Plug do
  @moduledoc false
  # The MCP Streamable HTTP transport at `/mcp`: JSON-RPC messages are POSTed and
  # answered with a JSON body (202 for notifications). There is no server-initiated
  # stream, so GET and DELETE are 405. Requests need `Authorization: Bearer <token>`; a
  # browser `Origin` other than localhost is refused (DNS rebinding). Other paths pass
  # through untouched.

  @behaviour Plug

  import Plug.Conn

  alias GPUI.DevServer.{Auth, MCP}

  @max_body 16_000_000

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["mcp"]} = conn, _opts) do
    cond do
      not local_origin?(conn) ->
        conn |> plain(403, "Forbidden origin\n") |> halt()

      not Auth.bearer?(conn) ->
        conn |> unauthorized() |> halt()

      not known_version?(conn) ->
        conn |> plain(400, "Unsupported MCP-Protocol-Version\n") |> halt()

      conn.method == "POST" ->
        conn |> post() |> halt()

      true ->
        conn |> put_resp_header("allow", "POST") |> plain(405, "Method not allowed\n") |> halt()
    end
  end

  def call(conn, _opts), do: conn

  defp post(conn) do
    case read_body(conn, length: @max_body) do
      {:ok, body, conn} -> respond(conn, decode(body))
      {:more, _partial, conn} -> plain(conn, 413, "Request too large\n")
      {:error, _reason} -> plain(conn, 400, "Unreadable body\n")
    end
  end

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> :parse_error
    end
  end

  defp respond(conn, :parse_error), do: json(conn, 400, MCP.error(nil, -32_700, "parse error"))

  defp respond(conn, [_ | _] = batch) do
    case batch |> Enum.map(&MCP.handle/1) |> Enum.reject(&is_nil/1) do
      [] -> send_resp(conn, 202, "")
      replies -> json(conn, 200, replies)
    end
  end

  defp respond(conn, message) do
    case MCP.handle(message) do
      nil -> send_resp(conn, 202, "")
      reply -> json(conn, 200, reply)
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode_to_iodata!(body))
  end

  defp plain(conn, status, text) do
    conn |> put_resp_content_type("text/plain") |> send_resp(status, text)
  end

  defp unauthorized(conn) do
    conn
    |> put_resp_header("www-authenticate", ~s(Bearer realm="gpui_dev"))
    |> plain(401, "Unauthorized: send Authorization: Bearer <token printed by mix gpui.server>\n")
  end

  defp known_version?(conn) do
    case get_req_header(conn, "mcp-protocol-version") do
      [] -> true
      [version | _] -> version in MCP.versions()
    end
  end

  defp local_origin?(conn) do
    case get_req_header(conn, "origin") do
      [] -> true
      [origin | _] -> URI.parse(origin).host in ["localhost", "127.0.0.1", "::1", "[::1]"]
    end
  end
end
