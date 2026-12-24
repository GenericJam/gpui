defmodule GPUI.Inspector.RecordingTest do
  use ExUnit.Case, async: true

  alias GPUI.Inspector.{Recorder, Recording}

  # The macOS shape: cmd is the primary modifier.
  defp recording, do: Recording.new(primary: "cmd")

  defp record(observations, state \\ recording()),
    do: observations |> Enum.reduce(state, &Recording.add(&2, &1)) |> Recording.steps()

  defp press(target, point, opts \\ []) do
    base = %{
      point: point,
      button: Keyword.get(opts, :button, "left"),
      clicks: Keyword.get(opts, :clicks, 1),
      modifiers: Keyword.get(opts, :modifiers, []),
      target: target,
      position: Keyword.get(opts, :position, [5, 5]),
      element: Keyword.get(opts, :element, %{type: :div, value: nil, precise: false}),
      window: opts[:window]
    }

    [Map.put(base, :kind, :down), Map.merge(base, %{kind: :up, point: opts[:to] || point})]
  end

  defp key(key, text, focused, modifiers \\ []),
    do: %{kind: :key, key: key, text: text, modifiers: modifiers, focused: focused}

  defp keys(text, focused),
    do: for(char <- String.graphemes(text), do: key(String.downcase(char), char, focused))

  # The auto-repeat of a key held down, and a key coming up.
  defp held(key), do: Map.put(key, :held, true)

  defp up(key),
    do: %{kind: :key_up, key: key.key, modifiers: key.modifiers, window: key[:window]}

  # Pressed and released.
  defp tap(key), do: [key, up(key)]

  @email %{target: "email", editable: true, value: ""}

  # Observations arriving `ms` apart, from 1000.
  defp timed(observations, ms) do
    observations
    |> Enum.with_index()
    |> Enum.map(fn {observation, index} -> Map.put(observation, :time_ms, 1000 + index * ms) end)
  end

  defp finger(phase, point, target \\ "list"),
    do: %{kind: :touch, phase: phase, point: point, target: target, position: [5, 5]}

  describe "pointer input" do
    test "a press and release in place is a click on its target" do
      assert record(press("save", {10, 10})) == [
               %{"cmd" => "click", "args" => %{"target" => "save"}}
             ]
    end

    test "a left press held half a second or more is a long press held that long" do
      assert record(timed(press("pad", {10, 10}), 750)) == [
               %{"cmd" => "long_press", "args" => %{"target" => "pad", "duration" => 750}}
             ]

      # Quicker, modified or not the left button: a click.
      assert [%{"cmd" => "click"}] = record(timed(press("pad", {10, 10}), 200))
      assert [%{"cmd" => "click"}] = record(timed(press("pad", {10, 10}, button: "right"), 750))

      assert [%{"cmd" => "click"}] =
               record(timed(press("pad", {10, 10}, modifiers: ["shift"]), 750))
    end

    test "a finger is a touch: a tap, a held tap, or a pan by how far it went" do
      assert record(timed([finger("start", {10, 10}), finger("end", {11, 10})], 80)) == [
               %{"cmd" => "touch", "args" => %{"target" => "list"}}
             ]

      assert record(timed([finger("start", {10, 10}), finger("end", {10, 10})], 600)) == [
               %{"cmd" => "touch", "args" => %{"target" => "list", "hold" => 600}}
             ]

      pan = [finger("start", {10, 100}), finger("move", {10, 60}), finger("end", {10, 10})]

      assert record(timed(pan, 30)) == [
               %{
                 "cmd" => "touch",
                 "args" => %{
                   "target" => %{"test_id" => "list", "position" => [5, 5]},
                   "by" => [0, -90]
                 }
               }
             ]

      # A cancelled touch, and the end of one that began before the recording, are no step.
      assert record([finger("start", {10, 10}), finger("cancel", {10, 10})]) == []
      assert record([finger("move", {10, 10}), finger("end", {10, 10})]) == []
    end

    test "right clicks and held modifiers are kept, the primary modifier portably" do
      steps =
        record(press("row-1", {10, 10}, button: "right", modifiers: ["shift", "cmd"]))

      assert steps == [
               %{
                 "cmd" => "click",
                 "args" => %{
                   "target" => "row-1",
                   "button" => "right",
                   "modifiers" => ["primary", "shift"]
                 }
               }
             ]
    end

    test "the second click of a double click turns the click into a dblclick" do
      steps = record(press("item", {10, 10}) ++ press("item", {10, 10}, clicks: 2))
      assert steps == [%{"cmd" => "dblclick", "args" => %{"target" => "item"}}]
    end

    test "a press that moves past the drag threshold is a drag between positioned targets" do
      steps =
        record([
          %{
            kind: :down,
            point: {10, 10},
            button: "left",
            clicks: 1,
            modifiers: [],
            target: "grip-1",
            position: [4, 6],
            element: nil
          },
          %{
            kind: :up,
            point: {10, 90},
            button: "left",
            clicks: 1,
            modifiers: [],
            target: %{"role" => "listitem", "name" => "Row 3", "exact" => true},
            position: [20.04, 2],
            element: nil
          }
        ])

      assert steps == [
               %{
                 "cmd" => "drag",
                 "args" => %{
                   "from" => %{"test_id" => "grip-1", "position" => [4, 6]},
                   "to" => %{
                     "role" => "listitem",
                     "name" => "Row 3",
                     "exact" => true,
                     "position" => [20, 2]
                   }
                 }
               }
             ]
    end

    test "a small wobble during a click is still a click" do
      assert [%{"cmd" => "click"}] = record(press("save", {10, 10}, to: {12, 11}))
    end

    test "a click where the place matters (a slider) lands at the same place" do
      element = %{type: :ui_slider, value: "3", precise: true}
      steps = record(press("volume", {10, 10}, element: element, position: [42.5, 8]))

      assert steps == [
               %{
                 "cmd" => "click",
                 "args" => %{"target" => %{"test_id" => "volume", "position" => [42.5, 8]}}
               }
             ]
    end

    test "a press on nothing is a click at the point; other windows are named" do
      steps = record(press(nil, {12.345, 7}, window: 2))
      assert steps == [%{"cmd" => "click", "args" => %{"target" => [12.3, 7], "window" => 2}}]
    end

    # As the recorder resolves presses against the window. An id is kept by default: only
    # the app knows whether it changes between runs. With `stable: true` (record_start's
    # stable_targets) one that looks generated gives way to what else names the element.
    test "a press on an element with a generated-looking id keeps it, or with stable " <>
           "targets records its role and name instead" do
      button = fn index, id, name, x ->
        %{
          index: index,
          order: index,
          id: id,
          role: "button",
          name: name,
          label: name,
          text: nil,
          tag: "div",
          type: :div,
          value: nil,
          editable: false,
          features: ["click"],
          x: x,
          y: 0.0,
          width: 50.0,
          height: 20.0,
          clip: {0.0, 0.0, 400.0, 300.0}
        }
      end

      model = %{
        nodes: %{},
        viewport: {0.0, 0.0, 400.0, 300.0},
        elements: [
          button.(1, "draft-426aec762192fb0d1f0f8e089eedc504", "Discard draft", 0.0),
          button.(2, "save", "Save", 100.0),
          # Its role and name fit two: the first of those, which the next run has too.
          button.(3, "drop-9f3c51d0e2a84b7c", "Drop", 200.0),
          button.(4, nil, "Drop", 300.0)
        ]
      }

      press = fn x, opts ->
        input = %{kind: "down", window_id: 1, x: x, y: 10.0, modifiers: [], button: "left"}
        Recorder.resolve(model, Map.put(input, :clicks, 1), 1, opts).target
      end

      assert press.(10.0, []) == "draft-426aec762192fb0d1f0f8e089eedc504"
      assert press.(210.0, []) == "drop-9f3c51d0e2a84b7c"

      assert press.(10.0, stable: true) ==
               %{"role" => "button", "name" => "Discard draft", "exact" => true}

      assert press.(110.0, stable: true) == "save"

      assert press.(210.0, stable: true) ==
               %{"role" => "button", "name" => "Drop", "exact" => true, "nth" => 0}
    end

    # A virtual list scrolled past its first items doesn't draw them, but replaying an
    # `nth` counts them (`Inspector.resolve/3`): the recorded `nth` must count them too.
    test "an nth among a virtual list's items counts the items it doesn't draw" do
      item = fn n ->
        %{
          type: :ui_virtual_item,
          attrs: %{id: "item-#{n}"},
          children: [
            %{
              type: :button,
              attrs: %{id: "open-9f3c51d0e2a8#{n}", "phx-click": "open"},
              children: [%{type: :text, attrs: %{}, children: ["Open"]}]
            }
          ]
        }
      end

      tree = %{
        type: :div,
        attrs: %{},
        children: [
          %{type: :ui_virtual_collection, attrs: %{id: "items"}, children: Enum.map(1..4, item)}
        ]
      }

      # Pre-order: root 0, collection 1, then item, button, text per item (2-4, 5-7, 8-10,
      # 11-13). Items 3 and 4 are drawn.
      laid = fn index, tag, y, extra ->
        Map.merge(
          %{index: index, tag: tag, x: 0.0, y: y, width: 200.0, height: 20.0, order: index}
          |> Map.merge(%{id: nil, features: [], role: nil, label: nil, text: nil, scroll: nil}),
          Map.new(extra)
        )
      end

      elements = [
        laid.(0, "div", 0.0, width: 400.0, height: 300.0),
        laid.(1, "ui_virtual_collection", 0.0,
          id: "items",
          height: 100.0,
          features: ["scroll"],
          scroll: [0.0, 40.0, 0.0, 40.0]
        ),
        laid.(8, "ui_virtual_item", 0.0, id: "item-3"),
        laid.(9, "button", 0.0, id: "open-9f3c51d0e2a83", features: ["click"]),
        laid.(10, "text", 0.0, text: "Open"),
        laid.(11, "ui_virtual_item", 20.0, id: "item-4"),
        laid.(12, "button", 20.0, id: "open-9f3c51d0e2a84", features: ["click"]),
        laid.(13, "text", 20.0, text: "Open")
      ]

      model =
        GPUI.Inspector.Model.build(
          %{frame: 1, width: 400.0, height: 300.0, elements: elements},
          tree
        )

      third = Enum.find(model.elements, &(&1.index == 9))

      assert %{"role" => "button", "name" => "Open", "nth" => 2} =
               Recorder.locator(model, third, stable: true)
    end
  end

  describe "keyboard input" do
    test "typing into an input is one fill with the text it ended up showing" do
      steps =
        record(
          press("email", {5, 5}) ++
            keys("ada@x", @email) ++
            [%{kind: :value, target: "email", value: "ada@x.org"}] ++
            press("save", {5, 40})
        )

      assert steps == [
               %{"cmd" => "click", "args" => %{"target" => "email"}},
               %{"cmd" => "fill", "args" => %{"target" => "email", "text" => "ada@x.org"}},
               %{"cmd" => "click", "args" => %{"target" => "save"}}
             ]
    end

    test "without the input's value, typed text and backspaces are replayed onto what it showed" do
      focused = %{@email | value: "ab"}
      observed = keys("cd", focused) ++ [key("backspace", nil, focused)] ++ keys("é", focused)

      assert record(observed) == [
               %{"cmd" => "fill", "args" => %{"target" => "email", "text" => "abcé"}}
             ]
    end

    test "typing that leaves the input as it was records nothing" do
      focused = %{@email | value: "a"}
      assert record([key("b", "b", focused), key("backspace", nil, focused)]) == []
    end

    test "keys that end typing are presses, after the fill" do
      steps =
        record(
          keys("hi", @email) ++
            tap(key("enter", "\r", @email)) ++
            tap(key("tab", "\t", @email, ["shift"])) ++ tap(key("s", "s", nil, ["cmd"]))
        )

      assert steps == [
               %{"cmd" => "fill", "args" => %{"target" => "email", "text" => "hi"}},
               %{"cmd" => "press", "args" => %{"key" => "enter"}},
               %{"cmd" => "press", "args" => %{"key" => "shift-tab"}},
               %{"cmd" => "press", "args" => %{"key" => "primary-s"}}
             ]
    end

    test "the key or press ending the typing says what was typed, past a lagging value" do
      # The value read while typing lags behind the keys (the view hadn't rendered the
      # rest yet); Enter and the click arrive with what the field held.
      for ending <- [
            [Map.put(key("enter", "\r", @email), :field_value, "Rent note")],
            press("save", {5, 40}) |> List.update_at(0, &Map.put(&1, :field_value, "Rent note"))
          ] do
        steps =
          record(
            keys("Rent note", @email) ++
              [%{kind: :value, target: "email", value: "R"}] ++ ending
          )

        assert [%{"cmd" => "fill", "args" => %{"target" => "email", "text" => "Rent note"}} | _] =
                 steps
      end
    end

    test "a press in another window doesn't lend its field's text to the fill" do
      other = press("search", {5, 5}, window: 2)
      ending = List.update_at(other, 0, &Map.put(&1, :field_value, "other window"))
      steps = record(keys("hi", @email) ++ ending)

      assert [%{"cmd" => "fill", "args" => %{"target" => "email", "text" => "hi"}} | _] = steps
      state = Enum.reduce(keys("hi", @email), recording(), &Recording.add(&2, &1))
      refute Recording.field_value?(state, hd(ending))
      assert Recording.field_value?(state, Map.put(hd(ending), :window, nil))
    end

    test "an input method's composition in an input is typed there: the fill's text" do
      compose = fn phase, text -> %{kind: :compose, key: phase, text: text, focused: @email} end

      steps =
        record(
          keys("a", @email) ++
            [
              compose.("mark", "に"),
              compose.("mark", "にほん"),
              compose.("commit", "日本"),
              %{kind: :value, target: "email", value: "a日本"}
            ] ++ press("save", {5, 40})
        )

      assert steps == [
               %{"cmd" => "fill", "args" => %{"target" => "email", "text" => "a日本"}},
               %{"cmd" => "click", "args" => %{"target" => "save"}}
             ]

      # Cancelled, it leaves the input as it was: nothing.
      assert record([
               compose.("mark", "か"),
               compose.("mark", ""),
               %{kind: :value, target: "email", value: ""}
             ]) == []

      # Nothing focused that takes text: no step.
      assert record([%{kind: :compose, key: "commit", text: "x", focused: nil}]) == []
    end

    test "a dead key and the letter it accents are typed into the input" do
      steps =
        record(
          tap(key("dead_acute", nil, @email)) ++
            tap(key("eacute", "é", @email)) ++
            [%{kind: :value, target: "email", value: "é"}]
        )

      assert steps == [%{"cmd" => "fill", "args" => %{"target" => "email", "text" => "é"}}]
    end

    test "editing shortcuts inside an input stay part of its fill" do
      observed =
        [key("a", "a", @email, ["cmd"])] ++
          keys("new", @email) ++ [%{kind: :value, target: "email", value: "new"}]

      assert record(observed) == [
               %{"cmd" => "fill", "args" => %{"target" => "email", "text" => "new"}}
             ]
    end

    test "text typed where no input has focus is one type step" do
      canvas = %{target: "canvas", editable: false, value: nil}

      assert record(keys("ok", canvas) ++ keys("!", nil)) == [
               %{"cmd" => "type", "args" => %{"text" => "ok"}},
               %{"cmd" => "type", "args" => %{"text" => "!"}}
             ]
    end

    test "typing into a second input starts a second fill" do
      name = %{target: "name", editable: true, value: ""}

      assert record(keys("a", @email) ++ keys("b", name)) == [
               %{"cmd" => "fill", "args" => %{"target" => "email", "text" => "a"}},
               %{"cmd" => "fill", "args" => %{"target" => "name", "text" => "b"}}
             ]
    end

    test "on other platforms ctrl is the primary modifier and cmd stays cmd" do
      state = Recording.new(primary: "ctrl")

      observed = tap(key("s", "s", nil, ["ctrl"])) ++ tap(key("q", "q", nil, ["cmd"]))

      assert record(observed, state) == [
               %{"cmd" => "press", "args" => %{"key" => "primary-s"}},
               %{"cmd" => "press", "args" => %{"key" => "cmd-q"}}
             ]
    end

    test "a key pressed and released is a press, with the count of its repeats right after" do
      right = key("right", nil, nil)
      space = key("space", " ", nil)

      assert record([right, held(right), held(right), held(right), up(right)] ++ tap(right)) ==
               [
                 %{"cmd" => "press", "args" => %{"key" => "right", "repeat" => 3}},
                 %{"cmd" => "press", "args" => %{"key" => "right"}}
               ]

      # Typed where no input has focus, the held key leaves the text typed before it.
      assert record(keys("ab", nil) ++ [space, held(space), held(space), up(space)]) == [
               %{"cmd" => "type", "args" => %{"text" => "ab"}},
               %{"cmd" => "press", "args" => %{"key" => "space", "repeat" => 2}}
             ]

      # Into an input, the repeats are text the fill ends up with.
      a = key("a", "a", @email)

      assert record([a, held(a), held(a), up(a)]) == [
               %{"cmd" => "fill", "args" => %{"target" => "email", "text" => "aaa"}}
             ]

      # Down since before the recording started: its repeats and release, no press.
      assert record([held(right), up(right)]) == [
               %{"cmd" => "press", "args" => %{"key" => "right", "held" => true, "repeat" => 1}}
             ]

      assert record([up(right)]) == []
    end

    test "input while a key is down: the press leaves it down, its repeats and release follow" do
      right = key("right", nil, nil)
      repeats = &List.duplicate(held(right), &1)
      scroll = %{kind: :scroll, target: "list", dx: 0, dy: 40}

      observed =
        [right] ++
          repeats.(2) ++
          press("row-1", {10, 10}) ++ repeats.(2) ++ [scroll] ++ repeats.(1) ++ [up(right)]

      assert record(observed) == [
               %{
                 "cmd" => "press",
                 "args" => %{"key" => "right", "repeat" => 2, "release" => false}
               },
               %{"cmd" => "click", "args" => %{"target" => "row-1"}},
               %{
                 "cmd" => "press",
                 "args" => %{"key" => "right", "held" => true, "repeat" => 2, "release" => false}
               },
               %{"cmd" => "scroll", "args" => %{"target" => "list", "dx" => 0, "dy" => 40}},
               %{"cmd" => "press", "args" => %{"key" => "right", "held" => true, "repeat" => 1}}
             ]

      # Released after the click, without repeats: its release is a step of its own.
      assert record([right] ++ press("row-1", {10, 10}) ++ [up(right)]) == [
               %{"cmd" => "press", "args" => %{"key" => "right", "release" => false}},
               %{"cmd" => "click", "args" => %{"target" => "row-1"}},
               %{"cmd" => "press", "args" => %{"key" => "right", "held" => true}}
             ]

      # Typed while it is down, before its release.
      assert record([right, key("a", "a", nil), up(key("a", "a", nil)), up(right)]) == [
               %{"cmd" => "press", "args" => %{"key" => "right", "release" => false}},
               %{"cmd" => "type", "args" => %{"text" => "a"}},
               %{"cmd" => "press", "args" => %{"key" => "right", "held" => true}}
             ]

      # Typed where no input has focus and held through a click: the type step pressed
      # it, its repeats after the click are held.
      b = key("b", "b", nil)

      assert record(keys("ab", nil) ++ press("row-1", {10, 10}) ++ [held(b), up(b)]) == [
               %{"cmd" => "type", "args" => %{"text" => "ab"}},
               %{"cmd" => "click", "args" => %{"target" => "row-1"}},
               %{"cmd" => "press", "args" => %{"key" => "b", "held" => true, "repeat" => 1}}
             ]
    end

    test "a hold longer than one press can replay goes on in held presses" do
      right = key("right", nil, nil)
      # 1803 repeats are 500 + 1803 × 33 ms, the most one press holds within 60 s; 1817
      # when it goes on with a hold (33 + 1817 × 33 ms).
      observed = [right | List.duplicate(held(right), 1803 + 1817 + 5)] ++ [up(right)]

      assert record(observed) == [
               %{
                 "cmd" => "press",
                 "args" => %{"key" => "right", "repeat" => 1803, "release" => false}
               },
               %{
                 "cmd" => "press",
                 "args" => %{
                   "key" => "right",
                   "held" => true,
                   "repeat" => 1817,
                   "release" => false
                 }
               },
               %{"cmd" => "press", "args" => %{"key" => "right", "held" => true, "repeat" => 5}}
             ]
    end

    test "repeats with other modifiers, another key name or in another window stay repeats" do
      left = key("left", nil, nil)
      shift_left = key("left", nil, nil, ["shift"])
      in_second = Map.put(left, :window, 2)

      assert record([left, held(left), held(shift_left), held(shift_left), up(shift_left)]) == [
               %{
                 "cmd" => "press",
                 "args" => %{"key" => "left", "repeat" => 1, "release" => false}
               },
               %{
                 "cmd" => "press",
                 "args" => %{"key" => "shift-left", "held" => true, "repeat" => 2}
               }
             ]

      assert record([left, held(in_second), held(in_second), up(in_second)]) == [
               %{"cmd" => "press", "args" => %{"key" => "left", "release" => false}},
               %{
                 "cmd" => "press",
                 "args" => %{"key" => "left", "held" => true, "repeat" => 2, "window" => 2}
               }
             ]

      # Shift+1 types "!" (named so, without the Shift); Shift released while 1 stays
      # down, the repeats are 1's.
      one = key("1", "1", nil)

      assert record([key("!", "!", nil), held(one), held(one), up(one)]) == [
               %{"cmd" => "press", "args" => %{"key" => "!", "release" => false}},
               %{"cmd" => "press", "args" => %{"key" => "1", "held" => true, "repeat" => 2}}
             ]
    end

    test "a key coming up under another name, as Shift renames a symbol, still comes up" do
      # Ctrl+Shift+= goes down as ctrl-+ (X11, macOS and Windows drop the Shift of a
      # shifted symbol); Shift released first, it comes up as ctrl-=.
      plus = key("+", "+", nil, ["ctrl"])
      equals_up = %{kind: :key_up, key: "=", modifiers: ["ctrl"]}

      assert record([plus, equals_up] ++ press("row-1", {10, 10})) == [
               %{"cmd" => "press", "args" => %{"key" => "ctrl-+", "release" => false}},
               %{"cmd" => "press", "args" => %{"key" => "ctrl-=", "held" => true}},
               %{"cmd" => "click", "args" => %{"target" => "row-1"}}
             ]

      # A platform that kept the Shift: the same.
      with_shift = %{plus | modifiers: ["ctrl", "shift"]}

      assert [
               %{"args" => %{"key" => "ctrl-shift-+", "release" => false}},
               %{"args" => %{"key" => "ctrl-=", "held" => true}}
             ] = record([with_shift, equals_up])

      # Shift+1 held, typing "!", Shift released, 1 comes up: after the click, or before.
      bang = key("!", "!", nil)
      one_up = %{kind: :key_up, key: "1", modifiers: []}

      assert record([bang, held(bang), held(bang)] ++ press("row-1", {10, 10}) ++ [one_up]) ==
               [
                 %{
                   "cmd" => "press",
                   "args" => %{"key" => "!", "repeat" => 2, "release" => false}
                 },
                 %{"cmd" => "click", "args" => %{"target" => "row-1"}},
                 %{"cmd" => "press", "args" => %{"key" => "1", "held" => true}}
               ]

      assert record([bang, held(bang), one_up] ++ press("row-1", {10, 10})) == [
               %{"cmd" => "press", "args" => %{"key" => "!", "repeat" => 1, "release" => false}},
               %{"cmd" => "press", "args" => %{"key" => "1", "held" => true}},
               %{"cmd" => "click", "args" => %{"target" => "row-1"}}
             ]

      # Its repeats renamed it: nothing of "!" is left down for a later release to end.
      one = key("1", "1", nil)

      assert record([bang, held(one), up(one), %{one_up | key: "2"}]) == [
               %{"cmd" => "press", "args" => %{"key" => "!", "release" => false}},
               %{"cmd" => "press", "args" => %{"key" => "1", "held" => true, "repeat" => 1}}
             ]

      # Of several keys down, the newest comes up.
      a = key("a", nil, nil, ["ctrl"])

      assert record([a, plus, equals_up, up(a)]) == [
               %{"cmd" => "press", "args" => %{"key" => "ctrl-a", "release" => false}},
               %{"cmd" => "press", "args" => %{"key" => "ctrl-+", "release" => false}},
               %{"cmd" => "press", "args" => %{"key" => "ctrl-=", "held" => true}},
               %{"cmd" => "press", "args" => %{"key" => "ctrl-a", "held" => true}}
             ]

      # Not one in another window, nor a named key (one down before the recording started
      # comes up).
      assert record([plus, Map.put(equals_up, :window, 2)]) == [
               %{"cmd" => "press", "args" => %{"key" => "ctrl-+"}}
             ]

      right = key("right", nil, nil)
      left_up = %{kind: :key_up, key: "left", modifiers: []}

      assert record([right, left_up, up(right)]) == [
               %{"cmd" => "press", "args" => %{"key" => "right"}}
             ]
    end

    test "a key held into or out of an input: text there, held presses elsewhere" do
      space = key("space", " ", nil)
      in_email = %{space | focused: @email}

      # Held down in the input, then the background clicked.
      observed =
        [in_email, held(in_email)] ++ press(nil, {300, 200}) ++ [held(space), up(space)]

      assert record(observed) == [
               %{"cmd" => "fill", "args" => %{"target" => "email", "text" => "  "}},
               %{"cmd" => "click", "args" => %{"target" => [300, 200]}},
               %{"cmd" => "press", "args" => %{"key" => "space", "held" => true, "repeat" => 1}}
             ]

      # Held down outside, through the input and out again.
      observed =
        [space, held(space)] ++
          press("email", {5, 5}) ++
          [held(in_email), held(in_email)] ++
          press(nil, {300, 200}) ++ [held(space), up(space)]

      assert record(observed) == [
               %{
                 "cmd" => "press",
                 "args" => %{"key" => "space", "repeat" => 1, "release" => false}
               },
               %{"cmd" => "click", "args" => %{"target" => "email"}},
               %{"cmd" => "fill", "args" => %{"target" => "email", "text" => "  "}},
               %{"cmd" => "click", "args" => %{"target" => [300, 200]}},
               %{"cmd" => "press", "args" => %{"key" => "space", "held" => true, "repeat" => 1}}
             ]
    end
  end

  describe "scrolling" do
    test "wheel turns over one area add up to one scroll; another area starts another" do
      scroll = fn target, dy -> %{kind: :scroll, target: target, dx: 0, dy: dy} end

      steps = record([scroll.("list", 30), scroll.("list", 45.5), scroll.("pane", -10)])

      assert steps == [
               %{"cmd" => "scroll", "args" => %{"target" => "list", "dx" => 0, "dy" => 75.5}},
               %{"cmd" => "scroll", "args" => %{"target" => "pane", "dx" => 0, "dy" => -10}}
             ]
    end

    test "each wheel turn with Ctrl or Cmd held is a step of its own, where it turned" do
      scroll = fn dy, modifiers ->
        %{
          kind: :scroll,
          target: "page",
          position: [40, 30],
          dx: 0,
          dy: dy,
          modifiers: modifiers
        }
      end

      steps =
        record([
          scroll.(30, []),
          scroll.(10, ["shift"]),
          scroll.(-20, ["cmd"]),
          scroll.(-25, ["cmd"])
        ])

      zoom = fn dy ->
        %{
          "cmd" => "scroll",
          "args" => %{
            "target" => %{"test_id" => "page", "position" => [40, 30]},
            "dx" => 0,
            "dy" => dy,
            "modifiers" => ["primary"]
          }
        }
      end

      assert steps == [
               %{"cmd" => "scroll", "args" => %{"target" => "page", "dx" => 0, "dy" => 30}},
               %{
                 "cmd" => "scroll",
                 "args" => %{"target" => "page", "dx" => 0, "dy" => 10, "modifiers" => ["shift"]}
               },
               zoom.(-20),
               zoom.(-25)
             ]
    end

    test "a pinch is replayed where it began, turning back where it turned back" do
      pinch = fn phase, delta ->
        %{kind: :pinch, target: "page", position: [40, 30], phase: phase, delta: delta}
      end

      page = %{"test_id" => "page", "position" => [40, 30]}

      steps =
        record([
          pinch.("start", 0.0),
          pinch.("move", 1.0),
          pinch.("move", 0.0),
          pinch.("move", -0.5),
          pinch.("move", -0.5),
          pinch.("move", 0.5),
          pinch.("end", 0.0)
        ])

      assert steps == [
               %{"cmd" => "pinch", "args" => %{"target" => page, "factor" => [2.0, 0.25, 1.5]}}
             ]
    end

    test "a trackpad pinch is one pinch by the magnification of its steps" do
      pinch = fn phase, delta -> %{kind: :pinch, target: "page", phase: phase, delta: delta} end

      steps =
        record([
          pinch.("start", 0.0),
          pinch.("move", 0.5),
          pinch.("move", 1.0),
          pinch.("end", 0.0),
          pinch.("start", 0.0),
          pinch.("move", -0.5),
          pinch.("cancel", 0.0)
        ])

      assert steps == [
               %{"cmd" => "pinch", "args" => %{"target" => "page", "factor" => 3.0}},
               %{
                 "cmd" => "pinch",
                 "args" => %{"target" => "page", "factor" => 0.5, "cancel" => true}
               }
             ]

      # The rest of a pinch that began before the recording is no step.
      assert record([pinch.("move", 0.5), pinch.("end", 0.0)]) == []
    end
  end

  describe "line breaks and reversals" do
    test "a run that types into a multi-line value replays its keystrokes, not a fill" do
      notes = %{target: "notes", editable: true, value: "first\n"}

      observed =
        keys("ab", notes) ++
          [key("backspace", nil, notes), %{kind: :value, target: "notes", value: "first\na"}]

      # A fill would type the line break as Enter, which may submit the input.
      assert record(observed) == [
               %{"cmd" => "type", "args" => %{"text" => "ab"}},
               %{"cmd" => "press", "args" => %{"key" => "backspace"}}
             ]
    end

    test "a dead key in a multi-line value replays the accent marked, then the key typing" do
      notes = %{target: "notes", editable: true, value: "first\n"}

      # As the native recorder passes X11's and Wayland's: the key that ends a dead key
      # types the character (its commit of it is that key's, not recorded twice).
      observed = [
        key("dead_acute", nil, notes),
        %{kind: :compose, key: "mark", text: "´", focused: notes},
        key("eacute", "é", notes),
        %{kind: :value, target: "notes", value: "first\né"}
      ]

      assert record(observed) == [
               %{"cmd" => "press", "args" => %{"key" => "dead_acute"}},
               %{"cmd" => "compose", "args" => %{"target" => "notes", "text" => "´"}},
               %{"cmd" => "type", "args" => %{"text" => "é"}}
             ]
    end

    test "compositions in a text surface are compose steps after what was typed there" do
      body = %{target: "body", editable: false, value: nil}
      compose = fn phase, text -> %{kind: :compose, key: phase, text: text, focused: body} end

      observed =
        keys("ab", body) ++
          [compose.("mark", "にほん"), compose.("commit", "日本"), compose.("mark", "か")] ++
          [compose.("mark", ""), %{kind: :compose, key: "keep", text: nil, focused: nil}]

      assert record(observed) == [
               %{"cmd" => "type", "args" => %{"text" => "ab"}},
               %{"cmd" => "compose", "args" => %{"target" => "body", "text" => "にほん"}},
               %{
                 "cmd" => "compose",
                 "args" => %{"target" => "body", "text" => "日本", "commit" => true}
               },
               %{"cmd" => "compose", "args" => %{"target" => "body", "text" => "か"}},
               %{"cmd" => "compose", "args" => %{"target" => "body", "cancel" => true}}
             ]
    end

    test "an input method's composition in a multi-line value replays as compose steps" do
      notes = %{target: "notes", editable: true, value: "first\n"}
      compose = fn phase, text -> %{kind: :compose, key: phase, text: text, focused: notes} end

      observed =
        keys("a", notes) ++
          [
            compose.("mark", "に"),
            compose.("mark", "にほん"),
            compose.("commit", "日本"),
            compose.("mark", "か"),
            compose.("mark", ""),
            compose.("mark", "えき"),
            compose.("keep", nil),
            %{kind: :value, target: "notes", value: "first\na日本えき"}
          ]

      assert record(observed) == [
               %{"cmd" => "type", "args" => %{"text" => "a"}},
               %{"cmd" => "compose", "args" => %{"target" => "notes", "text" => "に"}},
               %{"cmd" => "compose", "args" => %{"target" => "notes", "text" => "にほん"}},
               %{
                 "cmd" => "compose",
                 "args" => %{"target" => "notes", "text" => "日本", "commit" => true}
               },
               %{"cmd" => "compose", "args" => %{"target" => "notes", "text" => "か"}},
               %{"cmd" => "compose", "args" => %{"target" => "notes", "cancel" => true}},
               %{"cmd" => "compose", "args" => %{"target" => "notes", "text" => "えき"}},
               %{"cmd" => "compose", "args" => %{"target" => "notes", "commit" => true}}
             ]
    end

    test "wheel turns that change direction are separate scrolls" do
      scroll = fn dx, dy -> %{kind: :scroll, target: "list", dx: dx, dy: dy} end

      assert record([scroll.(0, 40), scroll.(0, 20), scroll.(0, -15), scroll.(5, -5)]) == [
               %{"cmd" => "scroll", "args" => %{"target" => "list", "dx" => 0, "dy" => 60}},
               %{"cmd" => "scroll", "args" => %{"target" => "list", "dx" => 5, "dy" => -20}}
             ]

      assert [_, _] = record([scroll.(30, 0), scroll.(-30, 0)])
    end
  end

  describe "selects, files and dialogs" do
    test "the steps that chose a select's option become one select_option" do
      select = %{type: :ui_select, value: "red", precise: false}

      steps =
        record(
          press("save", {5, 5}) ++
            press("color", {5, 30}, element: select) ++
            press(%{"role" => "option", "name" => "Blue", "exact" => true}, {5, 80}) ++
            [%{kind: :value, target: "color", value: "blue"}]
        )

      assert steps == [
               %{"cmd" => "click", "args" => %{"target" => "save"}},
               %{"cmd" => "select_option", "args" => %{"target" => "color", "option" => "blue"}}
             ]
    end

    test "a select that kept its value leaves the clicks as they were" do
      select = %{type: :ui_select, value: "red", precise: false}

      observed =
        press("color", {5, 30}, element: select) ++
          [%{kind: :value, target: "color", value: "red"}]

      assert [%{"cmd" => "click"}] = record(observed)
    end

    test "keys held while choosing in a select: their releases follow the select_option" do
      select = %{type: :ui_select, value: "red", precise: false}
      option = press(%{"role" => "option", "name" => "Blue"}, {5, 80})
      chose = [%{kind: :value, target: "color", value: "blue"}]
      down = key("down", nil, nil)

      chosen = %{
        "cmd" => "select_option",
        "args" => %{"target" => "color", "option" => "blue"}
      }

      # Down held from before the select opened: its repeats moved the highlight.
      for released <- [[up(down)] ++ chose, chose ++ [up(down)]] do
        observed =
          [down, held(down)] ++
            press("color", {5, 30}, element: select) ++
            [held(down), held(down)] ++ option ++ released

        assert record(observed) == [
                 %{
                   "cmd" => "press",
                   "args" => %{"key" => "down", "repeat" => 1, "release" => false}
                 },
                 chosen,
                 %{"cmd" => "press", "args" => %{"key" => "down", "held" => true}}
               ]
      end

      # A key put down after the click is gone with the steps that chose, and its release.
      observed =
        tap(key("right", nil, nil)) ++
          press("color", {5, 30}, element: select) ++ [down] ++ chose ++ [up(down)]

      assert record(observed) == [%{"cmd" => "press", "args" => %{"key" => "right"}}, chosen]

      # Typed before the click and held through it: the type step pressed it.
      b = key("b", "b", nil)

      observed =
        keys("ab", nil) ++ press("color", {5, 30}, element: select) ++ [held(b)] ++ chose

      assert record(observed ++ [up(b)]) == [
               %{"cmd" => "type", "args" => %{"text" => "ab"}},
               chosen
             ]
    end

    test "a dialog's answer goes before the action that opened it, not a key's release" do
      right = key("right", nil, nil)

      observed =
        [right] ++ press("open", {5, 5}) ++ [up(right), %{kind: :answer, value: nil}]

      assert record(observed) == [
               %{"cmd" => "press", "args" => %{"key" => "right", "release" => false}},
               %{"cmd" => "file_chooser", "args" => %{"cancel" => true}},
               %{"cmd" => "click", "args" => %{"target" => "open"}},
               %{"cmd" => "press", "args" => %{"key" => "right", "held" => true}}
             ]
    end

    test "a file dialog's answer is queued before the action that opened it" do
      steps =
        record(
          press("open", {5, 5}) ++
            [%{kind: :answer, value: ["/tmp/a.txt"]}] ++
            press("import", {5, 40}) ++ [%{kind: :answer, value: nil}]
        )

      assert steps == [
               %{"cmd" => "file_chooser", "args" => %{"paths" => ["/tmp/a.txt"]}},
               %{"cmd" => "click", "args" => %{"target" => "open"}},
               %{"cmd" => "file_chooser", "args" => %{"cancel" => true}},
               %{"cmd" => "click", "args" => %{"target" => "import"}}
             ]
    end

    test "a dialog's answer goes before the latest action in its own window" do
      steps =
        record(
          press("open", {5, 5}, window: 2) ++
            press("save", {5, 40}) ++ [%{kind: :answer, value: ["/tmp/a.txt"], window: 2}]
        )

      assert steps == [
               %{"cmd" => "file_chooser", "args" => %{"paths" => ["/tmp/a.txt"], "window" => 2}},
               %{"cmd" => "click", "args" => %{"target" => "open", "window" => 2}},
               %{"cmd" => "click", "args" => %{"target" => "save"}}
             ]
    end

    test "files dragged in and dropped are a drop_files; one that left is nothing" do
      steps =
        record([
          %{kind: :file_enter, paths: ["/tmp/a.png"]},
          %{kind: :file_exit},
          %{kind: :file_enter, paths: ["/tmp/b.png"]},
          %{kind: :file_drop, target: "dropzone"}
        ])

      assert steps == [
               %{
                 "cmd" => "drop_files",
                 "args" => %{"target" => "dropzone", "paths" => ["/tmp/b.png"]}
               }
             ]
    end
  end

  test "what is being gathered shows up in the steps and is reported as watched" do
    state = Enum.reduce(keys("x", @email), recording(), &Recording.add(&2, &1))

    assert Recording.typing?(state)
    assert Recording.watching(state) == [{nil, "email"}]

    assert Recording.flow(state, "draft") == %{
             "name" => "draft",
             "steps" => [%{"cmd" => "fill", "args" => %{"target" => "email", "text" => "x"}}]
           }
  end

  describe "masked inputs" do
    @password %{target: "password", editable: true, value: nil, masked: true, secret: "password"}

    test "typing, editing and pasting into a masked input records a secret placeholder step" do
      # Native record.rs clears key/text for masked typing, and even if raw characters
      # reach Recording directly, none are kept in the resulting steps.
      native_redacted = [
        %{kind: :key, key: "", text: nil, modifiers: [], masked: true, focused: @password},
        %{kind: :key_up, key: "", modifiers: []},
        %{kind: :key, key: "", text: nil, modifiers: [], masked: true, focused: @password},
        %{kind: :key_up, key: "", modifiers: []},
        key("enter", nil, @password)
      ]

      assert record(native_redacted) == [
               %{"cmd" => "fill", "args" => %{"target" => "password", "secret" => "password"}},
               %{"cmd" => "press", "args" => %{"key" => "enter"}}
             ]

      raw_typed =
        keys("hunter2", @password) ++
          [key("backspace", nil, @password), key("v", nil, @password, ["cmd"])] ++
          [%{kind: :compose, key: "commit", text: "秘密", masked: true, focused: @password}] ++
          [key("tab", nil, @password)]

      steps = record(raw_typed)

      assert steps == [
               %{"cmd" => "fill", "args" => %{"target" => "password", "secret" => "password"}},
               %{"cmd" => "press", "args" => %{"key" => "tab"}}
             ]

      refute inspect(steps) =~ "hunter2"
      refute inspect(steps) =~ "秘密"
    end

    test "a masked typing run is not watched for live values" do
      state =
        Recording.add(recording(), %{
          kind: :key,
          key: "",
          text: nil,
          modifiers: [],
          masked: true,
          focused: @password
        })

      assert Recording.typing?(state)
      assert Recording.watching(state) == []
    end

    test "Recorder.resolve strips text and field_value when the focused input is masked" do
      model = %{
        nodes: %{},
        viewport: {0.0, 0.0, 400.0, 300.0},
        elements: [
          %{
            index: 1,
            order: 1,
            id: "api-token",
            role: "textbox",
            name: "API token",
            label: "API token",
            text: nil,
            tag: "ui_input",
            type: :ui_input,
            value: nil,
            masked: true,
            editable: true,
            focused: true,
            features: ["focus"],
            x: 10.0,
            y: 10.0,
            width: 200.0,
            height: 30.0,
            clip: {0.0, 0.0, 400.0, 300.0}
          }
        ]
      }

      input = %{
        kind: "key",
        window_id: 1,
        x: 0.0,
        y: 0.0,
        modifiers: [],
        key: "",
        text: "s",
        value: "hunter2",
        masked: true
      }

      resolved = Recorder.resolve(model, input, 1)
      assert resolved.masked == true
      assert resolved.text == nil
      assert resolved.field_value == nil

      assert resolved.focused == %{
               target: "api-token",
               editable: true,
               masked: true,
               secret: "api-token",
               value: nil
             }
    end

    test "Option/AltGr, dead keys and Shift combos in a masked field never record key steps" do
      observations = [
        # Option+g (macOS), AltGr+e (Ctrl+Alt), dead keys, Shift+char, Cmd+Alt+k
        key("g", "©", @password, ["alt"]),
        %{kind: :key_up, key: "g", modifiers: ["alt"]},
        key("e", "€", @password, ["ctrl", "alt"]),
        %{kind: :key_up, key: "e", modifiers: ["ctrl", "alt"]},
        key("dead_acute", nil, @password, []),
        %{kind: :key_up, key: "dead_acute", modifiers: []},
        key("dead_tilde", nil, @password, ["alt"]),
        %{kind: :key_up, key: "dead_tilde", modifiers: ["alt"]},
        key("a", nil, @password, ["shift"]),
        %{kind: :key_up, key: "a", modifiers: ["shift"]},
        key("k", nil, @password, ["cmd", "alt"]),
        %{kind: :key_up, key: "k", modifiers: ["cmd", "alt"]},
        # Allowed passthrough keys still record as presses (without Alt):
        key("tab", nil, @password, ["shift"]),
        %{kind: :key_up, key: "tab", modifiers: ["shift"]},
        key("f5", nil, @password, []),
        %{kind: :key_up, key: "f5", modifiers: []},
        key("s", nil, @password, ["cmd"]),
        %{kind: :key_up, key: "s", modifiers: ["cmd"]}
      ]

      steps = record(observations)

      assert steps == [
               %{"cmd" => "fill", "args" => %{"target" => "password", "secret" => "password"}},
               %{"cmd" => "press", "args" => %{"key" => "shift-tab"}},
               %{"cmd" => "press", "args" => %{"key" => "f5"}},
               %{"cmd" => "press", "args" => %{"key" => "primary-s"}}
             ]

      refute inspect(steps) =~ "alt"
      refute inspect(steps) =~ "dead_"
      refute inspect(steps) =~ "©"
      refute inspect(steps) =~ "€"
    end

    test "Locator.generated_id?/1 treats synthetic gpui-elixir-input ids as generated" do
      alias GPUI.Inspector.Locator

      assert Locator.generated_id?("gpui-elixir-input-1-root-3")
      assert Locator.generated_id?("#gpui-elixir-input-1-root-3")

      model = %{
        nodes: %{},
        viewport: {0.0, 0.0, 400.0, 300.0},
        elements: [
          %{
            index: 1,
            order: 1,
            id: "gpui-elixir-input-1-root-3",
            role: "textbox",
            name: "Search",
            label: "Search",
            text: nil,
            tag: "text_input",
            type: :text_input,
            value: "",
            masked: false,
            editable: true,
            focused: true,
            features: ["focus"],
            x: 10.0,
            y: 10.0,
            width: 200.0,
            height: 30.0,
            clip: {0.0, 0.0, 400.0, 300.0}
          }
        ]
      }

      input = %{
        kind: "down",
        window_id: 1,
        x: 20.0,
        y: 20.0,
        button: "left",
        clicks: 1,
        modifiers: []
      }

      resolved = Recorder.resolve(model, input, 1, stable: true)
      assert resolved.target == %{"role" => "textbox", "name" => "Search", "exact" => true}
    end
  end
end
