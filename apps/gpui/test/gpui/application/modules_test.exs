defmodule GPUI.Application.ModulesTest do
  # Loads an application spec, which is the whole VM's.
  use ExUnit.Case, async: false

  defmodule Desktop do
    use GPUI.Application
    def mount(_session), do: {:ok, []}
  end

  setup do
    on_exit(fn -> Application.unload(:gpui_modules_fixture) end)
  end

  test "finds the modules of an OTP application that use GPUI.Application" do
    spec = [description: ~c"fixture", vsn: ~c"0.1.0", modules: [Desktop, __MODULE__, String]]
    :ok = :application.load({:application, :gpui_modules_fixture, spec})

    assert GPUI.Application.modules(:gpui_modules_fixture) == {:ok, [Desktop]}
  end

  test "an application that can't be loaded isn't compiled" do
    assert GPUI.Application.modules(:gpui_no_such_application) == :not_compiled
  end
end
