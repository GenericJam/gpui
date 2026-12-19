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
      assert editor["never_handled"] == ["delete"]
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
      assert view(report, "Demo.Settings")["never_handled"] == []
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
      assert "find" in editor["never_handled"]

      assert ["#row-1", "#row-3"] =
               for(e <- editor["never_acted"], e["id"] =~ "row", do: e["target"])
    end

    test "a view keeps a bounded number of elements and event names, and says so" do
      rows = for n <- 1..1_200, do: node(:div, %{"phx-click": "open-#{n}"}, ["Row #{n}"])

      report =
        Coverage.new("run", [editor()])
        |> Coverage.observe([], Coverage.scan([editor(rows)]))
        |> Coverage.build([])

      editor = view(report, "Demo.Editor")
      assert editor["capped"]
      assert length(editor["elements"]) == 1_000
      assert length(editor["events"]) == 1_000
      # What it saw first stays.
      assert Enum.find(editor["elements"], &(&1["id"] == "save"))
      refute view(Coverage.build(Coverage.new("run", [editor()]), []), "Demo.Editor")["capped"]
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
      assert editor["never_handled"] == ["title"]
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
      assert view(report, inspect(MainView))["never_handled"] == ~w(increment open_settings reset)

      GPUI.Test.click(runtime, "increment")
      GPUI.Test.click(runtime, "open_settings")

      report = Coverage.report(runtime)
      main = view(report, inspect(MainView))

      assert main["never_handled"] == ["reset"]
      # The counter's text changed with each click: still one element.
      assert [_, _, _] = main["elements"]
      assert [%{"target" => "#reset", "text" => "Reset"}] = main["never_acted"]
      assert view(report, inspect(SettingsView))["never_handled"] == ["close"]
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
      assert line =~ "never handled: increment, open_settings"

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

      assert view(Coverage.report(runtime, "all"), inspect(MainView))["never_handled"] ==
               ["open_settings"]

      assert view(Coverage.report(runtime, "after"), inspect(MainView))["never_handled"] ==
               ["increment", "open_settings"]

      Coverage.start(runtime, name: "all", views: @views)

      assert view(Coverage.report(runtime, "all"), inspect(MainView))["never_handled"] ==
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
      assert view(report, inspect(MainView))["never_handled"] == ["increment", "open_settings"]

      assert_raise ArgumentError, ~r/no coverage collection "unowned"/, fn ->
        Coverage.report(runtime, "unowned")
      end
    end
  end

  ## With Erlang's :cover, in a VM of its own: `:cover` is one per VM, and this one's may
  ## be the suite's (`mix test --cover`).

  # An app of compiled modules (`:cover` covers those with a beam file), its own OTP
  # application's.
  @probe """
  defmodule CoverProbe.Wait do
    def wait do
      receive do
        :stop -> :ok
      end
    end
  end

  defmodule CoverProbe.Counted do
    def touch, do: :touched
  end

  defmodule CoverProbe.View do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI\"\"\"
      <div>
        <div id="ping" phx-click="ping"><text>Ping</text></div>
        <div id="pong" phx-click="pong"><text>Pong</text></div>
      </div>
      \"\"\"
    end

    @impl GPUI.View
    def handle_event("ping", _event, assigns), do: ping(assigns)
    def handle_event("pong", _event, assigns), do: pong(assigns)

    def ping(assigns), do: {:noreply, assigns}
    def pong(assigns), do: {:noreply, assigns}
  end

  defmodule CoverProbe.App do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "Probe" do
           root(CoverProbe.View, %{})
         end
       ]}
    end
  end
  """

  # Compiles the probe app into `dir`, starts a runtime of it and runs `scenario` (code
  # with `runtime` bound); returns its value.
  defp in_peer(scenario) do
    dir = Path.join(System.tmp_dir!(), "gpui-cover-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    source = Path.join(dir, "probe.ex")
    File.write!(source, @probe)

    {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io})

    try do
      :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])

      setup = """
      {:ok, _} = Application.ensure_all_started(:gpui)

      {:ok, modules, _} =
        Kernel.ParallelCompiler.compile_to_path([source], dir, return_diagnostics: true)

      :ok =
        :application.load(
          {:application, :cover_probe,
           [description: ~c"probe", vsn: ~c"1", modules: modules, registered: [],
            applications: [:kernel, :stdlib]]}
        )

      {:ok, runtime} =
        GPUI.Runtime.start_link(app: CoverProbe.App, display: GPUI.Test.Display, poll_interval: nil)
      """

      {result, _binding} =
        :peer.call(
          peer,
          Code,
          :eval_string,
          [setup <> scenario, [source: source, dir: dir]],
          120_000
        )

      result
    after
      :peer.stop(peer)
      File.rm_rf(dir)
    end
  end

  defp cover_module(report, module),
    do: Enum.find(report["cover"]["modules"], &(&1["module"] == module))

  describe "cover: true" do
    test "stopping leaves the app's processes running and a :cover already running as it was" do
      result =
        in_peer("""
        # A :cover someone else started (mix test --cover) has counted one of the app's
        # modules already.
        {:ok, _} = :cover.start()
        {:ok, CoverProbe.Counted} = :cover.compile_beam(CoverProbe.Counted)
        CoverProbe.Counted.touch()

        # Waiting in the module's code as loaded from its file, and as cover-compiled.
        before = spawn(fn -> CoverProbe.Wait.wait() end)
        started = GPUI.Inspector.Coverage.start(runtime, name: "s", cover: true)
        during = spawn(fn -> CoverProbe.Wait.wait() end)
        GPUI.Test.click(runtime, "ping")
        report = GPUI.Inspector.Coverage.stop(runtime, "s")

        %{
          started: started,
          report: report,
          alive: Enum.map([before, during], &Process.alive?/1),
          loaded: :code.which(CoverProbe.Wait),
          cover_server: is_pid(Process.whereis(:cover_server)),
          counted: :cover.analyse(CoverProbe.Counted, :calls, :function)
        }
        """)

      assert %{cover: %{modules: 4, skipped: []}} = result.started
      assert result.alive == [true, true]
      # Still cover-compiled: loading its file again would purge what processes run.
      assert result.loaded == :cover_compiled
      assert result.cover_server
      # The other user's count is untouched; the collection counts from its start.
      assert {:ok, [_ | _] = calls} = result.counted
      assert {{CoverProbe.Counted, :touch, 0}, 1} in calls

      assert "touch/0" in cover_module(result.report, "CoverProbe.Counted")[
               "functions_never_called"
             ]

      view = cover_module(result.report, "CoverProbe.View")
      assert "pong/1" in view["functions_never_called"]
      refute "ping/1" in view["functions_never_called"]
      assert view["lines"] > 0 and view["covered"] < view["lines"]
    end

    test "a collection with cover restarts, and runs alongside another one" do
      result =
        in_peer("""
        alias GPUI.Inspector.Coverage
        Coverage.start(runtime, name: "s", cover: true)
        GPUI.Test.click(runtime, "pong")

        # At once: "s" again (counting from now) and another.
        started =
          Task.await_many([
            Task.async(fn -> Coverage.start(runtime, name: "s", cover: true) end),
            Task.async(fn -> Coverage.start(runtime, name: "other", cover: true) end)
          ])

        GPUI.Test.click(runtime, "ping")
        %{started: started, s: Coverage.stop(runtime, "s"), other: Coverage.stop(runtime, "other")}
        """)

      assert [%{name: "s", cover: %{modules: 4}}, %{name: "other", cover: %{modules: 4}}] =
               result.started

      for report <- [result.s, result.other] do
        never = cover_module(report, "CoverProbe.View")["functions_never_called"]
        # pong ran before the restart: not counted.
        assert "pong/1" in never
        refute "ping/1" in never
      end
    end
  end
end
