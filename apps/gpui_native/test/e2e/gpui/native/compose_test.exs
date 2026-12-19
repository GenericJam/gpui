defmodule GPUI.Native.ComposeE2ETest do
  # An input method's composition (marked text, its commit, cancelling it, dead keys),
  # driven through the inspector into each kind of text field of a real window.
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop
  alias GPUI.TestSupport.Desktop.HeadlessProcess
  alias GPUI.Text.Buffer

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]
  import HeadlessProcess, only: [request!: 2, request!: 3]

  @moduletag :e2e
  @moduletag timeout: 90_000

  setup context do
    endpoint =
      Path.join(System.tmp_dir!(), "gpui-compose-#{System.unique_integer([:positive])}.json")

    System.put_env("GPUI_INSPECT_FILE", endpoint)
    Application.put_env(:gpui, :inspect, true)

    on_exit(fn ->
      Application.delete_env(:gpui, :inspect)
      System.delete_env("GPUI_INSPECT_FILE")
      File.rm(endpoint)
    end)

    Desktop.setup(context, [])
  end

  defmodule FieldsView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-4 gap-3 bg-white text-black">
        <text_input id="title" class="w-[300px] h-[32px]" value={assigns.title} phx-change="title" />
        <div class="flex w-[300px]">
          <GPUI.UI.input id="name" label="Name" value={assigns.name} phx-change="name" />
        </div>
        <div class="flex w-[300px]">
          <GPUI.UI.input
            id="notes"
            label="Notes"
            value={assigns.notes}
            multiline={true}
            max_lines={3}
            phx-change="notes"
          />
        </div>
        <text_surface
          id="body"
          class="w-[300px] h-[60px] p-2"
          buffer={assigns.buffer}
          phx-transaction="body"
          phx-selection-change="body-selection"
        />
        <text id="ticks">Ticks: {assigns.ticks}</text>
      </div>
      """
    end

    # Each change the view hears, in order.
    @impl GPUI.View
    def handle_event(field, %{value: value}, assigns) when field in ~w(title name notes),
      do:
        {:noreply,
         %{assigns | String.to_existing_atom(field) => value, changes: assigns.changes ++ [value]}}

    def handle_event("body", _transaction, assigns) do
      {:ok, %{text: text}} = Buffer.snapshot(assigns.buffer)
      {:noreply, %{assigns | changes: assigns.changes ++ [text]}}
    end

    def handle_event("body-selection", _selection, assigns),
      do: {:noreply, %{assigns | selections: assigns.selections + 1}}

    # A render for something else while text is being composed.
    @impl GPUI.View
    def handle_info(:tick, assigns), do: {:noreply, %{assigns | ticks: assigns.ticks + 1}}
  end

  defmodule FieldsApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{buffer: buffer}) do
      {:ok,
       [
         window "GPUI Compose E2E #{System.unique_integer([:positive])}" do
           size(420, 360)

           root(FieldsView,
             title: "",
             name: "",
             notes: "",
             buffer: buffer,
             ticks: 0,
             changes: [],
             selections: 0
           )
         end
       ]}
    end
  end

  setup %{desktop: desktop} do
    {:ok, buffer} = Buffer.new("ab")
    runtime = start_runtime!(desktop, app: FieldsApp, args: %{buffer: buffer})
    Inspector.settle(runtime)
    %{runtime: runtime, buffer: buffer}
  end

  defp changes(runtime), do: Inspector.assigns(runtime).changes

  defp value(runtime, id), do: hd(Inspector.find(runtime, test_id: id)).value

  # A render for something else (the view's own value unchanged) keeps the composition.
  defp tick(runtime) do
    [%{id: window_id} | _] = GPUI.Runtime.snapshot!(runtime).windows
    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :tick)
    Inspector.settle(runtime)
  end

  for {field, kind} <- [title: "text_input", name: "UI.input", notes: "multi-line UI.input"] do
    @field Atom.to_string(field)

    test "a #{kind} shows marked text, hears only its commit, and a cancel restores it",
         %{runtime: runtime} do
      # Marked text appears in the field, in its value, but the view isn't told.
      assert %{value: "にほん"} = Inspector.compose(runtime, @field, "にほん")
      tick(runtime)
      assert value(runtime, @field) == "にほん"
      assert %{value: "にほん"} = Inspector.compose(runtime, @field, "にほん", selection: {0, 2})
      assert changes(runtime) == []

      # Committed: the conversion replaces it and the view hears it once.
      assert %{value: "日本"} = Inspector.compose(runtime, @field, "日本", commit: true)
      assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:changes], equals: ["日本"])

      # Cancelled: the field shows what it did before; the view hears nothing.
      assert %{value: "日本か"} = Inspector.compose(runtime, @field, "か")
      assert %{value: "日本"} = Inspector.compose(runtime, @field, nil, cancel: true)
      tick(runtime)
      assert value(runtime, @field) == "日本"
      assert changes(runtime) == ["日本"]

      # Kept as marked: the marked text is the commit.
      Inspector.compose(runtime, @field, "えき")
      assert %{value: "日本えき"} = Inspector.compose(runtime, @field, nil, commit: true)

      # A dead key: the accent shows marked until the next key, then the view hears é.
      assert %{value: "日本えき´"} = Inspector.compose(runtime, @field, "´", dead_keys: true)
      assert %{value: "日本えき"} = Inspector.compose(runtime, @field, nil, cancel: true)
      assert %{value: "日本えきé"} = Inspector.compose(runtime, @field, "´e", dead_keys: true)

      assert %{pass: true} =
               Inspector.expect(runtime, nil,
                 assigns: [:changes],
                 equals: ["日本", "日本えき", "日本えきé"]
               )

      assert Inspector.assigns(runtime)[unquote(field)] == "日本えきé"
    end
  end

  test "a text_surface's buffer gets the commit as one transaction, a cancel none",
       %{runtime: runtime, buffer: buffer} do
    Inspector.focus(runtime, "body")
    selections = Inspector.assigns(runtime).selections

    # While composing, the buffer (text and selection) hears nothing, renders or not.
    Inspector.compose(runtime, "body", "n")
    tick(runtime)
    Inspector.compose(runtime, "body", "にほん")
    tick(runtime)
    assert %{changes: [], selections: ^selections} = Inspector.assigns(runtime)
    assert {:ok, %{text: "ab"}} = Buffer.snapshot(buffer)

    Inspector.compose(runtime, "body", "日本", commit: true)
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:changes], equals: ["日本ab"])
    assert {:ok, %{text: "日本ab"}} = Buffer.snapshot(buffer)

    Inspector.compose(runtime, "body", "か")
    Inspector.compose(runtime, "body", nil, cancel: true)
    Inspector.compose(runtime, "body", "´e", dead_keys: true)

    assert %{pass: true} =
             Inspector.expect(runtime, nil, assigns: [:changes], equals: ["日本ab", "日本éab"])

    assert {:ok, %{text: "日本éab"}} = Buffer.snapshot(buffer)
  end

  test "composing needs something focused that takes text", %{runtime: runtime} do
    assert_raise ArgumentError, ~r/no_text_input/, fn ->
      Inspector.compose(runtime, "ticks", "x")
    end

    Inspector.compose(runtime, "title", "x", commit: true)

    assert_raise ArgumentError, ~r/nothing_composed/, fn ->
      Inspector.compose(runtime, "title", nil, cancel: true)
    end
  end

  # A headless app (its own OS process), over the endpoint as `mix gpui.inspect` and MCP
  # drive it.
  @tag timeout: 240_000
  test "a headless app composes over the endpoint as a shown one does" do
    id = System.unique_integer([:positive])
    tmp = Path.join(System.tmp_dir!(), "gpui-compose-headless-#{id}")
    on_exit(fn -> File.rm_rf(tmp) end)
    wire = HeadlessProcess.start!("GPUI Compose Headless E2E #{id}", tmp)
    compose = &request!(wire, "compose", Map.put(&1, "target", "note"))

    request!(wire, "settle")
    assert %{"headless" => true} = request!(wire, "capabilities")
    assert %{"value" => "にほん"} = compose.(%{"text" => "にほん", "selection" => [0, 2]})
    assert %{"note" => ""} = request!(wire, "assigns")
    assert %{"value" => "日本"} = compose.(%{"text" => "日本", "commit" => true})
    assert %{"value" => "日本か"} = compose.(%{"text" => "か"})
    assert %{"value" => "日本"} = compose.(%{"cancel" => true})
    assert %{"value" => "日本é"} = compose.(%{"text" => "´e", "dead_keys" => true})

    assert %{"pass" => true} =
             request!(wire, "expect", %{"assigns" => ["note"], "equals" => "日本é"})
  end
end
