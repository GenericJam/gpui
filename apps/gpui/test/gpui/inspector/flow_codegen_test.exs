defmodule GPUI.Inspector.Flow.CodegenTest do
  use ExUnit.Case, async: true

  alias GPUI.Inspector.Flow
  alias GPUI.Inspector.Flow.Codegen

  # One step of every kind a flow replays, each with the arguments that change its call.
  @steps [
    {"click", %{"target" => "save"}},
    {"click",
     %{
       "target" => %{"name" => "Delete", "role" => "button"},
       "button" => "right",
       "modifiers" => ["primary"],
       "click_count" => 1,
       "option" => "Remove"
     }},
    {"dblclick", %{"target" => [120, 48.5]}},
    {"hover", %{"target" => %{"text" => "Row 3", "within" => %{"test_id" => "table"}}}},
    {"move", %{"target" => "canvas"}},
    {"down", %{"target" => "canvas"}},
    {"up", %{"target" => [200, 80]}},
    {"fill",
     %{
       "target" => %{"name" => "Display name", "role" => "textbox", "exact" => true},
       "text" => "Grace Hopper"
     }},
    {"clear", %{"target" => "search"}},
    {"check", %{"target" => "notifications"}},
    {"uncheck", %{"target" => %{"label" => "Done"}, "force" => true}},
    {"select_option", %{"target" => "size", "option" => "Large"}},
    {"press", %{"key" => "primary-s"}},
    {"press", %{"key" => "left", "release" => false, "repeat" => 3}},
    {"press", %{"key" => "enter", "target" => "name", "window" => 2}},
    {"type", %{"text" => "hello"}},
    {"type", %{"text" => "note", "into" => "memo"}},
    {"focus", %{"target" => "name"}},
    {"blur", %{}},
    {"drag",
     %{"from" => %{"test_id" => "card", "position" => [5, 5]}, "to" => "trash", "steps" => 10}},
    {"drop_files", %{"target" => "attachments", "paths" => ["/tmp/report.pdf"]}},
    {"scroll", %{"target" => "list", "dy" => 300}},
    {"pinch", %{"target" => "page", "factor" => 2}},
    {"scroll_to", %{"target" => %{"nth" => -1, "role" => "row"}}},
    {"resize", %{"width" => 800, "height" => 600}},
    {"activate", %{}},
    {"menu", %{"path" => ["File", "Save"]}},
    {"file_chooser", %{"paths" => ["/tmp/a.txt"]}},
    {"file_chooser", %{"cancel" => true}},
    {"file_chooser", %{"clear" => true}},
    {"announcements", %{"clear" => true}},
    {"clock", %{"pause" => true}},
    {"clock", %{"advance" => 250}},
    {"clock", %{"finish" => true, "caret" => "hide"}},
    {"clock", %{"resume" => true}},
    {"perf", %{"mark" => "warm"}},
    {"ui_scale", %{"scale" => 1.5}},
    {"text_scale", %{"scale" => "system"}},
    {"appearance", %{"mode" => "dark"}},
    {"clipboard", %{"set" => "copied text"}},
    {"clipboard", %{"clear" => true}},
    {"settle", %{}},
    {"wait_for", %{"query" => %{"text" => "Loaded"}}},
    {"wait_for", %{"query" => "spinner", "gone" => true, "timeout" => 10_000}},
    {"expect", %{"target" => "status", "text" => "Saved"}},
    {"expect", %{"target" => %{"text" => "/^Total/"}, "visible" => true, "timeout" => 1000}},
    {"expect", %{"target" => "title", "text" => "Invoice", "exact" => true}},
    {"expect", %{"assigns" => ["items"], "equals" => ["Milk"]}},
    {"expect",
     %{
       "screenshot" => "profile",
       "mask" => ["clock", %{"role" => "img"}],
       "max_diff_pixels" => 10
     }},
    {"expect", %{"a11y" => %{"max" => 0}}},
    {"expect", %{"tab_order" => ["name", "save"]}},
    {"expect", %{"announced" => "Saved"}},
    {"expect", %{"perf" => %{"since" => "warm", "max_frame_ms" => 50}}},
    {"eval", %{"code" => "MyApp.Store.put(:user, \"ada\")"}},
    {"aria_snapshot", %{}},
    {"close", %{}}
  ]

  defp flow(steps, name \\ "every step") do
    {:ok, flow} =
      Flow.parse(
        %{
          "name" => name,
          "steps" => Enum.map(steps, fn {c, a} -> %{"cmd" => c, "args" => a} end)
        },
        "x"
      )

    flow
  end

  defp generate(steps, opts),
    do: Codegen.to_exunit(flow(steps), Keyword.put_new(opts, :app, MyApp.App))

  # The test body's lines, without the module around them.
  defp body(steps) do
    [_, body] = String.split(generate(steps, []), "%{runtime: runtime} do\n")
    [body, _] = String.split(body, "\n  end\nend\n")
    body |> String.split("\n") |> Enum.map_join("\n", &String.trim/1)
  end

  test "every step kind becomes its GPUI.Inspector call, formatted and valid Elixir" do
    source = generate(@steps, source: "smoke/every_step.json")

    assert source == ~S"""
           # Generated from the GPUI flow smoke/every_step.json.
           # Run it with the windows kept off the screen: GPUI_HEADLESS=1 mix test --only e2e
           defmodule MyApp.EveryStepTest do
             use ExUnit.Case, async: false

             alias GPUI.Inspector

             @moduletag :e2e

             setup do
               %{runtime: start_supervised!(MyApp.App)}
             end

             test "every step", %{runtime: runtime} do
               Inspector.click(runtime, "save")

               Inspector.click(runtime, %{role: "button", name: "Delete"},
                 option: "Remove",
                 button: "right",
                 click_count: 1,
                 modifiers: ["primary"]
               )

               Inspector.dblclick(runtime, {120, 48.5})
               Inspector.hover(runtime, %{text: "Row 3", within: %{test_id: "table"}})
               Inspector.move(runtime, "canvas")
               Inspector.down(runtime, "canvas")
               Inspector.up(runtime, {200, 80})
               Inspector.fill(runtime, %{role: "textbox", name: "Display name", exact: true}, "Grace Hopper")
               Inspector.clear(runtime, "search")
               Inspector.check(runtime, "notifications")
               Inspector.uncheck(runtime, %{label: "Done"}, force: true)
               Inspector.select_option(runtime, "size", "Large")
               Inspector.press(runtime, "primary-s")
               Inspector.press(runtime, "left", repeat: 3, release: false)
               Inspector.press(runtime, "enter", target: "name", window: 2)
               Inspector.type(runtime, "hello")
               Inspector.type(runtime, "note", into: "memo")
               Inspector.focus(runtime, "name")
               Inspector.blur(runtime)
               Inspector.drag(runtime, %{test_id: "card", position: [5, 5]}, "trash", steps: 10)
               Inspector.drop_files(runtime, "attachments", ["/tmp/report.pdf"])
               Inspector.scroll(runtime, "list", {0, 300})
               Inspector.pinch(runtime, "page", 2)
               Inspector.scroll_to(runtime, %{role: "row", nth: -1})
               Inspector.resize(runtime, {800, 600})
               Inspector.activate(runtime)
               Inspector.menu(runtime, ["File", "Save"])
               Inspector.file_chooser(runtime, ["/tmp/a.txt"])
               Inspector.file_chooser(runtime, :cancel)
               Inspector.file_chooser(runtime, :clear)
               Inspector.announcements(runtime, clear: true)
               assert %{state: _} = Inspector.clock(runtime, :pause)
               assert %{state: _} = Inspector.clock(runtime, {:advance, 250})
               assert %{state: _} = Inspector.clock(runtime, :finish, caret: :hide)
               assert %{state: _} = Inspector.clock(runtime, :resume)
               Inspector.perf(runtime, mark: "warm")
               Inspector.ui_scale(runtime, 1.5)
               Inspector.text_scale(runtime, :system)
               Inspector.appearance(runtime, :dark)
               Inspector.clipboard(runtime, {:set, "copied text"})
               Inspector.clipboard(runtime, :clear)
               Inspector.settle(runtime)
               Inspector.wait_for(runtime, %{text: "Loaded"})
               Inspector.wait_for(runtime, "spinner", gone: true, timeout: 10_000)
               assert %{pass: true} = Inspector.expect(runtime, "status", text: "Saved")

               assert %{pass: true} =
                        Inspector.expect(runtime, %{text: "/^Total/"}, [visible: true], timeout: 1000)

               assert %{pass: true} = Inspector.expect(runtime, "title", text: "Invoice", exact: true)
               assert %{pass: true} = Inspector.expect(runtime, nil, assigns: ["items"], equals: ["Milk"])

               assert %{pass: true} =
                        Inspector.expect(runtime, nil,
                          screenshot: "profile",
                          mask: ["clock", %{role: "img"}],
                          max_diff_pixels: 10
                        )

               assert %{pass: true} = Inspector.expect(runtime, nil, a11y: %{max: 0})
               assert %{pass: true} = Inspector.expect(runtime, nil, tab_order: ["name", "save"])
               assert %{pass: true} = Inspector.expect(runtime, nil, announced: "Saved")

               assert %{pass: true} =
                        Inspector.expect(runtime, nil, perf: %{max_frame_ms: 50, since: "warm"})

               MyApp.Store.put(:user, "ada")
               # aria_snapshot {} only looks at the app; not replayed
               Inspector.close(runtime)
             end
           end
           """

    assert {:defmodule, _, _} = Code.string_to_quoted!(source)
    assert IO.iodata_to_binary([Code.format_string!(source), "\n"]) == source
  end

  test "a selector with a key locators don't know stays as the flow wrote it" do
    assert body([{"click", %{"target" => %{"css" => ".save"}}}]) ==
             ~S[Inspector.click(runtime, %{"css" => ".save"})]
  end

  test "input method compositions the recorder writes become compose calls" do
    steps = [
      {"compose", %{"target" => "name", "text" => "にほん", "selection" => [0, 2]}},
      {"compose", %{"target" => "name", "text" => "日本", "commit" => true}},
      {"compose", %{"target" => "name", "commit" => true}},
      {"compose", %{"target" => "name", "cancel" => true}},
      {"compose", %{"target" => "name", "text" => "´e", "dead_keys" => true}}
    ]

    assert body(steps) == """
           Inspector.compose(runtime, "name", "にほん", selection: [0, 2])
           Inspector.compose(runtime, "name", "日本", commit: true)
           Inspector.compose(runtime, "name", nil, commit: true)
           Inspector.compose(runtime, "name", nil, cancel: true)
           Inspector.compose(runtime, "name", "´e", dead_keys: true)\
           """
  end

  test "steps that only look at the app are kept as comments" do
    steps = [
      {"aria_snapshot", %{"format" => "yaml"}},
      {"find", %{"query" => "save"}},
      {"clipboard", %{}},
      {"clock", %{}},
      {"perf", %{"since" => "warm"}},
      {"file_chooser", %{}},
      {"ui_scale", %{}}
    ]

    assert body(steps) == """
           # aria_snapshot {"format":"yaml"} only looks at the app; not replayed
           # find {"query":"save"} only looks at the app; not replayed
           # clipboard {} only looks at the app; not replayed
           # clock {} only looks at the app; not replayed
           # perf {"since":"warm"} only looks at the app; not replayed
           # file_chooser {} only looks at the app; not replayed
           # ui_scale {} only looks at the app; not replayed\
           """
  end

  test "eval code runs in the test as written, with runtime bound" do
    code = "items = [\"Milk\"]\nGPUI.Runtime.send_view(runtime, 1, {:items, items})"

    assert body([{"eval", %{"code" => code}}, {"click", %{"target" => "add"}}]) == """
           items = ["Milk"]
           GPUI.Runtime.send_view(runtime, 1, {:items, items})
           Inspector.click(runtime, "add")\
           """
  end

  test "eval code that isn't Elixir names its step" do
    assert_raise ArgumentError, "save: step 2: eval code isn't Elixir", fn ->
      Codegen.to_exunit(flow([{"settle", %{}}, {"eval", %{"code" => "1 +"}}], "save"),
        app: MyApp.App
      )
    end
  end

  test "an assertion, limit or caret the inspector doesn't know fails naming its step" do
    for {step, message} <- [
          {{"expect", %{"target" => "x", "shown" => true}}, ~s(unknown assertion "shown")},
          {{"expect", %{"perf" => %{"max_ms" => 5}}}, ~s(unknown perf option "max_ms")},
          {{"clock", %{"pause" => true, "caret" => "blink"}}, ~s(unknown clock caret "blink")},
          {{"fill", %{"target" => "name"}}, "text is required"}
        ] do
      assert_raise ArgumentError, "save: step 2: " <> message, fn ->
        Codegen.to_exunit(flow([{"settle", %{}}, step], "save"), app: MyApp.App)
      end
    end
  end

  test "the app's mount args, the module and the header" do
    source =
      generate([{"settle", %{}}],
        app: "MyApp.App",
        args: ~S[%{title: "Test", data: System.tmp_dir!()}],
        module: "MyApp.UI.ProfileTest"
      )

    assert source =~ ~s(# Generated from the GPUI flow "every step".\n)
    assert source =~ "defmodule MyApp.UI.ProfileTest do\n"

    assert source =~
             ~S[%{runtime: start_supervised!({MyApp.App, args: %{title: "Test", data: System.tmp_dir!()}})}]

    assert_raise ArgumentError, ~r/args must be Elixir source/, fn ->
      generate([{"settle", %{}}], args: "%{title:")
    end

    assert_raise ArgumentError, ~s("my app" is not a module name), fn ->
      generate([{"settle", %{}}], module: "my app")
    end
  end

  test "the default module and file name come from the flow's name" do
    assert Codegen.default_module(MyApp.App, "save profile") == "MyApp.SaveProfileTest"
    assert Codegen.default_module("Shop", "Add to cart!") == "Shop.AddToCartTest"
    assert Codegen.slug("1st run") == "flow_1st_run"
    assert Codegen.slug("¿?") == "flow"
  end
end
