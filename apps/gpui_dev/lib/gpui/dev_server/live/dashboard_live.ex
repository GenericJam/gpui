defmodule GPUI.DevServer.DashboardLive do
  @moduledoc false
  # The dev server dashboard: running apps, launch/stop/restart, each window's latest
  # screenshot (or a live stream of it), recent events, Logger messages and process output,
  # and recent traces (served by `GPUI.DevServer.TraceFiles`).

  use Phoenix.LiveView

  alias GPUI.DevServer.{Apps, FrameStream, Launcher, Traces}
  alias GPUI.Inspector.Client

  @tick_ms 2_000

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(GPUI.DevServer.PubSub, "apps")
      Phoenix.PubSub.subscribe(GPUI.DevServer.PubSub, "traces")
      :timer.send_interval(@tick_ms, :tick)
    end

    socket =
      assign(socket,
        apps: [],
        selected: nil,
        windows: [],
        shots: %{},
        live: MapSet.new(),
        output: [],
        events: [],
        logs: [],
        notice: nil,
        busy: MapSet.new(),
        output_pending: false,
        traces: Traces.list(),
        form: %{"command" => Launcher.default_command(), "cwd" => File.cwd!(), "name" => ""}
      )

    {:ok, refresh(socket)}
  end

  @impl Phoenix.LiveView
  def handle_info(:tick, socket), do: {:noreply, refresh(socket)}

  def handle_info({:app, :changed, _handle}, socket), do: {:noreply, refresh(socket)}

  def handle_info({:traces, :changed}, socket),
    do: {:noreply, assign(socket, traces: Traces.list())}

  def handle_info({:app, :output, handle}, %{assigns: %{selected: handle}} = socket) do
    if socket.assigns.output_pending do
      {:noreply, socket}
    else
      Process.send_after(self(), :output, 250)
      {:noreply, assign(socket, output_pending: true)}
    end
  end

  def handle_info({:app, :output, _other}, socket), do: {:noreply, socket}

  def handle_info(:output, socket),
    do: {:noreply, socket |> assign(output_pending: false) |> load_output()}

  @impl Phoenix.LiveView
  def handle_event("launch", %{"launch" => form}, socket) do
    spec = %{
      "command" => blank(form["command"]),
      "cwd" => blank(form["cwd"]),
      "name" => blank(form["name"])
    }

    socket =
      socket
      |> assign(form: form, notice: "Launching #{spec["command"] || Launcher.default_command()}…")
      |> start_async(:launch, fn -> Launcher.launch(spec) end)

    {:noreply, socket}
  end

  def handle_event("select", %{"handle" => handle}, socket),
    do:
      {:noreply, socket |> assign(selected: handle, shots: %{}, live: MapSet.new()) |> details()}

  def handle_event("stop", %{"handle" => handle}, socket),
    do: {:noreply, start_async(socket, {:host, handle}, fn -> Launcher.stop(handle) end)}

  def handle_event("restart", %{"handle" => handle}, socket) do
    socket = assign(socket, notice: "Restarting #{handle}…")
    {:noreply, start_async(socket, {:host, handle}, fn -> Launcher.restart(handle) end)}
  end

  def handle_event("traces", _params, socket),
    do: {:noreply, assign(socket, traces: Traces.list())}

  def handle_event("shot", %{"window" => window}, socket),
    do: {:noreply, shoot(socket, String.to_integer(window))}

  def handle_event("live", %{"window" => window}, socket) do
    id = String.to_integer(window)
    live = socket.assigns.live
    live = if id in live, do: MapSet.delete(live, id), else: MapSet.put(live, id)
    {:noreply, assign(socket, live: live)}
  end

  @impl Phoenix.LiveView
  def handle_async(:launch, {:ok, {:ok, info}}, socket) do
    notice = "#{info.handle} is #{info.status}"
    {:noreply, socket |> assign(notice: notice, selected: info.handle) |> refresh()}
  end

  def handle_async(:launch, {:ok, {:error, message}}, socket),
    do: {:noreply, socket |> assign(notice: message) |> refresh()}

  def handle_async({:host, handle}, {:ok, result}, socket) do
    notice =
      case result do
        {:ok, info} -> "#{handle} is #{info.status}"
        {:error, message} -> message
      end

    {:noreply, socket |> assign(notice: notice) |> refresh()}
  end

  def handle_async(:details, {:ok, details}, socket) do
    socket = assign(socket, details)
    {:noreply, Enum.reduce(socket.assigns.windows, socket, &first_shot/2)}
  end

  def handle_async({:shot, id}, result, socket) do
    shot =
      case result do
        {:ok, {:ok, png}} -> {:ok, "data:image/png;base64," <> Base.encode64(png)}
        {:ok, {:error, message}} -> {:error, message}
        {:exit, reason} -> {:error, "capture failed: #{inspect(reason)}"}
      end

    {:noreply,
     assign(socket,
       shots: Map.put(socket.assigns.shots, id, shot),
       busy: MapSet.delete(socket.assigns.busy, {:shot, id})
     )}
  end

  def handle_async(_name, {:exit, reason}, socket),
    do: {:noreply, assign(socket, notice: "failed: #{inspect(reason)}")}

  defp refresh(socket) do
    apps = Apps.list()

    selected = keep_or_first_running(apps, socket.assigns.selected)
    socket |> assign(apps: apps, selected: selected) |> details() |> load_output()
  end

  defp keep_or_first_running(apps, current) do
    Enum.reduce_while(apps, nil, fn
      %{handle: ^current}, _found -> {:halt, current}
      %{handle: handle, status: :running}, nil -> {:cont, handle}
      _app, found -> {:cont, found}
    end)
  end

  defp details(%{assigns: %{selected: nil}} = socket),
    do: assign(socket, windows: [], events: [], logs: [])

  defp details(socket) do
    handle = socket.assigns.selected
    start_async(socket, :details, fn -> fetch_details(handle) end)
  end

  defp fetch_details(handle) do
    case Apps.endpoint(handle) do
      {:ok, endpoint} ->
        %{
          windows: request(endpoint, "windows", %{}, []),
          events: request(endpoint, "events", %{"limit" => 30}, []),
          logs: endpoint |> request("logs", %{}, []) |> Enum.take(-100)
        }

      {:error, _not_running} ->
        %{windows: [], events: [], logs: []}
    end
  end

  defp request(endpoint, cmd, args, default) do
    case Client.request(endpoint, cmd, args, 10_000, trace: false) do
      {:ok, result} when is_list(result) -> result
      _failed -> default
    end
  end

  defp load_output(%{assigns: %{selected: handle}} = socket) when is_binary(handle) do
    case Launcher.output(handle, nil, 300) do
      {:ok, %{lines: lines}} -> assign(socket, output: lines)
      {:error, _not_launched} -> assign(socket, output: [])
    end
  end

  defp load_output(socket), do: assign(socket, output: [])

  defp first_shot(%{"id" => id}, socket) do
    if Map.has_key?(socket.assigns.shots, id), do: socket, else: shoot(socket, id)
  end

  defp first_shot(_window, socket), do: socket

  defp shoot(socket, id) do
    handle = socket.assigns.selected

    if MapSet.member?(socket.assigns.busy, {:shot, id}) do
      socket
    else
      socket
      |> assign(busy: MapSet.put(socket.assigns.busy, {:shot, id}))
      |> start_async({:shot, id}, fn -> capture(handle, id) end)
    end
  end

  defp capture(handle, id) do
    with {:ok, endpoint} <- Apps.endpoint(handle), do: FrameStream.capture(endpoint, id)
  end

  defp blank(value) when value in [nil, ""], do: nil
  defp blank(value), do: String.trim(value)

  defp stream_url(handle, id),
    do: "/stream?" <> URI.encode_query(%{app: handle, window: id, fps: 4})

  defp status_class(:running), do: "bg-emerald-600"
  defp status_class(:starting), do: "bg-amber-600"
  defp status_class(_stopped), do: "bg-zinc-600"

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div class="flex h-full">
      <aside class="w-80 shrink-0 border-r border-zinc-800 p-4 flex flex-col gap-4 overflow-y-auto">
        <h1 class="text-lg font-semibold">GPUI Dev</h1>
        <form phx-submit="launch" class="flex flex-col gap-2">
          <label class="text-xs text-zinc-400">Command</label>
          <input name="launch[command]" value={@form["command"]} class="mono bg-zinc-900 border border-zinc-700 rounded px-2 py-1" />
          <label class="text-xs text-zinc-400">Directory</label>
          <input name="launch[cwd]" value={@form["cwd"]} class="mono bg-zinc-900 border border-zinc-700 rounded px-2 py-1" />
          <label class="text-xs text-zinc-400">Handle (optional)</label>
          <input name="launch[name]" value={@form["name"]} class="mono bg-zinc-900 border border-zinc-700 rounded px-2 py-1" />
          <button class="bg-sky-700 hover:bg-sky-600 rounded px-3 py-1 text-sm">Launch</button>
        </form>
        <p :if={@notice} class="mono whitespace-pre-wrap text-amber-300">{@notice}</p>
        <div class="flex flex-col gap-2">
          <h2 class="text-sm text-zinc-400">Apps</h2>
          <p :if={@apps == []} class="text-sm text-zinc-500">No apps running.</p>
          <div
            :for={app <- @apps}
            class={"rounded border p-2 text-sm " <> if(app.handle == @selected, do: "border-sky-600", else: "border-zinc-800")}
          >
            <button phx-click="select" phx-value-handle={app.handle} class="w-full text-left">
              <span class={"inline-block w-2 h-2 rounded-full mr-1 " <> status_class(app.status)}></span>
              <span class="font-semibold">{app.handle}</span>
              <span class="text-zinc-400">{app.status}</span>
              <div class="mono text-zinc-500 truncate">{app[:app] || app[:command]}</div>
            </button>
            <div :if={app.launched} class="flex gap-2 mt-1">
              <button :if={app.status in [:running, :starting]} phx-click="stop" phx-value-handle={app.handle} class="text-xs bg-zinc-800 hover:bg-zinc-700 rounded px-2">Stop</button>
              <button phx-click="restart" phx-value-handle={app.handle} class="text-xs bg-zinc-800 hover:bg-zinc-700 rounded px-2">Restart</button>
            </div>
          </div>
        </div>
        <div class="flex flex-col gap-2">
          <div class="flex items-center gap-2">
            <h2 class="text-sm text-zinc-400">Traces</h2>
            <button phx-click="traces" class="text-xs bg-zinc-800 hover:bg-zinc-700 rounded px-2">Refresh</button>
          </div>
          <p :if={@traces == []} class="text-sm text-zinc-500">No traces yet: trace_start, act, trace_stop.</p>
          <a
            :for={trace <- @traces}
            href={"/traces/#{trace.id}/index.html"}
            target="_blank"
            class="rounded border border-zinc-800 hover:border-zinc-600 p-2 text-sm block"
          >
            <span class="font-semibold">{trace.name}</span>
            <span class="text-zinc-400">{trace.steps} steps</span>
            <span :if={trace.failed > 0} class="text-red-400">{trace.failed} failed</span>
            <span :if={trace.recording} class="text-amber-300">recording</span>
            <div class="mono text-zinc-500 truncate">{trace.started_at}</div>
          </a>
        </div>
      </aside>
      <main class="flex-1 flex flex-col min-w-0">
        <section class="flex-1 overflow-auto p-4">
          <p :if={@selected && @windows == []} class="text-sm text-zinc-500">No windows (yet).</p>
          <div class="flex flex-wrap gap-4">
            <div :for={window <- @windows} class="rounded border border-zinc-800 p-2 flex flex-col gap-2 max-w-full">
              <div class="flex items-center gap-2 text-sm">
                <span class="font-semibold">{window["title"] || "window"}</span>
                <span class="mono text-zinc-500">#{window["id"]} {inspect(window["size"])}</span>
                <button phx-click="shot" phx-value-window={window["id"]} class="text-xs bg-zinc-800 hover:bg-zinc-700 rounded px-2">Refresh</button>
                <button phx-click="live" phx-value-window={window["id"]} class="text-xs bg-zinc-800 hover:bg-zinc-700 rounded px-2">
                  {if window["id"] in @live, do: "Stop live", else: "Live"}
                </button>
              </div>
              <img :if={window["id"] in @live} src={stream_url(@selected, window["id"])} class="max-w-2xl border border-zinc-800" />
              <%= if window["id"] not in @live do %>
                <%= case @shots[window["id"]] do %>
                  <% {:ok, url} -> %>
                    <img src={url} class="max-w-2xl border border-zinc-800" />
                  <% {:error, message} -> %>
                    <p class="mono text-red-400">{message}</p>
                  <% nil -> %>
                    <p class="text-sm text-zinc-500">Capturing…</p>
                <% end %>
              <% end %>
            </div>
          </div>
        </section>
        <section class="h-72 shrink-0 border-t border-zinc-800 grid grid-cols-3 min-h-0">
          <div class="flex flex-col min-h-0 border-r border-zinc-800">
            <h2 class="text-xs text-zinc-400 px-2 py-1">Output</h2>
            <div id="output" phx-hook="ScrollBottom" class="flex-1 overflow-auto px-2 mono whitespace-pre">{Enum.join(@output, "\n")}</div>
          </div>
          <div class="flex flex-col min-h-0 border-r border-zinc-800">
            <h2 class="text-xs text-zinc-400 px-2 py-1">Logs</h2>
            <div id="logs" phx-hook="ScrollBottom" class="flex-1 overflow-auto px-2 mono">
              <div :for={entry <- @logs}>
                <span class="text-zinc-500">{entry["level"]}</span> {entry["message"]}
              </div>
            </div>
          </div>
          <div class="flex flex-col min-h-0">
            <h2 class="text-xs text-zinc-400 px-2 py-1">Events</h2>
            <div id="events" phx-hook="ScrollBottom" class="flex-1 overflow-auto px-2 mono">
              <div :for={event <- @events} class="truncate">
                {event["window_id"]} {event["type"]} {event["event"]}
                <span :if={event["value"] != nil}>{JSON.encode!(event["value"])}</span>
              </div>
            </div>
          </div>
        </section>
      </main>
    </div>
    """
  end
end
