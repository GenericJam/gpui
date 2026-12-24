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

  test "gestures become swipe, long_press and touch calls" do
    steps = [
      {"swipe", %{"target" => "gallery", "direction" => "left"}},
      {"swipe", %{"target" => "list", "direction" => "up", "distance" => 320, "steps" => 8}},
      {"long_press", %{"target" => "pad", "duration" => 750}},
      {"long_press", %{"target" => [40, 50], "touch" => true, "window" => 2}},
      {"touch", %{"target" => "list"}},
      {"touch", %{"target" => "list", "hold" => 600}},
      {"touch",
       %{"target" => %{"test_id" => "list", "position" => [5, 5]}, "by" => [0, -90], "steps" => 3}}
    ]

    assert body(steps) == """
           Inspector.swipe(runtime, "gallery", :left)
           Inspector.swipe(runtime, "list", :up, distance: 320, steps: 8)
           Inspector.long_press(runtime, "pad", duration: 750)
           Inspector.long_press(runtime, {40, 50}, touch: true, window: 2)
           Inspector.touch(runtime, "list")
           Inspector.touch(runtime, "list", hold: 600)
           Inspector.touch(runtime, %{test_id: "list", position: [5, 5]}, by: {0, -90}, steps: 3)\
           """
  end

  test "window states become their calls" do
    steps = [
      {"minimize", %{}},
      {"restore", %{"timeout" => 10_000}},
      {"maximize", %{"window" => 2}},
      {"unmaximize", %{}},
      {"fullscreen", %{}},
      {"fullscreen", %{"exit" => true}}
    ]

    assert body(steps) == """
           Inspector.minimize(runtime)
           Inspector.restore(runtime, timeout: 10_000)
           Inspector.maximize(runtime, window: 2)
           Inspector.unmaximize(runtime)
           Inspector.fullscreen(runtime, true)
           Inspector.fullscreen(runtime, false)\
           """
  end

  test "move_window keeps its point and display" do
    steps = [
      {"move_window", %{"x" => 120, "y" => 80}},
      {"move_window", %{"x" => 10.5, "y" => 0, "display" => 2}},
      {"move_window", %{"display" => 2}}
    ]

    assert body(steps) == """
           Inspector.move_window(runtime, {120, 80})
           Inspector.move_window(runtime, {10.5, 0}, display: 2)
           Inspector.move_window(runtime, nil, display: 2)\
           """
  end

  test "the gesture and window calls name GPUI.Inspector functions with their arities" do
    steps = [
      {"swipe", %{"target" => "list", "direction" => "down", "distance" => 120}},
      {"long_press", %{"target" => "pad", "duration" => 750}},
      {"touch", %{"target" => "list", "by" => [0, -90]}},
      {"minimize", %{}},
      {"restore", %{}},
      {"maximize", %{}},
      {"unmaximize", %{}},
      {"fullscreen", %{"exit" => true}},
      {"move_window", %{"x" => 1, "y" => 2, "display" => 1}}
    ]

    {:defmodule, _, _} = quoted = Code.string_to_quoted!(generate(steps, []))

    {_quoted, calls} =
      Macro.prewalk(quoted, [], fn
        {{:., _, [{:__aliases__, _, [:Inspector]}, fun]}, _, args} = call, calls ->
          {call, [{fun, length(args)} | calls]}

        other, calls ->
          {other, calls}
      end)

    Code.ensure_loaded!(GPUI.Inspector)
    assert length(calls) == length(steps)

    for {fun, arity} <- calls,
        do: assert(function_exported?(GPUI.Inspector, fun, arity), "#{fun}/#{arity}")
  end

  test "a step a flow replays but codegen has no call for fails instead of a comment" do
    for {step, message} <- [
          {{"swipe", %{"target" => "list", "direction" => "sideways"}},
           ~s(unknown swipe direction "sideways")},
          {{"touch", %{"target" => "list", "by" => [1]}}, "by must be [dx, dy] points, got: [1]"},
          {{"move_window", %{"x" => 5}}, "move_window needs both x and y, got: {5, nil}"},
          {{"appearance", %{"mode" => "sepia"}}, ~s(unknown appearance mode "sepia")}
        ] do
      assert_raise ArgumentError, "save: step 2: " <> message, fn ->
        Codegen.to_exunit(flow([{"settle", %{}}, step], "save"), app: MyApp.App)
      end
    end

    # Every command a flow replays (Flow.replayable?/2) has a call: none is left as a
    # comment or fails for want of one, so a new command can't fall through silently.
    for cmd <- GPUI.Inspector.Server.commands(),
        args = replay_args(cmd),
        Flow.replayable?(cmd, args) do
      source =
        try do
          Codegen.to_exunit(%{name: "every", steps: [%{cmd: cmd, args: args}]}, app: MyApp.App)
        rescue
          error in ArgumentError -> Exception.message(error)
        end

      refute source =~ "not replayed", "#{cmd} became a comment"
      refute source =~ "no GPUI.Inspector call", "#{cmd} has no call"
    end
  end

  # Arguments that make a command a replayed step (the ones that only look without them).
  defp replay_args("file_chooser"), do: %{"cancel" => true}
  defp replay_args("announcements"), do: %{"clear" => true}
  defp replay_args("clock"), do: %{"pause" => true}
  defp replay_args("perf"), do: %{"mark" => "m"}
  defp replay_args(cmd) when cmd in ~w(ui_scale text_scale), do: %{"scale" => 1.5}
  defp replay_args("appearance"), do: %{"mode" => "dark"}
  defp replay_args("clipboard"), do: %{"clear" => true}
  defp replay_args(_cmd), do: %{}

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

  test "masked secret placeholder steps read from environment variables with no literal secrets" do
    steps = [
      {"fill", %{"target" => "api-token", "secret" => "api-token"}},
      {"type", %{"into" => "pin", "secret" => "pin"}},
      {"compose", %{"target" => "passphrase", "secret" => "passphrase", "commit" => true}}
    ]

    generated = body(steps)

    assert generated == """
           Inspector.fill(runtime, "api-token", System.fetch_env!("GPUI_SECRET_API_TOKEN"))
           Inspector.type(runtime, System.fetch_env!("GPUI_SECRET_PIN"), into: "pin")

           Inspector.compose(runtime, "passphrase", System.fetch_env!("GPUI_SECRET_PASSPHRASE"),
           commit: true
           )\
           """

    source = generate(steps, [])
    assert {:defmodule, _, _} = Code.string_to_quoted!(source)
    assert IO.iodata_to_binary([Code.format_string!(source), "\n"]) == source
  end
end
