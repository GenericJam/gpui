defmodule GPUI.Native.Generated do
  @moduledoc "Generated Rustler NIF declarations loaded by GPUI.Native.NIF."
  defmacro __using__(_opts) do
    quote do
      def decode_image(_bytes) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def decode_image_thumbnail(_bytes, _max_width, _max_height) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def text_buffer_new(_text, _revision, _selections) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def text_buffer_snapshot(_buffer) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def text_buffer_transact(_buffer, _transaction) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def text_buffer_undo(_buffer, _base_revision) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def text_buffer_redo(_buffer, _base_revision) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def host_info do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_build do
        :erlang.nif_error(:nif_not_loaded)
      end

      def set_app_identity(_identifier, _name) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def set_app_icon(_paths, _small_path) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def check_app_icon(_path) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def package_app_icon(_path, _small_path) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def start_runtime do
        :erlang.nif_error(:nif_not_loaded)
      end

      def stop_runtime(_runtime) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def open_window(_runtime, _window) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def update_window(_runtime, _window_id, _tree) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def close_window(_runtime, _window_id) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def await_frame(_runtime, _window_id, _timeout_ms) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def frame_token(_runtime, _window_id) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def await_frame_after(_runtime, _window_id, _generation, _timeout_ms) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def set_theme(_runtime, _mode, _colors, _overlay_opacity) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def set_fonts(_runtime, _paths, _family) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def set_ui_scale(_runtime, _scale) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def set_menus(_runtime, _lines) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def activate_window(_runtime, _window_id) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def request_window_attention(_runtime, _window_id) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def announce(_runtime, _window_id, _text, _politeness) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def prompt_path(_runtime, _window_id, _event, _mode, _directory, _name) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def system_open(_runtime, _kind, _target) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def inspect_layout(_runtime, _window_id) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def inject_input(_runtime, _window_id, _names, _numbers, _modifiers) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def inspect_window(_runtime, _window_id) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def capture_window(_runtime, _window_id, _rect) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def clock(_runtime, _action, _milliseconds, _caret) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def text_scale(_action, _scale) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def capture_support do
        :erlang.nif_error(:nif_not_loaded)
      end

      def appearance(_runtime, _mode) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def clipboard(_runtime, _action, _text) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def frame_times(_runtime, _window_id, _since) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def test_crash(_kind) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def observe_input(_runtime, _action) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def os_accessibility(_runtime, _window_id) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def put_resource(_runtime, _resource_id, _resource) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def drop_resource(_runtime, _resource_id) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def stream_open(_runtime, _stream_id) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def stream_push(_stream, _data, _format, _width, _height, _stride) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def stream_close(_stream) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def stream_stats(_stream) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def stream_await(_stream, _seq, _timeout_ms) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def drain_events(_runtime) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def inject_event(_runtime, _event) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_start(_width, _height, _commands, _release_focus) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_render(_session, _tree) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_resize(_session, _width, _height) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_bounds(_session, _target) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_focus(_session, _target) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_click(_session, _target) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_hover(_session, _target) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_drag(_session, _from_x, _from_y, _to_x, _to_y) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_click_at(_session, _x, _y) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_scroll(_session, _target, _delta_x, _delta_y) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_input(_session, _text) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_key(_session, _key, _repeats) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_advance(_session, _milliseconds) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_idle(_session) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_events(_session) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_accessibility(_session) do
        :erlang.nif_error(:nif_not_loaded)
      end

      def native_test_stop(_session) do
        :erlang.nif_error(:nif_not_loaded)
      end
    end
  end
end
