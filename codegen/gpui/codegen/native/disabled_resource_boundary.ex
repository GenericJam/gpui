defmodule GPUI.Codegen.Native.DisabledResourceBoundary do
  @moduledoc "Defines RustQ-owned resource NIF fallbacks without real GPUI."

  use RustQ.Native,
    otp_app: :gpui_native,
    build: false,
    load: false,
    rust_sources: ["apps/gpui_native/native/src/disabled.rs"]

  alias RustQ.Type, as: R

  @nif schedule: :dirty_cpu
  @spec put_resource(
          R.resource(RuntimeResource.t()),
          String.t(),
          term()
        ) :: R.nif_result(term())
  defnif(put_resource(_runtime, _resource_id, _resource), do: real_gpui_disabled())

  @spec drop_resource(
          R.resource(RuntimeResource.t()),
          String.t()
        ) :: R.nif_result(term())
  defnif(drop_resource(_runtime, _resource_id), do: real_gpui_disabled())

  @spec stream_open(R.resource(RuntimeResource.t()), String.t()) :: R.nif_result(term())
  defnif(stream_open(_runtime, _stream_id), do: real_gpui_disabled())

  @spec stream_push(
          R.resource(StreamResource.t()),
          term(),
          String.t(),
          R.u32(),
          R.u32(),
          R.u32()
        ) :: R.nif_result(term())
  defnif(stream_push(_stream, _data, _format, _width, _height, _stride),
    do: real_gpui_disabled()
  )

  @spec stream_close(R.resource(StreamResource.t())) :: R.nif_result(term())
  defnif(stream_close(_stream), do: real_gpui_disabled())

  @spec stream_stats(R.resource(StreamResource.t())) :: R.nif_result(term())
  defnif(stream_stats(_stream), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec stream_await(R.resource(StreamResource.t()), R.u64(), R.u64()) :: R.nif_result(term())
  defnif(stream_await(_stream, _seq, _timeout_ms), do: real_gpui_disabled())
end
