defmodule GPUI.Native.FlowExUnitE2ETest do
  # Records a flow on the controlled-form example, writes it as an ExUnit test with
  # `GPUI.Inspector.Flow.Codegen` and runs that test, as is and broken, in its own VM.
  use ExUnit.Case, async: false

  alias GPUI.Inspector.{Flow, Trace}
  alias GPUI.Inspector.Flow.Codegen
  alias GPUI.TestSupport.Examples

  @moduletag :e2e
  @moduletag :tmp_dir
  @moduletag timeout: 600_000

  @project_root Mix.Project.project_file() |> Path.dirname()
  @umbrella_root Path.expand("../..", @project_root)
  @example Path.join(
             @umbrella_root,
             "apps/gpui/examples/getting_started/support/controlled_form.exs"
           )

  # Loads the app and the generated test files given, runs them and exits with ExUnit's
  # verdict: what `mix test` does with a project's test files.
  @runner """
  [app | tests] = System.argv()
  ExUnit.start(autorun: false)
  Code.require_file(app)
  Enum.each(tests, &Code.require_file/1)
  %{failures: failures} = ExUnit.run()
  System.halt(if failures == 0, do: 0, else: 1)
  """

  setup_all do
    Examples.load!(:controlled_form)
    :ok
  end

  test "a recorded flow written as an ExUnit test passes against the app; broken, it fails at its step",
       %{tmp_dir: tmp} do
    flow = record!(tmp)

    assert Enum.map(flow.steps, & &1.cmd) == ~w(fill expect uncheck click expect)

    passing = Path.join(tmp, "save_profile_test.exs")
    File.write!(passing, generate(flow, "GPUI.Native.Generated.SaveProfileTest"))

    broken = Path.join(tmp, "broken_test.exs")
    steps = List.replace_at(flow.steps, 4, expect_published())

    File.write!(
      broken,
      generate(%{flow | name: "broken", steps: steps}, "GPUI.Native.Generated.BrokenTest")
    )

    {output, status} = run_tests(tmp, [passing])
    assert status == 0, output
    assert output =~ "Result: 1 passed"

    {output, status} = run_tests(tmp, [passing, broken])
    assert status == 1, output
    assert output =~ "Result: 1/2 passed"
    assert output =~ "test broken (GPUI.Native.Generated.BrokenTest)"
    # The expectation's message, at the step's line in the generated file.
    assert output =~ ~s(expect {text: "Published"} visible true failed after 1000ms)
    assert output =~ ~r/broken_test\.exs:#{line(broken, "Published")}: \(test\)/
  end

  # The steps of the gpui_dev smoke E2E's "save profile", traced on the example app.
  defp record!(tmp) do
    runtime = start_supervised!(GettingStarted.ControlledForm.App)
    trace_dir = Path.join(tmp, "trace")
    {:ok, trace} = Trace.start(runtime, path: trace_dir, name: "save profile", screenshots: false)

    name = %{"role" => "textbox", "name" => "Display name"}
    Trace.run(trace, "aria_snapshot", %{})
    Trace.run(trace, "fill", %{"target" => name, "text" => "Grace Hopper"})
    Trace.run(trace, "expect", %{"target" => %{"text" => "Unsaved"}, "visible" => true})
    Trace.run(trace, "uncheck", %{"target" => "notifications"})
    Trace.run(trace, "click", %{"target" => "save"})

    Trace.run(trace, "expect", %{
      "target" => %{"text" => "Saved", "exact" => true},
      "visible" => true
    })

    %{flow: flow_file} = Trace.stop(trace)
    stop_supervised!(GettingStarted.ControlledForm.App)
    {:ok, flow} = Flow.load(flow_file)
    flow
  end

  defp expect_published,
    do: %{
      cmd: "expect",
      args: %{"target" => %{"text" => "Published"}, "visible" => true, "timeout" => 1000}
    }

  defp line(file, text) do
    file |> File.read!() |> String.split("\n") |> Enum.find_index(&(&1 =~ text)) |> Kernel.+(1)
  end

  defp generate(flow, module),
    do: Codegen.to_exunit(flow, app: GettingStarted.ControlledForm.App, module: module)

  # Headless in its own OS process (`mix run`, this MIX_ENV, already compiled), as a
  # project runs its end-to-end tests.
  defp run_tests(tmp, tests) do
    runner = Path.join(tmp, "runner.exs")
    File.write!(runner, @runner)

    System.cmd("mix", ["run", "--no-compile", runner, @example | tests],
      cd: @umbrella_root,
      stderr_to_stdout: true,
      env: [{"MIX_ENV", to_string(Mix.env())}, {"GPUI_HEADLESS", "1"}]
    )
  end
end
