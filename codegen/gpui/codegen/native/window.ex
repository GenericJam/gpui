defmodule GPUI.Codegen.Native.Window do
  @moduledoc "Defines the schema-owned native window payload and directional Rust codec."

  use RustQ.Native,
    otp_app: :gpui_native,
    build: false,
    load: false,
    rust_sources: ["apps/gpui_native/native/src/window_codec.rs"]

  alias RustQ.Type, as: R

  @type chrome :: :system | :content
  @type lifecycle :: :close_request | :focus | :blur | :appearance | :state
  @type theme :: :light | :dark

  @type close_request :: %{
          required(:window_id) => R.u64()
        }

  @type update_request :: %{
          required(:window_id) => R.u64(),
          required(:tree) => term()
        }

  @type frame_request :: %{
          required(:window_id) => R.u64(),
          required(:timeout_ms) => R.u64()
        }

  @type frame_after_request :: %{
          required(:window_id) => R.u64(),
          required(:generation) => R.u64(),
          required(:timeout_ms) => R.u64()
        }

  @spec frame_request(R.u64(), R.u64()) :: frame_request()
  defrust(frame_request(window_id, timeout_ms),
    do: %{window_id: window_id, timeout_ms: timeout_ms}
  )

  @spec frame_after_request(R.u64(), R.u64(), R.u64()) :: frame_after_request()
  defrust(frame_after_request(window_id, generation, timeout_ms),
    do: %{window_id: window_id, generation: generation, timeout_ms: timeout_ms}
  )

  @spec update_request(R.u64(), term()) :: update_request()
  defrust(update_request(window_id, tree), do: %{window_id: window_id, tree: tree})

  @spec close_request(R.u64()) :: close_request()
  defrust(close_request(window_id), do: %{window_id: window_id})

  @spec decode_close(close_request()) :: R.u64()
  defrust(decode_close(request), do: request.window_id)

  @nif schedule: :dirty_io
  @spec open_window(
          R.resource(RuntimeResource.t()),
          term()
        ) :: R.nif_result(term())
  defnif(open_window(runtime, window), do: open_window_impl(nif_env(), runtime, window))

  @nif schedule: :dirty_io
  @spec update_window(
          R.resource(RuntimeResource.t()),
          R.u64(),
          term()
        ) :: R.nif_result(term())
  defnif update_window(runtime, window_id, tree) do
    request = update_request(window_id, tree)
    update_window_impl(nif_env(), runtime, request)
  end

  @nif schedule: :dirty_io
  @spec close_window(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif close_window(runtime, window_id) do
    close_window_impl(nif_env(), runtime, close_request(window_id))
  end

  @nif schedule: :dirty_io
  @spec await_frame(
          R.resource(RuntimeResource.t()),
          R.u64(),
          R.u64()
        ) :: R.nif_result(term())
  defnif await_frame(runtime, window_id, timeout_ms) do
    await_frame_impl(nif_env(), runtime, frame_request(window_id, timeout_ms))
  end

  @nif schedule: :dirty_io
  @spec frame_token(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif frame_token(runtime, window_id) do
    frame_token_impl(nif_env(), runtime, close_request(window_id))
  end

  @nif schedule: :dirty_io
  @spec await_frame_after(
          R.resource(RuntimeResource.t()),
          R.u64(),
          R.u64(),
          R.u64()
        ) :: R.nif_result(term())
  defnif await_frame_after(runtime, window_id, generation, timeout_ms) do
    await_frame_after_impl(
      nif_env(),
      runtime,
      frame_after_request(window_id, generation, timeout_ms)
    )
  end

  @nif schedule: :dirty_io
  @spec set_theme(
          R.resource(RuntimeResource.t()),
          theme(),
          R.vec({String.t(), R.u32()}),
          R.option(R.f64())
        ) :: R.nif_result(term())
  defnif set_theme(runtime, mode, colors, overlay_opacity) do
    set_theme_impl(nif_env(), runtime, mode, colors, overlay_opacity)
  end

  @nif schedule: :dirty_io
  @spec set_fonts(
          R.resource(RuntimeResource.t()),
          R.vec(String.t()),
          String.t()
        ) :: R.nif_result(term())
  defnif set_fonts(runtime, paths, family) do
    set_fonts_impl(nif_env(), runtime, paths, family)
  end

  @nif schedule: :dirty_io
  @spec set_ui_scale(R.resource(RuntimeResource.t()), R.f64()) :: R.nif_result(term())
  defnif set_ui_scale(runtime, scale) do
    set_ui_scale_impl(nif_env(), runtime, scale)
  end

  @nif schedule: :dirty_io
  @spec set_menus(
          R.resource(RuntimeResource.t()),
          R.vec(String.t())
        ) :: R.nif_result(term())
  defnif set_menus(runtime, lines) do
    set_menus_impl(nif_env(), runtime, lines)
  end

  @nif schedule: :dirty_io
  @spec activate_window(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif activate_window(runtime, window_id) do
    activate_window_impl(nif_env(), runtime, window_id)
  end

  @nif schedule: :dirty_io
  @spec request_window_attention(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif request_window_attention(runtime, window_id) do
    request_window_attention_impl(nif_env(), runtime, window_id)
  end

  @nif schedule: :dirty_io
  @spec announce(
          R.resource(RuntimeResource.t()),
          R.u64(),
          String.t(),
          String.t()
        ) :: R.nif_result(term())
  defnif announce(runtime, window_id, text, politeness) do
    announce_impl(nif_env(), runtime, window_id, text, politeness)
  end

  @nif schedule: :dirty_io
  @spec prompt_path(
          R.resource(RuntimeResource.t()),
          R.u64(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: R.nif_result(term())
  defnif prompt_path(runtime, window_id, event, mode, directory, name) do
    prompt_path_impl(nif_env(), runtime, window_id, event, mode, directory, name)
  end

  # `kind` is "url" (open with its handler), "path" (open with its default app) or
  # "reveal" (show in the file manager).
  @nif schedule: :dirty_io
  @spec system_open(
          R.resource(RuntimeResource.t()),
          String.t(),
          String.t()
        ) :: R.nif_result(term())
  defnif system_open(runtime, kind, target) do
    system_open_impl(nif_env(), runtime, kind, target)
  end

  @nif schedule: :dirty_io
  @spec inspect_layout(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif inspect_layout(runtime, window_id) do
    inspect_layout_impl(nif_env(), runtime, window_id)
  end

  @nif schedule: :dirty_io
  @spec inspect_window(
          R.resource(RuntimeResource.t()),
          R.u64()
        ) :: R.nif_result(term())
  defnif inspect_window(runtime, window_id) do
    inspect_window_impl(nif_env(), runtime, window_id)
  end

  # `rect` is [] for the whole window or [x, y, width, height] in window points.
  @nif schedule: :dirty_io
  @spec capture_window(
          R.resource(RuntimeResource.t()),
          R.u64(),
          [R.f64()]
        ) :: R.nif_result(term())
  defnif capture_window(runtime, window_id, rect) do
    capture_window_impl(nif_env(), runtime, window_id, rect)
  end

  # `names` is [kind, button, key, paths...] and `numbers` is [x, y, delta_x, delta_y, clicks].
  @nif schedule: :dirty_io
  @spec inject_input(
          R.resource(RuntimeResource.t()),
          R.u64(),
          [String.t()],
          [R.f64()],
          [String.t()]
        ) :: R.nif_result(term())
  defnif inject_input(runtime, window_id, names, numbers, modifiers) do
    inject_input_impl(nif_env(), runtime, window_id, names, numbers, modifiers)
  end

  # The animation clock of every window: `action` is "status", "pause", "resume",
  # "finish" or "advance" (by `milliseconds`); `caret` is "hide", "initial" or "" for the
  # action's default.
  @nif schedule: :dirty_io
  @spec clock(
          R.resource(RuntimeResource.t()),
          String.t(),
          R.u64(),
          String.t()
        ) :: R.nif_result(term())
  defnif clock(runtime, action, milliseconds, caret) do
    clock_impl(nif_env(), runtime, action, milliseconds, caret)
  end

  # The system's text size setting as a scale: `action` "read", "follow" / "unfollow"
  # (the calling process is sent `{:gpui_system_text_scale, scale}` on every change), or
  # "simulate" with `scale` (0: the system's setting again). Returns `{scale, simulated}`.
  @nif schedule: :dirty_io
  @spec text_scale(String.t(), R.f64()) :: R.nif_result(term())
  defnif text_scale(action, scale) do
    text_scale_impl(nif_env(), action, scale)
  end

  # Whether windows can be captured here (`capture_window`): `{:ok, nil}`, or
  # `{:error, reason}` when this build or this platform can't.
  @spec capture_support() :: R.nif_result(term())
  defnif capture_support() do
    capture_support_impl(nif_env())
  end

  # The light or dark appearance the app's windows report: `mode` "" reads it, "light" or
  # "dark" simulates it, "system" follows the system's again. Returns `{mode, simulated}`.
  @nif schedule: :dirty_io
  @spec appearance(R.resource(RuntimeResource.t()), String.t()) :: R.nif_result(term())
  defnif appearance(runtime, mode) do
    appearance_impl(nif_env(), runtime, mode)
  end

  # The app's clipboard: `action` "read", "write" (`text`) or "clear". Returns its text
  # after, or nil.
  @nif schedule: :dirty_io
  @spec clipboard(R.resource(RuntimeResource.t()), String.t(), String.t()) ::
          R.nif_result(term())
  defnif clipboard(runtime, action, text) do
    clipboard_impl(nif_env(), runtime, action, text)
  end

  # A window's frames after the first `since` it drew (build-and-paint milliseconds each,
  # the most recent 4096 kept) and the process's resident memory, for
  # `GPUI.Inspector.perf`.
  @spec frame_times(
          R.resource(RuntimeResource.t()),
          R.u64(),
          R.u64()
        ) :: R.nif_result(term())
  defnif frame_times(runtime, window_id, since) do
    frame_times_impl(nif_env(), runtime, window_id, since)
  end

  # Crashes the process on purpose ("panic", "segv" or "abort"), for tests of crash
  # reports; development builds only.
  @spec test_crash(String.t()) :: R.nif_result(term())
  defnif test_crash(kind) do
    test_crash_impl(nif_env(), kind)
  end

  # Real platform input the runtime's windows received, for `GPUI.Inspector.record_start`:
  # `action` "start" clears and starts observing, "drain" returns what was observed since
  # the last call, "stop" returns it and stops.
  @nif schedule: :dirty_io
  @spec observe_input(R.resource(RuntimeResource.t()), String.t()) :: R.nif_result(term())
  defnif observe_input(runtime, action) do
    observe_input_impl(nif_env(), runtime, action)
  end

  # The window as the operating system's accessibility API shows it to screen readers,
  # for `GPUI.Inspector.os_a11y`: Windows reads UI Automation's control view of it, macOS
  # its NSAccessibility tree in-process, Linux its AT-SPI tree over D-Bus; other platforms
  # answer
  # `{:error, "os_accessibility_unsupported: ..."}`.
  @nif schedule: :dirty_io
  @spec os_accessibility(R.resource(RuntimeResource.t()), R.u64()) :: R.nif_result(term())
  defnif os_accessibility(runtime, window_id) do
    os_accessibility_impl(nif_env(), runtime, window_id)
  end

  @type root :: %{
          required(:tree) => term()
        }

  @type decoded :: %{
          required(:id) => R.u64(),
          required(:title) => String.t(),
          required(:size) => [R.u32()],
          required(:min_size) => R.option([R.u32()]),
          required(:resizable) => boolean(),
          required(:chrome) => chrome(),
          required(:lifecycle) => [Lifecycle.t()],
          required(:commands) => [{String.t(), String.t(), boolean(), boolean()}],
          required(:release_focus) => boolean(),
          required(:root) => root()
        }

  @type config :: %{
          required(:id) => R.u64(),
          required(:title) => String.t(),
          required(:width) => R.f32(),
          required(:height) => R.f32(),
          required(:min_width) => R.option(R.f32()),
          required(:min_height) => R.option(R.f32()),
          required(:resizable) => boolean(),
          required(:content_chrome) => boolean(),
          required(:close_request) => boolean(),
          required(:focus) => boolean(),
          required(:blur) => boolean(),
          required(:appearance) => boolean(),
          required(:state) => boolean(),
          required(:commands) => [{String.t(), String.t(), boolean(), boolean()}],
          required(:release_focus) => boolean(),
          required(:tree) => term()
        }

  @spec decode_update(update_request()) :: R.nif_result({R.u64(), ElementNode.t()})
  defrust decode_update(request) do
    case decode_tree(request.tree) do
      {:ok, tree} -> {:ok, {request.window_id, tree}}
      {:error, reason} -> {:error, reason}
    end
  end

  @allow :dead_code
  @spec normalize(decoded()) :: R.nif_result(config())
  defrust normalize(decoded) do
    case decoded.size do
      [width, height] when deref(width) > 0 and deref(height) > 0 ->
        {min_width, min_height} = normalize_min_size(decoded.min_size)

        close_request =
          Enum.any?(decoded.lifecycle.clone(), fn event -> event == lifecycle_close_request() end)

        focus =
          Enum.any?(decoded.lifecycle.clone(), fn event -> event == lifecycle_focus() end)

        blur = Enum.any?(decoded.lifecycle.clone(), fn event -> event == lifecycle_blur() end)

        appearance =
          Enum.any?(decoded.lifecycle.clone(), fn event -> event == lifecycle_appearance() end)

        state = Enum.any?(decoded.lifecycle, fn event -> event == lifecycle_state() end)

        {:ok,
         %{
           id: decoded.id,
           title: decoded.title,
           width: cast(deref(width), R.f32()),
           height: cast(deref(height), R.f32()),
           min_width: min_width,
           min_height: min_height,
           resizable: decoded.resizable,
           content_chrome: decoded.chrome == chrome_content(),
           close_request: close_request,
           focus: focus,
           blur: blur,
           appearance: appearance,
           state: state,
           commands: decoded.commands,
           release_focus: decoded.release_focus,
           tree: decoded.root.tree
         }}

      _other ->
        {:error, badarg()}
    end
  end

  @allow :dead_code
  @spec normalize_min_size(R.option([R.u32()])) ::
          {R.option(R.f32()), R.option(R.f32())}
  defrustp(normalize_min_size(nil), do: {nil, nil})

  defrustp normalize_min_size({:some, size}) do
    case size do
      [width, height] when deref(width) > 0 and deref(height) > 0 ->
        {some(cast(deref(width), R.f32())), some(cast(deref(height), R.f32()))}

      _invalid ->
        {nil, nil}
    end
  end
end
