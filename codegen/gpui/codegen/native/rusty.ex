defmodule GPUI.Codegen.Native.Rusty do
  @moduledoc "Defines RustQ-owned NIF entrypoints for GPUI's externally owned native crate."

  use RustQ.Native,
    otp_app: :gpui_native,
    build: false,
    load: false,
    rust_sources: ["apps/gpui_native/native/src/nif.rs"]

  alias RustQ.Type, as: R

  @nif schedule: :dirty_cpu
  @spec decode_image(binary()) :: R.nif_result(R.term())
  defnif(decode_image(bytes), do: decode_image_impl(nif_env(), bytes))

  @nif schedule: :dirty_cpu
  @spec decode_image_thumbnail(binary(), R.u32(), R.u32()) :: R.nif_result(R.term())
  defnif(decode_image_thumbnail(bytes, max_width, max_height),
    do: decode_image_thumbnail_impl(nif_env(), bytes, max_width, max_height)
  )
end
