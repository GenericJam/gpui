defmodule GPUI.Native.InspectorMaskedE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.{Flow, Trace}
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 90_000

  setup context do
    endpoint =
      Path.join(
        System.tmp_dir!(),
        "gpui-masked-inspect-#{System.unique_integer([:positive])}.json"
      )

    System.put_env("GPUI_INSPECT_FILE", endpoint)
    Application.put_env(:gpui, :inspect, true)

    on_exit(fn ->
      Application.delete_env(:gpui, :inspect)
      System.delete_env("GPUI_INSPECT_FILE")
      File.rm(endpoint)
    end)

    Desktop.setup(context, [])
  end

  defmodule LoginView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-3 p-4 bg-white text-slate-900">
        <UI.input id="username" label="Username" value={assigns.username} phx-change="user_changed" />
        <UI.input
          id="password"
          label="Password"
          value={assigns.password}
          masked={true}
          phx-change="pw_changed"
          phx-submit="pw_submit"
        />
        <text id="status">{assigns.status}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("user_changed", %{value: value}, assigns),
      do: {:noreply, %{assigns | username: value}}

    def handle_event("pw_changed", params, assigns) do
      if assigns[:test], do: send(assigns.test, {:pw_params, params})
      {:noreply, %{assigns | password: params.value}}
    end

    def handle_event("pw_submit", params, assigns) do
      if assigns[:test], do: send(assigns.test, {:pw_submit_params, params})

      {:noreply,
       %{assigns | status: if(params.value == "s3cr3t!", do: "Logged in", else: "Denied")}}
    end
  end

  defmodule LoginApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(args) do
      title = args[:title] || "GPUI Masked Input E2E #{System.unique_integer([:positive])}"

      {:ok,
       [
         window title do
           size(420, 260)

           root(LoginView,
             username: "ada",
             password: Keyword.get(args, :password, "initial-secret"),
             status: "",
             test: args[:test]
           )
         end
       ]}
    end
  end

  test "masked inputs keep secrets out of inspector reads, actions, events, traces and flows", %{
    desktop: desktop
  } do
    runtime = start_runtime!(desktop, app: LoginApp, args: [test: self()])
    Inspector.settle(runtime)

    # Initial masked value never leaks through reads.
    refute inspect(Inspector.layout(runtime)) =~ "initial-secret"
    refute inspect(Inspector.find(runtime, "password")) =~ "initial-secret"
    refute inspect(Inspector.tree(runtime)) =~ "initial-secret"
    refute Inspector.aria_snapshot(runtime).snapshot =~ "initial-secret"

    # Unmasked sibling input still reports its value normally.
    assert %{pass: true} = Inspector.expect(runtime, "username", value: "ada")

    # Traced fill + submit delivers the real secret to handle_event/3 without :masked,
    # while redacting inspector events, action results, trace.jsonl, index.html and flow.json.
    trace_dir =
      Path.join(System.tmp_dir!(), "gpui-masked-trace-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(trace_dir) end)

    {:ok, trace} = Trace.start(runtime, path: trace_dir, screenshots: false)
    fill_result = Trace.run(trace, "fill", %{"target" => "password", "text" => "s3cr3t!"})
    Trace.run(trace, "press", %{"key" => "enter"})
    %{flow: flow_path, index: index_path} = Trace.stop(trace)

    assert %{pass: true} = Inspector.expect(runtime, "status", text: "Logged in")
    assert fill_result.filled == "[masked]"
    refute inspect(fill_result) =~ "s3cr3t!"

    assert_receive {:pw_params, %{value: "s3cr3t!"} = params}, 3_000
    refute Map.has_key?(params, :masked)
    assert_receive {:pw_submit_params, %{value: "s3cr3t!"} = submit_params}, 3_000
    refute Map.has_key?(submit_params, :masked)

    refute inspect(Inspector.events(runtime)) =~ "s3cr3t!"
    assert Enum.any?(GPUI.Runtime.events(runtime), &(&1[:value] == "s3cr3t!"))

    for file <- [Path.join(trace_dir, "trace.jsonl"), index_path, flow_path] do
      refute File.read!(file) =~ "s3cr3t!"
    end

    # Replaying the recorded flow without secrets raises naming the field; with secrets it succeeds.
    {:ok, flow} = Flow.load(flow_path)
    assert_raise ArgumentError, ~r/password/, fn -> Flow.run(runtime, flow, health: false) end

    assert %{passed: true} =
             Flow.run(runtime, flow, health: false, secrets: %{"password" => "s3cr3t!"})
  end

  test "select-all then copy and cut in a masked field leaves clipboard sentinel and text untouched",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: LoginApp, args: [test: self()])
    Inspector.settle(runtime)

    Inspector.clipboard(runtime, {:set, "sentinel-clipboard-value"})
    assert %{text: "sentinel-clipboard-value"} = Inspector.clipboard(runtime, :get)

    Inspector.fill(runtime, "password", "s3cr3t!")
    Inspector.press(runtime, "primary-a")
    Inspector.press(runtime, "primary-c")
    Inspector.press(runtime, "primary-x")
    Inspector.settle(runtime)

    assert %{text: "sentinel-clipboard-value"} = Inspector.clipboard(runtime, :get)
    assert Inspector.assigns(runtime).password == "s3cr3t!"
  end

  test "Option-typed characters in a masked field while recording leave no key steps", %{
    desktop: desktop
  } do
    Desktop.require_capability!(desktop, :synthetic_input)
    title = "GPUI Masked Option Record E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: LoginApp, args: [title: title, password: ""])
    window = Desktop.window!(desktop, title)
    Desktop.await_frame!(desktop, runtime, 1, window)

    {:ok, recorder} = Inspector.record_start(runtime, name: "masked option")

    [element] = Inspector.find(runtime, "password")
    center = {round(element.x + element.width / 2), round(element.y + element.height / 2)}
    Desktop.click!(desktop, window, at: center)
    Desktop.press!(desktop, window, "alt+a")
    Desktop.press!(desktop, window, "Return")
    Inspector.settle(runtime)

    %{steps: steps} = Inspector.record_stop(recorder)

    assert Enum.any?(steps, fn
             %{"cmd" => "fill", "args" => %{"target" => "password", "secret" => "password"}} ->
               true

             _ ->
               false
           end)

    refute Enum.any?(steps, fn
             %{"cmd" => "press", "args" => %{"key" => key}} -> key != "enter"
             _ -> false
           end)

    refute inspect(steps) =~ "alt"
    refute inspect(steps) =~ "å"
  end

  test "run_flow with secrets inside a trace leaves the secret in no file of the trace directory",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: LoginApp, args: [test: self()])
    Inspector.settle(runtime)

    flow_path =
      Path.join(System.tmp_dir!(), "gpui-masked-flow-#{System.unique_integer([:positive])}.json")

    trace_dir =
      Path.join(
        System.tmp_dir!(),
        "gpui-masked-runflow-trace-#{System.unique_integer([:positive])}"
      )

    on_exit(fn ->
      File.rm(flow_path)
      File.rm_rf!(trace_dir)
    end)

    Flow.write!(flow_path, %{
      "name" => "masked-login",
      "steps" => [
        %{"cmd" => "fill", "args" => %{"target" => "password", "secret" => "password"}},
        %{"cmd" => "press", "args" => %{"key" => "enter"}},
        %{"cmd" => "expect", "args" => %{"target" => "status", "text" => "Logged in"}}
      ]
    })

    {:ok, trace} = Trace.start(runtime, path: trace_dir, screenshots: false)

    assert %{passed: true} =
             Trace.run(trace, "run_flow", %{
               "path" => flow_path,
               "health" => false,
               "secrets" => %{"password" => "s3cr3t!"}
             })

    Trace.stop(trace)

    files =
      trace_dir
      |> Path.join("**/*")
      |> Path.wildcard()
      |> Enum.filter(&File.regular?/1)

    assert files != []

    for file <- files do
      refute File.read!(file) =~ "s3cr3t!", "#{file} leaked the run_flow secret"
    end
  end
end
