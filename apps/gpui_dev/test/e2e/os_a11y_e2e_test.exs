defmodule GPUI.DevServer.OSA11yE2ETest do
  # The controlled-form example's UI Automation tree, read over its inspector endpoint
  # (`os_a11y`) and compared with aria_snapshot. Headless: a visible window the launcher
  # started on Windows didn't draw here (the launcher starts apps with their console
  # hidden), so the inspector's reads timed out.
  use ExUnit.Case, async: false

  alias GPUI.DevServer.{Apps, Launcher}
  alias GPUI.Inspector.Client

  @moduletag :e2e
  @moduletag :capture_log
  @moduletag timeout: 900_000
  @moduletag skip: not match?({:win32, _}, :os.type()) && "UI Automation: Windows only"

  @root Path.expand("../../../..", __DIR__)
  @command "mix run --no-halt apps/gpui/examples/getting_started/04_controlled_form.exs"

  # The form's standalone text (its heading, the field's visible label and the status
  # line) is a UI Automation Text element each, named by its text (#102: AccessKit
  # static text, a label whose value is the text). The text box keeps "Display name" as
  # its name, so the field's label is a node of its own.

  setup do
    start_supervised!({Phoenix.PubSub, name: GPUI.DevServer.PubSub})
    start_supervised!(Launcher)
    :ok
  end

  defp with_form(name, headless, fun) do
    assert {:ok, %{status: :running}} =
             Launcher.launch(%{
               "command" => @command,
               "cwd" => @root,
               "name" => name,
               "headless" => headless,
               "timeout" => 600_000
             })

    try do
      {:ok, endpoint} = Apps.endpoint(name)
      fun.(endpoint)
    after
      Launcher.stop(name)
    end
  end

  defp request!(endpoint, command, args \\ %{}) do
    assert {:ok, result} = Client.request(endpoint, command, args, 60_000)
    result
  end

  test "UI Automation follows the form, its text included" do
    with_form("form", true, fn endpoint ->
      report = request!(endpoint, "os_a11y")

      assert %{"platform" => "windows", "api" => "uia", "window" => "Controlled Form"} = report

      assert report["snapshot"] ==
               ~s(- text: Profile\n) <>
                 ~s(- text: Display name \(required\)\n) <>
                 ~s(- textbox "Display name" #display-name: Ada Lovelace\n) <>
                 ~s(- button "Desktop notifications" #notifications [checked]\n) <>
                 ~s(- button "Save" #save\n) <>
                 ~s(- text: Saved\n)

      assert report["differences"] == []
      assert report["counts"] == %{}

      request!(endpoint, "fill", %{"target" => "display-name", "text" => "Grace Hopper"})
      request!(endpoint, "uncheck", %{"target" => "notifications"})
      report = request!(endpoint, "os_a11y", %{"format" => "tree"})

      assert [
               %{"role" => "text", "name" => "Profile", "native" => %{"control_type" => "Text"}},
               %{"role" => "text", "name" => "Display name (required)"},
               %{
                 "id" => "display-name",
                 "value" => "Grace Hopper",
                 "native" => %{"control_type" => "Edit"}
               },
               %{"id" => "notifications", "native" => %{"aria_role" => "switch"}} = switch,
               %{"id" => "save", "role" => "button"},
               %{"role" => "text", "name" => "Unsaved"}
             ] = report["nodes"]

      assert switch["checked"] == false
      assert report["differences"] == []

      # A headless window is never the foreground one: focus isn't compared.
      assert %{"compared" => false, "reason" => "UI Automation reports" <> _} = report["focus"]
    end)
  end
end
