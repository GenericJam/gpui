defmodule GPUI.Inspector.CoverageTest do
  use GPUI.Test, async: false

  alias GPUI.Inspector.Coverage

  # A window as a snapshot carries it: id, title, root view and its rendered tree.
  defp window(id, module, children, commands \\ []) do
    %{
      id: id,
      title: "Window #{id}",
      commands: commands,
      root: %{module: module, assigns: %{}, tree: node(:viewport, %{}, children)}
    }
  end

  defp node(type, attrs, children \\ []), do: %{type: type, attrs: attrs, children: children}

  defp handled(window_id, type, event, extra \\ %{}),
    do: Map.merge(%{type: type, window_id: window_id, event: event}, extra)

  defp view(report, module), do: Enum.find(report["views"], &(&1["module"] == module))
  defp never_handled(view), do: Enum.map(view["never_handled"], & &1["event"])

  # A report as written before binding locations (#86), read back from JSON: events
  # without `locations` or `rendered` (and none bound only by a template that didn't
  # render), `never_handled` as event names.
  defp old_report(report) do
    views =
      for view <- report["views"] do
        events =
          for event <- view["events"],
              event["rendered"] or event["bindings"] == [],
              do: Map.drop(event, ~w(locations rendered))

        names = MapSet.new(events, & &1["event"])

        %{
          view
          | "events" => events,
            "never_handled" =>
              for(%{"event" => name} <- view["never_handled"], name in names, do: name)
        }
      end

    %{report | "views" => views} |> JSON.encode!() |> JSON.decode!()
  end

  defp editor(rows \\ []) do
    window(1, "Demo.Editor", [
      node(:button, %{id: "save", label: "Save", "phx-click": "save"}),
      node(:button, %{id: "delete", "phx-click": "delete"}, [node(:text, %{}, ["Delete"])]),
      node(:text_input, %{id: "title", "phx-change": "title", "phx-submit": "save"}),
      node(:virtual_list, %{id: "rows", "phx-range": "rows"}, rows),
      node(:div, %{"phx-bounds-change": "measured"})
    ])
  end

  describe "bound against handled" do
    test "names the handlers never reached and the elements never acted on" do
      acc =
        Coverage.new("run", [editor()])
        |> Coverage.observe(
          [handled(1, :change, "title", %{value: "A"}), handled(1, :click, "save")],
          Coverage.scan([editor()])
        )
        |> Coverage.observe([handled(1, :click, "save")], Coverage.scan([editor()]))

      report = Coverage.build(acc, views: ["Demo.Editor"])
      editor = view(report, "Demo.Editor")

      assert editor["windows"] == [%{"id" => 1, "title" => "Window 1"}]
      assert never_handled(editor) == ["delete"]
      assert editor["handled_unbound"] == []

      assert %{"bindings" => ["click", "submit"], "elements" => 2, "handled" => 2} =
               Enum.find(editor["events"], &(&1["event"] == "save"))

      # Fired by the layout itself: listed, never counted as untouched.
      assert %{"observer" => true, "handled" => 0} =
               Enum.find(editor["events"], &(&1["event"] == "measured"))

      assert %{"observer" => true} = Enum.find(editor["events"], &(&1["event"] == "rows"))

      assert [%{"target" => "#delete", "text" => "Delete", "events" => %{"click" => "delete"}}] =
               editor["never_acted"]

      assert report["summary"] == %{
               "views" => %{"rendered" => 1, "known" => 1, "never_rendered" => 0},
               "events" => %{"bound" => 3, "handled" => 2, "never_handled" => 1},
               "elements" => %{"with_handlers" => 3, "acted" => 2, "never_acted" => 1}
             }

      assert report["summary_line"] ==
               "Coverage: 1/1 views rendered, 2/3 bound events handled, " <>
                 "2/3 elements with handlers acted on; never handled: delete"
    end

    test "an element is acted on through any of its events; one sharing an event name with it too" do
      acc =
        Coverage.new("run", [editor()])
        |> Coverage.observe([handled(1, :submit, "save", %{value: "x"})], [])

      report = Coverage.build(acc, [])
      acted = for e <- view(report, "Demo.Editor")["elements"], e["acted"], do: e["id"]
      assert Enum.sort(acted) == ["save", "title"]
    end

    test "events go to the view their window showed; errors and unbound events are counted" do
      settings = window(2, "Demo.Settings", [node(:button, %{"phx-click": "close"})])

      acc =
        Coverage.new("run", [editor()])
        |> Coverage.observe(
          [
            handled(1, :click, "delete", %{error: {:callback_failed, Demo, :handle_event, :x, []}}),
            handled(1, :command, "refresh"),
            # Opened by the event: its events go to it.
            handled(2, :click, "close"),
            handled(9, :click, "unknown-window"),
            %{type: :window_focus, window_id: 1}
          ],
          Coverage.scan([editor(), settings])
        )

      report = Coverage.build(acc, views: ["Demo.Editor", "Demo.Settings", "Demo.Help"])

      assert %{"handled" => 1, "errors" => 1, "types" => ["click"]} =
               Enum.find(view(report, "Demo.Editor")["events"], &(&1["event"] == "delete"))

      assert view(report, "Demo.Editor")["handled_unbound"] == ["refresh"]
      assert never_handled(view(report, "Demo.Settings")) == []
      assert report["never_rendered"] == ["Demo.Help"]
      assert report["summary"]["views"] == %{"rendered" => 2, "known" => 3, "never_rendered" => 1}
      assert report["summary_line"] =~ "never rendered: Help"
    end

    test "window commands are bound events; a list's rows each an element" do
      rows = for n <- 1..3, do: node(:div, %{id: "row-#{n}", "phx-click": "open-#{n}"})
      commands = [{"find", "cmd-f", true, false}]
      win = put_in(editor(rows), [:commands], commands)

      report =
        Coverage.new("run", [win])
        |> Coverage.observe([handled(1, :click, "open-2")], Coverage.scan([win]))
        |> Coverage.build([])

      editor = view(report, "Demo.Editor")
      assert %{"bindings" => ["command"]} = Enum.find(editor["events"], &(&1["event"] == "find"))
      assert "find" in never_handled(editor)

      assert ["#row-1", "#row-3"] =
               for(e <- editor["never_acted"], e["id"] =~ "row", do: e["target"])
    end
  end

  describe "merge" do
    test "adds up handled events across instances and keeps a line covered by any" do
      one = Coverage.new("a", [editor()]) |> Coverage.observe([handled(1, :click, "save")], [])
      two = Coverage.new("b", [editor()]) |> Coverage.observe([handled(1, :click, "delete")], [])

      cover_a = [Coverage.Cover.module_report("Demo.Editor", 10, [3, 4, 9], ["a/0", "b/1"])]
      cover_b = [Coverage.Cover.module_report("Demo.Editor", 10, [4, 7], ["b/1"])]

      merged =
        Coverage.merge([
          Coverage.build(one, cover: cover_a),
          # As a report read back from JSON.
          two |> Coverage.build(cover: cover_b) |> JSON.encode!() |> JSON.decode!()
        ])

      editor = view(merged, "Demo.Editor")
      assert merged["instances"] == 2
      assert never_handled(editor) == ["title"]
      assert Enum.find(editor["events"], &(&1["event"] == "save"))["handled"] == 1

      assert merged["summary"]["elements"] == %{
               "with_handlers" => 3,
               "acted" => 3,
               "never_acted" => 0
             }

      assert %{
               "modules" => [
                 %{"uncovered_lines" => [4], "covered" => 9, "functions_never_called" => ["b/1"]}
               ],
               "total" => %{"lines" => 10, "covered" => 9, "percent" => 90.0}
             } = merged["cover"]

      assert merged["summary_line"] =~ "lines 9/10 (90.0%) ran (:cover)"
    end

    test "takes reports from before binding locations: their events were rendered" do
      one = Coverage.new("a", [editor()]) |> Coverage.observe([handled(1, :click, "save")], [])
      two = Coverage.new("b", [editor()]) |> Coverage.observe([handled(1, :click, "delete")], [])

      merged =
        Coverage.merge([old_report(Coverage.build(one, [])), old_report(Coverage.build(two, []))])

      editor = view(merged, "Demo.Editor")

      assert [%{"event" => "title", "rendered" => true, "file" => nil, "locations" => []}] =
               editor["never_handled"]

      assert %{"rendered" => true, "locations" => [], "handled" => 1} =
               Enum.find(editor["events"], &(&1["event"] == "delete"))

      assert merged["summary"]["events"] == %{"bound" => 3, "handled" => 2, "never_handled" => 1}
    end

    test "an old report merged with a new one keeps the new one's locations" do
      module = inspect(__MODULE__.PrizeView)
      prize = window(1, module, [node(:div, %{id: "count", "phx-click": "increment"})])
      new = Coverage.new("a", [prize]) |> Coverage.build([])

      old =
        Coverage.new("b", [prize])
        |> Coverage.observe([handled(1, :click, "increment")], [])
        |> Coverage.build([])
        |> old_report()

      prize_view = view(Coverage.merge([old, new]), module)
      here = Path.relative_to_cwd(__ENV__.file)

      assert %{"rendered" => true, "handled" => 1, "locations" => [%{"file" => ^here}]} =
               Enum.find(prize_view["events"], &(&1["event"] == "increment"))

      assert [%{"event" => "claim_prize", "rendered" => false, "file" => ^here}] =
               Enum.filter(prize_view["never_handled"], &(&1["event"] == "claim_prize"))
    end
  end

  ## From a runtime

  defmodule HelpView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns), do: ~GPUI"<div><text>Help</text></div>"
  end

  defmodule SettingsView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns),
      do: ~GPUI|<div><div id="close" phx-click="close"><text>Close</text></div></div>|

    @impl GPUI.View
    def handle_event("close", _event, assigns), do: {:close, assigns}
  end

  defmodule MainView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div>
        <div id="count" phx-click="increment"><text>{assigns.count}</text></div>
        <div id="settings" phx-click="open_settings"><text>Settings</text></div>
        <div id="reset" phx-click="reset"><text>Reset</text></div>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("increment", _event, assigns),
      do: {:noreply, %{assigns | count: assigns.count + 1}}

    def handle_event("open_settings", _event, assigns) do
      window = %GPUI.WindowSpec{key: "settings", title: "Settings", root: {SettingsView, %{}}}
      {:open_window, window, assigns}
    end

    def handle_event("reset", _event, assigns), do: {:noreply, %{assigns | count: 0}}
  end

  defmodule CounterApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "Counter" do
           root(MainView, count: 0)
         end
       ]}
    end
  end

  @views [MainView, SettingsView, HelpView]

  describe "a collection on a runtime" do
    setup do
      %{runtime: start_runtime!(CounterApp)}
    end

    test "reports what the run rendered and handled since its start", %{runtime: runtime} do
      GPUI.Test.click(runtime, "increment")

      assert %{name: "default", cover: false} = Coverage.start(runtime, views: @views)

      # Handled before the start: not counted.
      report = Coverage.report(runtime)
      assert never_handled(view(report, inspect(MainView))) == ~w(increment open_settings reset)

      GPUI.Test.click(runtime, "increment")
      GPUI.Test.click(runtime, "open_settings")

      report = Coverage.report(runtime)
      main = view(report, inspect(MainView))

      assert never_handled(main) == ["reset"]
      # The counter's text changed with each click: still one element.
      assert [_, _, _] = main["elements"]
      assert [%{"target" => "#reset", "text" => "Reset"}] = main["never_acted"]
      assert never_handled(view(report, inspect(SettingsView))) == ["close"]
      assert report["never_rendered"] == [inspect(HelpView)]

      path =
        Path.join(System.tmp_dir!(), "gpui-coverage-#{System.unique_integer([:positive])}.json")

      on_exit(fn -> File.rm(path) end)

      assert %{"summary" => summary} = Coverage.stop(runtime, "default", path: path)
      assert %{"summary" => ^summary} = path |> File.read!() |> JSON.decode!()

      assert_raise ArgumentError, ~r/no coverage collection "default"/, fn ->
        Coverage.report(runtime)
      end
    end

    test "the endpoint's coverage command starts, reports and stops", %{runtime: runtime} do
      run = &GPUI.Inspector.Server.run(runtime, "coverage", &1)

      assert %{name: "smoke", cover: false} = run.(%{"start" => "smoke"})
      GPUI.Test.click(runtime, "reset")

      assert %{"summary_line" => line} = run.(%{"since" => "smoke"})
      assert line =~ "1/3 bound events handled"

      assert line =~
               ~r"never handled: increment \(test/gpui/inspector/coverage_test.exs:\d+\), open_settings \("

      assert_raise ArgumentError, ~r/no coverage collection "default"/, fn -> run.(%{}) end
      assert %{"name" => "smoke"} = run.(%{"stop" => "smoke"})

      assert_raise ArgumentError, ~r/no coverage collection "smoke"/, fn ->
        run.(%{"since" => "smoke"})
      end
    end

    test "named collections are independent; starting one again starts it over",
         %{runtime: runtime} do
      Coverage.start(runtime, name: "all", views: @views)
      GPUI.Test.click(runtime, "increment")
      Coverage.start(runtime, name: "after", views: @views)
      GPUI.Test.click(runtime, "reset")

      assert never_handled(view(Coverage.report(runtime, "all"), inspect(MainView))) ==
               ["open_settings"]

      assert never_handled(view(Coverage.report(runtime, "after"), inspect(MainView))) ==
               ["increment", "open_settings"]

      Coverage.start(runtime, name: "all", views: @views)

      assert never_handled(view(Coverage.report(runtime, "all"), inspect(MainView))) ==
               ~w(increment open_settings reset)
    end

    test "an owned collection outlives its runtime", %{runtime: runtime} do
      owner = self()
      Coverage.start(runtime, name: "owned", owner: owner, views: @views)
      GPUI.Test.click(runtime, "reset")
      Coverage.start(runtime, name: "unowned", views: @views)

      # (Its supervisor starts another; this one, and its collections, are gone.)
      ref = Process.monitor(runtime)
      GenServer.stop(runtime)
      assert_receive {:DOWN, ^ref, :process, _, _}

      report = Coverage.stop(runtime, "owned")
      assert report["ended"] == "the runtime stopped"
      assert never_handled(view(report, inspect(MainView))) == ["increment", "open_settings"]

      assert_raise ArgumentError, ~r/no coverage collection "unowned"/, fn ->
        Coverage.report(runtime, "unowned")
      end
    end

    test "cover: true reports the lines of the application's compiled modules" do
      assert {:ok, cover} = Coverage.Cover.start([GPUI.Inspector.Perf.Marks, __MODULE__.HelpView])
      assert cover.modules == [GPUI.Inspector.Perf.Marks]
      assert cover.skipped == [inspect(__MODULE__.HelpView)]

      try do
        assert {:error, message} = Coverage.Cover.start([GPUI.Inspector.Perf.Marks])
        assert message =~ "already covering"

        [%{"module" => "GPUI.Inspector.Perf.Marks", "lines" => lines} = marks] =
          Coverage.Cover.analyse(cover)

        assert lines > 0 and marks["covered"] < lines
        assert "put/3" in marks["functions_never_called"]
      after
        Coverage.Cover.stop(cover)
      end

      # Its own compiled code again, not the cover-compiled one.
      assert {:file, path} = :code.is_loaded(GPUI.Inspector.Perf.Marks)
      assert is_list(path)
    end
  end

  defmodule PrizeView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div>
        <div id="count" phx-click="increment"><text>{assigns.count}</text></div>
        <div id="help" phx-click={"open-" <> "help"}><text>Help</text></div>
        <div :if={assigns.count > 99} id="prize" phx-click="claim_prize"><text>Prize</text></div>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("increment", _event, assigns),
      do: {:noreply, %{assigns | count: assigns.count + 1}}
  end

  defmodule PrizeApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "Prize" do
           root(PrizeView, count: 0)
         end
       ]}
    end
  end

  describe "where events are bound" do
    test "an event bound in a branch that never rendered is never handled, with where" do
      runtime = start_runtime!(PrizeApp)
      Coverage.start(runtime, views: [PrizeView])
      GPUI.Test.click(runtime, "increment")
      report = Coverage.report(runtime)
      prize_view = view(report, inspect(PrizeView))

      assert [%{"event" => "claim_prize", "bindings" => ["click"], "rendered" => false} = prize] =
               Enum.filter(prize_view["never_handled"], &(&1["event"] == "claim_prize"))

      here = Path.relative_to_cwd(__ENV__.file)
      assert %{"file" => ^here, "line" => line, "locations" => [%{"file" => ^here}]} = prize

      assert __ENV__.file |> File.read!() |> String.split("\n") |> Enum.at(line - 1) =~
               "claim_prize"

      assert %{"rendered" => true, "handled" => 1, "locations" => [%{"file" => ^here}]} =
               Enum.find(prize_view["events"], &(&1["event"] == "increment"))

      # Built at runtime: known once rendered, with no location.
      assert %{"rendered" => true, "locations" => []} =
               Enum.find(prize_view["events"], &(&1["event"] == "open-help"))

      assert %{"event" => "open-help", "file" => nil, "line" => nil} =
               Enum.find(prize_view["never_handled"], &(&1["event"] == "open-help"))

      assert report["summary_line"] =~
               ~r"never handled: claim_prize \(test/gpui/inspector/coverage_test\.exs:\d+\), open-help"
    end
  end
end
