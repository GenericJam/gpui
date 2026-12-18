defmodule Mix.Tasks.Gpui.Test.NativeTest do
  use ExUnit.Case, async: true

  alias GPUI.Maintainer.Paths

  test "started in apps/gpui_native, it names the root command instead of compiling" do
    {output, status} =
      System.cmd(
        "mix",
        ["gpui.test.native", "test/test/gpui/test/native/controls_test.exs", "--trace"],
        cd: Paths.app(:gpui_native),
        stderr_to_stdout: true
      )

    assert status != 0
    assert output =~ "mix gpui.test.native runs from the repository root"

    assert output =~
             "cd ../.. && mix gpui.test.native apps/gpui_native/test/test/gpui/test/native/controls_test.exs --trace"

    refute output =~ "Compiling"
  end
end
