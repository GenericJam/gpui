defmodule GPUI.DevServer.Auth do
  @moduledoc false
  # Per-run access control for `mix gpui.server`.
  #
  # Every run has an access token (random unless `--token` or `GPUI_DEV_TOKEN` names
  # one). Agents and scripts send it as `Authorization: Bearer <token>`. A browser opens
  # the printed `/?token=...` URL once: that request stores a SHA-256 digest of the token
  # in the signed session cookie and redirects to `/` without the query string; later
  # requests and the LiveView socket present the session. The endpoint's
  # `secret_key_base` is random per run, so cookies from an earlier run are worthless.

  @behaviour Plug

  import Plug.Conn

  @session_key "gpui_dev_auth"
  @query_param "token"

  @spec generate_token() :: String.t()
  def generate_token, do: random(32)

  @spec generate_secret_key_base() :: String.t()
  def generate_secret_key_base, do: random(64)

  @doc "The current run's access token, or `nil` when none is configured."
  @spec token() :: String.t() | nil
  def token, do: Application.get_env(:gpui_dev, :token)

  @spec url_with_token(String.t(), String.t()) :: String.t()
  def url_with_token(base, token), do: base <> "/?" <> URI.encode_query(%{@query_param => token})

  @doc """
  Whether `given` matches `expected`, compared in constant time. An unset or empty
  expected token matches nothing.
  """
  @spec valid?(term(), term()) :: boolean()
  def valid?(given, expected)
      when is_binary(given) and is_binary(expected) and expected != "",
      do: Plug.Crypto.secure_compare(given, expected)

  def valid?(_given, _expected), do: false

  @doc "Whether the request carries `Authorization: Bearer <current token>`."
  @spec bearer?(Plug.Conn.t()) :: boolean()
  def bearer?(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> given | _] -> valid?(String.trim(given), token())
      _ -> false
    end
  end

  @spec authorized_session?(map() | nil) :: boolean()
  def authorized_session?(%{@session_key => given}), do: valid?(given, session_value(token()))
  def authorized_session?(_session), do: false

  defp session_value(token) when token in [nil, ""], do: nil

  defp session_value(token),
    do: :sha256 |> :crypto.hash(token) |> Base.url_encode64(padding: false)

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn = conn |> fetch_session() |> fetch_query_params()
    expected = token()

    cond do
      bearer?(conn) ->
        conn

      valid?(conn.query_params[@query_param], expected) ->
        conn
        |> configure_session(renew: true)
        |> put_session(@session_key, session_value(expected))
        |> put_resp_header("location", "/")
        |> send_resp(302, "")
        |> halt()

      authorized_session?(get_session(conn)) ->
        conn

      true ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(401, "Unauthorized. Open the URL printed by `mix gpui.server`.\n")
        |> halt()
    end
  end

  defp random(bytes),
    do: bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
end
