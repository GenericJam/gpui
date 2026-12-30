defmodule GPUI.Remote.SessionTest do
  use ExUnit.Case, async: true

  alias GPUI.Remote.Session

  defmodule StuckView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <text>Stuck</text>
      """
    end

    @impl GPUI.View
    def handle_event("hang", _event, _assigns), do: Process.sleep(:infinity)
  end

  defmodule StuckApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args), do: {:ok, [window("Stuck", do: root(StuckView))]}
  end

  @tag :capture_log
  test "a hosted session whose callback never returns ends and is cleaned up" do
    opts = [app: StuckApp, args: [], session_id: "stuck", ttl: :infinity, request_limit: 4]

    tree =
      start_supervised!(%{
        id: :tree,
        start: {Session.Supervisor, :start_link, [opts]},
        restart: :temporary,
        type: :supervisor
      })

    monitor = Process.monitor(tree)
    {:ok, route} = Session.route(tree)
    assert {:ok, %{session_id: "stuck"}} = Session.call(route, :mount)

    event = %{type: :click, window_id: 1, event: "hang"}
    assert {:error, {:session_unavailable, _reason}} = Session.call(route, {:event, event})
    assert_receive {:DOWN, ^monitor, :process, ^tree, _reason}, 5_000
  end
end
