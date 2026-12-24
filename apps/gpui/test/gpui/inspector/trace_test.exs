defmodule GPUI.Inspector.TraceTest do
  # The display reports to and reads settings from one shared owner.
  use GPUI.Test, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.{Client, Flow, Trace}

  @moduletag :capture_log

  @png <<137, 80, 78, 71, 13, 10, 26, 10, "trace-test">>

  # Plays the native renderer's part for a small form: a fixed layout, typing that changes
  # the controlled input through the app, a click on the checkbox that toggles it, and
  # window capture when the test turns it on. Its "Discard draft" button has an id the app
  # generates, different each run (`:draft`).
  defmodule FormDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    defdelegate start_link(opts), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate sync(display, snapshot), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate drain_events(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate inject_event(display, event), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate presentation_capabilities(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate frame_token(display, window_id), to: GPUI.Test.Display

    @impl GPUI.Display
    def inspect_layout(_display, window_id) do
      elements = [
        element(nil, 1, "div", {0, 0, 400, 300}, 0, []),
        element("name", 2, "input", {10, 10, 200, 30}, 1, ["focus"], role: "textbox"),
        element("agree", 3, "div", {10, 50, 100, 30}, 2, ["click"], label: "Agree"),
        element(nil, 4, "text", {15, 55, 50, 20}, 3, [], text: "Agree"),
        element(setting(:draft), 5, "div", {10, 90, 100, 30}, 4, ["click"],
          label: "Discard draft"
        ),
        element(nil, 6, "text", {15, 95, 50, 20}, 5, [], text: "Discard")
      ]

      # With `:twin`, a second "Discard draft" button.
      elements =
        if setting(:twin),
          do:
            elements ++
              [
                element("draft-twin", 7, "div", {10, 130, 100, 30}, 6, ["click"],
                  label: "Discard draft"
                ),
                element(nil, 8, "text", {15, 135, 50, 20}, 7, [], text: "Discard")
              ],
          else: elements

      {:ok,
       %{
         window_id: window_id,
         frame: System.unique_integer([:positive, :monotonic]),
         newly_enabled: false,
         width: 400.0,
         height: 300.0,
         elements: elements
       }}
    end

    @impl GPUI.Display
    def inject_input(_display, _window_id, input) do
      handle_input(input, setting(:runtime))
      :ok
    end

    @impl GPUI.Display
    def capture_window(_display, _window_id, _opts) do
      if setting(:capture),
        do: {:ok, %{png: setting(:png), width: 4, height: 3}},
        else: {:error, :capture_not_built}
    end

    defp handle_input(%{kind: "up", x: x, y: y}, runtime)
         when x >= 10 and x < 110 and y >= 50 and y < 80,
         do: GPUI.Test.click(runtime, "toggle")

    defp handle_input(%{kind: "up", x: x, y: y}, runtime)
         when x >= 10 and x < 110 and y >= 90 and y < 120,
         do: GPUI.Test.click(runtime, "discard")

    defp handle_input(%{kind: "key", key: "secondary-a"}, _runtime),
      do: :persistent_term.put({__MODULE__, :selected}, true)

    defp handle_input(%{kind: "text", key: character}, runtime) do
      selected = :persistent_term.get({__MODULE__, :selected}, false)
      :persistent_term.put({__MODULE__, :selected}, false)
      name = if selected, do: "", else: GPUI.Inspector.assigns(runtime).name
      GPUI.Test.change(runtime, "named", name <> character)
    end

    defp handle_input(_input, _runtime), do: :ok

    defp setting(key), do: :persistent_term.get({__MODULE__, key})

    defp element(id, index, tag, {x, y, w, h}, order, features, extra \\ []),
      do: %{
        id: id,
        index: index,
        tag: tag,
        x: x / 1,
        y: y / 1,
        width: w / 1,
        height: h / 1,
        order: order,
        features: features,
        role: extra[:role],
        label: extra[:label],
        text: extra[:text]
      }
  end

  defmodule FormView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col">
        <text_input id="name" value={assigns.name} placeholder="Name" phx-change="named" />
        <div id="agree" accessibility_role="checkbox" accessibility_label="Agree" accessibility_checked={assigns.agree} phx-click="toggle"><text>Agree</text></div>
        <div id={assigns.draft} accessibility_role="button" accessibility_label="Discard draft" phx-click="discard"><text>Discard</text></div>
        <div :if={assigns.twin} id="draft-twin" accessibility_role="button" accessibility_label="Discard draft" phx-click="discard"><text>Discard</text></div>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("named", %{value: value}, assigns), do: {:noreply, %{assigns | name: value}}

    def handle_event("toggle", _event, assigns),
      do: {:noreply, %{assigns | agree: not assigns.agree}}

    def handle_event("discard", _event, assigns), do: {:noreply, %{assigns | name: ""}}
  end

  defmodule FormApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "Form" do
           root(FormView,
             name: "",
             agree: false,
             draft: :persistent_term.get({FormDisplay, :draft}),
             twin: :persistent_term.get({FormDisplay, :twin})
           )
         end
       ]}
    end
  end

  setup context do
    :persistent_term.put({FormDisplay, :capture}, Map.get(context, :capture, true))
    :persistent_term.put({FormDisplay, :twin}, Map.get(context, :twin, false))
    :persistent_term.put({FormDisplay, :png}, @png)
    :persistent_term.erase({FormDisplay, :selected})
    # As an app generates it: random hex after a prefix.
    :persistent_term.put({FormDisplay, :draft}, "draft-426aec762192fb0d1f0f8e089eedc504")

    # Expanded as the trace reports it (`c:/Users/...` rather than `C:\Users\...` on Windows).
    dir =
      Path.join(System.tmp_dir!(), "gpui-trace-test-#{System.unique_integer([:positive])}")
      |> Path.expand()

    on_exit(fn -> File.rm_rf(dir) end)

    if context[:endpoint] do
      file = Path.join(dir, "endpoint.json")
      System.put_env("GPUI_INSPECT_FILE", file)
      Application.put_env(:gpui, :inspect, true)

      on_exit(fn ->
        Application.delete_env(:gpui, :inspect)
        System.delete_env("GPUI_INSPECT_FILE")
      end)
    end

    runtime = start_runtime!(FormApp, display: FormDisplay)
    :persistent_term.put({FormDisplay, :runtime}, runtime)
    %{runtime: runtime, dir: dir}
  end

  defp lines(dir) do
    dir
    |> Path.join("trace.jsonl")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  describe "a trace" do
    test "records each step as it finishes, with screenshots and the outline around actions",
         %{runtime: runtime, dir: dir} do
      {:ok, trace} = Trace.start(runtime, path: dir, name: "profile")

      assert %{value: "Ada"} =
               Trace.run(trace, "fill", %{"target" => %{"role" => "textbox"}, "text" => "Ada"})

      assert %{pass: true} = Trace.run(trace, "expect", %{"target" => "name", "value" => "Ada"})
      assert [_, _] = Trace.run(trace, "find", %{"query" => "agree"})

      assert_raise ArgumentError, ~r/observed "Ada"/, fn ->
        Trace.run(trace, "expect", %{"target" => "name", "value" => "Bo", "timeout" => 50})
      end

      Trace.run(trace, "eval", %{"code" => ~s[require Logger; Logger.warning("careful")]})

      # Written as each step finished: a crash now would keep them all.
      assert [%{"type" => "trace", "name" => "profile", "screenshots" => true} | steps] =
               lines(dir)

      assert Enum.map(steps, & &1["cmd"]) == ~w(fill expect find expect eval)
      refute File.exists?(Path.join(dir, "index.html"))

      [fill, expect, find, failed, eval] = steps

      assert %{
               "index" => 1,
               "ok" => true,
               "args" => %{"target" => %{"role" => "textbox"}, "text" => "Ada"},
               "verdict" => "changed state",
               "screenshots" => %{
                 "before" => "shots/0001-before.png",
                 "after" => "shots/0001-after.png"
               }
             } = fill

      assert is_integer(fill["duration_ms"])
      assert fill["aria_snapshot"] =~ ~s(- textbox "Name" #name: Ada)
      assert File.read!(Path.join(dir, "shots/0001-after.png")) == @png
      assert %{"verdict" => "pass", "screenshots" => %{"after" => _}} = expect

      # Looking takes no pictures.
      refute Map.has_key?(find, "screenshots")
      refute Map.has_key?(find, "aria_snapshot")

      assert %{"ok" => false, "error" => error} = failed
      assert error =~ ~s(observed "Ada")
      assert [%{"level" => "warning", "message" => "careful"}] = eval["logs"]

      assert %{dir: ^dir, steps: 5, failed: 1, screenshots: 6} = summary = Trace.stop(trace)

      assert summary.files == [
               "trace.jsonl",
               "index.html",
               "flow.json",
               "shots/",
               "coverage.json"
             ]

      assert %{"type" => "end", "reason" => "stopped", "steps" => 5} = List.last(lines(dir))

      # The trace's coverage: the checkbox's and the discard button's handlers were never
      # reached, each with where FormView binds it (the discard twin's too).
      assert %{"views" => [view]} = summary.coverage |> File.read!() |> JSON.decode!()
      assert view["module"] == inspect(FormView)
      here = Path.relative_to_cwd(__ENV__.file)

      assert [
               %{"event" => "discard", "locations" => [_discard, _twin]},
               %{"event" => "toggle", "bindings" => ["click"], "file" => ^here, "line" => line}
             ] = view["never_handled"]

      assert __ENV__.file |> File.read!() |> String.split("\n") |> Enum.at(line - 1) =~
               ~s(phx-click="toggle")

      assert [%{"target" => "#agree", "label" => "Agree"}, discard] = view["never_acted"]
      assert %{"label" => "Discard draft"} = discard

      html = File.read!(summary.index)
      assert html =~ ~s(<img src="shots/0001-before.png")
      assert html =~ ~s(<span class="cmd">fill</span>)
      assert html =~ "1 failed"
      assert html =~ "observed &quot;Ada&quot;"
      assert html =~ "careful"
      refute html =~ ~r/<(script|link)\b/

      # Its coverage first: what was handled, the handler never reached and where it is
      # bound, the element never acted on.
      assert html =~ ~s(<span class="cmd">Coverage</span>)
      assert html =~ "1 of 3 bound events handled · 1 of 3 elements acted on"

      assert html =~
               ~s(<tr class="bad"><td>toggle</td><td>click</td><td>#{here}:#{line}</td></tr>)

      assert html =~ "<li>div #agree &quot;Agree&quot; (click: toggle)</li>"
      assert html =~ ~s(<a href="coverage.json">coverage.json</a>)

      [coverage_at, steps_at] =
        for part <- [~s(class="coverage"), ~s(id="step-)],
            do: html |> :binary.match(part) |> elem(0)

      assert coverage_at < steps_at

      # Only what changed or checked the app and succeeded is replayed.
      assert %{"name" => "profile", "steps" => flow_steps} =
               summary.flow |> File.read!() |> JSON.decode!()

      assert flow_steps == [
               %{
                 "cmd" => "fill",
                 "args" => %{"target" => %{"role" => "textbox"}, "text" => "Ada"}
               },
               %{"cmd" => "expect", "args" => %{"target" => "name", "value" => "Ada"}}
             ]

      # The eval it left out is named, so whoever saves the flow can add it back.
      assert summary.notes == [
               "1 eval step (step 5) left out of flow.json: add it back if it puts test " <>
                 "data in place, or trace_start with keep_eval: true"
             ]
    end

    test "with keep_eval the evals that succeeded stay in the flow, in order",
         %{runtime: runtime, dir: dir} do
      {:ok, trace} = Trace.start(runtime, path: dir, keep_eval: true)
      Trace.run(trace, "eval", %{"code" => "GPUI.Test.change(runtime, \"named\", \"Seed\")"})
      Trace.run(trace, "expect", %{"target" => "name", "value" => "Seed"})
      # One that failed put nothing in place: it stays out.
      assert_raise RuntimeError, fn -> Trace.run(trace, "eval", %{"code" => ~s[raise "no"]}) end
      assert %{notes: []} = summary = Trace.stop(trace)

      assert {:ok, %{steps: [%{cmd: "eval"}, %{cmd: "expect"}]} = flow} = Flow.load(summary.flow)

      # Replayed on an app that never had the data, the eval puts it in place again.
      GPUI.Test.change(runtime, "named", "")
      assert %{passed: true, executed: 2} = Flow.run(runtime, flow)
    end

    test "a target by a generated-looking id stays as sent, with a note suggesting its role " <>
           "and name",
         %{runtime: runtime, dir: dir} do
      draft = "draft-426aec762192fb0d1f0f8e089eedc504"
      {:ok, trace} = Trace.start(runtime, path: dir)
      Trace.run(trace, "click", %{"target" => "#" <> draft})
      summary = Trace.stop(trace)

      by_role = %{"role" => "button", "name" => "Discard draft", "exact" => true}
      assert {:ok, %{steps: [%{args: %{"target" => "#" <> ^draft}}]}} = Flow.load(summary.flow)

      assert summary.notes == [
               ~s(step 1 \(click\): target "##{draft}" looks generated; if it changes ) <>
                 "between runs, replace the target with #{JSON.encode!(by_role)} (or " <>
                 "trace_start with stable_targets: true)"
             ]
    end

    test "with stable_targets a generated-looking id is written by its role and name, so the " <>
           "flow replays on the next run, whose id differs",
         %{runtime: runtime, dir: dir} do
      draft = "draft-426aec762192fb0d1f0f8e089eedc504"
      {:ok, trace} = Trace.start(runtime, path: dir, stable_targets: true)
      Trace.run(trace, "fill", %{"target" => "name", "text" => "Ada"})
      Trace.run(trace, "click", %{"target" => "#" <> draft})
      Trace.run(trace, "expect", %{"target" => %{"test_id" => draft}, "visible" => true})
      summary = Trace.stop(trace)

      by_role = %{"role" => "button", "name" => "Discard draft", "exact" => true}
      assert {:ok, flow} = Flow.load(summary.flow)
      assert Enum.map(flow.steps, & &1.args["target"]) == ["name", by_role, by_role]

      assert summary.notes == [
               ~s(step 2 \(click\): target "##{draft}" looks generated; flow.json names it ) <>
                 JSON.encode!(by_role) <> " instead",
               ~s(step 3 \(expect\): target {"test_id":"#{draft}"} looks generated; ) <>
                 "flow.json names it #{JSON.encode!(by_role)} instead"
             ]

      # The next run's app generates another id.
      :persistent_term.put({FormDisplay, :draft}, "draft-9f3c51d0e2a84b7c")
      next = start_runtime!(FormApp, display: FormDisplay)
      :persistent_term.put({FormDisplay, :runtime}, next)
      Inspector.fill(next, "name", "Ada")

      assert %{passed: true, executed: 3} = Flow.run(next, flow)
      assert Inspector.assigns(next).name == ""

      # The id as recorded names nothing there; the error points at the button it became.
      literal =
        flow!([%{"cmd" => "click", "args" => %{"target" => "#" <> draft, "timeout" => 50}}])

      assert %{passed: false, failed: %{error: error}} = Flow.run(next, literal)
      assert error =~ ~s(close: button "Discard draft" #draft-9f3c51d0e2a84b7c)
    end

    # Two buttons share the name: the click becomes the first of them, but a count of the
    # id's matches would count both, so the count keeps the id.
    @tag twin: true
    test "with stable_targets a count assertion keeps an id no other target matches alike",
         %{runtime: runtime, dir: dir} do
      draft = "draft-426aec762192fb0d1f0f8e089eedc504"
      {:ok, trace} = Trace.start(runtime, path: dir, stable_targets: true)
      Trace.run(trace, "expect", %{"target" => %{"test_id" => draft}, "count" => 1})
      Trace.run(trace, "click", %{"target" => "#" <> draft})
      summary = Trace.stop(trace)

      first = %{"role" => "button", "name" => "Discard draft", "exact" => true, "nth" => 0}
      assert {:ok, flow} = Flow.load(summary.flow)
      assert Enum.map(flow.steps, & &1.args["target"]) == [%{"test_id" => draft}, first]
      assert %{passed: true, executed: 2} = Flow.run(runtime, flow)

      assert [count_note, _click_note] = summary.notes
      assert count_note =~ "nothing else names that element alone"
    end

    @tag capture: false
    test "a build without window capture records that, and still outlines the window",
         %{runtime: runtime, dir: dir} do
      {:ok, trace} = Trace.start(runtime, path: dir)
      Trace.run(trace, "check", %{"target" => "agree"})
      Trace.run(trace, "uncheck", %{"target" => "agree"})
      assert %{steps: 2, screenshots: 0} = Trace.stop(trace)

      [_header, check, uncheck, _end] = lines(dir)
      assert check["screenshots"] =~ "unavailable: screenshots need a development build"
      assert uncheck["screenshots"] =~ "unavailable"
      assert check["aria_snapshot"] =~ ~s(- checkbox "Agree" #agree [checked])
    end

    test "stops and writes its report when the process that started it exits",
         %{runtime: runtime, dir: dir} do
      owner =
        spawn(fn ->
          {:ok, trace} = Trace.start(runtime, path: dir)
          Trace.run(trace, "check", %{"target" => "agree"})
        end)

      ref = Process.monitor(owner)
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
      index = Path.join(dir, "index.html")
      wait_until(fn -> File.exists?(Path.join(dir, "flow.json")) end)
      assert File.read!(index) =~ "its owner stopped"

      assert {:ok, %{steps: [%{"cmd" => "check"}], ended: %{"reason" => "its owner stopped"}}} =
               Trace.read(dir)
    end

    test "a report can be rebuilt from trace.jsonl cut short", %{runtime: runtime, dir: dir} do
      {:ok, trace} = Trace.start(runtime, path: dir)
      Trace.run(trace, "check", %{"target" => "agree"})
      Trace.stop(trace)

      # As if the app died mid-write: a torn last line and no end.
      body = dir |> lines() |> Enum.reject(&(&1["type"] == "end")) |> Enum.map(&JSON.encode!/1)
      File.write!(Path.join(dir, "trace.jsonl"), Enum.join(body, "\n") <> "\n{\"type\": \"st")
      File.rm!(Path.join(dir, "index.html"))

      assert {:ok, %{index: index, flow: flow}} = Trace.write_report(dir)
      assert File.read!(index) =~ "still recording, or cut short"
      assert %{"steps" => [%{"cmd" => "check"}]} = flow |> File.read!() |> JSON.decode!()
    end

    test "the viewer shows a coverage.json from before binding locations", %{dir: dir} do
      File.mkdir_p!(dir)

      File.write!(Path.join(dir, "trace.jsonl"), [
        ~s({"type":"trace","started_at":"2026-12-17T10:00:00Z"}\n),
        ~s({"type":"step","index":1,"cmd":"click","args":{},"ok":true,"time":"2026-12-17T10:00:01Z"}\n)
      ])

      # never_handled as event names; events without locations or rendered.
      File.write!(
        Path.join(dir, "coverage.json"),
        JSON.encode!(%{
          "summary_line" => "Coverage: 1/1 views rendered; never handled: delete, find",
          "views" => [
            %{
              "module" => "Demo.Editor",
              "events" => [
                %{"event" => "delete", "bindings" => ["click"], "handled" => 0},
                %{"event" => "save", "bindings" => ["click"], "handled" => 2}
              ],
              "never_handled" => ["delete", "find"],
              "elements" => [],
              "never_acted" => []
            }
          ]
        })
      )

      assert {:ok, %{index: index}} = Trace.write_report(dir)
      html = File.read!(index)
      assert html =~ "1 of 2 bound events handled"

      assert html =~
               ~s|<tr class="bad"><td>delete</td><td>click</td><td>not recorded (a report from before locations)</td></tr>|

      assert html =~
               ~s|<tr class="bad"><td>find</td><td></td><td>not recorded (a report from before locations)</td></tr>|
    end

    test "the video frames of a trace whose app crashed become its video, kept from then on",
         %{dir: dir} do
      # What a crashed app left: steps, no end line, and its recorder's frames.
      File.mkdir_p!(Path.join(dir, "video"))

      File.write!(Path.join(dir, "trace.jsonl"), [
        ~s({"type":"trace","os_pid":"1","started_at":"2026-12-17T10:00:00Z"}\n),
        ~s({"type":"step","index":1,"cmd":"click","args":{},"ok":true,"time":"2026-12-17T10:00:01Z"}\n)
      ])

      frames =
        for {seed, at} <- [{1, 0}, {2, 300}] do
          file = "00000#{seed}.png"
          png = GPUI.Inspector.PNG.encode(:binary.copy(<<seed, 0, 0, 255>>, 4), 2, 2)
          File.write!(Path.join([dir, "video", file]), png)
          JSON.encode!(%{file: file, at_ms: at, width: 2, height: 2})
        end

      File.write!(Path.join([dir, "video", "frames.jsonl"]), [
        ~s({"fps":10}\n) | Enum.map(frames, &[&1, "\n"])
      ])

      for _again <- 1..2 do
        assert {:ok, %{index: index}} = Trace.write_report(dir)
        assert File.read!(index) =~ ~s(<img class="video" src="video.png")
      end

      assert {:ok, %{ended: %{"video" => %{"file" => "video.png", "frames" => 2}}}} =
               Trace.read(dir)

      assert dir |> lines() |> Enum.count(&(&1["type"] == "end")) == 1
      refute File.exists?(Path.join(dir, "video"))

      assert {:ok, %{frames: [%{delay_ms: 300}, %{delay_ms: 100}]}} =
               GPUI.Inspector.PNG.decode_animation(File.read!(Path.join(dir, "video.png")))
    end

    test "a stop waits for a step another process is still running, and records it",
         %{runtime: runtime, dir: dir} do
      Process.register(self(), :trace_test_owner)
      {:ok, trace} = Trace.start(runtime, path: dir)
      code = "send(:trace_test_owner, :running); Process.sleep(300); :slept"
      task = Task.async(fn -> Trace.run(trace, "eval", %{"code" => code}) end)
      assert_receive :running, 5_000

      assert %{steps: 1} = Trace.stop(trace)
      assert %{result: ":slept"} = Task.await(task)

      assert {:ok, %{steps: [%{"cmd" => "eval", "ok" => true}], ended: %{"reason" => "stopped"}}} =
               Trace.read(dir)
    end

    test "a stop doesn't wait for a step whose caller died", %{runtime: runtime, dir: dir} do
      Process.register(self(), :trace_test_owner)
      {:ok, trace} = Trace.start(runtime, path: dir)
      code = "send(:trace_test_owner, :running); Process.sleep(60_000)"
      caller = spawn(fn -> Trace.run(trace, "eval", %{"code" => code}) end)
      assert_receive :running, 5_000
      Process.exit(caller, :kill)

      {micros, summary} = :timer.tc(fn -> Trace.stop(trace) end)
      assert %{steps: 0} = summary
      assert micros < 5_000_000
    end

    test "the viewer escapes whatever a step line holds and links only its own screenshots",
         %{dir: dir} do
      File.mkdir_p!(dir)
      xss = ~s[<img src=x onerror="alert(1)">]

      File.write!(Path.join(dir, "trace.jsonl"), [
        JSON.encode!(%{type: "trace", app: ~s(<span onmouseover="x">), os: xss}),
        "\n",
        JSON.encode!(%{
          type: "step",
          index: xss,
          cmd: "<script>alert(1)</script>",
          args: %{"window" => xss},
          window: xss,
          ok: false,
          error: %{"nested" => xss},
          duration_ms: xss,
          time: xss,
          screenshots: %{before: "javascript:alert(1)", after: "shots/0001-after.png"},
          logs: [%{level: ~s("><script>), message: xss}, "not a log"]
        }),
        "\n",
        JSON.encode!(%{type: "end", reason: xss}),
        "\n"
      ])

      assert {:ok, html} = Trace.render_html(dir)
      html = IO.iodata_to_binary(html)
      refute html =~ "<img src=x"
      refute html =~ "<script"
      refute html =~ "<span onmouseover"
      refute html =~ "javascript:"
      assert html =~ ~s(<img src="shots/0001-after.png")
      assert html =~ "window &lt;img src=x"
    end
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && wait_until(fun, attempts - 1)
    end
  end

  describe "a flow" do
    defp flow!(steps), do: elem(Flow.parse(%{"name" => "test", "steps" => steps}, "x"), 1)

    test "replays its steps and stops at the first that fails", %{runtime: runtime} do
      flow =
        flow!([
          %{"cmd" => "fill", "args" => %{"target" => "name", "text" => "Grace"}},
          %{
            "cmd" => "expect",
            "args" => %{"target" => "name", "value" => "Ada", "timeout" => 50}
          },
          %{"cmd" => "check", "args" => %{"target" => "agree"}}
        ])

      report = Flow.run(runtime, flow)

      assert %{passed: false, steps: 3, executed: 2, failed: failed} = report
      assert %{index: 2, cmd: "expect", error: error} = failed
      assert error =~ ~s(observed "Grace")
      # The step after the failure never ran.
      assert GPUI.Inspector.assigns(runtime).agree == false
      assert report.health.checked
    end

    test "passes when every step does and the app stays healthy", %{runtime: runtime} do
      flow =
        flow!([
          %{"cmd" => "check", "args" => %{"target" => "agree"}},
          %{"cmd" => "expect", "args" => %{"target" => "agree", "checked" => true}}
        ])

      assert %{passed: true, executed: 2, failed: nil, health: %{checked: true, findings: []}} =
               Flow.run(runtime, flow)
    end

    test "errors logged while it runs fail it; warnings are reported", %{runtime: runtime} do
      erroring =
        flow!([
          %{"cmd" => "eval", "args" => %{"code" => ~s[require Logger; Logger.error("db gone")]}}
        ])

      assert %{passed: false, failed: nil, health: %{findings: [finding]}} =
               Flow.run(runtime, erroring)

      assert %{level: "failure", message: "1 error logged during the flow, first: db gone"} =
               finding

      warning =
        flow!([
          %{"cmd" => "eval", "args" => %{"code" => ~s[require Logger; Logger.warning("slow")]}}
        ])

      assert %{passed: true, health: %{findings: [%{level: "warning"}]}} =
               Flow.run(runtime, warning)

      assert %{passed: true, health: %{checked: false, findings: []}} =
               Flow.run(runtime, erroring, health: false)
    end

    test "a step still running at the step timeout is stopped, fails the flow at it and is traced",
         %{runtime: runtime, dir: dir} do
      Process.register(self(), :trace_test_owner)

      # Trapping exits doesn't keep it alive.
      code =
        "Process.flag(:trap_exit, true); send(:trace_test_owner, {:evaluating, self()}); " <>
          "Process.sleep(:infinity)"

      stuck =
        flow!([
          %{"cmd" => "check", "args" => %{"target" => "agree"}},
          %{"cmd" => "eval", "args" => %{"code" => code}},
          %{"cmd" => "check", "args" => %{"target" => "agree"}}
        ])

      assert %{passed: false, executed: 2, failed: failed} =
               Flow.run(runtime, stuck, step_timeout: 300, trace: dir)

      assert %{index: 2, cmd: "eval", error: error} = failed
      assert error == "the step didn't finish within 300 ms (step timeout); it was stopped"
      assert_receive {:evaluating, evaluating}
      ref = Process.monitor(evaluating)
      assert_receive {:DOWN, ^ref, :process, ^evaluating, _killed}

      assert {:ok, %{steps: [%{"cmd" => "check", "ok" => true}, timed_out]}} = Trace.read(dir)
      assert %{"cmd" => "eval", "ok" => false, "error" => ^error} = timed_out

      # A step's own longer timeout is its time, plus a margin.
      own = %{"code" => "Process.sleep(500); :done", "timeout" => 2_000}

      assert %{passed: true, executed: 1} =
               Flow.run(runtime, flow!([%{"cmd" => "eval", "args" => own}]), step_timeout: 100)
    end

    test "a runtime that dies during the flow fails it", %{runtime: runtime} do
      kill =
        flow!([
          %{
            "cmd" => "eval",
            "args" => %{"code" => "Process.exit(:sys.get_state(runtime).display, :kill)"}
          }
        ])

      assert %{passed: false, health: %{findings: findings}} = Flow.run(runtime, kill)

      assert [%{level: "failure", message: "the runtime died or stopped answering" <> _}] =
               findings
    end

    test "traced, a runtime that dies keeps the failure report and the trace's summary",
         %{runtime: runtime, dir: dir} do
      kill =
        flow!([
          %{"cmd" => "settle", "args" => %{}},
          %{"cmd" => "eval", "args" => %{"code" => "Process.exit(runtime, :kill)"}},
          %{"cmd" => "settle", "args" => %{}}
        ])

      report = Flow.run(runtime, kill, trace: dir)

      assert %{passed: false, trace: %{dir: ^dir, steps: steps}, health: %{findings: findings}} =
               report

      assert steps >= 1

      assert [%{level: "failure", message: "the runtime died or stopped answering" <> _}] =
               findings

      assert {:ok, %{ended: %{"reason" => "the runtime stopped"}}} = Trace.read(dir)
    end

    test "file dialog answers are kept in a recorded flow, a clear included" do
      steps =
        for {args, index} <-
              Enum.with_index(
                [%{"paths" => ["/a"]}, %{"clear" => true}, %{"cancel" => true}, %{}],
                1
              ),
            do: %{"ok" => true, "index" => index, "cmd" => "file_chooser", "args" => args}

      assert %{"steps" => kept} = Flow.from_steps(steps, "dialogs")

      assert Enum.map(kept, & &1["args"]) == [
               %{"paths" => ["/a"]},
               %{"clear" => true},
               %{"cancel" => true}
             ]
    end

    test "is traced into a directory when asked", %{runtime: runtime, dir: dir} do
      flow = flow!([%{"cmd" => "check", "args" => %{"target" => "agree"}}])

      assert %{passed: true, trace: %{dir: ^dir, steps: 1}} = Flow.run(runtime, flow, trace: dir)
      assert File.exists?(Path.join(dir, "shots/0001-after.png"))
    end

    test "files are checked: known commands, objects for args, no endpoint commands", %{dir: dir} do
      assert {:error, "x: the flow has no steps"} = Flow.parse(%{"steps" => []}, "x")

      assert {:error, "x: step 1: unknown command \"explode\""} =
               Flow.parse([%{"cmd" => "explode"}], "x")

      assert {:error, "x: step 2: run_flow can't run inside a flow"} =
               Flow.parse([%{"cmd" => "settle"}, %{"cmd" => "run_flow"}], "x")

      assert {:error, "x: step 1: args must be an object"} =
               Flow.parse([%{"cmd" => "click", "args" => ["save"]}], "x")

      path = Path.join(dir, "saved.json")
      Flow.write!(path, %{"name" => "saved", "steps" => [%{"cmd" => "settle", "args" => %{}}]})
      assert {:ok, %{name: "saved", steps: [%{cmd: "settle", args: %{}}]}} = Flow.load(path)
      assert {:error, "can't read flow" <> _} = Flow.load(Path.join(dir, "missing.json"))
    end
  end

  describe "over the endpoint" do
    @describetag :endpoint

    setup %{dir: dir} do
      {:ok, endpoint} = Client.endpoint(file: Path.join(dir, "endpoint.json"))
      %{endpoint: endpoint}
    end

    test "trace_start records every command until trace_stop, except those opting out",
         %{endpoint: endpoint, dir: dir} do
      trace_dir = Path.join(dir, "trace")

      assert {:ok, %{"dir" => ^trace_dir}} =
               Client.request(endpoint, "trace_start", %{"path" => trace_dir})

      assert {:error, "a trace is already recording" <> _} =
               Client.request(endpoint, "trace_start", %{})

      {:ok, _} = Client.request(endpoint, "fill", %{"target" => "name", "text" => "Lin"})
      {:ok, _} = Client.request(endpoint, "windows", %{}, 5_000, trace: false)
      {:error, _} = Client.request(endpoint, "click", %{"target" => "nowhere", "timeout" => 50})
      {:ok, _} = Client.request(endpoint, "aria_snapshot", %{})

      assert {:ok, %{"steps" => 3, "failed" => 1, "flow" => flow, "index" => index}} =
               Client.request(endpoint, "trace_stop", %{})

      assert {:ok, %{steps: steps}} = Trace.read(trace_dir)
      assert Enum.map(steps, & &1["cmd"]) == ~w(fill click aria_snapshot)
      assert File.read!(index) =~ "Lin"

      assert %{"steps" => [%{"cmd" => "fill", "args" => %{"target" => "name", "text" => "Lin"}}]} =
               flow |> File.read!() |> JSON.decode!()

      assert {:error, "no trace is recording" <> _} = Client.request(endpoint, "trace_stop", %{})

      # The flow it wrote replays over the wire.
      assert {:ok, %{"passed" => true, "executed" => 1}} =
               Client.request(endpoint, "run_flow", %{"path" => flow})
    end

    test "trace_stop records a command another connection is still running",
         %{endpoint: endpoint, dir: dir} do
      Process.register(self(), :trace_test_owner)
      trace_dir = Path.join(dir, "trace")
      {:ok, _} = Client.request(endpoint, "trace_start", %{"path" => trace_dir})
      code = "send(:trace_test_owner, :running); Process.sleep(300); :slept"
      slow = Task.async(fn -> Client.request(endpoint, "eval", %{"code" => code}) end)
      assert_receive :running, 5_000

      assert {:ok, %{"steps" => 1}} = Client.request(endpoint, "trace_stop", %{})
      assert {:ok, %{"result" => ":slept"}} = Task.await(slow)
      assert {:ok, %{steps: [%{"cmd" => "eval", "ok" => true}]}} = Trace.read(trace_dir)
    end

    test "trace_stop's notes count the evals flow.json left out; keep_eval keeps them",
         %{endpoint: endpoint, dir: dir} do
      left_out =
        "1 eval step (step 1) left out of flow.json: add it back if it puts test data in " <>
          "place, or trace_start with keep_eval: true"

      for {keep, notes, cmds} <- [{false, [left_out], ~w(fill)}, {true, [], ~w(eval fill)}] do
        trace_dir = Path.join(dir, "trace-#{keep}")
        args = %{"path" => trace_dir, "keep_eval" => keep}
        {:ok, _} = Client.request(endpoint, "trace_start", args)
        {:ok, _} = Client.request(endpoint, "eval", %{"code" => "1 + 1"})
        {:ok, _} = Client.request(endpoint, "fill", %{"target" => "name", "text" => "Lin"})

        assert {:ok, %{"notes" => ^notes, "flow" => flow}} =
                 Client.request(endpoint, "trace_stop", %{})

        assert {:ok, %{steps: steps}} = Flow.load(flow)
        assert Enum.map(steps, & &1.cmd) == cmds
      end
    end

    test "run_flow takes inline steps and reports the failing one", %{endpoint: endpoint} do
      steps = [
        %{"cmd" => "check", "args" => %{"target" => "agree"}},
        %{
          "cmd" => "expect",
          "args" => %{"target" => "agree", "checked" => false, "timeout" => 50}
        }
      ]

      assert {:ok, %{"passed" => false, "failed" => %{"index" => 2, "cmd" => "expect"}}} =
               Client.request(endpoint, "run_flow", %{"steps" => steps, "name" => "inline"})

      assert {:error, "run_flow needs path or steps"} = Client.request(endpoint, "run_flow", %{})
    end

    test "eval stops code still running at its timeout and fails saying so",
         %{endpoint: endpoint} do
      Process.register(self(), :trace_test_owner)

      code =
        "Process.flag(:trap_exit, true); send(:trace_test_owner, {:evaluating, self()}); " <>
          "Process.sleep(:infinity)"

      args = %{"code" => code, "timeout" => 300}

      assert {:error, "eval didn't return within 300 ms; it was stopped"} =
               Client.request(endpoint, "eval", args, 10_000, trace: false)

      assert_receive {:evaluating, evaluating}
      ref = Process.monitor(evaluating)
      assert_receive {:DOWN, ^ref, :process, ^evaluating, _killed}

      # Within its time it answers as before; what it raises is the error.
      assert {:ok, %{"result" => "3"}} =
               Client.request(endpoint, "eval", %{"code" => "1 + 2", "timeout" => 5_000})

      assert {:error, "boom"} =
               Client.request(endpoint, "eval", %{"code" => ~s[raise "boom"], "timeout" => 5_000})
    end

    test "run_flow stops a step still running at step_timeout and fails at it",
         %{endpoint: endpoint} do
      steps = [%{"cmd" => "eval", "args" => %{"code" => "Process.sleep(:infinity)"}}]
      args = %{"steps" => steps, "name" => "stuck", "step_timeout" => 300}

      assert {:ok, %{"passed" => false, "failed" => %{"index" => 1, "error" => error}}} =
               Client.request(endpoint, "run_flow", args, 10_000, trace: false)

      assert error =~ "didn't finish within 300 ms"
    end
  end

  describe "masked inputs in traces and flows" do
    defmodule SecretDisplay do
      @behaviour GPUI.Display

      @impl GPUI.Display
      defdelegate start_link(opts), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate sync(display, snapshot), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate drain_events(display), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate inject_event(display, event), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate presentation_capabilities(display), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
      @impl GPUI.Display
      defdelegate frame_token(display, window_id), to: GPUI.Test.Display

      @impl GPUI.Display
      def inspect_layout(_display, window_id) do
        {:ok,
         %{
           window_id: window_id,
           frame: System.unique_integer([:positive, :monotonic]),
           newly_enabled: false,
           width: 400.0,
           height: 200.0,
           elements: [
             %{
               id: nil,
               index: 1,
               tag: "div",
               x: 0.0,
               y: 0.0,
               width: 400.0,
               height: 200.0,
               order: 0,
               features: []
             },
             %{
               id: "password",
               index: 2,
               tag: "ui_input",
               x: 10.0,
               y: 10.0,
               width: 200.0,
               height: 30.0,
               order: 1,
               features: ["focus"],
               focused: true
             }
           ]
         }}
      end

      @impl GPUI.Display
      def inject_input(_display, _window_id, input) do
        runtime = :persistent_term.get({__MODULE__, :runtime})

        case input do
          %{kind: "key", key: "secondary-a"} ->
            :persistent_term.put({__MODULE__, :selected}, true)

          %{kind: "text", key: char} ->
            selected = :persistent_term.get({__MODULE__, :selected}, false)
            :persistent_term.put({__MODULE__, :selected}, false)
            current = if selected, do: "", else: Inspector.assigns(runtime).password

            GPUI.Runtime.dispatch_event(runtime, %{
              type: :change,
              window_id: 1,
              event: "pw_changed",
              value: current <> char,
              masked: true
            })

          _other ->
            :ok
        end

        :ok
      end
    end

    defmodule SecretView do
      use GPUI.View

      @impl GPUI.View
      def render(assigns) do
        %GPUI.Element{
          type: :div,
          attrs: [],
          children: [
            %GPUI.Element{
              type: :ui_input,
              attrs: [
                id: "password",
                label: "Password",
                value: assigns.password,
                masked: true,
                "phx-change": "pw_changed"
              ]
            }
          ]
        }
      end

      @impl GPUI.View
      def handle_event("pw_changed", %{value: value}, assigns),
        do: {:noreply, %{assigns | password: value}}
    end

    defmodule SecretApp do
      use GPUI.Application

      @impl GPUI.Application
      def mount(_args), do: {:ok, [window("Login", do: root(SecretView, password: ""))]}
    end

    setup %{dir: dir} do
      :persistent_term.put({SecretDisplay, :selected}, false)
      runtime = start_runtime!(SecretApp, display: SecretDisplay)
      :persistent_term.put({SecretDisplay, :runtime}, runtime)
      %{secret_runtime: runtime, secret_dir: Path.join(dir, "secret")}
    end

    test "Trace.run redacts masked fill/type/expect in trace.jsonl, index.html and flow.json",
         %{secret_runtime: runtime, secret_dir: dir} do
      {:ok, trace} = Trace.start(runtime, path: dir, screenshots: false)

      Trace.run(trace, "fill", %{"target" => "password", "text" => "hunter2"})
      Trace.run(trace, "type", %{"text" => "!"})

      assert_raise ArgumentError, fn ->
        Trace.run(trace, "expect", %{
          "target" => "password",
          "value" => "hunter2!",
          "timeout" => 50
        })
      end

      %{flow: flow_path, index: index_path} = Trace.stop(trace)

      assert Inspector.assigns(runtime).password == "hunter2!"

      for file <- [Path.join(dir, "trace.jsonl"), index_path, flow_path] do
        content = File.read!(file)
        refute content =~ "hunter2", "#{file} leaked the masked value"
      end

      # Generated flow.json contains a secret placeholder step, never raw text.
      assert {:ok, %{steps: steps}} = Flow.load(flow_path)

      assert Enum.any?(steps, fn
               %{cmd: "fill", args: %{"target" => "password", "secret" => "password"}} -> true
               _ -> false
             end)
    end

    test "replaying a secret placeholder raises without secrets and succeeds with secrets without leaking",
         %{secret_runtime: runtime, secret_dir: dir} do
      {:ok, flow} =
        Flow.parse(
          [
            %{"cmd" => "fill", "args" => %{"target" => "password", "secret" => "password"}},
            %{"cmd" => "expect", "args" => %{"target" => "password", "visible" => true}}
          ],
          "login"
        )

      # Replaying without supplying secrets must raise a clear error naming the field.
      assert_raise ArgumentError, ~r/password/, fn ->
        Flow.run(runtime, flow, health: false)
      end

      # Replaying with secrets delivers the real value to the app and keeps it out of traces.
      replay_dir = Path.join(dir, "replay")

      assert %{passed: true, executed: 2} =
               Flow.run(runtime, flow,
                 health: false,
                 trace: replay_dir,
                 screenshots: false,
                 secrets: %{"password" => "s3cr3t-pass"}
               )

      assert Inspector.assigns(runtime).password == "s3cr3t-pass"

      for file <- [
            Path.join(replay_dir, "trace.jsonl"),
            Path.join(replay_dir, "index.html"),
            Path.join(replay_dir, "flow.json")
          ] do
        refute File.read!(file) =~ "s3cr3t-pass"
      end

      # If a secret placeholder step fails, report.failed.args keeps the placeholder, not the secret.
      {:ok, failing_flow} =
        Flow.parse(
          [
            %{
              "cmd" => "fill",
              "args" => %{"target" => "missing-pw", "secret" => "password", "timeout" => 50}
            }
          ],
          "bad-login"
        )

      report =
        Flow.run(runtime, failing_flow, health: false, secrets: %{"password" => "s3cr3t-pass"})

      assert %{passed: false, failed: %{args: failed_args}} = report
      assert failed_args["secret"] == "password"
      refute Map.has_key?(failed_args, "text")
      refute inspect(report) =~ "s3cr3t-pass"
    end

    test "Trace.run redacts secrets maps in run_flow and nested args at any depth",
         %{secret_runtime: runtime, secret_dir: dir} do
      nested_dir = Path.join(dir, "run-flow-trace")
      {:ok, trace} = Trace.start(runtime, path: nested_dir, screenshots: false)

      Trace.run(trace, "run_flow", %{
        "name" => "login",
        "health" => false,
        "steps" => [
          %{"cmd" => "fill", "args" => %{"target" => "password", "secret" => "password"}}
        ],
        "secrets" => %{"password" => "ultra-secret-value"}
      })

      # Even a failing command with nested secrets in a list/map must never write the secret.
      assert %{passed: false} =
               Trace.run(trace, "run_flow", %{
                 "health" => false,
                 "steps" => [
                   %{
                     "cmd" => "fill",
                     "args" => %{"secrets" => %{"nested" => "nested-secret-value"}}
                   }
                 ]
               })

      %{flow: flow_path, index: index_path} = Trace.stop(trace)

      for file <- [Path.join(nested_dir, "trace.jsonl"), index_path, flow_path] do
        content = File.read!(file)
        refute content =~ "ultra-secret-value", "#{file} leaked top-level run_flow secret"
        refute content =~ "nested-secret-value", "#{file} leaked nested secret"
      end
    end

    test "Trace.run fails closed when target masking is unknown (unresolved target)",
         %{secret_runtime: runtime, secret_dir: dir} do
      unknown_dir = Path.join(dir, "unknown-target")
      {:ok, trace} = Trace.start(runtime, path: unknown_dir, screenshots: false)

      assert_raise ArgumentError, fn ->
        Trace.run(trace, "fill", %{
          "target" => "does-not-exist",
          "text" => "unknown-fill-secret",
          "timeout" => 50
        })
      end

      assert_raise ArgumentError, fn ->
        Trace.run(trace, "expect", %{
          "target" => "does-not-exist",
          "value" => "unknown-expect-secret",
          "timeout" => 50
        })
      end

      %{flow: flow_path, index: index_path} = Trace.stop(trace)

      for file <- [Path.join(unknown_dir, "trace.jsonl"), index_path, flow_path] do
        content = File.read!(file)
        refute content =~ "unknown-fill-secret", "#{file} leaked fill text on unknown target"
        refute content =~ "unknown-expect-secret", "#{file} leaked expect value on unknown target"
      end
    end

    test "secret CLI helpers read GPUI_SECRET_<FIELD>, accept FIELD=VALUE, and never echo secrets",
         %{secret_runtime: runtime} do
      assert Flow.secret_env_var("api-token") == "GPUI_SECRET_API_TOKEN"
      assert Flow.parse_secret_option!("password=hunter2") == {"password", "hunter2"}

      System.put_env("GPUI_SECRET_API_TOKEN", "from-env-token")
      on_exit(fn -> System.delete_env("GPUI_SECRET_API_TOKEN") end)
      assert Flow.parse_secret_option!("api-token") == {"api-token", "from-env-token"}

      System.delete_env("GPUI_SECRET_MISSING_PW")

      assert_raise ArgumentError, ~r/GPUI_SECRET_MISSING_PW/, fn ->
        Flow.parse_secret_option!("missing_pw")
      end

      bad_err =
        assert_raise ArgumentError, fn ->
          Flow.parse_secret_option!("=do-not-echo-me")
        end

      refute Exception.message(bad_err) =~ "do-not-echo-me"

      {:ok, flow} = Flow.parse([%{"cmd" => "settle", "args" => %{}}], "noop")

      norm_err =
        assert_raise ArgumentError, fn ->
          Flow.run(runtime, flow, health: false, secrets: "do-not-echo-secret-arg")
        end

      refute Exception.message(norm_err) =~ "do-not-echo-secret-arg"
    end

    test "a plain field that appears during the step is recorded in full and replays",
         %{dir: dir} do
      defmodule DelayedPlainDisplay do
        @behaviour GPUI.Display

        @impl GPUI.Display
        defdelegate start_link(opts), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate sync(display, snapshot), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate drain_events(display), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate inject_event(display, event), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate presentation_capabilities(display), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate frame_token(display, window_id), to: GPUI.Test.Display

        @impl GPUI.Display
        def inspect_layout(_display, window_id) do
          reads = :persistent_term.get({__MODULE__, :reads}, 0) + 1
          :persistent_term.put({__MODULE__, :reads}, reads)
          delay = :persistent_term.get({__MODULE__, :delay_ms}, 0)
          if delay > 0, do: Process.sleep(delay)
          runtime = :persistent_term.get({__MODULE__, :runtime})
          value = Inspector.assigns(runtime).note
          appear_at = :persistent_term.get({__MODULE__, :appear_at}, 2)

          elements =
            [
              %{
                id: nil,
                index: 1,
                tag: "div",
                x: 0.0,
                y: 0.0,
                width: 400.0,
                height: 300.0,
                order: 0,
                features: []
              }
            ] ++
              if reads >= appear_at do
                [
                  %{
                    id: "note",
                    index: 2,
                    tag: "ui_input",
                    x: 10.0,
                    y: 10.0,
                    width: 200.0,
                    height: 30.0,
                    order: 1,
                    features: ["focus"],
                    focused: true,
                    value: value
                  }
                ]
              else
                []
              end

          {:ok,
           %{
             window_id: window_id,
             frame: System.unique_integer([:positive, :monotonic]),
             newly_enabled: false,
             width: 400.0,
             height: 300.0,
             elements: elements
           }}
        end

        @impl GPUI.Display
        def inject_input(_display, _window_id, input) do
          runtime = :persistent_term.get({__MODULE__, :runtime})

          case input do
            %{kind: "key", key: "secondary-a"} ->
              :persistent_term.put({__MODULE__, :selected}, true)

            %{kind: "text", key: char} ->
              selected = :persistent_term.get({__MODULE__, :selected}, false)
              :persistent_term.put({__MODULE__, :selected}, false)
              current = if selected, do: "", else: Inspector.assigns(runtime).note

              GPUI.Runtime.dispatch_event(runtime, %{
                type: :change,
                window_id: 1,
                event: "note_changed",
                value: current <> char
              })

            _other ->
              :ok
          end

          :ok
        end
      end

      defmodule DelayedPlainView do
        use GPUI.View

        @impl GPUI.View
        def render(assigns) do
          %GPUI.Element{
            type: :div,
            attrs: [],
            children: [
              %GPUI.Element{
                type: :ui_input,
                attrs: [
                  id: "note",
                  label: "Note",
                  value: assigns.note,
                  "phx-change": "note_changed"
                ]
              }
            ]
          }
        end

        @impl GPUI.View
        def handle_event("note_changed", %{value: value}, assigns),
          do: {:noreply, %{assigns | note: value}}
      end

      defmodule DelayedPlainApp do
        use GPUI.Application

        @impl GPUI.Application
        def mount(_args), do: {:ok, [window("Delayed", do: root(DelayedPlainView, note: ""))]}
      end

      :persistent_term.put({DelayedPlainDisplay, :reads}, 0)
      :persistent_term.put({DelayedPlainDisplay, :delay_ms}, 0)
      :persistent_term.put({DelayedPlainDisplay, :appear_at}, 2)
      :persistent_term.put({DelayedPlainDisplay, :selected}, false)
      runtime = start_runtime!(DelayedPlainApp, display: DelayedPlainDisplay)
      :persistent_term.put({DelayedPlainDisplay, :runtime}, runtime)

      # Target is absent at step start (read 1) and appears during fill (read 2+).
      delayed_dir = Path.join(dir, "delayed-plain")
      {:ok, trace} = Trace.start(runtime, path: delayed_dir, screenshots: false)

      assert %{filled: "hello world"} =
               Trace.run(trace, "fill", %{"target" => "note", "text" => "hello world"})

      assert %{pass: true} =
               Trace.run(trace, "expect", %{"target" => "note", "value" => "hello world"})

      %{flow: flow_path} = Trace.stop(trace)

      assert {:ok, %{steps: [fill_step, expect_step]} = flow} = Flow.load(flow_path)
      assert fill_step.args == %{"target" => "note", "text" => "hello world"}
      assert expect_step.args == %{"target" => "note", "value" => "hello world"}

      # Replay from a fresh runtime works cleanly without secrets.
      :persistent_term.put({DelayedPlainDisplay, :reads}, 0)
      :persistent_term.put({DelayedPlainDisplay, :selected}, false)
      replay_rt = start_runtime!(DelayedPlainApp, display: DelayedPlainDisplay)
      :persistent_term.put({DelayedPlainDisplay, :runtime}, replay_rt)
      assert %{passed: true, executed: 2} = Flow.run(replay_rt, flow, health: false)
      assert Inspector.assigns(replay_rt).note == "hello world"

      # A busy window (layout read taking > 200ms) keeps a plain field's text in full.
      :persistent_term.put({DelayedPlainDisplay, :reads}, 10)
      :persistent_term.put({DelayedPlainDisplay, :delay_ms}, 260)
      :persistent_term.put({DelayedPlainDisplay, :appear_at}, 1)
      :persistent_term.put({DelayedPlainDisplay, :selected}, false)

      busy_dir = Path.join(dir, "busy-plain")
      {:ok, busy_trace} = Trace.start(replay_rt, path: busy_dir, screenshots: false)

      assert %{typed: "!"} = Trace.run(busy_trace, "type", %{"text" => "!"})

      assert %{filled: "busy-ok"} =
               Trace.run(busy_trace, "fill", %{"target" => "note", "text" => "busy-ok"})

      assert %{pass: true} =
               Trace.run(busy_trace, "expect", %{"target" => "note", "value" => "busy-ok"})

      %{flow: busy_flow_path} = Trace.stop(busy_trace)
      :persistent_term.put({DelayedPlainDisplay, :delay_ms}, 0)

      assert {:ok, %{steps: [busy_type, busy_fill, busy_expect]}} = Flow.load(busy_flow_path)
      assert busy_type.args == %{"text" => "!"}
      assert busy_fill.args == %{"target" => "note", "text" => "busy-ok"}
      assert busy_expect.args == %{"target" => "note", "value" => "busy-ok"}
    end

    test "a failed ambiguous fill writes a secret placeholder that replay refuses, never [masked] text",
         %{dir: dir} do
      defmodule AmbiguousDisplay do
        @behaviour GPUI.Display

        @impl GPUI.Display
        defdelegate start_link(opts), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate sync(display, snapshot), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate drain_events(display), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate inject_event(display, event), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate presentation_capabilities(display), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate frame_token(display, window_id), to: GPUI.Test.Display

        @impl GPUI.Display
        def inspect_layout(_display, window_id) do
          {:ok,
           %{
             window_id: window_id,
             frame: System.unique_integer([:positive, :monotonic]),
             newly_enabled: false,
             width: 400.0,
             height: 300.0,
             elements: [
               %{
                 id: "a",
                 index: 2,
                 tag: "ui_input",
                 x: 10.0,
                 y: 10.0,
                 width: 120.0,
                 height: 30.0,
                 order: 1,
                 features: ["focus"],
                 value: ""
               },
               %{
                 id: "b",
                 index: 3,
                 tag: "ui_input",
                 x: 10.0,
                 y: 50.0,
                 width: 120.0,
                 height: 30.0,
                 order: 2,
                 features: ["focus"]
               }
             ]
           }}
        end
      end

      defmodule AmbiguousView do
        use GPUI.View

        @impl GPUI.View
        def render(_assigns) do
          %GPUI.Element{
            type: :div,
            attrs: [],
            children: [
              %GPUI.Element{type: :ui_input, attrs: [id: "a", value: ""]},
              %GPUI.Element{type: :ui_input, attrs: [id: "b", value: "", masked: true]}
            ]
          }
        end
      end

      defmodule AmbiguousApp do
        use GPUI.Application

        @impl GPUI.Application
        def mount(_args), do: {:ok, [window("Amb", do: root(AmbiguousView, %{}))]}
      end

      runtime = start_runtime!(AmbiguousApp, display: AmbiguousDisplay)
      amb_dir = Path.join(dir, "ambiguous")
      {:ok, trace} = Trace.start(runtime, path: amb_dir, screenshots: false)

      assert_raise ArgumentError, ~r/matches 2/, fn ->
        Trace.run(trace, "fill", %{
          "target" => %{"role" => "textbox"},
          "text" => "ambiguous-secret",
          "timeout" => 50
        })
      end

      Trace.stop(trace)

      [%{"type" => "trace"}, step, %{"type" => "end"}] = lines(amb_dir)
      assert step["args"]["secret"] == "secret"
      refute Map.has_key?(step["args"], "text")
      refute File.read!(Path.join(amb_dir, "trace.jsonl")) =~ "ambiguous-secret"
      refute File.read!(Path.join(amb_dir, "index.html")) =~ "ambiguous-secret"

      {:ok, flow} = Flow.parse([%{"cmd" => step["cmd"], "args" => step["args"]}], "ambiguous")

      assert_raise ArgumentError, ~r/needs a secret/, fn ->
        Flow.run(runtime, flow, health: false)
      end
    end

    test "replaying a secret into an unmasked field (fill, type, compose, expect) leaks no secret",
         %{dir: dir} do
      defmodule RewritingUnmaskedDisplay do
        @behaviour GPUI.Display

        @impl GPUI.Display
        defdelegate start_link(opts), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate sync(display, snapshot), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate drain_events(display), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate inject_event(display, event), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate presentation_capabilities(display), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
        @impl GPUI.Display
        defdelegate frame_token(display, window_id), to: GPUI.Test.Display

        @impl GPUI.Display
        def inspect_layout(_display, window_id) do
          runtime = :persistent_term.get({__MODULE__, :runtime})
          value = Inspector.assigns(runtime).field

          {:ok,
           %{
             window_id: window_id,
             frame: System.unique_integer([:positive, :monotonic]),
             newly_enabled: false,
             width: 400.0,
             height: 300.0,
             elements: [
               %{
                 id: "field",
                 index: 2,
                 tag: "ui_input",
                 x: 10.0,
                 y: 10.0,
                 width: 200.0,
                 height: 30.0,
                 order: 1,
                 features: ["focus"],
                 focused: true,
                 value: value
               }
             ]
           }}
        end

        @impl GPUI.Display
        def inject_input(_display, _window_id, input) do
          runtime = :persistent_term.get({__MODULE__, :runtime})

          case input do
            %{kind: "key", key: "secondary-a"} ->
              :persistent_term.put({__MODULE__, :selected}, true)

            %{kind: "text", key: char} ->
              selected = :persistent_term.get({__MODULE__, :selected}, false)
              :persistent_term.put({__MODULE__, :selected}, false)
              current = if selected, do: "", else: Inspector.assigns(runtime).field

              GPUI.Runtime.dispatch_event(runtime, %{
                type: :change,
                window_id: 1,
                event: "field_changed",
                value: current <> char
              })

            %{kind: "compose_commit", key: text} ->
              GPUI.Runtime.dispatch_event(runtime, %{
                type: :change,
                window_id: 1,
                event: "field_changed",
                value: text
              })

            _other ->
              :ok
          end

          :ok
        end
      end

      defmodule RewritingUnmaskedView do
        use GPUI.View

        @impl GPUI.View
        def render(assigns) do
          %GPUI.Element{
            type: :div,
            attrs: [],
            children: [
              %GPUI.Element{
                type: :ui_input,
                attrs: [
                  id: "field",
                  label: "Unmasked Field",
                  value: assigns.field,
                  "phx-change": "field_changed"
                ]
              }
            ]
          }
        end

        # Deliberately rewrites incoming text so fill's value check fails.
        @impl GPUI.View
        def handle_event("field_changed", %{value: value}, assigns),
          do: {:noreply, %{assigns | field: "rewritten:" <> value}}
      end

      defmodule RewritingUnmaskedApp do
        use GPUI.Application

        @impl GPUI.Application
        def mount(_args),
          do: {:ok, [window("Unmasked", do: root(RewritingUnmaskedView, field: ""))]}
      end

      :persistent_term.put({RewritingUnmaskedDisplay, :selected}, false)
      runtime = start_runtime!(RewritingUnmaskedApp, display: RewritingUnmaskedDisplay)
      :persistent_term.put({RewritingUnmaskedDisplay, :runtime}, runtime)

      secret = "hunter2-unmasked-secret"

      # 1. fill into an unmasked field that rewrites the value: error, report and trace hide it.
      {:ok, fill_flow} =
        Flow.parse(
          [
            %{
              "cmd" => "fill",
              "args" => %{"target" => "field", "secret" => "pw", "timeout" => 80}
            }
          ],
          "rewrite-fill"
        )

      fill_trace_dir = Path.join(dir, "unmasked-fill")

      fill_report =
        Flow.run(runtime, fill_flow,
          health: false,
          trace: fill_trace_dir,
          screenshots: false,
          secrets: %{"pw" => secret}
        )

      assert %{passed: false, failed: %{error: fill_error}} = fill_report
      assert fill_error =~ "[masked]"
      refute fill_error =~ secret
      refute inspect(fill_report) =~ secret

      for file <- [
            Path.join(fill_trace_dir, "trace.jsonl"),
            Path.join(fill_trace_dir, "index.html"),
            Path.join(fill_trace_dir, "flow.json")
          ] do
        refute File.read!(file) =~ secret, "#{file} leaked replayed secret"
      end

      # 2. type, compose, and expect secret steps against the unmasked field leak no secret.
      {:ok, other_flow} =
        Flow.parse(
          [
            %{"cmd" => "type", "args" => %{"into" => "field", "secret" => "pw"}},
            %{
              "cmd" => "compose",
              "args" => %{"target" => "field", "secret" => "pw", "commit" => true}
            },
            %{
              "cmd" => "expect",
              "args" => %{"target" => "field", "secret" => "pw", "timeout" => 80}
            }
          ],
          "unmasked-other"
        )

      other_trace_dir = Path.join(dir, "unmasked-other")

      other_report =
        Flow.run(runtime, other_flow,
          health: false,
          trace: other_trace_dir,
          screenshots: false,
          secrets: %{"pw" => secret}
        )

      assert %{passed: false, failed: %{cmd: "expect", error: expect_error}} = other_report
      assert expect_error =~ "[masked]"
      refute expect_error =~ secret
      refute inspect(other_report) =~ secret

      for file <- [
            Path.join(other_trace_dir, "trace.jsonl"),
            Path.join(other_trace_dir, "index.html"),
            Path.join(other_trace_dir, "flow.json")
          ] do
        refute File.read!(file) =~ secret, "#{file} leaked replayed secret"
      end
    end

    test "press producing text on a masked field records a placeholder while navigation/shortcuts stay",
         %{secret_runtime: runtime, secret_dir: dir} do
      press_dir = Path.join(dir, "masked-press")
      {:ok, trace} = Trace.start(runtime, path: press_dir, screenshots: false)

      assert %{key: "[masked]", masked: true} = Trace.run(trace, "press", %{"key" => "a"})
      assert %{key: "[masked]", masked: true} = Trace.run(trace, "press", %{"key" => "alt-g"})
      assert %{key: "enter"} = enter = Trace.run(trace, "press", %{"key" => "enter"})
      refute Map.has_key?(enter, :masked)
      assert %{key: "secondary-s"} = save = Trace.run(trace, "press", %{"key" => "primary-s"})
      refute Map.has_key?(save, :masked)

      %{flow: flow_path, index: index_path} = Trace.stop(trace)

      for file <- [Path.join(press_dir, "trace.jsonl"), index_path, flow_path] do
        content = File.read!(file)
        refute content =~ "alt-g", "#{file} leaked alt-g press on masked field"
      end

      assert {:ok, %{steps: steps} = flow} = Flow.load(flow_path)

      assert Enum.map(steps, &{&1.cmd, &1.args}) == [
               {"press", %{"secret" => "password"}},
               {"press", %{"secret" => "password"}},
               {"press", %{"key" => "enter"}},
               {"press", %{"key" => "primary-s"}}
             ]

      # One key is not the field's text: no secret makes the step replayable.
      refused = ~r/step 1.*masked field "password".*fill step/

      assert_raise ArgumentError, refused, fn ->
        Flow.run(runtime, flow, health: false, secrets: %{"password" => "hunter2"})
      end

      assert_raise ArgumentError, refused, fn ->
        GPUI.Inspector.Flow.Codegen.to_exunit(flow, app: "MyApp")
      end
    end

    test "a failing step whose error quotes a secret leaves it out of the report",
         %{secret_runtime: runtime} do
      {:ok, flow} =
        Flow.parse(
          [
            %{"cmd" => "fill", "args" => %{"target" => "password", "secret" => "password"}},
            %{
              "cmd" => "expect",
              "args" => %{"assigns" => ["password"], "equals" => "other", "timeout" => 50}
            }
          ],
          "quoting"
        )

      report = Flow.run(runtime, flow, health: false, secrets: %{"password" => "hunter2"})

      assert %{passed: false, failed: %{index: 2, error: error}} = report
      assert error =~ "[masked]"
      refute inspect(report) =~ "hunter2"
    end

    test "a test generated from an asserted secret reads it from the environment" do
      {:ok, flow} =
        Flow.parse(
          [%{"cmd" => "expect", "args" => %{"target" => "note", "secret" => "note"}}],
          "asserted"
        )

      code = GPUI.Inspector.Flow.Codegen.to_exunit(flow, app: "MyApp")
      assert code =~ ~s[value: System.fetch_env!("GPUI_SECRET_NOTE")]
      assert {:ok, _quoted} = Code.string_to_quoted(code)
    end
  end
end
