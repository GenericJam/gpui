defmodule GPUI.Codegen.Native.ResourceBoundary do
  @moduledoc "Defines RustQ-owned native resource request and NIF boundaries."

  use RustQ.Native,
    otp_app: :gpui_native,
    build: false,
    load: false,
    rust_sources: ["apps/gpui_native/native/src/nif.rs"]

  alias RustQ.Type, as: R

  @type put_request :: %{
          required(:resource_id) => String.t(),
          required(:resource) => term()
        }

  @type drop_request :: %{
          required(:resource_id) => String.t()
        }

  @spec put_request(String.t(), term()) :: put_request()
  defrust(put_request(resource_id, resource),
    do: %{resource_id: resource_id, resource: resource}
  )

  @spec drop_request(String.t()) :: drop_request()
  defrust(drop_request(resource_id), do: %{resource_id: resource_id})

  @nif schedule: :dirty_cpu
  @spec put_resource(
          R.resource(RuntimeResource.t()),
          String.t(),
          term()
        ) :: R.nif_result(term())
  defnif put_resource(runtime, resource_id, resource) do
    put_resource_impl(nif_env(), runtime, put_request(resource_id, resource))
  end

  @spec drop_resource(
          R.resource(RuntimeResource.t()),
          String.t()
        ) :: R.nif_result(term())
  defnif drop_resource(runtime, resource_id) do
    drop_resource_impl(nif_env(), runtime, drop_request(resource_id))
  end

  # Opens a streamed image resource (`GPUI.Stream`): returns its handle, which closes it
  # when collected. Replaces an open stream of the same id.
  @spec stream_open(R.resource(RuntimeResource.t()), String.t()) :: R.nif_result(term())
  defnif stream_open(runtime, stream_id) do
    stream_open_impl(nif_env(), runtime, stream_id)
  end

  # Keeps a frame (a binary, not copied) as the stream's next one to decode: `format` is
  # "rgba", "bgra", "nv12", "yuy2" or "jpeg"; raw formats give their size and row stride
  # (0: unpadded). Returns its sequence number.
  @spec stream_push(
          R.resource(StreamResource.t()),
          term(),
          String.t(),
          R.u32(),
          R.u32(),
          R.u32()
        ) :: R.nif_result(term())
  defnif stream_push(stream, data, format, width, height, stride) do
    stream_push_impl(nif_env(), stream, data, format, width, height, stride)
  end

  @spec stream_close(R.resource(StreamResource.t())) :: R.nif_result(term())
  defnif stream_close(stream) do
    stream_close_impl(nif_env(), stream)
  end

  @spec stream_stats(R.resource(StreamResource.t())) :: R.nif_result(term())
  defnif stream_stats(stream) do
    stream_stats_impl(nif_env(), stream)
  end

  # Waits up to `timeout_ms` until a window drew frame `seq` or a later one.
  @nif schedule: :dirty_io
  @spec stream_await(R.resource(StreamResource.t()), R.u64(), R.u64()) :: R.nif_result(term())
  defnif stream_await(stream, seq, timeout_ms) do
    stream_await_impl(nif_env(), stream, seq, timeout_ms)
  end
end
