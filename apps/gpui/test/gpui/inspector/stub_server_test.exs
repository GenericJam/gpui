defmodule GPUI.Inspector.StubServerTest do
  use GPUI.Test, async: false

  require GPUI.Stub

  alias GPUI.Inspector
  alias GPUI.Inspector.{Flow, Recorder, Recording, Server, Trace}
  alias GPUI.Inspector.Flow.Codegen

  @moduletag :capture_log

  defmodule FakeLink do
    use GPUI.Stub,
      name: :fake_link,
      doc: "Simulated link for inspector tests",
      scenarios: ["none", "connected"]

    @impl GPUI.Stub
    def init("none"), do: {:ok, %{phones: []}}
    def init("connected"), do: {:ok, %{phones: ["Pixel"]}}
    def init(%{"phones" => phones}), do: {:ok, %{phones: phones}}

    @impl GPUI.Stub
    def handle_call(:remove_phone, [phone], state) do
      {:reply, :ok, %{state | phones: List.delete(state.phones, phone)}}
    end

    def handle_call(:open_pairing, _args, state) do
      {:reply, {:ok, "123456"}, state}
    end

    @impl GPUI.Stub
    def handle_emit("page_received", %{"title" => title}, state) do
      {:emit, [{:stub_page, title}], state}
    end
  end

  # Minimal display with one clickable button that triggers a seam call.
  defmodule StubDisplay do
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
         width: 300.0,
         height: 200.0,
         elements: [
           %{
             id: nil,
             index: 0,
             tag: "div",
             x: 0.0,
             y: 0.0,
             width: 300.0,
             height: 200.0,
             order: 0,
             features: []
           },
           %{
             id: "remove",
             index: 1,
             tag: "div",
             x: 10.0,
             y: 10.0,
             width: 120.0,
             height: 32.0,
             order: 1,
             features: ["click"],
             label: "Remove phone"
           }
         ]
       }}
    end

    @impl GPUI.Display
    def inject_input(_display, _window_id, %{kind: "up", x: x, y: y})
        when x >= 10 and x <= 130 and y >= 10 and y <= 42 do
      runtime = :persistent_term.get({__MODULE__, :runtime})
      GPUI.Test.click(runtime, "remove_phone")
      :ok
    end

    def inject_input(_display, _window_id, _input), do: :ok

    @impl GPUI.Display
    def observe_input(_display, :start) do
      :persistent_term.put({__MODULE__, :observed}, [])
      {:ok, []}
    end

    def observe_input(_display, _drain_or_stop) do
      inputs = :persistent_term.get({__MODULE__, :observed}, [])
      :persistent_term.put({__MODULE__, :observed}, [])
      {:ok, inputs}
    end
  end

  defmodule StubView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col">
        <div id="remove" phx-click="remove_phone"><text>Remove phone</text></div>
        <text id="pages">{Enum.join(assigns.pages, ", ")}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("remove_phone", _event, assigns) do
      _ = GPUI.Stub.call(:fake_link, :remove_phone, ["Pixel"], fn -> :real_removed end)
      {:noreply, %{assigns | removed: assigns.removed + 1}}
    end

    @impl GPUI.View
    def handle_info({:stub_page, title}, assigns) do
      {:noreply, %{assigns | pages: assigns.pages ++ [title]}}
    end
  end

  defmodule StubApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "Stub Server Test" do
           size(300, 200)
           root(StubView, pages: [], removed: 0)
         end
       ]}
    end
  end

  setup do
    _sup = start_supervised!({GPUI.Stub, enabled: true, fakes: [FakeLink]})
    runtime = start_runtime!(StubApp, display: StubDisplay)
    :persistent_term.put({StubDisplay, :runtime}, runtime)
    on_exit(fn -> :persistent_term.erase({StubDisplay, :runtime}) end)
    %{runtime: runtime}
  end

  test "Server.specs includes stub, stubs, and expect.stub" do
    specs = Map.new(Server.specs(), &{&1.name, &1})
    assert Map.has_key?(specs, "stub")
    assert Map.has_key?(specs, "stubs")
    assert Map.has_key?(specs["expect"].args["properties"], "stub")
  end

  test "server stub, stubs, effect.stub_calls, and expect stub work together", %{runtime: runtime} do
    assert %{active: true, name: :fake_link, with: %{"phones" => ["Pixel"]}} =
             Server.run(runtime, "stub", %{
               "name" => "fake_link",
               "with" => %{"phones" => ["Pixel"]}
             })

    result = Inspector.click(runtime, "remove")

    assert [%{name: :fake_link, fun: :remove_phone, args: ["Pixel"], result: :ok}] =
             result.effect.stub_calls

    assert %{pass: true, observed: %{count: 1}} =
             Server.run(runtime, "expect", %{
               "stub" => %{"name" => "fake_link", "called" => "remove_phone", "times" => 1}
             })

    assert %{stubs: [%{name: :fake_link, active: true, calls: [%{fun: :remove_phone}]}]} =
             Server.run(runtime, "stubs", %{"name" => "fake_link", "clear" => true})

    assert %{stubs: [%{name: :fake_link, calls: []}]} =
             Server.run(runtime, "stubs", %{"name" => "fake_link"})

    # expect stub retries until an async call arrives.
    spawn(fn ->
      Process.sleep(40)
      GPUI.Stub.call(:fake_link, :open_pairing, [], fn -> :real end)
    end)

    assert %{pass: true, observed: %{count: 1}} =
             Server.run(runtime, "expect", %{
               "stub" => %{"name" => "fake_link", "called" => "open_pairing", "times" => 1},
               "timeout" => 1_000
             })

    assert %{name: :fake_link, active: false, reset: true} =
             Server.run(runtime, "stub", %{"name" => "fake_link", "reset" => true})
  end

  test "Flow.replayable?, Flow.run reset before/after, and Trace preserve stub steps", %{
    runtime: runtime
  } do
    assert Flow.replayable?("stub", %{"name" => "fake_link", "with" => "none"})
    assert Flow.replayable?("stub", %{"reset" => true})
    refute Flow.replayable?("stubs", %{})
    assert Flow.replayable?("stubs", %{"clear" => true})

    # Pre-activate stub to verify Flow.run resets before the flow starts.
    GPUI.Stub.enable(:fake_link, "connected")
    GPUI.Stub.call(:fake_link, :open_pairing, [], fn -> :real end)

    tmp = Path.join(System.tmp_dir!(), "gpui-stub-flow-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(tmp) end)

    {:ok, flow} =
      Flow.parse(
        %{
          "name" => "stub replay",
          "steps" => [
            %{"cmd" => "stub", "args" => %{"name" => "fake_link", "with" => "connected"}},
            %{"cmd" => "click", "args" => %{"target" => "remove"}},
            %{
              "cmd" => "expect",
              "args" => %{
                "stub" => %{"name" => "fake_link", "called" => "remove_phone", "times" => 1}
              }
            }
          ]
        },
        "stub replay"
      )

    report = Flow.run(runtime, flow, trace: tmp, screenshots: false, health: false)
    assert report.passed
    assert report.executed == 3

    # Flow.run resets all stubs after completion.
    assert [%{name: :fake_link, active: false, calls: []}] = GPUI.Stub.list()

    # Trace wrote flow.json keeping the stub step.
    saved = tmp |> Path.join("flow.json") |> File.read!() |> JSON.decode!()
    assert Enum.map(saved["steps"], & &1["cmd"]) == ["stub", "click", "expect"]
  end

  test "Recording and Flow.Codegen.to_exunit handle stub steps" do
    rec =
      Recording.new()
      |> Recording.add(%{kind: :stub, args: %{"name" => "fake_link", "with" => "connected"}})
      |> Recording.add(%{
        kind: :stub,
        args: %{"name" => "fake_link", "emit" => "page_received", "args" => %{"title" => "Doc"}}
      })

    assert [
             %{"cmd" => "stub", "args" => %{"name" => "fake_link", "with" => "connected"}},
             %{
               "cmd" => "stub",
               "args" => %{
                 "name" => "fake_link",
                 "emit" => "page_received",
                 "args" => %{"title" => "Doc"}
               }
             }
           ] = Recording.steps(rec)

    {:ok, flow} =
      Flow.parse(
        %{
          "name" => "stub codegen",
          "steps" => [
            %{
              "cmd" => "stub",
              "args" => %{"name" => "fake_link", "with" => %{"phones" => ["P"]}}
            },
            %{
              "cmd" => "stub",
              "args" => %{
                "name" => "fake_link",
                "emit" => "page_received",
                "args" => %{"title" => "Doc"}
              }
            },
            %{"cmd" => "stubs", "args" => %{"name" => "fake_link", "clear" => true}},
            %{
              "cmd" => "expect",
              "args" => %{
                "stub" => %{"name" => "fake_link", "called" => "remove_phone", "times" => 1}
              }
            },
            %{"cmd" => "stub", "args" => %{"name" => "fake_link", "reset" => true}},
            %{"cmd" => "stub", "args" => %{"reset" => true}}
          ]
        },
        "stub codegen"
      )

    source = Codegen.to_exunit(flow, app: StubApp)
    assert {:ok, _ast} = Code.string_to_quoted(source)
    assert source =~ ~S|Inspector.stub(runtime, "fake_link", with: %{"phones" => ["P"]})|

    assert source =~
             ~S|Inspector.stub(runtime, "fake_link", emit: "page_received", args: %{"title" => "Doc"})|

    assert source =~ ~S|Inspector.stubs(runtime, name: "fake_link", clear: true)|

    assert source =~ ~S|Inspector.expect(runtime, nil,|
    assert source =~ ~S|stub: %{called: "remove_phone", name: "fake_link", times: 1}|

    assert source =~ ~S|Inspector.stub(runtime, "fake_link", reset: true)|
    assert source =~ ~S|Inspector.stub(runtime, reset: true)|
  end

  test "trace records stub emit and preserves it in flow.json", %{runtime: runtime} do
    GPUI.Stub.sink(:fake_link, self())
    tmp = Path.join(System.tmp_dir!(), "gpui-stub-trace-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(tmp) end)

    {:ok, trace} = Trace.start(runtime, path: tmp, screenshots: false)
    Trace.run(trace, "stub", %{"name" => "fake_link", "with" => "connected"})

    Trace.run(trace, "stub", %{
      "name" => "fake_link",
      "emit" => "page_received",
      "args" => %{"title" => "Hello"}
    })

    Trace.run(trace, "stubs", %{})
    Trace.run(trace, "stubs", %{"clear" => true})
    %{flow: flow_path} = Trace.stop(trace)

    assert_receive {:stub_page, "Hello"}
    saved = flow_path |> File.read!() |> JSON.decode!()
    assert Enum.map(saved["steps"], & &1["cmd"]) == ["stub", "stub", "stubs"]
  end

  test "mix gpui.inspect stub, stubs, and expect stub drive the endpoint", %{runtime: runtime} do
    GPUI.Stub.sink(:fake_link, self())
    {:ok, server} = GenServer.start(Server, runtime: runtime, app: StubApp)
    file = :sys.get_state(server).file
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    run_cli = fn argv ->
      Mix.Tasks.Gpui.Inspect.run(["--file", file | argv])
      assert_received {:mix_shell, :info, [output]}
      JSON.decode!(output)
    end

    try do
      assert %{"active" => true, "name" => "fake_link"} =
               run_cli.(["stub", "fake_link", "with", ~s({"phones":["Pixel"]})])

      assert %{"emitted" => "page_received", "count" => 1} =
               run_cli.(["stub", "fake_link", "emit", "page_received", ~s({"title":"Receipt"})])

      assert_receive {:stub_page, "Receipt"}

      assert %{"effect" => %{"stub_calls" => [%{"fun" => "remove_phone"}]}} =
               run_cli.(["click", "remove"])

      assert %{"pass" => true} = run_cli.(["expect", "stub", "fake_link", "remove_phone", "1"])

      assert %{"stubs" => [%{"name" => "fake_link", "calls" => [%{"fun" => "remove_phone"}]}]} =
               run_cli.(["stubs", "fake_link", "--clear"])

      assert %{"stubs" => [%{"name" => "fake_link", "calls" => []}]} = run_cli.(["stubs"])
      assert %{"reset" => true} = run_cli.(["stub", "fake_link", "reset"])
      assert %{"reset" => true} = run_cli.(["stub", "reset"])
    after
      Mix.shell(shell)
      GenServer.stop(server)
    end
  end

  defp click_inputs(t_click) do
    [
      %{
        window_id: 1,
        kind: "down",
        x: 50.0,
        y: 25.0,
        button: "left",
        clicks: 1,
        modifiers: [],
        frame: 0,
        time_ms: t_click
      },
      %{
        window_id: 1,
        kind: "up",
        x: 50.0,
        y: 25.0,
        button: "left",
        clicks: 1,
        modifiers: [],
        frame: 0,
        time_ms: t_click + 2
      }
    ]
  end

  test "Recorder merges stub controls and drained inputs in chronological order", %{
    runtime: runtime
  } do
    GPUI.Stub.sink(:fake_link, self())
    on_exit(fn -> :persistent_term.erase({StubDisplay, :observed}) end)

    {:ok, recorder} = Recorder.start(runtime, name: "chrono")

    # Enable stub BEFORE the click, then emit AFTER the click, all within one drain.
    GPUI.Stub.enable(:fake_link, "connected")
    Process.sleep(5)
    :persistent_term.put({StubDisplay, :observed}, click_inputs(System.os_time(:millisecond)))

    Process.sleep(10)
    GPUI.Stub.emit(:fake_link, "page_received", %{"title" => "AfterClick"})

    %{steps: steps} = Recorder.stop(recorder)

    assert [
             %{"cmd" => "stub", "args" => %{"name" => "fake_link", "with" => "connected"}},
             %{"cmd" => "click", "args" => %{"target" => "remove"}},
             %{
               "cmd" => "stub",
               "args" => %{
                 "name" => "fake_link",
                 "emit" => "page_received",
                 "args" => %{"title" => "AfterClick"}
               }
             }
           ] = steps
  end

  test "Recorder preserves click then stub control on the first drain using wall-clock time_ms",
       %{runtime: runtime} do
    on_exit(fn -> :persistent_term.erase({StubDisplay, :observed}) end)
    GPUI.Stub.enable(:fake_link, "connected")

    {:ok, recorder} = Recorder.start(runtime, name: "click-then-reset")

    # Click occurs first (wall-clock UNIX ms, as native inputs arrive), followed by a stub
    # reset before the first poll drains either source.
    :persistent_term.put({StubDisplay, :observed}, click_inputs(System.os_time(:millisecond)))

    Process.sleep(10)
    GPUI.Stub.reset(:fake_link)

    %{steps: steps} = Recorder.stop(recorder)

    assert [
             %{"cmd" => "click", "args" => %{"target" => "remove"}},
             %{"cmd" => "stub", "args" => %{"name" => "fake_link", "reset" => true}}
           ] = steps
  end
end
