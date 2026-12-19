defmodule Mix.Tasks.Gpui.Gen.FlowTestTest do
  # Changes the working directory and the Mix shell.
  use ExUnit.Case, async: false

  alias GPUI.Inspector.Flow
  alias Mix.Tasks.Gpui.Gen.FlowTest

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)

    flow = Path.join(tmp, "save_profile.json")

    Flow.write!(flow, %{
      "name" => "save profile",
      "steps" => [
        %{"cmd" => "fill", "args" => %{"target" => "display-name", "text" => "Grace Hopper"}},
        %{"cmd" => "click", "args" => %{"target" => %{"role" => "button", "name" => "Save"}}},
        %{"cmd" => "expect", "args" => %{"target" => "status", "text" => "Saved"}}
      ]
    })

    %{flow: flow}
  end

  test "writes the test under test/e2e, named after the flow", %{tmp_dir: tmp, flow: flow} do
    File.cd!(tmp, fn -> FlowTest.run([flow, "--app", "MyApp.App"]) end)

    source = File.read!(Path.join(tmp, "test/e2e/save_profile_test.exs"))
    assert source =~ "# Generated from the GPUI flow save_profile.json.\n"
    assert source =~ "defmodule MyApp.SaveProfileTest do\n"
    assert source =~ "%{runtime: start_supervised!(MyApp.App)}"
    assert source =~ ~S[Inspector.click(runtime, %{role: "button", name: "Save"})]
    assert source =~ ~S[assert %{pass: true} = Inspector.expect(runtime, "status", text: "Saved")]

    assert_received {:mix_shell, :info, ["* creating test/e2e/save_profile_test.exs"]}

    assert_received {:mix_shell, :info,
                     [
                       "Run it with: GPUI_HEADLESS=1 mix test --only e2e test/e2e/save_profile_test.exs"
                     ]}
  end

  test "--out, --module and --args; an existing file is kept unless confirmed or --force",
       %{tmp_dir: tmp, flow: flow} do
    out = Path.join(tmp, "profile_test.exs")
    File.write!(out, "kept")
    args = [flow, "--app", "MyApp.App", "--out", out, "--module", "MyApp.ProfileTest"]

    send(self(), {:mix_shell_input, :yes?, false})
    FlowTest.run(args)
    assert File.read!(out) == "kept"

    FlowTest.run(args ++ ["--args", ~S[%{user: "ada"}], "--force"])
    source = File.read!(out)
    assert source =~ "defmodule MyApp.ProfileTest do\n"
    assert source =~ ~S[start_supervised!({MyApp.App, args: %{user: "ada"}})]
  end

  test "fails on a flow it can't read or convert, or with no app to start", %{
    tmp_dir: tmp,
    flow: flow
  } do
    assert_raise Mix.Error, ~r/can't read flow/, fn ->
      FlowTest.run([Path.join(tmp, "nope.json"), "--app", "MyApp"])
    end

    assert_raise Mix.Error, ~r/args must be Elixir source/, fn ->
      FlowTest.run([flow, "--app", "MyApp", "--args", "%{", "--out", Path.join(tmp, "x.exs")])
    end

    # This project (gpui_dev) has no GPUI.Application.
    assert_raise Mix.Error, ~r/found no GPUI.Application module in this project/, fn ->
      FlowTest.run([flow, "--out", Path.join(tmp, "x.exs")])
    end

    assert_raise Mix.Error, ~r/usage: mix gpui.gen.flow_test FLOW.json/, fn ->
      FlowTest.run([])
    end
  end
end
