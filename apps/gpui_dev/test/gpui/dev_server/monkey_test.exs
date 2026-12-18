defmodule GPUI.DevServer.MonkeyTest do
  use ExUnit.Case, async: true

  alias GPUI.DevServer.Monkey

  # A window as `aria_snapshot` (format "tree") describes it over the wire.
  @nodes [
    %{
      "role" => "dialog",
      "name" => "Profile",
      "children" => [
        %{"role" => "textbox", "name" => "Display name", "id" => "display-name"},
        %{"role" => "switch", "name" => "Notifications", "id" => "notifications"},
        %{"role" => "button", "name" => "Save", "id" => "save"},
        %{"role" => "button", "name" => "Delete account", "id" => "delete"},
        %{"role" => "button", "name" => "Archived", "enabled" => false, "id" => "archived"},
        %{"role" => "text", "name" => "Saved"},
        %{"role" => "listitem", "name" => "Row"},
        %{"role" => "listitem", "name" => "Row"}
      ]
    }
  ]

  test "the same seed plans the same actions against the same window; another seed doesn't" do
    plan = Monkey.plan(42, @nodes, 60)

    assert plan == Monkey.plan(42, @nodes, 60)
    refute plan == Monkey.plan(43, @nodes, 60)
    assert length(Enum.uniq_by(plan, & &1["cmd"])) > 3
  end

  test "jobs get distinct seeds that stay the same for the same run seed" do
    assert Monkey.job_seed(42, 1) == 42
    assert Monkey.job_seed(42, 2) == Monkey.job_seed(42, 2)
    refute Monkey.job_seed(42, 2) in [42, Monkey.job_seed(42, 3), Monkey.job_seed(43, 2)]
  end

  test "only enabled elements that take input are targets, by id, else role, name and nth" do
    targets = Enum.map(Monkey.candidates(@nodes), & &1.target)

    assert targets == [
             "display-name",
             "notifications",
             "save",
             "delete",
             %{"role" => "listitem", "name" => "Row", "exact" => true, "nth" => 0},
             %{"role" => "listitem", "name" => "Row", "exact" => true, "nth" => 1}
           ]
  end

  test "excluded elements are never acted on, by text or /regex/ on id or name" do
    for exclude <- [["delete"], ["ACCOUNT"], ["/^del/"]] do
      plan = Monkey.plan(7, @nodes, 300, exclude: exclude)

      refute Enum.any?(
               plan,
               &(&1["args"]
                 |> Map.take(~w(target from to))
                 |> Map.values()
                 |> Enum.member?("delete"))
             )
    end
  end

  test "Enter and Space never act on an excluded element that has keyboard focus" do
    nodes = [
      %{"role" => "button", "name" => "Delete account", "id" => "delete", "focused" => true}
    ]

    for step <- Monkey.plan(9, nodes, 400, exclude: ["delete"]),
        step["cmd"] == "press",
        do:
          refute(
            step["args"]["key"] in ~w(enter space) and not Map.has_key?(step["args"], "target")
          )

    assert Enum.any?(Monkey.plan(9, nodes, 400), &(&1["args"]["key"] in ~w(enter space)))
  end

  test "actions fit the element: text goes into text boxes, every step names the window" do
    plan = Monkey.plan(3, @nodes, 300, window: 2)

    for %{"cmd" => cmd, "args" => args} <- plan, cmd in ~w(fill type) do
      assert (args["target"] || args["into"]) == "display-name"
      assert is_binary(args["text"])
    end

    assert Enum.all?(plan, &(&1["args"]["window"] == 2))

    assert Enum.any?(
             plan,
             &(&1["cmd"] in ~w(fill type) and String.match?(&1["args"]["text"], ~r/[^\x00-\x7F]/u))
           )
  end

  test "a window with nothing to act on still gets keys, resizes or nothing aimed at elements" do
    plan = Monkey.plan(5, [%{"role" => "text", "name" => "Empty"}], 50)
    assert Enum.all?(plan, &(&1["cmd"] in ~w(press resize)))
  end

  test "durations read as seconds, or with a unit" do
    assert Monkey.parse_duration("90") == {:ok, 90_000}
    assert Monkey.parse_duration("30s") == {:ok, 30_000}
    assert Monkey.parse_duration("5m") == {:ok, 300_000}
    assert Monkey.parse_duration("1.5h") == {:ok, 5_400_000}
    assert {:error, _} = Monkey.parse_duration("soon")
  end

  test "what stops a run: an exit, a hang, a dead process or a logged error" do
    alive = %{"alive" => true}
    healthy = %{"runtime" => alive, "session" => alive, "display" => alive}

    assert Monkey.problem(%{cmd: "click", reply: {:ok, %{}}, health: healthy, errors: []}) == nil

    assert Monkey.problem(%{
             cmd: "click",
             reply: {:error, "timed out waiting for save to be visible"},
             health: healthy,
             errors: []
           }) == nil

    assert Monkey.problem(%{exited: "the app exited (exit status 134)"}) =~ "the app exited"

    assert Monkey.problem(%{cmd: "fill", reply: {:error, "no answer from the app: :timeout"}}) ==
             "fill hung: the app didn't answer in time"

    assert Monkey.problem(%{
             cmd: "click",
             reply: {:ok, %{}},
             health: %{healthy | "session" => %{"alive" => false}},
             errors: []
           }) == "the session process died"

    assert Monkey.problem(%{
             cmd: "click",
             reply: {:ok, %{}},
             health: healthy,
             errors: [%{"message" => "boom"}, %{"message" => "again"}]
           }) == "2 error(s) logged, first: boom"
  end
end
