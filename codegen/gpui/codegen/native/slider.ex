defmodule GPUI.Codegen.Native.Slider do
  @moduledoc "Generates slider event emission and the tracking of values sent to the view."

  use RustQ.Meta,
    rust_sources: [
      "apps/gpui_components/native/src/controlled.rs",
      "apps/gpui_components/native/src/slider.rs"
    ]

  alias RustQ.Type, as: R

  @spec change_event(R.ref(SharedBinding.t(R.f64()))) :: {R.option(String.t()), boolean()}
  defrust change_event(binding) do
    case binding.lock() do
      {:ok, guard} -> {guard.event.clone(), true}
      {:error, _} -> {none(), false}
    end
  end

  @spec release_event(R.ref(SharedBinding.t(R.f64())), R.ref(SharedEvent.t())) ::
          {R.option(String.t()), boolean()}
  defrust release_event(binding, release) do
    event =
      case release.lock() do
        {:ok, guard} -> guard.clone()
        {:error, _} -> none()
      end

    # Without a change event the release carries the value the view answers.
    track =
      case binding.lock() do
        {:ok, guard} -> guard.event.is_none() and event.is_some()
        {:error, _} -> false
      end

    {event, track}
  end

  @spec handle_slider(
          R.ref(SharedBinding.t(R.f64())),
          R.ref(SharedEvent.t()),
          R.ref(ComponentHost.t()),
          R.u64(),
          R.ref(SliderEvent.t())
        ) :: R.unit()
  defrust handle_slider(binding, release, host, window_id, event) do
    {change, event_name, value, track} =
      case event do
        enum_variant(SliderEvent, :change, value) ->
          value = number(deref(value))
          {name, track} = change_event(binding)
          {true, name, value, track}

        enum_variant(SliderEvent, :release, value) ->
          value = number(deref(value))
          {name, track} = release_event(binding, release)
          {false, name, value, track}
      end

    case event_name do
      {:some, name} ->
        payload =
          struct_literal(ComponentValueEvent,
            envelope: struct_literal(ComponentEventEnvelope, window_id: window_id, event: name),
            value: enum_variant(ComponentValue, :number, value)
          )

        result =
          host.emit(
            if change do
              enum_variant(ComponentEvent, :change, payload)
            else
              enum_variant(ComponentEvent, :release, payload)
            end
          )

        case result do
          {:ok, sequence} ->
            if track do
              case binding.lock() do
                {:ok, guard} -> guard.push_pending(value, sequence)
                {:error, _} -> :ok
              end
            end

          {:error, _} ->
            :ok
        end

      :none ->
        :ok
    end

    :ok
  end
end
