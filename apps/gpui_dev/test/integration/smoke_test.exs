defmodule Mix.Tasks.Gpui.SmokeTest do
  use ExUnit.Case, async: false

  alias GPUI.DevServer.Smoke
  alias GPUI.TestSupport.DevServer.FakeInspector

  @moduletag :capture_log
  @moduletag timeout: 120_000

  @fake_app Path.expand("../support/fake_app.exs", __DIR__)

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    tmp = Path.join(System.tmp_dir!(), "gpui-smoke-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(tmp, "flows"))

    on_exit(fn ->
      Mix.shell(shell)
      File.rm_rf(tmp)
    end)

    %{tmp: tmp, flows: Path.join(tmp, "flows")}
  end

  defp flow!(dir, name, steps, file \\ nil) do
    path = Path.join(dir, file || "#{name}.json")
    File.write!(path, JSON.encode!(%{name: name, steps: steps}))
    path
  end

  defp trace_dir(tmp, file, name, attempt \\ 1),
    do: Smoke.trace_dir(Path.join(tmp, "artifacts"), file, name, attempt)

  defp smoke(args, tmp) do
    Mix.Tasks.Gpui.Smoke.run(
      ["--command", "elixir #{@fake_app}", "--timeout", "30000"] ++
        ["--artifacts-dir", Path.join(tmp, "artifacts")] ++ args
    )
  end

  defp output do
    Stream.repeatedly(fn ->
      receive do
        {:mix_shell, :info, [line]} -> line
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)
    |> Enum.join("\n")
  end

  defp junit!(path) do
    {xml, _rest} = path |> String.to_charlist() |> :xmerl_scan.file(quiet: true)
    xml
  end

  defp coverage!(tmp),
    do: Path.join([tmp, "artifacts", "coverage.json"]) |> File.read!() |> JSON.decode!()

  # The fake app's coverage: each flow it ran while collecting is a handled event.
  defp covered_flows(report) do
    for %{"events" => events} <- report["views"], %{"event" => flow} <- events, do: flow
  end

  defp attr(xml, xpath), do: xpath |> String.to_charlist() |> :xmerl_xpath.string(xml)

  defp value([{:xmlAttribute, _, _, _, _, _, _, _, value, _}]), do: to_string(value)

  test "launches the app, replays each flow, stops the app and reports", %{tmp: tmp, flows: flows} do
    flow!(flows, "save", [%{cmd: "click", args: %{target: "save"}}])

    edit =
      flow!(flows, "edit", [
        %{cmd: "fill", args: %{target: "name", text: "Ada"}},
        %{cmd: "expect", args: %{target: "name", value: "Ada"}}
      ])

    junit = Path.join(tmp, "smoke.xml")
    smoke(["--junit", junit, flows], tmp)
    out = output()

    assert out =~ "✓ edit  2 steps"
    assert out =~ "✓ save  1 steps"
    assert out =~ "All 2 flow(s) passed and the app held up."
    # Traces of passing flows aren't kept.
    refute File.exists?(trace_dir(tmp, edit, "edit"))

    xml = junit!(junit)
    assert value(attr(xml, "/testsuites/@tests")) == "2"
    assert value(attr(xml, "/testsuites/@failures")) == "0"
    assert [_, _] = :xmerl_xpath.string(~c"//testcase", xml)
  end

  test "a failing step fails the run, naming it, and keeps the trace; fail-fast skips the rest",
       %{tmp: tmp, flows: flows} do
    broken =
      flow!(flows, "a_broken", [
        %{cmd: "click", args: %{target: "save"}},
        %{
          cmd: "expect",
          args: %{target: "status", text: "Saved", fake_error: "observed \"Unsaved\""}
        }
      ])

    flow!(flows, "b_never", [%{cmd: "click", args: %{target: "save"}}])
    junit = Path.join(tmp, "smoke.xml")

    error =
      assert_raise Mix.Error, fn -> smoke(["--junit", junit, "--fail-fast", flows], tmp) end

    assert error.message =~ ~s(a_broken: step 2 (expect {"fake_error":)
    assert error.message =~ ~s(failed: observed "Unsaved")
    assert error.message =~ "b_never: not run (--fail-fast)"

    trace = trace_dir(tmp, broken, "a_broken")
    assert File.exists?(Path.join(trace, "trace.jsonl"))
    assert output() =~ "trace: #{trace}/index.html"

    xml = junit!(junit)
    assert value(attr(xml, "/testsuites/testsuite/@failures")) == "1"
    assert value(attr(xml, "/testsuites/testsuite/@skipped")) == "1"

    assert value(attr(xml, "//testcase[@name='a_broken']/failure/@message")) =~
             ~s(step 2 (expect)
  end

  test "retries a failed flow; a pass on retry passes", %{tmp: tmp, flows: flows} do
    flaky =
      flow!(flows, "flaky", [%{cmd: "click", args: %{target: "save", fake_error_once: "flaked"}}])

    smoke(["--retries", "1", flows], tmp)
    out = output()

    assert out =~ "✗ flaky (attempt 1/2)"
    assert out =~ "✓ flaky"
    # The failed attempt's trace is kept.
    assert File.exists?(Path.join(trace_dir(tmp, flaky, "flaky"), "trace.jsonl"))
  end

  test "flows named alike keep their own failure traces; dot names stay inside the artifacts",
       %{tmp: tmp, flows: flows} do
    fail = [%{cmd: "settle", args: %{fake_error: "broke"}}]
    spaced = flow!(flows, "save profile", fail, "a.json")
    dashed = flow!(flows, "save-profile", fail, "b.json")
    dots = flow!(flows, "..", fail, "c.json")
    artifacts = Path.join(tmp, "artifacts")
    File.mkdir_p!(artifacts)
    File.write!(Path.join(artifacts, "keep.txt"), "")
    File.write!(Path.join(tmp, "outside.txt"), "")

    assert_raise Mix.Error, ~r/save profile: step 1/, fn -> smoke([flows], tmp) end

    traces =
      for {file, name} <- [{spaced, "save profile"}, {dashed, "save-profile"}, {dots, ".."}],
          do: trace_dir(tmp, file, name)

    assert Enum.uniq(traces) == traces
    for trace <- traces, do: assert(File.exists?(Path.join(trace, "trace.jsonl")))
    assert File.exists?(Path.join(artifacts, "keep.txt"))
    assert File.exists?(Path.join(tmp, "outside.txt"))
  end

  test "errors logged during a flow fail it; --headless launches with GPUI_HEADLESS=1",
       %{tmp: tmp, flows: flows} do
    headless = flow!(flows, "headless", [%{cmd: "settle", args: %{fake_headless: true}}])
    smoke(["--headless", headless], tmp)
    assert output() =~ "(headless)"

    assert_raise Mix.Error, ~r/not headless/, fn -> smoke([headless], tmp) end

    logged = flow!(flows, "logged", [%{cmd: "settle", args: %{fake_log_error: true}}])

    assert_raise Mix.Error, ~r/logged: health: 1 error logged during the flow, first: boom/, fn ->
      smoke([logged], tmp)
    end
  end

  test "--jobs runs flows on several headless instances with their own data and fails if any fails",
       %{tmp: tmp, flows: flows} do
    for name <- ~w(a b), do: flow!(flows, name, [%{cmd: "settle", args: %{fake_job: true}}])
    for name <- ~w(c d), do: flow!(flows, name, [%{cmd: "settle", args: %{fake_headless: true}}])

    smoke(["--jobs", "2", flows], tmp)
    out = output()

    assert out =~ "Launching 2 headless instances"
    assert out =~ ~r/✓ \[[12]\] a  1 steps/
    assert out =~ ~r/\n  job\s+flow\s+status/
    assert out =~ "All 4 flow(s) passed"

    for job <- 1..2,
        do: assert(File.dir?(Path.join([tmp, "artifacts", "jobs", "#{job}", "data"])))

    # Both instances' coverage, merged.
    report = coverage!(tmp)
    assert report["instances"] == 2
    assert Enum.sort(covered_flows(report)) == ~w(a b c d)

    flow!(flows, "e", [%{cmd: "click", args: %{target: "x", fake_error: "broke"}}])
    error = assert_raise Mix.Error, fn -> smoke(["--jobs", "2", flows], tmp) end
    assert error.message =~ ~s(e: step 1 (click)
    refute error.message =~ "a:"
  end

  test "an app restarted after it died collects coverage for the flows after it",
       %{tmp: tmp, flows: flows} do
    flow!(flows, "a_crash", [%{cmd: "settle", args: %{fake_crash: true}}])
    for name <- ~w(b_after c_after), do: flow!(flows, name, [%{cmd: "settle", args: %{}}])

    assert_raise Mix.Error, ~r/a_crash/, fn -> smoke([flows], tmp) end
    out = output()
    assert out =~ "restarting it"
    refute out =~ "coverage not collected"

    report = coverage!(tmp)
    assert report["instances"] == 1
    # What the instance that died collected died with it.
    assert "c_after" in covered_flows(report)
    refute "a_crash" in covered_flows(report)
  end

  test "drives an app that is already running, leaving it running", %{tmp: tmp, flows: flows} do
    fake =
      FakeInspector.start(fn
        "run_flow", args ->
          {:ok,
           %{
             passed: true,
             steps: length(args["steps"]),
             executed: length(args["steps"]),
             failed: nil,
             health: %{checked: false, findings: []},
             duration_ms: 1
           }}

        "coverage", _args ->
          {:error, "unknown command"}
      end)

    on_exit(fn -> FakeInspector.stop(fake) end)
    flow = flow!(flows, "attached", [%{cmd: "settle", args: %{}}])
    # A previous run's report, where this run's would go.
    stale = Path.join([tmp, "artifacts", "coverage.json"])
    File.mkdir_p!(Path.dirname(stale))
    File.write!(stale, ~s({"summary_line": "stale"}))

    Mix.Tasks.Gpui.Smoke.run([
      "--endpoint",
      fake.file,
      "--no-health",
      "--update-screenshots",
      "--artifacts-dir",
      Path.join(tmp, "artifacts"),
      flow
    ])

    assert_received {:inspector_request, "run_flow",
                     %{"health" => false, "name" => "attached", "update_screenshots" => true}}

    refute_received {:inspector_request, "eval", _}
    out = output()
    assert out =~ "app health not checked for: attached"
    # The app collects no coverage: no report, not the stale one.
    assert out =~ "Coverage: not collected (unknown command)"
    refute File.exists?(stale)
  end

  test "flows are found and checked before anything launches", %{tmp: tmp, flows: flows} do
    File.cd!(tmp, fn ->
      assert_raise Mix.Error, ~r/No smoke flows \(\*\.json\) in smoke\/.*trace_start/s, fn ->
        Mix.Tasks.Gpui.Smoke.run([])
      end
    end)

    bad = flow!(flows, "bad", [%{cmd: "explode"}])

    assert_raise Mix.Error, ~s(bad: step 1: unknown command "explode"), fn ->
      Mix.Tasks.Gpui.Smoke.run([bad])
    end

    assert_raise Mix.Error, ~r/no such flow file/, fn ->
      Mix.Tasks.Gpui.Smoke.run([Path.join(tmp, "nope.json")])
    end
  end

  test "--secret FIELD reads GPUI_SECRET_<FIELD>, raises naming missing var, and never echoes secrets",
       %{tmp: tmp, flows: flows} do
    fake =
      FakeInspector.start(fn
        "run_flow", args ->
          {:ok,
           %{
             passed: true,
             steps: length(args["steps"]),
             executed: length(args["steps"]),
             failed: nil,
             health: %{checked: false, findings: []},
             duration_ms: 1
           }}

        "coverage", _args ->
          {:error, "unknown command"}
      end)

    on_exit(fn -> FakeInspector.stop(fake) end)
    flow = flow!(flows, "secret_flow", [%{cmd: "settle", args: %{}}])

    System.put_env("GPUI_SECRET_PASSWORD", "env-secret-pw")
    on_exit(fn -> System.delete_env("GPUI_SECRET_PASSWORD") end)

    Mix.Tasks.Gpui.Smoke.run([
      "--endpoint",
      fake.file,
      "--no-health",
      "--artifacts-dir",
      Path.join(tmp, "artifacts"),
      "--secret",
      "password",
      "--secret",
      "pin=1234",
      flow
    ])

    assert_received {:inspector_request, "run_flow",
                     %{"secrets" => %{"password" => "env-secret-pw", "pin" => "1234"}}}

    System.delete_env("GPUI_SECRET_MISSING_TOKEN")

    assert_raise Mix.Error, ~r/GPUI_SECRET_MISSING_TOKEN/, fn ->
      Mix.Tasks.Gpui.Smoke.run(["--endpoint", fake.file, "--secret", "missing_token", flow])
    end

    bad =
      assert_raise Mix.Error, fn ->
        Mix.Tasks.Gpui.Smoke.run([
          "--endpoint",
          fake.file,
          "--secret",
          "=leaked-cli-secret",
          flow
        ])
      end

    refute Exception.message(bad) =~ "leaked-cli-secret"
  end
end
