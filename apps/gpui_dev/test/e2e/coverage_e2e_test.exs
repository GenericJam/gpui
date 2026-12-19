defmodule GPUI.DevServer.CoverageE2ETest do
  # A smoke run of the controlled-form example that only types a name: its coverage
  # report names the notifications switch's handler as never reached.
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag :capture_log
  @moduletag timeout: 900_000

  @root Path.expand("../../../..", __DIR__)
  @command "mix run --no-halt apps/gpui/examples/getting_started/04_controlled_form.exs"
  @view "GettingStarted.ControlledForm.View"

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    tmp = Path.join(System.tmp_dir!(), "gpui-coverage-e2e-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> Mix.shell(shell) end)
    on_exit(fn -> File.rm_rf(tmp) end)
    %{tmp: tmp}
  end

  test "mix gpui.smoke reports the handlers its flows never reached", %{tmp: tmp} do
    flow = Path.join(tmp, "rename.json")

    File.write!(
      flow,
      JSON.encode!(%{
        "name" => "rename",
        "steps" => [
          %{"cmd" => "fill", "args" => %{"target" => "display-name", "text" => "Grace"}},
          %{"cmd" => "expect", "args" => %{"target" => %{"text" => "Unsaved"}, "visible" => true}}
        ]
      })
    )

    artifacts = Path.join(tmp, "artifacts")

    Mix.Tasks.Gpui.Smoke.run([
      "--command",
      @command,
      "--cwd",
      @root,
      "--env",
      "RUST_FONTCONFIG_DLOPEN=1",
      "--headless",
      "--timeout",
      "600000",
      "--artifacts-dir",
      artifacts,
      flow
    ])

    output = output()
    assert output =~ "Coverage: 1/1 views rendered"
    assert output =~ "never handled: notifications_changed"

    report = Path.join(artifacts, "coverage.json") |> File.read!() |> JSON.decode!()
    assert [%{"module" => @view} = view] = report["views"]

    assert %{"handled" => handled, "bindings" => ["change"]} =
             Enum.find(view["events"], &(&1["event"] == "name_changed"))

    assert handled > 0

    # Where the switch's handler is bound, from the example's compiled template.
    assert %{"file" => file, "line" => line} =
             Enum.find(view["never_handled"], &(&1["event"] == "notifications_changed"))

    assert file == "apps/gpui/examples/getting_started/support/controlled_form.exs"

    assert @root |> Path.join(file) |> File.read!() |> String.split("\n") |> Enum.at(line - 1) =~
             ~s(phx-change="notifications_changed")

    refute Enum.any?(view["never_handled"], &(&1["event"] == "name_changed"))

    targets = for element <- view["never_acted"], do: element["target"]
    assert "#notifications" in targets
    refute "#display-name" in targets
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
end
