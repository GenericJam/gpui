defmodule GPUI.EventTest do
  use ExUnit.Case, async: true

  alias GPUI.Event

  test "exposes one native injection subset from the canonical event contract" do
    assert Event.injectable_types() == [
             :click,
             :command,
             :change,
             :release,
             :search,
             :submit,
             :keydown,
             :keyup,
             :window_close_request,
             :window_focus,
             :window_blur,
             :window_closed
           ]
  end

  test "requires an explicit known event type" do
    assert {:error, {:invalid_event, :type}} =
             Event.normalize(%{window_id: 1, event: "save"})

    assert {:error, {:unsupported_event_type, :mystery}} =
             Event.normalize(%{type: :mystery, window_id: 1})

    assert {:error, {:invalid_event, :type}} =
             Event.normalize(%{type: "click", window_id: 1, event: "save"})
  end

  test "requires a positive window id and bounded non-empty routed event name" do
    assert {:error, {:invalid_event, :window_id}} =
             Event.normalize(%{type: :click, event: "save"})

    assert {:error, {:invalid_event, :window_id}} =
             Event.normalize(%{type: :click, window_id: 0, event: "save"})

    assert {:error, {:invalid_event, :event}} =
             Event.normalize(%{type: :click, window_id: 1, event: ""})

    assert {:error, {:invalid_event, :event}} =
             Event.normalize(%{type: :click, window_id: 1, event: :save})

    assert {:error, {:invalid_event, :event}} =
             Event.normalize(%{type: :click, window_id: 1, event: :binary.copy("x", 513)})
  end

  test "accepts lifecycle events without application event names" do
    assert {:ok, %{type: :window_focus, window_id: 1}} =
             Event.normalize(%{type: :window_focus, window_id: 1})

    assert {:error, {:invalid_event, :event}} =
             Event.normalize(%{type: :window_focus, window_id: 1, event: "focus"})
  end

  test "pointer facts become a phase and a position within the container" do
    assert {:ok, %{value: %{phase: :move, x: 12.5, y: 40.0, width: 300.0, height: 400.0}}} =
             Event.normalize(%{
               type: :pointer,
               window_id: 1,
               event: "crop",
               value: [1.0, 12.5, 40.0, 300.0, 400.0]
             })

    # Already normalized (a test or an injected event) stays as it is.
    value = %{phase: :up, x: -3, y: 410, width: 300, height: 400}

    assert {:ok, %{value: ^value}} =
             Event.normalize(%{type: :pointer, window_id: 1, event: "crop", value: value})

    for value <- [[3, 1, 1, 1, 1], [0, 1, 1, 1], [0, :nan, 1, 1, 1], %{phase: :hover}] do
      assert {:error, {:invalid_event, :value}} =
               Event.normalize(%{type: :pointer, window_id: 1, event: "crop", value: value})
    end
  end

  test "a scroll report is an offset with the view and content heights, none negative" do
    value = %{offset_y: 40.0, max_offset_y: 300.0, viewport_height: 100.0, content_height: 400.0}

    assert {:ok, %{type: :scroll, event: "scrolled", value: ^value}} =
             Event.normalize(%{type: :scroll, window_id: 1, event: "scrolled", value: value})

    for value <- [
          %{value | offset_y: -1.0},
          %{value | max_offset_y: :nan},
          Map.delete(value, :content_height),
          Map.put(value, :offset_x, 0.0),
          [40.0, 100.0, 300.0]
        ] do
      assert {:error, {:invalid_event, :value}} =
               Event.normalize(%{type: :scroll, window_id: 1, event: "scrolled", value: value})
    end
  end

  test "validates representative event value shapes" do
    assert {:ok, %{type: :click}} =
             Event.normalize(%{type: :click, window_id: 1, event: "save"})

    assert {:error, {:invalid_event, :value}} =
             Event.normalize(%{type: :click, window_id: 1, event: "save", value: true})

    assert {:ok, %{value: %{modifiers: [:primary, :shift]}}} =
             Event.normalize(%{
               type: :click,
               window_id: 1,
               event: "select",
               value: %{modifiers: [:primary, :shift]}
             })

    for modifiers <- [[], [:shift, :primary], [:shift, :shift], [:meta]] do
      assert {:error, {:invalid_event, :value}} =
               Event.normalize(%{
                 type: :click,
                 window_id: 1,
                 event: "select",
                 value: %{modifiers: modifiers}
               })
    end

    assert {:ok, %{value: %{repeat: true}}} =
             Event.normalize(%{
               type: :command,
               window_id: 1,
               event: "next_page",
               value: %{repeat: true}
             })

    for value <- [%{repeat: false}, %{repeat: true, modifiers: []}, true] do
      assert {:error, {:invalid_event, :value}} =
               Event.normalize(%{type: :command, window_id: 1, event: "scan", value: value})
    end

    assert {:ok, %{value: ["page-2", "page-5", "before"]}} =
             Event.normalize(%{
               type: :item_drop,
               window_id: 1,
               event: "dropped",
               value: ["page-2", "page-5", "before"]
             })

    assert {:ok, %{value: ["page-2"]}} =
             Event.normalize(%{
               type: :item_drag_end,
               window_id: 1,
               event: "ended",
               value: ["page-2"]
             })

    for value <- [["page-2", "page-5", "middle"], ["page-2", ""], [], "page-2"] do
      assert {:error, {:invalid_event, :value}} =
               Event.normalize(%{
                 type: :item_drag_over,
                 window_id: 1,
                 event: "over",
                 value: value
               })
    end

    assert {:ok, %{value: false}} =
             Event.normalize(%{
               type: :change,
               window_id: 1,
               event: "enabled",
               value: false
             })

    assert {:error, {:invalid_event, :value}} =
             Event.normalize(%{type: :change, window_id: 1, event: "enabled", value: %{}})

    assert {:ok, %{value: %{first: 2, last: 5}}} =
             Event.normalize(%{
               type: :range,
               window_id: 1,
               event: "visible",
               value: %{first: 2, last: 5}
             })

    assert {:error, {:invalid_event, :value}} =
             Event.normalize(%{
               type: :range,
               window_id: 1,
               event: "visible",
               value: %{first: 5, last: 2}
             })
  end
end
