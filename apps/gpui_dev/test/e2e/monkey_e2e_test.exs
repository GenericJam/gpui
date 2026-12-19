defmodule GPUI.DevServer.MonkeyE2ETest do
  # Monkey runs against real headless apps: the controlled-form example holds up; a
  # fixture whose "Break" button logs an error is caught, and the flow written replays it.
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag :capture_log
  @moduletag timeout: 900_000

  @root Path.expand("../../../..", __DIR__)
  @example "mix run --no-halt apps/gpui/examples/getting_started/04_controlled_form.exs"
  @fixture "mix run apps/gpui_dev/test/support/monkey_app.exs"

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    tmp = Path.join(System.tmp_dir!(), "gpui-monkey-e2e-#{System.unique_integer([:positive])}")
    on_exit(fn -> Mix.shell(shell) end)
    on_exit(fn -> File.rm_rf(tmp) end)
    %{tmp: tmp}
  end

  defp monkey(command, out, args) do
    Mix.Tasks.Gpui.Monkey.run(
      [@root, "--command", command, "--env", "RUST_FONTCONFIG_DLOPEN=1"] ++
        ["--timeout", "600000", "--out", out] ++ args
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

  test "a short run against the controlled-form example finds nothing and writes its trace and flow",
       %{tmp: tmp} do
    out = Path.join(tmp, "example")
    monkey(@example, out, ["--seed", "7", "--max-steps", "25", "--duration", "5m"])

    assert output() =~ "No problem found in 25 steps."
    assert File.exists?(Path.join([out, "trace", "index.html"]))
    assert {:ok, %{name: "monkey seed 7"}} = GPUI.Inspector.Flow.load(Path.join(out, "flow.json"))
  end

  test "a planted error stops the run at its step; the flow written reproduces it", %{tmp: tmp} do
    out = Path.join(tmp, "fixture")

    error =
      assert_raise Mix.Error, fn ->
        monkey(@fixture, out, ["--seed", "11", "--max-steps", "200", "--exclude", "count"])
      end

    assert error.message =~ "gpui.monkey found a problem (seed 11)"
    assert error.message =~ "error(s) logged, first: planted bug: Break was pressed"
    assert error.message =~ ~r/failing step \d+: (click|dblclick) \{"target":"break"/

    flow = Path.join(out, "flow.json")
    {:ok, %{steps: steps}} = GPUI.Inspector.Flow.load(flow)
    assert List.last(steps).args["target"] == "break"
    refute Enum.any?(steps, &(&1.args["target"] == "count"))

    assert_raise Mix.Error,
                 ~r/health: \d+ errors? logged during the flow, first: planted bug/,
                 fn ->
                   Mix.Tasks.Gpui.Smoke.run([
                     flow,
                     "--headless",
                     "--command",
                     @fixture,
                     "--cwd",
                     @root,
                     "--env",
                     "RUST_FONTCONFIG_DLOPEN=1",
                     "--timeout",
                     "600000",
                     "--artifacts-dir",
                     Path.join(tmp, "smoke")
                   ])
                 end
  end

  test "setup flows run before the first random step and begin the flow written; a failing one stops the run",
       %{tmp: tmp} do
    File.mkdir_p!(tmp)
    seed = Path.join(tmp, "seed.json")

    setup_steps = [
      %{"cmd" => "click", "args" => %{"target" => "count"}},
      %{"cmd" => "expect", "args" => %{"target" => %{"text" => "Count 1"}, "visible" => true}}
    ]

    File.write!(seed, JSON.encode!(%{"name" => "seed", "steps" => setup_steps}))
    out = Path.join(tmp, "set-up")
    only_note = ["--exclude", "count", "--exclude", "break"]
    monkey(@fixture, out, ["--setup", seed, "--seed", "5", "--max-steps", "3"] ++ only_note)

    assert output() =~ "No problem found in 3 steps."
    {:ok, %{steps: steps}} = GPUI.Inspector.Flow.load(Path.join(out, "flow.json"))
    assert Enum.take(Enum.map(steps, &%{"cmd" => &1.cmd, "args" => &1.args}), 2) == setup_steps

    unmet = Path.join(tmp, "unmet.json")
    expect = %{"target" => %{"text" => "Count 99"}, "visible" => true, "timeout" => 500}
    File.write!(unmet, JSON.encode!(%{"steps" => [%{"cmd" => "expect", "args" => expect}]}))

    error =
      assert_raise Mix.Error, fn ->
        monkey(@fixture, Path.join(tmp, "unmet"), ["--setup", unmet, "--seed", "5"] ++ only_note)
      end

    assert error.message =~ "gpui.monkey found a problem (seed 5): setup #{unmet} failed"
    assert error.message =~ "step 1 (expect {"
    assert error.message =~ "--setup #{unmet}"
    assert output() =~ "0 steps (seed 5)"
  end
end
