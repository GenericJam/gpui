defmodule GPUI.Inspector.Trace.Video do
  @moduledoc false
  # A trace's video: captures a window (the first one, again after it closes) `fps` times a
  # second through the display's window capture, the same capture as `screenshot` (so
  # development builds only; headless windows too), and writes each frame that differs
  # from the one before to `<trace>/video/NNNNNN.png` as it comes, listed with its time
  # in `video/frames.jsonl`. `stop/2` encodes them into `<trace>/video.png`, an animated
  # PNG, and removes the folder; `encode/2` does the same for a trace whose recorder
  # didn't stop (its app crashed). Recording ends by itself after `max_s` seconds or
  # 512 MB of frames.

  use GenServer

  alias GPUI.Inspector.PNG
  alias GPUI.Runtime

  @default_fps 10
  @default_max_s 120
  @max_bytes 512 * 1_048_576
  @folder "video"
  @file_name "video.png"

  @doc "Starts recording `runtime`'s window into trace directory `dir`."
  @spec start(pid(), Path.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start(runtime, dir, opts) do
    fps = opts[:fps] || @default_fps
    max_s = opts[:max_s] || @default_max_s

    cond do
      not (is_integer(fps) and fps in 1..30) ->
        {:error, "video fps must be 1 to 30, got: #{inspect(fps)}"}

      not (is_integer(max_s) and max_s > 0) ->
        {:error, "video max_s must be a positive number of seconds, got: #{inspect(max_s)}"}

      true ->
        GenServer.start(__MODULE__, %{
          runtime: runtime,
          owner: self(),
          dir: dir,
          fps: fps,
          max_s: max_s
        })
    end
  end

  @doc "The recording settings a trace header notes."
  @spec settings(keyword()) :: map()
  def settings(opts),
    do: %{fps: opts[:fps] || @default_fps, max_s: opts[:max_s] || @default_max_s}

  @doc """
  Stops recording and writes `video.png`. Returns what the trace's end line notes: `file`,
  `frames`, `duration_ms`, `width`, `height` and why recording ended early (`stopped`), or
  an `error`.
  """
  @spec stop(pid()) :: map()
  def stop(recorder) do
    GenServer.call(recorder, :stop, 120_000)
  catch
    :exit, reason -> %{error: "the video recorder stopped: #{inspect(reason)}"}
  end

  @doc """
  Encodes the frames a recorder left in trace directory `dir` into `video.png`, the last
  one shown until `end_ms` (else for one frame's time). Returns as `stop/1` does, or `nil` when
  there are none.
  """
  @spec encode(Path.t(), non_neg_integer() | nil) :: map() | nil
  def encode(dir, end_ms \\ nil) do
    folder = Path.join(dir, @folder)

    case read_index(folder) do
      {[], _fps} ->
        File.rm_rf(folder)
        nil

      {frames, fps} ->
        last = List.last(frames)
        end_ms = max(end_ms || last.at_ms + div(1000, fps), last.at_ms)
        times = Enum.map(frames, & &1.at_ms) ++ [end_ms]

        delays =
          times |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> max(b - a, 1) end)

        pngs = for {frame, delay} <- Enum.zip(frames, delays), do: {{:file, frame.path}, delay}

        result =
          case PNG.write_animation(Path.join(dir, @file_name), pngs) do
            :ok ->
              %{
                file: @file_name,
                frames: length(frames),
                duration_ms: end_ms,
                width: frames |> Enum.map(& &1.width) |> Enum.max(),
                height: frames |> Enum.map(& &1.height) |> Enum.max()
              }

            {:error, reason} ->
              %{error: "can't encode the video: #{reason}"}
          end

        File.rm_rf(folder)
        result
    end
  end

  defp read_index(folder) do
    case File.read(Path.join(folder, "frames.jsonl")) do
      {:ok, body} ->
        lines =
          for line <- String.split(body, "\n", trim: true),
              {:ok, map} <- [JSON.decode(line)],
              do: map

        fps = Enum.find_value(lines, @default_fps, & &1["fps"])

        frames =
          for %{"file" => file, "at_ms" => at, "width" => w, "height" => h} <- lines,
              file =~ ~r/\A[0-9]+\.png\z/,
              path = Path.join(folder, file),
              File.regular?(path),
              do: %{path: path, at_ms: at, width: w, height: h}

        {frames, fps}

      {:error, _none} ->
        {[], @default_fps}
    end
  end

  ## The recorder

  @impl GenServer
  def init(%{runtime: runtime, owner: owner, dir: dir, fps: fps, max_s: max_s}) do
    folder = Path.join(dir, @folder)
    File.rm_rf!(folder)
    File.rm(Path.join(dir, @file_name))
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "frames.jsonl"), [JSON.encode!(%{fps: fps}), "\n"])
    Process.monitor(runtime)
    Process.monitor(owner)
    send(self(), :tick)

    {:ok,
     %{
       runtime: runtime,
       owner: owner,
       dir: dir,
       folder: folder,
       interval: div(1000, fps),
       max_ms: max_s * 1000,
       started: System.monotonic_time(:millisecond),
       window: nil,
       last: nil,
       count: 0,
       bytes: 0,
       stopped: nil,
       timer: nil
     }}
  end

  @impl GenServer
  def handle_info(:tick, %{stopped: nil} = state) do
    began = now(state)

    state =
      cond do
        began >= state.max_ms ->
          %{state | stopped: "reached its #{div(state.max_ms, 1000)} s limit"}

        state.bytes >= @max_bytes ->
          %{state | stopped: "reached its #{div(@max_bytes, 1_048_576)} MB limit"}

        true ->
          capture(state, began)
      end

    wait = max(state.interval - (now(state) - began), 0)
    timer = if state.stopped, do: nil, else: Process.send_after(self(), :tick, wait)
    {:noreply, %{state | timer: timer}}
  end

  # Its trace went away without stopping it: the frames stay for `encode/2`.
  def handle_info({:DOWN, _ref, :process, owner, _reason}, %{owner: owner} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, _ref, :process, _runtime, _reason}, state),
    do: {:noreply, %{state | stopped: state.stopped || "the runtime stopped"}}

  def handle_info(_stale, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:stop, _from, state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    summary = encode(state.dir, now(state)) || %{error: no_frames(state)}
    summary = if state.stopped, do: Map.put(summary, :stopped, state.stopped), else: summary
    {:stop, :normal, summary, state}
  end

  defp no_frames(%{stopped: "unavailable: " <> reason}), do: reason
  defp no_frames(_state), do: "no frame was captured"

  defp now(state), do: System.monotonic_time(:millisecond) - state.started

  defp capture(state, at_ms) do
    with {:ok, window} <- window(state),
         {:ok, %{png: png}} <- Runtime.capture_window(state.runtime, window, []) do
      keep(%{state | window: window}, png, at_ms)
    else
      {:error, :capture_not_built} ->
        %{state | stopped: "unavailable: a release build has no window capture"}

      {:error, :unsupported} ->
        %{state | stopped: "unavailable: this display can't capture windows"}

      {:error, {:capture_unavailable, reason}} ->
        %{state | stopped: "unavailable: " <> reason}

      # No window yet, or it closed meanwhile: look for one next time.
      _other ->
        %{state | window: nil}
    end
  catch
    :exit, _runtime_gone -> %{state | window: nil}
  end

  defp window(%{window: nil, runtime: runtime}) do
    case Runtime.windows(runtime) do
      [%{id: id} | _] when is_integer(id) -> {:ok, id}
      _none -> {:error, :no_window}
    end
  end

  defp window(%{window: window}), do: {:ok, window}

  # A frame like the one before only makes that one last longer.
  defp keep(%{last: png} = state, png, _at_ms), do: state

  defp keep(state, png, at_ms) do
    <<_signature::binary-8, 13::32, "IHDR", width::32, height::32, _rest::binary>> = png
    count = state.count + 1
    file = String.pad_leading(Integer.to_string(count), 6, "0") <> ".png"
    File.write!(Path.join(state.folder, file), png)

    line = %{file: file, at_ms: at_ms, width: width, height: height}
    File.write!(Path.join(state.folder, "frames.jsonl"), [JSON.encode!(line), "\n"], [:append])
    %{state | last: png, count: count, bytes: state.bytes + byte_size(png)}
  end
end
