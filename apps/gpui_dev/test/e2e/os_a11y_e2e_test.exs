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
  # line) has no accessibility node: plain `<text>` has no id or role. The text box keeps
  # "Display name" as its name.
  @unexposed ["Profile", "Display name (required)", "Saved"]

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

  defp missing(report),
    do:
      for(
        %{"kind" => "missing", "element" => %{"name" => name}} <- report["differences"],
        do: name
      )

  test "UI Automation follows the form; its text runs aren't exposed" do
    with_form("form", true, fn endpoint ->
      report = request!(endpoint, "os_a11y")

      assert %{"platform" => "windows", "api" => "uia", "window" => "Controlled Form"} = report

      assert report["snapshot"] ==
               ~s(- textbox "Display name" #display-name: Ada Lovelace\n) <>
                 ~s(- button "Desktop notifications" #notifications [checked]\n) <>
                 ~s(- button "Save" #save\n)

      assert missing(report) == @unexposed
      assert report["counts"] == %{"missing" => 3}

      request!(endpoint, "fill", %{"target" => "display-name", "text" => "Grace Hopper"})
      request!(endpoint, "uncheck", %{"target" => "notifications"})
      report = request!(endpoint, "os_a11y", %{"format" => "tree"})

      assert [
               %{
                 "id" => "display-name",
                 "value" => "Grace Hopper",
                 "native" => %{"control_type" => "Edit"}
               },
               %{"id" => "notifications", "native" => %{"aria_role" => "switch"}} = switch,
               %{"id" => "save", "role" => "button"}
             ] = report["nodes"]

      assert switch["checked"] == false
      assert report["counts"] == %{"missing" => 3}

      # A headless window is never the foreground one: focus isn't compared.
      assert %{"compared" => false, "reason" => "UI Automation reports" <> _} = report["focus"]
    end)
  end
end
