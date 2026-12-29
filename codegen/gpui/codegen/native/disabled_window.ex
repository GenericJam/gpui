defmodule GPUI.Codegen.Native.DisabledWindow do
  @moduledoc "Defines RustQ-owned fallbacks for window NIFs without real GPUI."

  use RustQ.Native,
    otp_app: :gpui_native,
    build: false,
    load: false,
    rust_sources: ["apps/gpui_native/native/src/disabled.rs"]

  alias RustQ.Type, as: R

  @nif schedule: :dirty_io
  @spec open_window(
          R.resource(RuntimeResource.t()),
          term()
        ) :: R.nif_result(term())
  defnif(open_window(_runtime, _window), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec update_window(
          R.resource(RuntimeResource.t()),
          R.u64(),
          term()
        ) :: R.nif_result(term())
  defnif(update_window(_runtime, _window_id, _tree), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec close_window(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif(close_window(_runtime, _window_id), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec await_frame(
          R.resource(RuntimeResource.t()),
          R.u64(),
          R.u64()
        ) :: R.nif_result(term())
  defnif(await_frame(_runtime, _window_id, _timeout_ms), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec frame_token(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif(frame_token(_runtime, _window_id), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec await_frame_after(
          R.resource(RuntimeResource.t()),
          R.u64(),
          R.u64(),
          R.u64()
        ) :: R.nif_result(term())
  defnif(await_frame_after(_runtime, _window_id, _generation, _timeout_ms),
    do: real_gpui_disabled()
  )

  @nif schedule: :dirty_io
  @spec set_theme(
          R.resource(RuntimeResource.t()),
          Theme.t(),
          R.vec({String.t(), R.u32()}),
          R.option(R.f64())
        ) :: R.nif_result(term())
  defnif(set_theme(_runtime, _mode, _colors, _overlay_opacity), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec set_fonts(
          R.resource(RuntimeResource.t()),
          R.vec(String.t()),
          String.t()
        ) :: R.nif_result(term())
  defnif(set_fonts(_runtime, _paths, _family), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec set_ui_scale(R.resource(RuntimeResource.t()), R.f64()) :: R.nif_result(term())
  defnif(set_ui_scale(_runtime, _scale), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec set_menus(
          R.resource(RuntimeResource.t()),
          R.vec(String.t())
        ) :: R.nif_result(term())
  defnif(set_menus(_runtime, _lines), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec activate_window(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif(activate_window(_runtime, _window_id), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec request_window_attention(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif(request_window_attention(_runtime, _window_id), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec announce(
          R.resource(RuntimeResource.t()),
          R.u64(),
          String.t(),
          String.t()
        ) :: R.nif_result(term())
  defnif(announce(_runtime, _window_id, _text, _politeness), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec prompt_path(
          R.resource(RuntimeResource.t()),
          R.u64(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: R.nif_result(term())
  defnif(prompt_path(_runtime, _window_id, _event, _mode, _directory, _name),
    do: real_gpui_disabled()
  )

  @nif schedule: :dirty_io
  @spec system_open(
          R.resource(RuntimeResource.t()),
          String.t(),
          String.t()
        ) :: R.nif_result(term())
  defnif(system_open(_runtime, _kind, _target), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec inspect_layout(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif(inspect_layout(_runtime, _window_id), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec inspect_window(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif(inspect_window(_runtime, _window_id), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec capture_window(
          R.resource(RuntimeResource.t()),
          R.u64(),
          [R.f64()]
        ) :: R.nif_result(term())
  defnif(capture_window(_runtime, _window_id, _rect), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec inject_input(
          R.resource(RuntimeResource.t()),
          R.u64(),
          [String.t()],
          [R.f64()],
          [String.t()]
        ) :: R.nif_result(term())
  defnif(inject_input(_runtime, _window_id, _names, _numbers, _modifiers),
    do: real_gpui_disabled()
  )

  @nif schedule: :dirty_io
  @spec clock(
          R.resource(RuntimeResource.t()),
          String.t(),
          R.u64(),
          String.t()
        ) :: R.nif_result(term())
  defnif(clock(_runtime, _action, _milliseconds, _caret), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec text_scale(String.t(), R.f64()) :: R.nif_result(term())
  defnif(text_scale(_action, _scale), do: real_gpui_disabled())

  @spec capture_support() :: R.nif_result(term())
  defnif(capture_support(), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec appearance(R.resource(RuntimeResource.t()), String.t()) :: R.nif_result(term())
  defnif(appearance(_runtime, _mode), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec clipboard(R.resource(RuntimeResource.t()), String.t(), String.t()) ::
          R.nif_result(term())
  defnif(clipboard(_runtime, _action, _text), do: real_gpui_disabled())

  @spec frame_times(R.resource(RuntimeResource.t()), R.u64(), R.u64()) :: R.nif_result(term())
  defnif(frame_times(_runtime, _window_id, _since), do: real_gpui_disabled())

  @spec test_crash(String.t()) :: R.nif_result(term())
  defnif(test_crash(_kind), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec observe_input(R.resource(RuntimeResource.t()), String.t()) :: R.nif_result(term())
  defnif(observe_input(_runtime, _action), do: real_gpui_disabled())

  @nif schedule: :dirty_io
  @spec os_accessibility(R.resource(RuntimeResource.t()), R.u64()) :: R.nif_result(term())
  defnif(os_accessibility(_runtime, _window_id), do: real_gpui_disabled())
end
