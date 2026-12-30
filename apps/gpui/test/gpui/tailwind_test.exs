defmodule GPUI.TailwindTest do
  use ExUnit.Case, async: false

  setup do
    previous = Application.get_env(:gpui, :unknown_classes)
    Application.put_env(:gpui, :unknown_classes, :keep)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:gpui, :unknown_classes, previous),
        else: Application.delete_env(:gpui, :unknown_classes)
    end)
  end

  test "programmatic UI components normalize classes before serialization" do
    payload =
      GPUI.UI.tree_item(%{
        id: "file",
        class: "flex items-center px-2 truncate cursor-pointer unknown-class",
        style: [color: {:rgb, 0xFFFFFF}],
        children: ["long filename"]
      })
      |> GPUI.Element.to_payload()

    assert payload.attrs.class == "unknown-class"

    assert payload.attrs.style == [
             display: :flex,
             align_items: :center,
             padding_x: [:px, 8.0],
             truncate: true,
             cursor: :pointer,
             color: [:rgb, 0xFFFFFF]
           ]
  end

  test "normalizes a useful Tailwind subset" do
    assert %{
             style: [
               display: :flex,
               flex_direction: :column,
               align_items: :center,
               justify_content: :center,
               background: {:rgb, 0x404040},
               color: {:rgb, 0xFFFFFF},
               font_size: {:px, 20.0},
               width: {:px, 500.0},
               height: {:px, 500.0},
               gap: {:px, 12.0}
             ],
             unknown: []
           } =
             GPUI.Tailwind.normalize(
               "flex flex-col items-center justify-center bg-neutral-700 text-white text-xl size-[500px] gap-3"
             )
  end

  test "normalizes positioned layout and explicit insets" do
    assert %{
             style: [
               position: :relative,
               inset_x: {:fraction, 0.5},
               top: {:px, 8.0},
               right: :auto,
               bottom: {:px, 12.0},
               left: {:px, 18.0},
               margin_top: {:px, 4.0}
             ],
             unknown: []
           } =
             GPUI.Tailwind.normalize(
               "relative inset-x-1/2 top-2 right-auto bottom-3 left-[18px] mt-1"
             )

    assert %{style: style, unknown: []} =
             GPUI.Tailwind.normalize("absolute inset-0 -top-2 left-[-6px]")

    assert style == [
             position: :absolute,
             inset: {:px, 0},
             top: {:px, -8.0},
             left: {:px, -6.0}
           ]
  end

  test "normalizes full and fractional dimensions as relative native lengths" do
    assert %{
             style: [
               width: :full,
               height: :full,
               min_width: {:fraction, 0.5},
               max_height: {:fraction, 0.6666666666666666}
             ],
             unknown: []
           } = GPUI.Tailwind.normalize("w-full h-full min-w-1/2 max-h-2/3")
  end

  test "normalizes flex shorthand with native GPUI semantics" do
    assert %{
             style: [flex: :one, display: :flex],
             unknown: []
           } = GPUI.Tailwind.normalize("flex-1 flex")

    for {class, value} <- [
          {"flex-auto", :auto},
          {"flex-initial", :initial},
          {"flex-none", :none}
        ] do
      assert %{style: [flex: ^value], unknown: []} = GPUI.Tailwind.normalize(class)
    end
  end

  test "normalizes flex basis using lengths and auto" do
    assert %{style: style, unknown: []} =
             GPUI.Tailwind.normalize("basis-0 w-24 h-60 min-w-0 max-h-64")

    assert Keyword.fetch!(style, :flex_basis) == {:px, 0.0}
    assert Keyword.fetch!(style, :width) == {:px, 96.0}
    assert Keyword.fetch!(style, :height) == {:px, 240.0}
    assert Keyword.fetch!(style, :min_width) == {:px, 0.0}
    assert Keyword.fetch!(style, :max_height) == {:px, 256.0}

    for {class, expected} <- [
          {"basis-auto", :auto},
          {"basis-full", :full},
          {"basis-1/2", {:fraction, 0.5}},
          {"basis-[240px]", {:px, 240.0}}
        ] do
      assert %{style: [flex_basis: ^expected], unknown: []} = GPUI.Tailwind.normalize(class)
    end
  end

  test "normalizes clipping and dense text behavior" do
    assert %{
             style: [
               overflow: :hidden,
               white_space: :nowrap,
               text_overflow: :ellipsis,
               text_align: :right,
               truncate: true
             ],
             unknown: []
           } =
             GPUI.Tailwind.normalize(
               "overflow-hidden whitespace-nowrap text-ellipsis text-right truncate"
             )

    assert %{style: [white_space: :normal, text_align: :left], unknown: ["text-clip"]} =
             GPUI.Tailwind.normalize("whitespace-normal text-left text-clip")
  end

  test "normalizes digit widths and the missing shadow" do
    for {class, style} <- [
          {"tabular-nums", [font_variant_numeric: :tabular_nums]},
          {"normal-nums", [font_variant_numeric: :normal]},
          {"shadow-none", [shadow: :none]}
        ] do
      assert %{style: ^style, unknown: []} = GPUI.Tailwind.normalize(class)
    end
  end

  test "normalizes native cursor behavior" do
    for {class, expected} <- [
          {"cursor-default", :default},
          {"cursor-pointer", :pointer},
          {"cursor-text", :text},
          {"cursor-move", :move},
          {"cursor-not-allowed", :not_allowed}
        ] do
      assert %{style: [cursor: ^expected], unknown: []} = GPUI.Tailwind.normalize(class)
    end
  end

  test "normalizes numeric scales and safe arbitrary values" do
    assert %{
             style: [
               gap: {:px, 6.0},
               padding: {:px, 28.0},
               width: {:px, 500.0},
               height: {:fraction, 0.5},
               font_size: {:px, 13.0},
               line_height: {:px, 18.0},
               opacity: 0.65,
               background: {:rgb, 0x101828},
               color: {:rgb, 0x94A3B8},
               border_radius: {:px, 5.0}
             ],
             unknown: []
           } =
             GPUI.Tailwind.normalize(
               "gap-1.5 p-7 w-[500px] h-[50%] text-[13px] leading-[18px] " <>
                 "opacity-[0.65] bg-[#101828] text-[#94a3b8] rounded-[5px]"
             )
  end

  test "normalizes column and row gaps on their own" do
    assert %{style: [gap_x: {:px, 10.0}, gap_y: {:px, 6.0}], unknown: []} =
             GPUI.Tailwind.normalize("gap-x-[10px] gap-y-1.5")

    assert %{style: [gap: {:px, 16.0}, gap_x: {:px, 8.0}], unknown: []} =
             GPUI.Tailwind.normalize("gap-4 gap-x-2")

    assert %{style: [], unknown: ["gap-x-wide"]} = GPUI.Tailwind.normalize("gap-x-wide")
  end

  test "normalizes the complete pinned Tailwind palette" do
    assert GPUI.Tailwind.Palette.tailwind_version() == "3.4.17"
    assert map_size(GPUI.Tailwind.Palette.colors()) == 245

    for family <-
          ~w(slate gray zinc neutral stone red orange amber yellow lime green emerald teal cyan sky blue indigo violet purple fuchsia pink rose),
        shade <- ~w(50 100 200 300 400 500 600 700 800 900 950) do
      assert {:ok, {:rgb, rgb}} = GPUI.Tailwind.Palette.fetch("#{family}-#{shade}")
      assert rgb in 0..0xFFFFFF
    end

    assert GPUI.Tailwind.Palette.fetch!("slate-950") == {:rgb, 0x020617}
    assert GPUI.Tailwind.Palette.fetch!("white") == {:rgb, 0xFFFFFF}
    assert GPUI.Tailwind.Palette.fetch!("transparent") == {:rgba, 0x00000000}
  end

  test "normalizes named colors with deterministic alpha modifiers" do
    assert %{style: style, unknown: []} =
             GPUI.Tailwind.normalize("bg-black/40 text-slate-300/70 border-white/5")

    assert style == [
             background: {:rgba, 0x00000066},
             color: {:rgba, 0xCBD5E1B3},
             border_color: {:rgba, 0xFFFFFF0D}
           ]
  end

  test "normalizes bounded arbitrary RGB and RGBA colors" do
    assert %{style: style, unknown: []} =
             GPUI.Tailwind.normalize("bg-[#abc] text-[#abcd] border-[#0f172a] bg-[#0f172acc]/80")

    assert style == [
             color: {:rgba, 0xAABBCCDD},
             border_color: {:rgb, 0x0F172A},
             background: {:rgba, 0x0F172AA3}
           ]
  end

  test "preserves malformed color classes" do
    classes =
      "bg-red-500/101 text-slate-300/-1 border-white/foo bg-[#12] text-[#xyz] " <>
        "border-[#0f172a]extra bg-not-a-color"

    assert %{style: [], unknown: unknown} = GPUI.Tailwind.normalize(classes)
    assert unknown == String.split(classes)
  end

  test "normalizes colors used by the counter example" do
    assert %{style: [background: {:rgb, 0x0F172A}], unknown: []} =
             GPUI.Tailwind.normalize("bg-slate-900")

    assert %{style: [background: {:rgb, 0x2563EB}], unknown: []} =
             GPUI.Tailwind.normalize("bg-blue-600")
  end

  test "normalizes expanded layout, typography, and box styles" do
    assert %{style: style, unknown: []} =
             GPUI.Tailwind.normalize(
               "grid flex-row-reverse flex-wrap grow shrink-0 items-stretch justify-between " <>
                 "font-semibold leading-tight opacity-75 px-4 mb-2 min-w-10 max-h-12 " <>
                 "border border-red-500"
             )

    assert style == [
             display: :grid,
             flex_direction: :row_reverse,
             flex_wrap: :wrap,
             flex_grow: 1.0,
             flex_shrink: 0.0,
             align_items: :stretch,
             justify_content: :between,
             font_weight: :semibold,
             line_height: {:px, 20.0},
             opacity: 0.75,
             padding_x: {:px, 16.0},
             margin_bottom: {:px, 8.0},
             min_width: {:px, 40.0},
             max_height: {:px, 48.0},
             border_width: {:px, 1.0},
             border_color: {:rgb, 0xEF4444}
           ]
  end

  test "every normalized style is supported by the native schema" do
    classes =
      "flex block grid hidden flex-col-reverse flex-wrap grow shrink-0 items-baseline " <>
        "justify-evenly font-bold leading-normal opacity-50 p-2 px-3 mt-1 w-full h-full " <>
        "min-w-6 max-h-8 border border-blue-500 rounded-lg bg-slate-900 text-white"

    assert %{style: styles} = GPUI.Tailwind.normalize(classes)
    assert Enum.all?(Keyword.keys(styles), &(&1 in GPUI.Schema.styles()))
  end

  test "preserves unsupported classes exactly" do
    assert %{
             style: [display: :flex],
             unknown: ["hover:p-2", "w-[calc(100%-1rem)]", "mx-auto"]
           } = GPUI.Tailwind.normalize("flex hover:p-2 w-[calc(100%-1rem)] mx-auto")
  end

  describe "state variants" do
    test "each variant collects its paint into the states style" do
      assert %{style: style, unknown: []} =
               GPUI.Tailwind.normalize(
                 "bg-white hover:bg-slate-100 hover:text-blue-600 active:bg-slate-200 " <>
                   "focus:border-blue-500 focus-visible:opacity-80 focus-within:bg-blue-50 " <>
                   "group-hover:visible group-active:text-white"
               )

      assert style[:background] == {:rgb, 0xFFFFFF}

      assert style[:states] == %{
               hover: %{background: {:rgb, 0xF1F5F9}, color: {:rgb, 0x2563EB}},
               active: %{background: {:rgb, 0xE2E8F0}},
               focus: %{border_color: {:rgb, 0x3B82F6}},
               focus_visible: %{opacity: 0.8},
               focus_within: %{background: {:rgb, 0xEFF6FF}},
               group_hover: %{visibility: :visible},
               group_active: %{color: {:rgb, 0xFFFFFF}}
             }
    end

    test "group marks the group; named groups and their variants carry the name" do
      assert %{style: [group: true], unknown: []} = GPUI.Tailwind.normalize("group")
      assert %{style: [group: "row"], unknown: []} = GPUI.Tailwind.normalize("group/row")

      assert %{style: [visibility: :hidden, states: states], unknown: []} =
               GPUI.Tailwind.normalize(
                 "invisible group-hover/row:visible group-active/row:bg-black/50"
               )

      assert states == %{
               {:group_hover, "row"} => %{visibility: :visible},
               {:group_active, "row"} => %{background: {:rgba, 0x00000080}}
             }
    end

    test "layout and other non-paint classes in a variant are unsupported" do
      classes = ~w(hover:p-2 hover:border-2 focus:w-4 active:text-sm hover:hidden hover:group)

      assert %{style: [], unknown: ^classes} = GPUI.Tailwind.normalize(Enum.join(classes, " "))
    end

    test "unknown variants, stacked variants, bad group names and a second group are unsupported" do
      assert %{style: [], unknown: ["disabled:bg-white", "hover:focus:bg-white"]} =
               GPUI.Tailwind.normalize("disabled:bg-white hover:focus:bg-white")

      assert %{style: [], unknown: ["group/a.b", "group-hover/:bg-white"]} =
               GPUI.Tailwind.normalize("group/a.b group-hover/:bg-white")

      assert %{style: [states: %{group_hover: %{visibility: :visible}}], unknown: [second]} =
               GPUI.Tailwind.normalize("group-hover:visible group-hover/row:bg-white")

      assert second == "group-hover/row:bg-white"
    end

    test "every state style is supported by the native schema" do
      assert %{style: style} = GPUI.Tailwind.normalize("group invisible hover:bg-white")
      assert Enum.all?(Keyword.keys(style), &(&1 in GPUI.Schema.styles()))
    end

    test "the strict policy names what a state variant takes" do
      Application.put_env(:gpui, :unknown_classes, :error)

      assert_raise ArgumentError,
                   ~r/unsupported GPUI classes: hover:p-2 .*takes one class that only paints.*background, color, border_color, opacity, visibility/,
                   fn -> GPUI.Tailwind.handle_unknown!(["hover:p-2"]) end
    end
  end

  test "describes state styles for agents" do
    assert GPUI.StateStyle.describe(%{
             :hover => %{background: {:rgb, 0xF1F5F9}, opacity: 0.5},
             {:group_hover, "row"} => %{visibility: :visible, color: {:rgba, 0x11223380}}
           }) == %{
             "hover" => %{background: "#f1f5f9", opacity: 0.5},
             "group-hover/row" => %{visibility: :visible, color: "#11223380"}
           }

    assert GPUI.StateStyle.describe(%{}) == nil
  end

  test "the class cache outlives the process that first used it" do
    # Starts from no cache (nothing else runs during a synchronous test), so the
    # short-lived process below is the one that needs it made. Stopping the table's owner
    # takes the table with it.
    with owner when is_pid(owner) <- :ets.info(GPUI.Tailwind.Cache, :owner) do
      ref = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
    end

    classes = "flex cache-owner-#{System.unique_integer([:positive])}"
    {pid, ref} = spawn_monitor(fn -> GPUI.Tailwind.normalize(classes) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

    assert [{^classes, %{style: [display: :flex]}}] =
             :ets.lookup(GPUI.Tailwind.Cache, classes)
  end
end
