defmodule GPUI.Inspector.A11yTest do
  use ExUnit.Case, async: true

  alias GPUI.Inspector.{A11y, Model}

  @all A11y.select_rules(nil, nil)
  @white [1.0, 1.0, 1.0, 1.0]

  # A rendered tree by hand: the window's viewport (0) holding `children`, numbered in
  # pre-order as the native renderer numbers it.
  defp tree(children), do: %{type: :div, attrs: %{}, children: children}
  defp node(type, attrs, children \\ []), do: %{type: type, attrs: attrs, children: children}

  defp element(index, tag, {x, y, w, h}, order, extra \\ []) do
    Map.merge(
      %{
        id: nil,
        index: index,
        tag: tag,
        x: x / 1,
        y: y / 1,
        width: w / 1,
        height: h / 1,
        order: order,
        features: [],
        role: nil,
        label: nil,
        text: nil
      },
      Map.new(extra)
    )
  end

  defp model(tree, elements, size \\ {400, 300}) do
    {w, h} = size
    Model.build(%{frame: 1, width: w / 1, height: h / 1, elements: elements}, tree)
  end

  defp audit(model, opts),
    do: A11y.audit(model, Keyword.get(opts, :rules, @all), opts)

  defp rules(%{findings: findings}), do: Enum.map(findings, &{&1.rule, &1.element[:id]})

  test "a control's name from its content leaves out text that isn't displayed" do
    tree =
      tree([
        node(:button, %{id: "save"}, [
          "Save",
          node(:span, %{style: [display: :none]}, ["Delete"])
        ])
      ])

    model =
      model(tree, [
        element(1, "div", {10, 10, 80, 24}, 1, id: "save", role: "button", features: ["click"])
      ])

    assert [%{role: "button", name: "Save", id: "save"}] = Model.aria(model, 1)
  end

  test "a decorative image and an icon in a named button need no text alternative" do
    tree =
      tree([
        node(:div, %{}, [
          node(:img, %{id: "decor", alt: ""}),
          node(:button, %{id: "crop", accessibility_label: "Crop"}, [node(:img, %{id: "icon"})]),
          node(:img, %{id: "photo"}),
          node(:img, %{id: "map", alt: "Map of the route"})
        ])
      ])

    model =
      model(tree, [
        element(1, "div", {0, 0, 400, 300}, 1),
        element(2, "img", {10, 10, 24, 24}, 2),
        element(3, "div", {10, 40, 80, 24}, 3, id: "crop", role: "button", features: ["click"]),
        element(4, "img", {14, 44, 16, 16}, 4),
        element(5, "img", {10, 70, 24, 24}, 5),
        element(6, "img", {10, 100, 24, 24}, 6)
      ])

    assert rules(audit(model, rules: ["alt"])) == [{"alt", "photo"}]

    # The decorative image isn't in the tree at all.
    assert [
             %{role: "button", name: "Crop", children: [%{role: "img", id: "icon"}]},
             %{role: "img", id: "photo"},
             %{role: "img", id: "map", name: "Map of the route"}
           ] = Model.aria(model, 1)
  end

  test "a title describes an element something else names, and names one nothing does" do
    tree =
      tree([
        node(:button, %{id: "folder", accessibility_label: "Folder X", title: "Documents › X"}),
        node(:div, %{id: "note", title: "A note"})
      ])

    model =
      model(tree, [
        element(1, "div", {10, 10, 80, 24}, 1,
          id: "folder",
          role: "button",
          label: "Folder X",
          features: ["click"]
        ),
        element(2, "div", {10, 40, 80, 24}, 2, id: "note")
      ])

    assert [%{role: "button", name: "Folder X", description: "Documents › X"}] =
             Model.aria(model, 1)

    assert %{name: "A note", description: nil} = Enum.find(model.elements, &(&1.id == "note"))
  end

  test "OS comparison retains off-screen live regions, not hidden or unrendered content" do
    live = %{accessibility_role: "group", accessibility_live: "assertive"}

    tree =
      tree([
        node(:div, %{id: "wrapper"}, [
          node(:div, Map.merge(live, %{id: "announce", accessibility_label: "Saved"})),
          node(:button, %{id: "outside"}, ["Outside"])
        ]),
        node(:div, %{style: [visibility: :hidden]}, [
          node(:div, Map.merge(live, %{id: "hidden", accessibility_label: "Hidden"}))
        ]),
        node(:div, %{style: [display: :none]}, [
          node(:div, Map.merge(live, %{id: "unrendered", accessibility_label: "Unrendered"}))
        ])
      ])

    model =
      model(tree, [
        element(0, "div", {0, 0, 400, 300}, 0),
        element(1, "div", {0, 0, 0, 0}, 1),
        element(2, "div", {0, 0, 0, 0}, 2),
        element(3, "div", {500, 500, 80, 24}, 3),
        element(5, "div", {10, 10, 100, 24}, 5),
        element(6, "div", {10, 10, 100, 24}, 6)
      ])

    assert Model.aria(model, 0) == []

    assert [%{id: "announce", role: "group", name: "Saved", live: "assertive"}] =
             Model.aria(model, 0, include_live_regions: true)
  end

  describe "contrast" do
    test "the WCAG ratio of a color pair, whichever comes first" do
      assert A11y.contrast_ratio([0, 0, 0], [1, 1, 1]) == 21.0
      assert A11y.contrast_ratio([1, 1, 1], [0, 0, 0]) == 21.0
      assert A11y.contrast_ratio([0.5, 0.5, 0.5], [0.5, 0.5, 0.5]) == 1.0
      # #767676 on white is the lightest grey passing AA for normal text; #777777 fails.
      assert_in_delta A11y.contrast_ratio(gray(0x76), [1, 1, 1]), 4.54, 0.01
      assert_in_delta A11y.contrast_ratio(gray(0x77), [1, 1, 1]), 4.48, 0.01
    end

    test "translucent colors are composited over what is below them" do
      assert A11y.over([0.0, 0.0, 0.0, 0.5], [1.0, 1.0, 1.0]) == [0.5, 0.5, 0.5]
      assert A11y.over([0.2, 0.4, 0.6, 1.0], [1.0, 1.0, 1.0]) == [0.2, 0.4, 0.6]
    end

    test "large text is 24 points, or 18.66 bold" do
      assert A11y.large_text?(24, 400)
      assert A11y.large_text?(19, 700)
      refute A11y.large_text?(19, 400)
      refute A11y.large_text?(16, 700)
      refute A11y.large_text?(nil, nil)
    end

    test "colors are hex" do
      assert A11y.hex([1, 0.5, 0, 1]) == "#ff8000"
    end

    test "a region's background is its commonest color, its text the most contrasting" do
      # 4×2 pixels: white background, one black glyph pixel and one grey anti-aliased one.
      pixels =
        IO.iodata_to_binary([
          [
            <<255, 255, 255, 255>>,
            <<0, 0, 0, 255>>,
            <<128, 128, 128, 255>>,
            <<255, 255, 255, 255>>
          ],
          List.duplicate(<<255, 255, 255, 255>>, 4)
        ])

      image = %{width: 4, height: 2, pixels: pixels}
      assert {[+0.0, +0.0, +0.0], [1.0, 1.0, 1.0]} = A11y.region_colors(image, [0, 0, 4, 2])
      assert A11y.region_colors(image, [3, 0, 4, 2]) == nil
    end

    test "text below AA on the recorded background is a finding, from the styles" do
      model =
        model(
          tree([
            node(:div, %{}, [
              node(:text, %{id: "faint"}, ["Faint"]),
              node(:text, %{id: "big"}, ["Big"])
            ])
          ]),
          [
            element(1, "div", {0, 0, 400, 300}, 0, background: @white),
            element(2, "text", {10, 10, 100, 20}, 1,
              text: "Faint",
              color: gray_rgba(0xAA),
              font_size: 14.0,
              font_weight: 400.0
            ),
            # 3.0:1 is enough for large text.
            element(3, "text", {10, 40, 100, 30}, 2,
              text: "Big",
              color: gray_rgba(0x94),
              font_size: 24.0,
              font_weight: 400.0
            )
          ]
        )

      assert %{findings: [finding], contrast: %{style: 2, pixels: 0}} =
               audit(model, rules: ["contrast"])

      assert %{rule: "contrast", element: %{id: "faint"}, source: "style", required: 4.5} =
               finding

      assert finding.foreground == "#aaaaaa" and finding.background == "#ffffff"
      assert finding.ratio == 2.32
    end

    test "translucent backgrounds stack down to the first opaque one" do
      # White text on 50% black over white: grey #808080 behind the text, 3.95:1.
      model =
        model(tree([node(:div, %{}, [node(:div, %{}, [node(:text, %{id: "t"}, ["Text"])])])]), [
          element(1, "div", {0, 0, 400, 300}, 0, background: @white),
          element(2, "div", {0, 0, 200, 100}, 1, background: [0.0, 0.0, 0.0, 0.5]),
          element(3, "text", {10, 10, 100, 20}, 2,
            text: "Text",
            color: @white,
            font_size: 14.0,
            font_weight: 400.0
          )
        ])

      assert %{findings: [%{background: "#808080", ratio: 3.98}]} =
               audit(model, rules: ["contrast"])
    end

    test "where styles can't tell, the capture is measured, else the text is left unchecked" do
      tree = tree([node(:div, %{}, [node(:text, %{id: "t"}, ["Over a gradient"])])])

      elements = [
        element(1, "div", {0, 0, 4, 2}, 0, background: []),
        element(2, "text", {0, 0, 4, 2}, 1,
          text: "Over a gradient",
          color: [0.0, 0.0, 0.0, 1.0],
          font_size: 14.0,
          font_weight: 400.0
        )
      ]

      model = model(tree, elements, {4, 2})
      # Light grey text on white, as the capture shows it.
      pixels =
        IO.iodata_to_binary([<<200, 200, 200, 255>> | List.duplicate(<<255, 255, 255, 255>>, 7)])

      image = fn -> {:ok, %{image: %{width: 4, height: 2, pixels: pixels}, scale: 1.0}} end

      assert %{findings: [%{source: "pixels", foreground: "#c8c8c8"}], contrast: %{pixels: 1}} =
               audit(model, rules: ["contrast"], image: image)

      assert %{findings: [], contrast: %{unchecked: [%{reason: reason}]}} =
               audit(model, rules: ["contrast"], image: fn -> {:error, "no capture here"} end)

      assert reason =~ "no capture here"
    end
  end

  describe "contrast exemptions and a text run's own background" do
    test "disabled controls, and text inside them, are exempt" do
      model =
        model(
          tree([
            node(:div, %{}, [
              node(
                :div,
                %{id: "off", accessibility_role: "button", accessibility_disabled: "true"},
                [
                  node(:text, %{}, ["Later"])
                ]
              ),
              node(:ui_button, %{id: "muted", label: "Muted", disabled: true})
            ])
          ]),
          [
            element(1, "div", {0, 0, 400, 300}, 0, background: @white),
            element(2, "div", {10, 10, 80, 24}, 1, id: "off", role: "button"),
            element(3, "text", {12, 12, 60, 20}, 2,
              text: "Later",
              color: [0.0, 0.0, 0.0, 0.2],
              font_size: 14.0,
              font_weight: 400.0
            ),
            element(4, "ui_button", {10, 40, 80, 24}, 3, id: "muted", label: "Muted")
          ]
        )

      assert %{findings: [], contrast: %{style: 0, pixels: 0, unchecked: []}} =
               audit(model, rules: ["contrast"], image: fn -> flunk("no capture needed") end)
    end

    test "a text run's own background is what its text is drawn on" do
      text = fn color, background ->
        element(2, "text", {10, 10, 100, 20}, 1,
          text: "Badge",
          color: color,
          background: background,
          font_size: 14.0,
          font_weight: 400.0
        )
      end

      tree = tree([node(:div, %{}, [node(:text, %{id: "badge"}, ["Badge"])])])
      page = element(1, "div", {0, 0, 400, 300}, 0, background: @white)

      # White on its own black, on a white page: 21:1, not white on white.
      assert %{findings: [], contrast: %{style: 1}} =
               audit(model(tree, [page, text.(@white, [0.0, 0.0, 0.0, 1.0])]),
                 rules: ["contrast"]
               )

      assert %{findings: [%{background: "#000000", foreground: "#333333"}]} =
               audit(model(tree, [page, text.(gray_rgba(0x33), [0.0, 0.0, 0.0, 1.0])]),
                 rules: ["contrast"]
               )

      # A gradient behind the text: the styles can't tell.
      assert %{findings: [], contrast: %{unchecked: [_]}} =
               audit(model(tree, [page, text.(@white, [])]),
                 rules: ["contrast"],
                 image: fn -> {:error, "none"} end
               )
    end
  end

  describe "a modal dialog" do
    setup do
      tree =
        tree([
          node(:div, %{}, [
            node(:div, %{id: "behind", accessibility_role: "button", "phx-click": "x"}),
            node(:ui_dialog, %{id: "ask", title: "Sure?"}, [
              node(:div, %{id: "no", accessibility_role: "button", "phx-click": "n"}),
              node(:div, %{id: "yes", accessibility_role: "button", "phx-click": "y"}),
              node(:div, %{id: "skipped", accessibility_role: "button", "phx-click": "s"})
            ])
          ])
        ])

      button = ["click", "focus"]

      model =
        model(tree, [
          element(1, "div", {0, 0, 400, 300}, 0),
          element(2, "div", {10, 10, 80, 24}, 1, id: "behind", features: button),
          element(3, "ui_dialog", {100, 100, 300, 150}, 2, id: "ask"),
          element(4, "div", {110, 110, 80, 24}, 3, id: "no", features: button),
          element(5, "div", {210, 110, 80, 24}, 4, id: "yes", features: button),
          element(6, "div", {310, 110, 80, 24}, 5, id: "skipped", features: button)
        ])

      %{model: model}
    end

    defp walked(model, id), do: {:element, Enum.find(model.elements, &(&1.id == id))}

    test "the walk starts in the dialog and its order begins there", %{model: model} do
      assert %{id: "ask", title: "Sure?", start: %{id: "no"}} = modal = A11y.modal(model)
      assert A11y.modal(%{model | dialogs: []}) == nil

      # Focused on "no" without counting it, Tab goes to yes, then back to no; Shift+Tab
      # from "no" to yes and back.
      forward = [walked(model, "yes"), walked(model, "no"), walked(model, "yes")]
      reverse = [walked(model, "yes"), walked(model, "no"), walked(model, "yes")]
      report = A11y.tab_report(forward, reverse, model, modal)

      assert Enum.map(report.stops, & &1.id) == ~w(no yes)
      assert %{complete: true, problems: [], modal: %{id: "ask", title: "Sure?"}} = report

      # The page behind is inert: only the dialog's own controls must be reached.
      assert Enum.map(
               audit(model, rules: ["keyboard"], tab_order: report).findings,
               & &1.element.id
             ) ==
               ["skipped"]
    end

    test "contrast is measured in the dialog only: the page behind it is dimmed and inert" do
      faint = [color: gray_rgba(0xAA), font_size: 14.0, font_weight: 400.0]

      model =
        model(
          tree([
            node(:div, %{}, [
              node(:text, %{id: "search"}, ["Search"]),
              node(:ui_dialog, %{id: "rename", title: "Rename"}, [
                node(:text, %{id: "hint"}, ["New name"])
              ])
            ])
          ]),
          [
            element(1, "div", {0, 0, 400, 300}, 0, background: @white),
            element(2, "text", {10, 10, 100, 20}, 1, [id: "search", text: "Search"] ++ faint),
            element(3, "ui_dialog", {100, 100, 200, 100}, 2, id: "rename"),
            element(4, "text", {110, 110, 100, 20}, 3, [id: "hint", text: "New name"] ++ faint)
          ]
        )

      assert %{
               findings: [%{rule: "contrast", element: %{id: "hint"}}],
               contrast: %{style: 1, behind_modal: 1},
               modal: %{id: "rename", title: "Rename"}
             } = audit(model, rules: ["contrast"])

      # Closed, the page is measured again and nothing is said about a modal.
      closed = %{model | dialogs: []}
      assert %{findings: [_, _], contrast: contrast} = result = audit(closed, rules: ["contrast"])
      refute Map.has_key?(contrast, :behind_modal) or Map.has_key?(result, :modal)
    end
  end

  test "a radio group's radios count as reached from its Tab stop; others must be Tab stops" do
    radio = fn id, attrs ->
      node(:div, Map.merge(%{id: id, accessibility_role: "radio", "phx-click": "pick"}, attrs))
    end

    group = fn id, children -> node(:div, %{id: id, accessibility_role: "group"}, children) end

    tree =
      tree([
        group.("pages", [
          radio.("single", %{accessibility_checked: true}),
          radio.("two_sided", %{accessibility_checked: false})
        ]),
        group.("capture", [
          node(:div, %{}, [radio.("auto", %{})]),
          group.("inner", [radio.("inner_manual", %{})])
        ]),
        group.("skipped", [radio.("skipped_a", %{}), radio.("skipped_b", %{})]),
        radio.("lone", %{})
      ])

    radio_element = fn index, id, y ->
      element(index, "div", {10, y, 80, 24}, index, id: id, features: ["click", "focus"])
    end

    model =
      model(tree, [
        element(1, "div", {0, 0, 400, 60}, 1, id: "pages"),
        radio_element.(2, "single", 10),
        radio_element.(3, "two_sided", 40),
        element(4, "div", {0, 70, 400, 60}, 4, id: "capture"),
        element(5, "div", {0, 70, 400, 30}, 5),
        radio_element.(6, "auto", 70),
        element(7, "div", {0, 100, 400, 30}, 7, id: "inner"),
        radio_element.(8, "inner_manual", 100),
        element(9, "div", {0, 130, 400, 60}, 9, id: "skipped"),
        radio_element.(10, "skipped_a", 130),
        radio_element.(11, "skipped_b", 160),
        radio_element.(12, "lone", 190)
      ])

    stop = fn id ->
      %{id: id, index: 0, tag: "div", role: "radio", name: id, rect: [0, 0, 1, 1], visible: true}
    end

    # Tab stops at each group's checked (or first) radio; the arrow keys reach the rest of
    # its own group, not a nested group's, not a group Tab skips, not a radio in no group.
    report = %{stops: Enum.map(~w(single auto), stop), complete: true, problems: []}

    assert Enum.sort(rules(audit(model, rules: ["keyboard"], tab_order: report))) == [
             {"keyboard", "inner_manual"},
             {"keyboard", "lone"},
             {"keyboard", "skipped_a"},
             {"keyboard", "skipped_b"}
           ]
  end

  describe "rules" do
    setup do
      tree =
        tree([
          node(:div, %{}, [
            node(:div, %{id: "save", accessibility_role: "button", "phx-click": "save"}, [
              node(:text, %{}, ["Save"])
            ]),
            node(:div, %{id: "icon", accessibility_role: "button", "phx-click": "noop"}),
            node(:div, %{id: "fake", "phx-click": "noop"}, [node(:text, %{}, ["Click me"])]),
            node(:div, %{
              id: "agree",
              accessibility_role: "checkbox",
              accessibility_label: "Agree",
              "phx-click": "t"
            }),
            node(:div, %{
              id: "seen",
              accessibility_role: "checkbox",
              accessibility_label: "Seen",
              accessibility_checked: "false",
              "phx-click": "t"
            }),
            node(:div, %{
              id: "volume",
              accessibility_role: "slider",
              accessibility_label: "Volume"
            }),
            node(:text_input, %{id: "search", placeholder: "Search"}),
            node(:text_input, %{id: "bare"}),
            node(:ui_input, %{id: "email", label: "Email"}),
            node(:img, %{id: "logo"}),
            node(:div, %{id: "twin"}),
            node(:div, %{id: "twin"})
          ])
        ])

      button = ["click", "focus"]

      elements = [
        element(1, "div", {0, 0, 400, 300}, 0),
        element(2, "div", {10, 10, 80, 24}, 1, id: "save", features: button, role: "button"),
        element(3, "text", {12, 12, 40, 20}, 2, text: "Save"),
        element(4, "div", {10, 40, 24, 24}, 3, id: "icon", features: button, role: "button"),
        element(5, "div", {10, 70, 80, 24}, 4, id: "fake", features: ["click"]),
        element(6, "text", {12, 72, 60, 20}, 5, text: "Click me"),
        element(7, "div", {10, 100, 80, 24}, 6,
          id: "agree",
          features: button,
          role: "checkbox",
          label: "Agree"
        ),
        element(8, "div", {10, 130, 80, 24}, 7,
          id: "seen",
          features: button,
          role: "checkbox",
          label: "Seen"
        ),
        element(9, "div", {10, 160, 80, 24}, 8, id: "volume", role: "slider", label: "Volume"),
        element(10, "input", {10, 190, 80, 24}, 9,
          id: "search",
          features: ["focus"],
          role: "textbox",
          label: "Search"
        ),
        element(11, "input", {100, 190, 80, 24}, 10,
          id: "bare",
          features: ["focus"],
          role: "textbox"
        ),
        element(12, "ui_input", {10, 220, 80, 24}, 11,
          id: "email",
          features: ["focus"],
          label: "Email"
        ),
        element(13, "img", {10, 250, 24, 24}, 12)
      ]

      %{model: model(tree, elements)}
    end

    test "each rule finds its problem and leaves the good controls alone", %{model: model} do
      result =
        audit(model,
          rules: A11y.select_rules(nil, ~w(contrast keyboard focus_trap focus_hidden focus_order))
        )

      assert Enum.sort(rules(result)) ==
               Enum.sort([
                 {"name", "icon"},
                 {"role", "fake"},
                 {"state", "agree"},
                 {"state", "volume"},
                 {"label", "search"},
                 {"label", "bare"},
                 {"alt", "logo"},
                 {"duplicate_id", "twin"}
               ])

      by_id = Map.new(result.findings, &{{&1.rule, &1.element[:id]}, &1})
      assert by_id[{"label", "search"}].severity == "warning"
      assert by_id[{"label", "bare"}].severity == "error"
      assert by_id[{"duplicate_id", "twin"}].message =~ "used by 2 elements"
      assert by_id[{"name", "icon"}].element.rect == [10.0, 40.0, 24.0, 24.0]
      assert result.counts == %{"error" => 7, "warning" => 1}
      # Errors first.
      assert List.last(result.findings).severity == "warning"
    end

    test "rules are chosen by id, and unknown ones refused", %{model: model} do
      assert rules(audit(model, rules: A11y.select_rules(["alt"], nil))) == [{"alt", "logo"}]

      assert_raise ArgumentError, ~r/unknown rule "nope"/, fn ->
        A11y.select_rules(["nope"], nil)
      end
    end

    test "within keeps the findings inside one element", %{model: model} do
      icon = Enum.find(model.elements, &(&1.id == "icon"))
      assert rules(audit(model, rules: @all -- ["keyboard"], within: icon)) == [{"name", "icon"}]
    end

    test "a focusable control Tab never reached, and the walk's problems, are findings",
         %{model: model} do
      stop = fn id ->
        %{
          id: id,
          index: 0,
          tag: "div",
          role: "button",
          name: id,
          rect: [0, 0, 1, 1],
          visible: true
        }
      end

      report = %{
        stops: Enum.map(~w(save icon agree seen search bare email), stop),
        complete: true,
        problems: [
          %{kind: "hidden", element: %{stop.("save") | visible: false}, message: "hidden"},
          %{kind: "lost", message: "lost"}
        ]
      }

      assert Enum.sort(
               rules(
                 audit(model, rules: ~w(keyboard focus_hidden focus_order), tab_order: report)
               )
             ) ==
               [{"focus_hidden", "save"}, {"focus_order", nil}]

      # Without "email" in the walk it was never reached.
      report = %{report | stops: Enum.reject(report.stops, &(&1.id == "email")), problems: []}

      assert rules(audit(model, rules: ["keyboard"], tab_order: report)) == [
               {"keyboard", "email"}
             ]
    end
  end

  describe "tab order" do
    defp stop_element(id, extra \\ []),
      do:
        {:element,
         Map.merge(
           %{
             id: id,
             index: 1,
             tag: "div",
             role: "button",
             name: id,
             x: 0.0,
             y: 0.0,
             width: 10.0,
             height: 10.0,
             visible: true
           },
           Map.new(extra)
         )}

    defp report(forward, reverse \\ nil),
      do: A11y.tab_report(forward, reverse, %{viewport: {0.0, 0.0, 400.0, 300.0}})

    defp ids(stops), do: Enum.map(stops, &(&1[:id] || "?"))
    defp kinds(report), do: Enum.map(report.problems, & &1.kind)

    # Steps the latest first, as a walk collects them.
    test "a walk is over when it is back at a stop, or there is nothing to focus" do
      [a, b] = [stop_element("a"), stop_element("b")]
      assert A11y.walk_over?([:none])
      refute A11y.walk_over?([b, a])
      assert A11y.walk_over?([a, b, a])
      # Still on b after a press: one more to see whether it moves on, then a trap.
      refute A11y.walk_over?([b, b, a])
      assert A11y.walk_over?([b, b, b, a])
      refute A11y.walk_over?([:unidentified, :unidentified, a])
    end

    test "back at the first stop: the order is complete, and Shift+Tab's is its reverse" do
      [a, b, c] = Enum.map(~w(a b c), &stop_element/1)
      report = report([a, b, c, a], [c, b, a, c])
      assert ids(report.stops) == ~w(a b c)
      assert ids(report.reverse) == ~w(c b a)
      assert report.complete and report.problems == []

      assert ["reverse"] = kinds(report([a, b, c, a], [b, c, a, b]))
      assert %{stops: [], complete: true, problems: []} = report([:none])
    end

    test "a stop Tab doesn't leave, or a region it cycles in, is a trap" do
      [a, b, c] = Enum.map(~w(a b c), &stop_element/1)

      assert %{
               complete: false,
               problems: [%{kind: "trap", element: %{id: "b"}, message: message}]
             } =
               report([a, b, b, b])

      assert message =~ ~s(Tab doesn't move focus off button "b" #b)

      assert %{problems: [%{kind: "trap", message: cycle}]} = report([a, b, c, b])

      assert cycle =~
               ~s(cycles through button "b" #b, button "c" #c and never comes back to the first stop button "a" #a)

      assert ["incomplete"] = kinds(report([a, b, c]))
    end

    test "back at a stop past only unidentified ones, the walk has come round" do
      [a, b] = Enum.map(~w(a b), &stop_element/1)
      report = report([:unidentified, b, a, b])
      assert %{complete: true} = report
      assert ids(report.stops) == ~w(? b a)
      assert kinds(report) == ["unidentified"]
    end

    test "Shift+Tab's order is Tab's reversed from wherever it starts in the cycle" do
      [a, b, c] = Enum.map(~w(a b c), &stop_element/1)
      assert %{problems: []} = report([a, b, c, a], [b, a, c, b])
    end

    test "a single stop Tab comes back to is complete" do
      a = stop_element("a")
      assert %{stops: [%{id: "a"}], complete: true, problems: []} = report([a, a, a])
    end

    test "a control holding two stops, hidden, unidentified and lost focus are reported" do
      [a, b] = Enum.map(~w(a b), &stop_element/1)
      ghost = stop_element("ghost", x: -100.0, visible: false)
      flat = stop_element("flat", width: 0.0, visible: false)

      report = report([a, a, :unidentified, ghost, flat, :none, b, a])
      assert ids(report.stops) == ~w(a ? ghost flat b)
      assert Enum.sort(kinds(report)) == ~w(double hidden hidden lost unidentified)

      messages = Enum.map_join(report.problems, "\n", & &1.message)
      assert messages =~ ~s(stays on button "a" #a for 2 presses)
      assert messages =~ "outside the 400.0×300.0 window"
      assert messages =~ "it has no size (0.0×10.0)"
    end
  end

  describe "truncated text" do
    test "reads in full, marked truncated, in find and the outline" do
      tree =
        tree([
          node(:div, %{id: "place", class: "truncate"}, ["Taxes and other documents"]),
          node(:div, %{id: "short"}, ["Desktop"])
        ])

      model =
        model(tree, [
          element(0, "div", {0, 0, 400, 300}, 0),
          element(1, "div", {10, 10, 60, 20}, 1, id: "place"),
          element(2, "text", {10, 10, 60, 20}, 2,
            text: "Taxes and other documents",
            truncated: true
          ),
          element(3, "div", {10, 40, 60, 20}, 3, id: "short"),
          element(4, "text", {10, 40, 50, 20}, 4, text: "Desktop", truncated: false)
        ])

      texts = model.elements |> Enum.filter(&(&1.tag == "text")) |> Enum.map(&Model.public/1)

      assert [
               %{text: "Taxes and other documents", name: "Taxes and other documents"} = cut,
               %{text: "Desktop"} = whole
             ] = texts

      assert cut.truncated
      refute Map.has_key?(whole, :truncated)

      assert A11y.outline(Model.aria(model, 0)) ==
               "- text [truncated]: Taxes and other documents\n- text: Desktop\n"
    end
  end

  defp gray(value), do: List.duplicate(value / 255, 3)
  defp gray_rgba(value), do: gray(value) ++ [1.0]
end
