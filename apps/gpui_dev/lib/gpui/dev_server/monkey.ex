defmodule GPUI.DevServer.Monkey do
  @moduledoc false
  # The decisions behind `mix gpui.monkey`, free of I/O: from a window's accessibility
  # tree (`aria_snapshot` with format "tree", string keys) and a seeded random state, the
  # next action to send to the app's inspector endpoint. The same seed and the same trees
  # give the same actions.

  @actionable ~w(button link checkbox switch radio tab option menuitem menuitemcheckbox
                 menuitemradio listitem treeitem textbox searchbox combobox slider
                 spinbutton cell row gridcell)
  @typing ~w(textbox searchbox combobox spinbutton)
  @keys ~w(tab shift-tab escape enter space up down left right home end backspace pageup pagedown)
  @texts [
    "hello",
    "Grace Hopper",
    "",
    " ",
    "0",
    "-1",
    "3.14159",
    "99999999999999999999",
    "café crème",
    "Ünïcödé ß",
    "日本語のテキスト",
    "😀🎉👍🏽",
    "مرحبا بالعالم",
    "שלום",
    "a\u0301e\u0301",
    "<script>alert(1)</script>",
    "'; DROP TABLE users; --",
    "%s %d {0} ${x}",
    "line one\nline two",
    "\t tabbed",
    "Zalgo z̷̢a̶l̵g̸o̴"
  ]

  defmodule Finding do
    @moduledoc false
    # How one instance's run ended: the `problem` that stopped it (nil: none), the
    # `failing` step (`%{index:, step:, reply:}`), what else there is to say about it
    # (`details`, such as the crash the launcher saw) or why it `ended` early without one.
    defstruct problem: nil, failing: nil, details: [], ended: nil

    @type t :: %__MODULE__{
            problem: String.t() | nil,
            failing: %{index: pos_integer(), step: map(), reply: term()} | nil,
            details: [String.t()],
            ended: String.t() | nil
          }
  end

  @type rng :: :rand.state()
  @type step :: %{required(String.t()) => term()}

  @doc "A random state from `seed` (any integer)."
  @spec seed(integer()) :: rng()
  def seed(seed) when is_integer(seed), do: :rand.seed_s(:exsss, {seed, 0x6D6F6E, 0x6B6579})

  @doc "Job `job`'s seed: distinct per job, the same for the same seed."
  @spec job_seed(integer(), pos_integer()) :: integer()
  def job_seed(seed, 1), do: seed
  def job_seed(seed, job), do: :erlang.phash2({seed, job}, 4_294_967_296)

  @doc """
  Runs jobs `1..jobs`: `launch.(job)` for job 1 alone, then for the others at once (the
  first instance compiles, and consolidates protocols, what the others then only load;
  started together they'd all write the same build files), then `drive.(launched)` for
  every job at once. Returns the drives' results in job order.
  """
  @spec run_jobs(pos_integer(), (pos_integer() -> launched), (launched -> result)) ::
          [result]
        when launched: term(), result: term()
  def run_jobs(jobs, launch, drive) do
    # As `mix gpui.smoke --jobs` launches its instances; every job at once, however many
    # schedulers there are.
    all_at_once = [timeout: :infinity, ordered: true, max_concurrency: jobs]
    first = launch.(1)

    rest =
      2..jobs//1
      |> Task.async_stream(launch, all_at_once)
      |> Enum.map(fn {:ok, launched} -> launched end)

    [first | rest]
    |> Task.async_stream(drive, all_at_once)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  @doc "A duration like `90`, `30s`, `5m` or `1h` in milliseconds."
  @spec parse_duration(String.t()) :: {:ok, pos_integer()} | {:error, String.t()}
  def parse_duration(text) do
    case Regex.run(~r/^\s*(\d+(?:\.\d+)?)\s*(ms|s|m|h)?\s*$/, text) do
      [_, number, unit] -> {:ok, round(String.to_float(float(number)) * unit_ms(unit))}
      [_, number] -> {:ok, round(String.to_float(float(number)) * 1_000)}
      nil -> {:error, "a duration is like 90 (seconds), 30s, 5m or 1h, not #{inspect(text)}"}
    end
  end

  defp float(number), do: if(String.contains?(number, "."), do: number, else: number <> ".0")
  defp unit_ms(""), do: 1_000
  defp unit_ms("ms"), do: 1
  defp unit_ms("s"), do: 1_000
  defp unit_ms("m"), do: 60_000
  defp unit_ms("h"), do: 3_600_000

  @doc """
  The elements of `nodes` an action may target: enabled, with a role that takes input, not
  matching any of `opts[:exclude]` (substrings of the id or name, case-insensitive, or
  `/regex/`). Each as `%{target:, role:, name:, options:, fenced:}`, in tree order;
  `target` is the `#id`, else role and exact name (with `nth` when several share them).

  A select's or combobox's options (`"options"`, `%{"label", "value"}`) are excluded the
  same way, by value or label: `options` are the labels of the others, to choose with
  `select_option`, and `fenced` says some were excluded, so nothing is typed or pressed
  into it (typing or arrow keys could land on one).
  """
  @spec candidates([map()], keyword()) :: [map()]
  def candidates(nodes, opts \\ []) do
    excluded = Enum.map(Keyword.get(opts, :exclude, []), &matcher/1)
    flat = flatten(nodes)

    flat
    |> Enum.with_index()
    |> Enum.zip(in_fenced(nodes, excluded, false))
    |> Enum.filter(fn {{node, _at}, in_fenced?} ->
      node["role"] in @actionable and node["enabled"] != false and addressable?(node) and
        not in_fenced?
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.reject(fn {node, _at} -> Enum.any?(excluded, & &1.(node)) end)
    |> Enum.map(fn {node, at} ->
      options = Enum.reject(node["options"] || [], &(&1["disabled"] == true))
      {fenced, allowed} = Enum.split_with(options, &excluded_option?(&1, excluded))

      %{
        target: target(node, at, flat),
        role: node["role"],
        name: node["name"],
        options: Enum.map(allowed, &option_arg/1),
        fenced: fenced != []
      }
    end)
  end

  # Whether each node of `flatten(nodes)` is inside a select with an excluded option: the
  # rows of its open list, which name its options by label alone, are no targets.
  defp in_fenced(nodes, excluded, inside) do
    Enum.flat_map(nodes, fn node ->
      [inside | in_fenced(node["children"] || [], excluded, inside or fenced?(node, excluded))]
    end)
  end

  # What `select_option` is given: the option's value, which tells apart options with one
  # label (it takes a value before a label), else its label.
  defp option_arg(%{"value" => value}) when is_binary(value) and value != "", do: value
  defp option_arg(option), do: to_string(option["label"])

  # An option is excluded by its value as an element is by its id, by its label as by its name.
  defp excluded_option?(option, excluded),
    do: Enum.any?(excluded, & &1.(%{"id" => option["value"], "name" => option["label"]}))

  # A target needs an id or a name to find the element again.
  defp addressable?(node), do: Enum.any?([node["id"], node["name"]], &(&1 not in [nil, ""]))

  defp flatten(nodes),
    do: Enum.flat_map(nodes, &[&1 | flatten(&1["children"] || [])])

  defp target(%{"id" => id}, _at, _flat) when is_binary(id) and id != "", do: id

  # Role and name, with which of the elements sharing them (in tree order) when several do.
  defp target(%{"role" => role} = node, at, flat) do
    name = node["name"]
    selector = %{"role" => role, "name" => name || "", "exact" => true}
    same? = &(&1["role"] == role and &1["name"] == name)

    case Enum.count(flat, same?) do
      1 -> selector
      _several -> Map.put(selector, "nth", flat |> Enum.take(at) |> Enum.count(same?))
    end
  end

  defp matcher("/" <> _ = pattern) do
    case GPUI.Inspector.Locator.regex(pattern) do
      %Regex{} = regex -> &(text_of(&1) |> Enum.any?(fn text -> Regex.match?(regex, text) end))
      nil -> matcher(String.trim(pattern, "/"))
    end
  end

  defp matcher(text) do
    text = String.downcase(text)
    &(text_of(&1) |> Enum.any?(fn field -> String.contains?(String.downcase(field), text) end))
  end

  defp text_of(node), do: Enum.filter([node["id"], node["name"]], &is_binary/1)

  @doc """
  The next action against a window whose accessibility tree is `nodes`: a step
  (`%{"cmd" => ..., "args" => ...}`) and the advanced random state. Options: `:exclude`
  (as `candidates/2`), `:window` (added to every step).
  """
  @spec next(rng(), [map()], keyword()) :: {step(), rng()}
  def next(rng, nodes, opts \\ []) do
    elements = candidates(nodes, opts)
    {roll, rng} = :rand.uniform_s(100, rng)

    {step, rng} =
      if elements != [] and roll <= 75,
        do: on_element(rng, elements),
        else: anywhere(rng, elements)

    {step |> spare_excluded(nodes, opts) |> with_window(opts[:window]), rng}
  end

  @doc "`count` actions in a row against the same tree, from `seed`."
  @spec plan(integer(), [map()], pos_integer(), keyword()) :: [step()]
  def plan(seed, nodes, count, opts \\ []) do
    {steps, _rng} =
      Enum.map_reduce(1..count, seed(seed), fn _n, rng -> next(rng, nodes, opts) end)

    steps
  end

  defp on_element(rng, elements) do
    {element, rng} = pick(rng, elements)
    {roll, rng} = :rand.uniform_s(100, rng)
    act_on(element, roll, rng)
  end

  # A select chooses among the options left to it; one with an excluded option gets only
  # pointer actions.
  defp act_on(%{options: [_ | _] = options, target: target}, roll, rng) when roll <= 30 do
    {option, rng} = pick(rng, options)
    {step("select_option", %{"target" => target, "option" => option}), rng}
  end

  defp act_on(%{fenced: true, target: target}, roll, rng), do: {pointer(roll, target), rng}

  defp act_on(element, roll, rng) do
    target = element.target

    cond do
      element.role in @typing and roll <= 50 ->
        {text, rng} = pick(rng, @texts)
        {step("fill", %{"target" => target, "text" => text}), rng}

      element.role in @typing and roll <= 65 ->
        {text, rng} = pick(rng, @texts)
        {step("type", %{"into" => target, "text" => text}), rng}

      element.role == "slider" and roll <= 50 ->
        {key, rng} = pick(rng, ~w(left right home end pageup pagedown))
        {step("press", %{"key" => key, "target" => target}), rng}

      roll <= 94 ->
        {pointer(roll, target), rng}

      true ->
        {key, rng} = pick(rng, @keys)
        {step("press", %{"key" => key, "target" => target}), rng}
    end
  end

  defp pointer(roll, target) when roll <= 80, do: step("click", %{"target" => target})
  defp pointer(roll, target) when roll <= 88, do: step("dblclick", %{"target" => target})
  defp pointer(_roll, target), do: step("click", %{"target" => target, "button" => "right"})

  defp anywhere(rng, elements) do
    {roll, rng} = :rand.uniform_s(100, rng)

    cond do
      roll <= 45 ->
        {key, rng} = pick(rng, @keys)
        {step("press", %{"key" => key}), rng}

      roll <= 70 and elements != [] ->
        {element, rng} = pick(rng, elements)
        {dy, rng} = :rand.uniform_s(601, rng)
        {step("scroll", %{"target" => element.target, "dx" => 0, "dy" => dy - 301}), rng}

      roll <= 85 and length(elements) > 1 ->
        {from, rng} = pick(rng, elements)
        {to, rng} = pick(rng, elements)
        {step("drag", %{"from" => from.target, "to" => to.target}), rng}

      true ->
        {width, rng} = :rand.uniform_s(1_081, rng)
        {height, rng} = :rand.uniform_s(761, rng)
        {step("resize", %{"width" => width + 319, "height" => height + 239}), rng}
    end
  end

  # A key without a target acts on what has keyboard focus (Tab may have put it there):
  # never an excluded element, which Tab leaves instead, nor a select with an excluded
  # option, whose list Escape closes without choosing.
  defp spare_excluded(%{"cmd" => "press", "args" => %{"key" => key} = args} = step, nodes, opts)
       when key not in ~w(tab shift-tab escape) and not is_map_key(args, "target") do
    excluded = Enum.map(Keyword.get(opts, :exclude, []), &matcher/1)
    focused = nodes |> flatten() |> Enum.find(&(&1["focused"] == true))

    cond do
      focused == nil -> step
      Enum.any?(excluded, & &1.(focused)) -> put_in(step, ["args", "key"], "tab")
      fenced?(focused, excluded) -> put_in(step, ["args", "key"], "escape")
      true -> step
    end
  end

  defp spare_excluded(step, _nodes, _opts), do: step

  defp fenced?(node, excluded),
    do: Enum.any?(node["options"] || [], &excluded_option?(&1, excluded))

  defp pick(rng, list) do
    {n, rng} = :rand.uniform_s(length(list), rng)
    {Enum.at(list, n - 1), rng}
  end

  defp step(cmd, args), do: %{"cmd" => cmd, "args" => args}

  defp with_window(step, nil), do: step
  defp with_window(step, window), do: put_in(step, ["args", "window"], window)

  @doc """
  The commands that reproduce a run of `mix gpui.monkey` (its parsed `opts`, for the app
  in `app_dir`, from `seed`): replaying the `flow` it wrote with `mix gpui.smoke` (none
  without a flow) and running it again from the same seed. Both launch the app as the run
  did (`--command`, `--env`); the second also sets it up (`--setup`; the flow begins
  with those steps) and chooses actions as it did (`--exclude`, `--window`, `--jobs`).
  """
  @spec reproduce(keyword(), Path.t(), integer(), Path.t() | nil) :: [String.t()]
  def reproduce(opts, app_dir, seed, flow) do
    launch =
      for {key, value} <- opts, key in [:command, :env], do: ["--#{key}", value]

    choice =
      for {key, value} <- opts,
          key in [:setup, :exclude, :window, :jobs],
          do: ["--#{key}", value]

    smoke = ["mix", "gpui.smoke", flow, "--headless", "--cwd", app_dir, launch]
    monkey = ["mix", "gpui.monkey", app_dir, "--seed", seed, choice, launch]

    for command <- if(flow, do: [smoke, monkey], else: [monkey]),
        do: command |> List.flatten() |> Enum.map_join(" ", &shell_word/1)
  end

  # A word as a POSIX shell reads it back.
  defp shell_word(word) do
    word = to_string(word)

    if word =~ ~r{\A[\w@%+=:,./-]+\z},
      do: word,
      else: "'" <> String.replace(word, "'", ~S('\'')) <> "'"
  end

  @doc """
  What makes a run stop after a step, or nil: the app exited, a command hung, the
  app's health (`health` reply, string keys) shows a dead process, or errors were logged
  (`logs` entries since the run's mark).
  """
  @spec problem(map()) :: nil | String.t()
  def problem(%{exited: exited}) when is_binary(exited), do: "the app exited: #{exited}"

  def problem(%{reply: {:error, "no answer from the app: :timeout"}, cmd: cmd}),
    do: "#{cmd} hung: the app didn't answer in time"

  def problem(%{health: %{} = health, errors: errors}) do
    dead =
      for name <- ~w(runtime session display),
          not match?(%{"alive" => true}, health[name]),
          do: name

    cond do
      dead != [] -> "the #{Enum.join(dead, ", ")} process died"
      errors != [] -> "#{length(errors)} error(s) logged, first: #{first_message(errors)}"
      true -> nil
    end
  end

  def problem(%{health: {:error, message}}), do: "health unreadable: #{message}"
  def problem(_fine), do: nil

  defp first_message([%{"message" => message} | _]), do: message
  defp first_message([other | _]), do: inspect(other)
end
