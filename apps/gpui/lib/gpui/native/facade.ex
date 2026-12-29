defmodule GPUI.Native.Facade do
  @moduledoc "Generated native boundary delegates used by GPUI.Native."
  defmacro __using__(_opts) do
    quote do
      def decode_image(_bytes) do
        apply(GPUI.Native.Backend.module(), :decode_image, [_bytes])
      end

      def decode_image_thumbnail(_bytes, _max_width, _max_height) do
        apply(GPUI.Native.Backend.module(), :decode_image_thumbnail, [
          _bytes,
          _max_width,
          _max_height
        ])
      end

      def text_buffer_new(_text, _revision, _selections) do
        apply(GPUI.Native.Backend.module(), :text_buffer_new, [_text, _revision, _selections])
      end

      def text_buffer_snapshot(_buffer) do
        apply(GPUI.Native.Backend.module(), :text_buffer_snapshot, [_buffer])
      end

      def text_buffer_transact(_buffer, _transaction) do
        apply(GPUI.Native.Backend.module(), :text_buffer_transact, [_buffer, _transaction])
      end

      def text_buffer_undo(_buffer, _base_revision) do
        apply(GPUI.Native.Backend.module(), :text_buffer_undo, [_buffer, _base_revision])
      end

      def text_buffer_redo(_buffer, _base_revision) do
        apply(GPUI.Native.Backend.module(), :text_buffer_redo, [_buffer, _base_revision])
      end

      def host_info() do
        apply(GPUI.Native.Backend.module(), :host_info, [])
      end

      def native_build() do
        apply(GPUI.Native.Backend.module(), :native_build, [])
      end

      def set_app_identity(_identifier, _name) do
        apply(GPUI.Native.Backend.module(), :set_app_identity, [_identifier, _name])
      end

      def set_app_icon(_paths, _small_path) do
        apply(GPUI.Native.Backend.module(), :set_app_icon, [_paths, _small_path])
      end

      def check_app_icon(_path) do
        apply(GPUI.Native.Backend.module(), :check_app_icon, [_path])
      end

      def package_app_icon(_path, _small_path) do
        apply(GPUI.Native.Backend.module(), :package_app_icon, [_path, _small_path])
      end

      def start_runtime() do
        apply(GPUI.Native.Backend.module(), :start_runtime, [])
      end

      def stop_runtime(_runtime) do
        apply(GPUI.Native.Backend.module(), :stop_runtime, [_runtime])
      end

      def open_window(_runtime, _window) do
        apply(GPUI.Native.Backend.module(), :open_window, [_runtime, _window])
      end

      def update_window(_runtime, _window_id, _tree) do
        apply(GPUI.Native.Backend.module(), :update_window, [_runtime, _window_id, _tree])
      end

      def close_window(_runtime, _window_id) do
        apply(GPUI.Native.Backend.module(), :close_window, [_runtime, _window_id])
      end

      def await_frame(_runtime, _window_id, _timeout_ms) do
        apply(GPUI.Native.Backend.module(), :await_frame, [_runtime, _window_id, _timeout_ms])
      end

      def frame_token(_runtime, _window_id) do
        apply(GPUI.Native.Backend.module(), :frame_token, [_runtime, _window_id])
      end

      def await_frame_after(_runtime, _window_id, _generation, _timeout_ms) do
        apply(GPUI.Native.Backend.module(), :await_frame_after, [
          _runtime,
          _window_id,
          _generation,
          _timeout_ms
        ])
      end

      def set_theme(_runtime, _mode, _colors, _overlay_opacity) do
        apply(GPUI.Native.Backend.module(), :set_theme, [
          _runtime,
          _mode,
          _colors,
          _overlay_opacity
        ])
      end

      def set_fonts(_runtime, _paths, _family) do
        apply(GPUI.Native.Backend.module(), :set_fonts, [_runtime, _paths, _family])
      end

      def set_ui_scale(_runtime, _scale) do
        apply(GPUI.Native.Backend.module(), :set_ui_scale, [_runtime, _scale])
      end

      def set_menus(_runtime, _lines) do
        apply(GPUI.Native.Backend.module(), :set_menus, [_runtime, _lines])
      end

      def activate_window(_runtime, _window_id) do
        apply(GPUI.Native.Backend.module(), :activate_window, [_runtime, _window_id])
      end

      def request_window_attention(_runtime, _window_id) do
        apply(GPUI.Native.Backend.module(), :request_window_attention, [_runtime, _window_id])
      end

      def announce(_runtime, _window_id, _text, _politeness) do
        apply(GPUI.Native.Backend.module(), :announce, [_runtime, _window_id, _text, _politeness])
      end

      def prompt_path(_runtime, _window_id, _event, _mode, _directory, _name) do
        apply(GPUI.Native.Backend.module(), :prompt_path, [
          _runtime,
          _window_id,
          _event,
          _mode,
          _directory,
          _name
        ])
      end

      def system_open(_runtime, _kind, _target) do
        apply(GPUI.Native.Backend.module(), :system_open, [_runtime, _kind, _target])
      end

      def inspect_layout(_runtime, _window_id) do
        apply(GPUI.Native.Backend.module(), :inspect_layout, [_runtime, _window_id])
      end

      def inject_input(_runtime, _window_id, _names, _numbers, _modifiers) do
        apply(GPUI.Native.Backend.module(), :inject_input, [
          _runtime,
          _window_id,
          _names,
          _numbers,
          _modifiers
        ])
      end

      def inspect_window(_runtime, _window_id) do
        apply(GPUI.Native.Backend.module(), :inspect_window, [_runtime, _window_id])
      end

      def capture_window(_runtime, _window_id, _rect) do
        apply(GPUI.Native.Backend.module(), :capture_window, [_runtime, _window_id, _rect])
      end

      def clock(_runtime, _action, _milliseconds, _caret) do
        apply(GPUI.Native.Backend.module(), :clock, [_runtime, _action, _milliseconds, _caret])
      end

      def text_scale(_action, _scale) do
        apply(GPUI.Native.Backend.module(), :text_scale, [_action, _scale])
      end

      def capture_support() do
        apply(GPUI.Native.Backend.module(), :capture_support, [])
      end

      def appearance(_runtime, _mode) do
        apply(GPUI.Native.Backend.module(), :appearance, [_runtime, _mode])
      end

      def clipboard(_runtime, _action, _text) do
        apply(GPUI.Native.Backend.module(), :clipboard, [_runtime, _action, _text])
      end

      def frame_times(_runtime, _window_id, _since) do
        apply(GPUI.Native.Backend.module(), :frame_times, [_runtime, _window_id, _since])
      end

      def test_crash(_kind) do
        apply(GPUI.Native.Backend.module(), :test_crash, [_kind])
      end

      def observe_input(_runtime, _action) do
        apply(GPUI.Native.Backend.module(), :observe_input, [_runtime, _action])
      end

      def os_accessibility(_runtime, _window_id) do
        apply(GPUI.Native.Backend.module(), :os_accessibility, [_runtime, _window_id])
      end

      def put_resource(_runtime, _resource_id, _resource) do
        apply(GPUI.Native.Backend.module(), :put_resource, [_runtime, _resource_id, _resource])
      end

      def drop_resource(_runtime, _resource_id) do
        apply(GPUI.Native.Backend.module(), :drop_resource, [_runtime, _resource_id])
      end

      def stream_open(_runtime, _stream_id) do
        apply(GPUI.Native.Backend.module(), :stream_open, [_runtime, _stream_id])
      end

      def stream_push(_stream, _data, _format, _width, _height, _stride) do
        apply(GPUI.Native.Backend.module(), :stream_push, [
          _stream,
          _data,
          _format,
          _width,
          _height,
          _stride
        ])
      end

      def stream_close(_stream) do
        apply(GPUI.Native.Backend.module(), :stream_close, [_stream])
      end

      def stream_stats(_stream) do
        apply(GPUI.Native.Backend.module(), :stream_stats, [_stream])
      end

      def stream_await(_stream, _seq, _timeout_ms) do
        apply(GPUI.Native.Backend.module(), :stream_await, [_stream, _seq, _timeout_ms])
      end

      def drain_events(_runtime) do
        apply(GPUI.Native.Backend.module(), :drain_events, [_runtime])
      end

      def inject_event(_runtime, _event) do
        apply(GPUI.Native.Backend.module(), :inject_event, [_runtime, _event])
      end

      def native_test_start(_width, _height, _commands, _release_focus) do
        apply(GPUI.Native.Backend.module(), :native_test_start, [
          _width,
          _height,
          _commands,
          _release_focus
        ])
      end

      def native_test_render(_session, _tree) do
        apply(GPUI.Native.Backend.module(), :native_test_render, [_session, _tree])
      end

      def native_test_resize(_session, _width, _height) do
        apply(GPUI.Native.Backend.module(), :native_test_resize, [_session, _width, _height])
      end

      def native_test_bounds(_session, _target) do
        apply(GPUI.Native.Backend.module(), :native_test_bounds, [_session, _target])
      end

      def native_test_focus(_session, _target) do
        apply(GPUI.Native.Backend.module(), :native_test_focus, [_session, _target])
      end

      def native_test_click(_session, _target) do
        apply(GPUI.Native.Backend.module(), :native_test_click, [_session, _target])
      end

      def native_test_hover(_session, _target) do
        apply(GPUI.Native.Backend.module(), :native_test_hover, [_session, _target])
      end

      def native_test_drag(_session, _from_x, _from_y, _to_x, _to_y) do
        apply(GPUI.Native.Backend.module(), :native_test_drag, [
          _session,
          _from_x,
          _from_y,
          _to_x,
          _to_y
        ])
      end

      def native_test_click_at(_session, _x, _y) do
        apply(GPUI.Native.Backend.module(), :native_test_click_at, [_session, _x, _y])
      end

      def native_test_scroll(_session, _target, _delta_x, _delta_y) do
        apply(GPUI.Native.Backend.module(), :native_test_scroll, [
          _session,
          _target,
          _delta_x,
          _delta_y
        ])
      end

      def native_test_input(_session, _text) do
        apply(GPUI.Native.Backend.module(), :native_test_input, [_session, _text])
      end

      def native_test_key(_session, _key, _repeats) do
        apply(GPUI.Native.Backend.module(), :native_test_key, [_session, _key, _repeats])
      end

      def native_test_advance(_session, _milliseconds) do
        apply(GPUI.Native.Backend.module(), :native_test_advance, [_session, _milliseconds])
      end

      def native_test_idle(_session) do
        apply(GPUI.Native.Backend.module(), :native_test_idle, [_session])
      end

      def native_test_events(_session) do
        apply(GPUI.Native.Backend.module(), :native_test_events, [_session])
      end

      def native_test_accessibility(_session) do
        apply(GPUI.Native.Backend.module(), :native_test_accessibility, [_session])
      end

      def native_test_stop(_session) do
        apply(GPUI.Native.Backend.module(), :native_test_stop, [_session])
      end
    end
  end
end
