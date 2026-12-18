defmodule Mix.Tasks.Gpui.Server do
  @shortdoc "Starts the GPUI dev server (MCP endpoint + dashboard on 127.0.0.1:4050)"
  @moduledoc """
  Starts `GPUI.DevServer`: the server an agent dials into to launch, drive and inspect
  GPUI applications, with a dashboard for people.

      mix gpui.server
      mix gpui.server --port 4050        # default; --port 0 picks a free port
      mix gpui.server --token SECRET     # or GPUI_DEV_TOKEN; random per run otherwise
      mix gpui.server --open             # also open the dashboard in a browser

  It prints how to connect, for example:

      claude mcp add --transport http gpui http://127.0.0.1:4050/mcp --header "Authorization: Bearer TOKEN"

  and writes the URL and token to `GPUI.DevServer.connection_file/0`
  (`GPUI_DEV_SERVER_FILE` or `--file` to choose). The token authenticates every
  request: MCP clients send `Authorization: Bearer TOKEN`; a browser opens the printed
  dashboard URL once. Restarting with a new token invalidates earlier links and MCP
  configurations, so give a fixed `--token` (or `GPUI_DEV_TOKEN`) to keep an agent's
  configuration working across restarts.

  The server runs until you press Ctrl+C. For an interactive shell alongside it:

      iex -S mix gpui.server
  """

  use Mix.Task

  @switches [port: :integer, token: :string, file: :string, open: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} = OptionParser.parse(args, strict: @switches)

    token =
      opts[:token] ||
        case System.get_env("GPUI_DEV_TOKEN") do
          token when token not in [nil, ""] -> token
          _ -> nil
        end

    server_opts =
      [port: opts[:port] || GPUI.DevServer.default_port(), token: token]
      |> Keyword.merge(if opts[:file], do: [file: Path.expand(opts[:file])], else: [])

    case GPUI.DevServer.start(server_opts) do
      {:ok, sup, info} ->
        Mix.shell().info(GPUI.DevServer.instructions(info))
        if opts[:open], do: open_browser(info.dashboard_url)
        keep_running(sup)

      {:error, reason} ->
        Mix.raise(failure(reason))
    end
  end

  defp failure(:bandit_missing) do
    """
    mix gpui.server needs Bandit, its HTTP server, which gpui_dev leaves to the app.
    Add it to your mix.exs deps and run mix deps.get:

        {:bandit, "~> 1.5", only: :dev}
    """
  end

  defp failure(reason), do: "GPUI dev server didn't start: #{inspect(reason)}"

  defp keep_running(sup) do
    if IEx.started?() do
      # Survive this task process returning to the shell.
      Process.unlink(sup)
    else
      Mix.shell().info("Press Ctrl+C to stop.")
      Process.sleep(:infinity)
    end
  end

  defp open_browser(url) do
    {command, args} =
      case :os.type() do
        {:unix, :darwin} -> {"open", [url]}
        {:unix, _} -> {"xdg-open", [url]}
        {:win32, _} -> {"cmd", ["/c", "start", "", url]}
      end

    System.cmd(command, args, stderr_to_stdout: true)
  end
end
