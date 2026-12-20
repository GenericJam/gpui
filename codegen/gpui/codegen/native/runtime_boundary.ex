defmodule GPUI.Codegen.Native.RuntimeBoundary do
  @moduledoc "Defines RustQ-owned native runtime lifecycle NIF boundaries."

  use RustQ.Native,
    otp_app: :gpui_native,
    build: false,
    load: false,
    rust_sources: [
      "apps/gpui_native/native/src/nif.rs",
      "apps/gpui_native/native/src/native_build.rs"
    ]

  alias RustQ.Type, as: R

  @spec host_info() :: R.nif_result(term())
  defnif(host_info(), do: host_info_impl(nif_env()))

  # Stats the library's file: dirty I/O.
  @nif schedule: :dirty_io
  @spec native_build() :: R.nif_result(term())
  defnif(native_build(), do: native_build_impl(nif_env()))

  @spec set_app_identity(String.t(), String.t()) :: R.nif_result(term())
  defnif set_app_identity(identifier, name) do
    set_app_identity_impl(nif_env(), identifier, name)
  end

  @nif schedule: :dirty_io
  @spec set_app_icon([String.t()], R.option(String.t())) :: R.nif_result(term())
  defnif(set_app_icon(paths, small_path), do: set_app_icon_impl(nif_env(), paths, small_path))

  @nif schedule: :dirty_io
  @spec check_app_icon(String.t()) :: R.nif_result(term())
  defnif(check_app_icon(path), do: check_app_icon_impl(nif_env(), path))

  @nif schedule: :dirty_cpu
  @spec package_app_icon(String.t(), R.option(String.t())) :: R.nif_result(term())
  defnif(
    package_app_icon(path, small_path),
    do: package_app_icon_impl(nif_env(), path, small_path)
  )

  @nif schedule: :dirty_io
  @spec start_runtime() :: R.nif_result(term())
  defnif(start_runtime(), do: start_runtime_impl(nif_env()))

  @nif schedule: :dirty_io
  @spec stop_runtime(R.resource(RuntimeResource.t())) :: R.nif_result(term())
  defnif(stop_runtime(runtime), do: stop_runtime_impl(nif_env(), runtime))
end
