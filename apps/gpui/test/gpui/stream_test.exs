defmodule GPUI.StreamTest do
  use GPUI.Test, async: true

  defmodule CameraView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <img raster={GPUI.ResourceRef.new("camera", :raster)} label="Camera" />
      """
    end
  end

  defmodule CameraApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args), do: {:ok, [window("Camera", do: root(CameraView, []))]}
  end

  # A display's stream that hands each frame to the test process.
  defmodule Forwarding do
    @behaviour GPUI.Stream

    @impl GPUI.Stream
    def push(test, data, frame) do
      send(test, {:frame, data, frame})
      {:ok, 1}
    end

    @impl GPUI.Stream
    def close(_test), do: :ok
    @impl GPUI.Stream
    def stats(_test), do: {:error, :unsupported}
    @impl GPUI.Stream
    def await_presented(_test, _seq, _timeout), do: :ok
  end

  defp stream(opts) do
    {:ok, frame} = GPUI.Stream.frame(opts)
    %GPUI.Stream{id: "camera", module: Forwarding, handle: self(), frame: frame}
  end

  test "a frame takes the stream's layout, overridden by the push's" do
    camera = stream(format: :nv12, width: 640, height: 480)

    assert {:ok, 1} = GPUI.Stream.push(camera, "nv12")
    assert_receive {:frame, "nv12", %{format: :nv12, width: 640, height: 480, stride: 0}}

    assert {:ok, 1} = GPUI.Stream.push(camera, "padded", stride: 1024)
    assert_receive {:frame, "padded", %{format: :nv12, width: 640, height: 480, stride: 1024}}

    assert {:ok, 1} = GPUI.Stream.push(camera, "jpeg", format: :jpeg)
    assert_receive {:frame, "jpeg", %{format: :jpeg}}
  end

  test "a frame without a usable layout is refused before it reaches the display" do
    camera = stream([])

    assert {:error, {:invalid_frame, [format: :bgra]}} =
             GPUI.Stream.push(camera, "raw", format: :bgra)

    assert {:error, {:invalid_frame, [format: :png]}} =
             GPUI.Stream.push(camera, "png", format: :png)

    assert {:error, {:invalid_frame, [fps: 30]}} = GPUI.Stream.push(camera, "jpeg", fps: 30)
    refute_received {:frame, _data, _frame}
    assert {:error, {:invalid_frame, [width: -1]}} = GPUI.Stream.frame(width: -1)
  end

  test "the stream is a raster resource an img references" do
    assert GPUI.Stream.ref(stream([])) == GPUI.ResourceRef.new("camera", :raster)
  end

  test "a display without streams says so" do
    runtime = start_runtime!(CameraApp)
    assert {:error, :unsupported} = GPUI.Runtime.stream_resource(runtime, "camera")
  end
end
