defmodule GPUI.Display.Native.Stream do
  @moduledoc false
  # `GPUI.Stream` for `GPUI.Display.Native`: the handle is `{display, native_stream}`;
  # the calling process pushes to the native stream directly.

  @behaviour GPUI.Stream

  alias GPUI.Native.Backend

  @reasons Map.new(
             ~w(closed timeout unknown_frame invalid_jpeg invalid_frame_size odd_frame_size
                invalid_frame_stride frame_data_too_short gpui_runtime_stopped)a,
             &{Atom.to_string(&1), &1}
           )

  @impl GPUI.Stream
  def push({_display, stream}, data, %{
        format: format,
        width: width,
        height: height,
        stride: stride
      }) do
    case Backend.stream_push(stream, data, Atom.to_string(format), width, height, stride) do
      {:ok, seq} -> {:ok, seq}
      {:error, reason} -> {:error, reason(reason)}
    end
  end

  @impl GPUI.Stream
  # The display lets go of the stream (and stops watching its owner) as it closes it; a
  # display that stopped closed its streams already.
  def close({display, stream}) do
    GPUI.Display.Native.close_stream(display, stream)
  catch
    :exit, _reason -> :ok
  end

  @impl GPUI.Stream
  def stats({_display, stream}) do
    with {:ok, stats} <- Backend.stream_stats(stream),
         do: {:ok, Map.update!(stats, :last_error, &(&1 && reason(&1)))}
  end

  @impl GPUI.Stream
  def await_presented({_display, stream}, seq, timeout) do
    case Backend.stream_await(stream, seq, timeout) do
      {:ok, _seq} -> :ok
      {:error, reason} -> {:error, reason(reason)}
    end
  end

  @doc false
  def reason(reason), do: Map.get(@reasons, reason, reason)
end
