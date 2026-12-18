defmodule Mix.Tasks.Gpui.Record do
  @shortdoc "Records you using a GPUI app as a replayable flow"
  @moduledoc """
  Launches the app in a visible window (or attaches to one already running with
  `GPUI_INSPECT=1`) and records what you do in it with the mouse and keyboard as a flow
  (`GPUI.Inspector.Recorder`), the way a browser test recorder does. Stop with Enter,
  Ctrl-C or by closing the app. The flow is written as it grows, so it is kept whichever
  way the session ends, and an app this task launched is stopped with it (one it
  attached to is left running).

      mix gpui.record                                  # smoke/recording.json
      mix gpui.record --out smoke/save_profile.json --name "save profile"
      mix gpui.record --command "mix run --no-halt priv/app.exs"
      mix gpui.record --app MyApp                      # an app that is already running

  Clicks (double and right clicks too), drags, wheel turns, typing (one `fill` per input
  with the text it ended up showing, `type` elsewhere), other keys (`press`), choices in
  selects (`select_option`), files dragged in (`drop_files`) and answers to system file
  dialogs (`file_chooser`, queued before the action that opened the dialog) become steps
  whose targets are the element's `#id`, else its role and name, else its text. Replay the
  flow with `mix gpui.smoke` (add `expect` steps for what should hold afterwards).

  ## Options

    * `--out PATH` — the flow file (default `smoke/recording.json`)
    * `--name NAME` — the flow's name (default: the file's)
    * `--window ID` — record only this window
    * `--command CMD` (default `mix run --no-halt`), `--cwd DIR`, `--env K=V`
      (repeatable), `--timeout MS` (to start, default 120000)
    * `--endpoint FILE` / `--app NAME` — record an app that is already running; it is
      left running
  """

  use Mix.Task

  alias GPUI.DevServer.Targets
  alias GPUI.Inspector.Client

  @switches [
    out: :string,
    name: :string,
    window: :integer,
    command: :string,
    cwd: :string,
    env: :keep,
    timeout: :integer,
    endpoint: :string,
    app: :string
  ]

  @handle "record"

  @impl Mix.Task
  def run(args) do
    {opts, _rest, invalid} = OptionParser.parse(args, strict: @switches)

    unless invalid == [],
      do: Mix.raise("unknown option(s): #{Enum.map_join(invalid, ", ", &elem(&1, 0))}")

    out = Path.expand(opts[:out] || "smoke/recording.json")
    name = opts[:name] || Path.basename(out, ".json")
    sup = Targets.start_launcher()

    try do
      target = target!(opts)

      try do
        record(target, out, name, opts)
      after
        Targets.stop(target)
      end
    after
      Supervisor.stop(sup)
    end
  end

  defp target!(opts) do
    attached =
      cond do
        opts[:endpoint] -> Targets.attach(file: Path.expand(opts[:endpoint]))
        opts[:app] -> Targets.attach(app: opts[:app])
        true -> nil
      end

    launched =
      attached ||
        Targets.launch(@handle,
          # Ctrl-C at the break prompt ends this VM without cleanup: the app goes with it.
          command:
            Targets.tied_to_this_vm(opts[:command] || GPUI.DevServer.Launcher.default_command()),
          cwd: opts[:cwd],
          env: Map.new(Keyword.get_values(opts, :env), &Targets.env_pair!/1),
          timeout: opts[:timeout]
        )

    case launched do
      {:ok, target} -> target
      {:error, message} -> Mix.raise(message)
    end
  end

  defp record(target, out, name, opts) do
    args = %{"path" => out, "name" => name, "window" => opts[:window]}

    case Client.request(target.endpoint, "record_start", args, 30_000) do
      {:ok, _} -> :ok
      {:error, message} -> Mix.raise("can't record: " <> message)
    end

    info("Recording into #{out}")
    info("Use the app; press Enter here (or Ctrl-C, or close the app) to stop.")

    case await_end(target) do
      :stop ->
        case Client.request(target.endpoint, "record_stop", %{}, 60_000) do
          {:ok, %{"steps" => steps}} -> info("Recorded #{steps} step(s) into #{out}")
          {:error, message} -> Mix.raise("the recording didn't stop cleanly: " <> message)
        end

      :app_gone ->
        info("The app stopped; what was recorded is in #{out}")
    end

    info("Replay it with: mix gpui.smoke #{Path.relative_to_cwd(out)}")
  end

  # Enter on stdin, or the app going away.
  defp await_end(target) do
    parent = self()
    reader = spawn_link(fn -> send(parent, {:stdin, IO.gets("")}) end)

    try do
      wait(target)
    after
      Process.unlink(reader)
      Process.exit(reader, :kill)
    end
  end

  defp wait(target) do
    receive do
      {:stdin, _line} -> :stop
    after
      500 ->
        if Targets.running?(target) and reachable?(target), do: wait(target), else: :app_gone
    end
  end

  defp reachable?(%{launched: true}), do: true

  defp reachable?(target),
    do: match?({:ok, _}, Client.request(target.endpoint, "specs", %{}, 5_000, trace: false))

  defp info(message), do: Mix.shell().info(message)
end
