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

  test "jobs: the first launches alone, the rest once it is up, then all are driven at once" do
    {:ok, events} = Agent.start_link(fn -> [] end)
    record = fn event -> Agent.update(events, &[event | &1]) end
    # More jobs than schedulers: every one still runs at once.
    jobs = System.schedulers_online() + 2
    test = self()

    launch = fn job ->
      record.({:launch, job})
      # A first instance compiling the app.
      if job == 1, do: Process.sleep(100)
      record.({:up, job})
      {:target, job}
    end

    drive = fn {:target, job} ->
      record.({:drive, job})
      send(test, {:driving, job, self()})

      receive do
        :stop -> job * 10
      end
    end

    run = Task.async(fn -> Monkey.run_jobs(jobs, launch, drive) end)

    # Every job is being driven before any stops.
    drivers =
      for _job <- 1..jobs do
        assert_receive {:driving, _job, pid}, 2_000
        pid
      end

    Enum.each(drivers, &send(&1, :stop))
    assert Task.await(run) == Enum.map(1..jobs, &(&1 * 10))

    order = events |> Agent.get(&Enum.reverse/1) |> Enum.with_index() |> Map.new()
    others = for job <- 2..jobs, do: order[{:launch, job}]
    assert order[{:up, 1}] < Enum.min(others)

    last_up = Enum.max(for job <- 1..jobs, do: order[{:up, job}])
    assert last_up < Enum.min(for job <- 1..jobs, do: order[{:drive, job}])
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

  test "no key without a target reaches an excluded element that has keyboard focus" do
    nodes = [
      %{"role" => "slider", "name" => "Delete after (days)", "id" => "delete", "focused" => true}
    ]

    untargeted = fn plan ->
      for %{"cmd" => "press", "args" => args} <- plan,
          not Map.has_key?(args, "target"),
          do: args["key"]
    end

    keys = Enum.uniq(untargeted.(Monkey.plan(9, nodes, 400, exclude: ["delete"])))
    assert keys -- ~w(tab shift-tab escape) == []
    assert "tab" in keys
    assert "enter" in untargeted.(Monkey.plan(9, nodes, 400))
    assert "up" in untargeted.(Monkey.plan(9, nodes, 400))
  end

  # A select as `aria_snapshot` (format "tree") describes it: its options while closed.
  @source %{
    "role" => "combobox",
    "name" => "Source",
    "id" => "source",
    "value" => "file",
    "options" => [
      %{"label" => "File", "value" => "file"},
      %{"label" => "Webcam", "value" => "webcam"},
      %{"label" => "Screen", "value" => "screen"},
      %{"label" => "Archive", "value" => "archive", "disabled" => true}
    ]
  }

  test "an excluded option is never chosen, and nothing is typed or keyed into its select" do
    for exclude <- [["webcam"], ["/^Web/"]] do
      plan = Monkey.plan(11, [@source], 400, exclude: exclude)

      refute Enum.any?(
               plan,
               &(&1["cmd"] in ~w(fill type press) and
                   Map.take(&1["args"], ~w(target into)) != %{})
             )

      chosen = for %{"cmd" => "select_option", "args" => args} <- plan, do: args["option"]
      assert Enum.sort(Enum.uniq(chosen)) == ["file", "screen"]
    end

    # Without the exclusion every enabled option is chosen, and the select gets typing.
    plan = Monkey.plan(11, [@source], 400)
    chosen = for %{"cmd" => "select_option", "args" => args} <- plan, do: args["option"]
    assert Enum.sort(Enum.uniq(chosen)) == ["file", "screen", "webcam"]
    assert Enum.any?(plan, &(&1["cmd"] in ~w(fill type)))
  end

  test "options sharing a label are chosen by value, so an excluded one isn't reached by its label" do
    select =
      Map.put(@source, "options", [
        %{"label" => "Camera", "value" => "webcam"},
        %{"label" => "Camera", "value" => "fake"}
      ])

    chosen =
      for %{"cmd" => "select_option", "args" => args} <-
            Monkey.plan(17, [select], 300, exclude: ["webcam"]),
          uniq: true,
          do: args["option"]

    assert chosen == ["fake"]
  end

  test "the rows of an open list of a select with an excluded option are no targets" do
    rows = [
      %{"role" => "option", "name" => "Camera"},
      %{"role" => "option", "name" => "File"}
    ]

    nodes = [Map.put(@source, "children", rows), %{"role" => "button", "name" => "Other"}]
    targets = Enum.map(Monkey.candidates(nodes, exclude: ["webcam"]), & &1.target)

    assert targets == ["source", %{"role" => "button", "name" => "Other", "exact" => true}]

    # Without the exclusion its rows are targets like any option.
    assert length(Monkey.candidates(nodes)) == 4
  end

  test "a key without a target closes the list of a focused select with an excluded option" do
    nodes = [Map.put(@source, "focused", true)]

    keys =
      for %{"cmd" => "press", "args" => args} <- Monkey.plan(13, nodes, 400, exclude: ["webcam"]),
          not Map.has_key?(args, "target"),
          uniq: true,
          do: args["key"]

    assert keys -- ~w(tab shift-tab escape) == []
    assert "escape" in keys
  end

  test "the reproduce commands launch and set up the app and choose actions as the run did" do
    opts = [
      setup: "/apps/cam/smoke/seed data.json",
      exclude: "Webcam",
      command: "mix run --no-halt",
      env: "CAMERA=fake",
      env: "DATA_DIR=/tmp/scratch data",
      window: 2,
      duration: "2m"
    ]

    assert Monkey.reproduce(opts, "/apps/cam", 42, "/out/flow.json") == [
             "mix gpui.smoke /out/flow.json --headless --cwd /apps/cam " <>
               "--command 'mix run --no-halt' --env CAMERA=fake --env 'DATA_DIR=/tmp/scratch data'",
             "mix gpui.monkey /apps/cam --seed 42 --setup '/apps/cam/smoke/seed data.json' " <>
               "--exclude Webcam --window 2 " <>
               "--command 'mix run --no-halt' --env CAMERA=fake --env 'DATA_DIR=/tmp/scratch data'"
           ]

    assert Monkey.reproduce([exclude: "it's"], "/a", 1, nil) == [
             ~S(mix gpui.monkey /a --seed 1 --exclude 'it'\''s')
           ]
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
