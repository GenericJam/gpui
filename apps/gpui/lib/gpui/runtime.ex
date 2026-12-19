defmodule GPUI.Runtime do
  @moduledoc """
  Primary application-facing process API for one GPUI application and display.

  A runtime starts the renderer-independent `GPUI.Session`, owns the configured
  `GPUI.Display`, synchronizes authoritative snapshots, drains strict typed
  display events, and publishes completed updates to subscribers. Applications
  normally supervise their `GPUI.Application`, whose child specification starts
  this process; direct `GPUI.Session` use is reserved for remote hosting and
  custom display infrastructure.

  Use this module for application operations such as snapshots, resources,
  dynamic windows, view messages, subscriptions, and frame barriers.

  ## Options

    * `:app` - required `GPUI.Application` module;
    * `:args` - application mount argument, defaulting to `[]`;
    * `:display` - display module, defaulting to `GPUI.Display.Native`;
    * `:display_opts` - options passed to the display;
    * `:poll_interval` - positive milliseconds or `nil` to disable polling,
      defaulting to `16`;
    * `:name` - optional runtime process name.
  """

  use GenServer
  use GPUI.Display.FrameAPI

  require Logger

  @call_timeout 5_000
  @capture_timeout 30_000
  # Display callbacks the runtime forwards (for `GPUI.Inspector`, and streams).
  @display_calls [
    :open_stream,
    :inspect_layout,
    :inject_input,
    :inspect_window,
    :capture_window,
    :native_ui,
    :clock,
    :environment,
    :observe_input,
    :frame_times,
    :os_accessibility
  ]
  @event_history_limit 1_000
  @sync_retry_interval 50

  @type display_error ::
          {:display_start_failed, term()}
          | {:display_sync_failed, term()}
          | {:display_drain_failed, term()}
          | {:display_inject_failed, term()}

  @type error :: GPUI.Session.operation_error() | GPUI.Session.topology_error() | display_error()

  @type state :: %{
          application: module(),
          identity: GPUI.Application.Identity.t() | nil,
          session: pid(),
          display: pid(),
          display_module: module(),
          events: [map()],
          poll_interval: pos_integer() | nil,
          revision: non_neg_integer(),
          subscribers: %{pid() => reference()},
          unsynchronized?: boolean()
        }

  @doc "Starts a runtime linked to the caller."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    with {:ok, _poll_interval} <- GPUI.Display.Polling.interval(opts) do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))
    end
  end

  @doc "Returns stable runtime topology and synchronization information."
  @spec info(GenServer.server()) :: map()
  def info(runtime), do: GenServer.call(runtime, :info, @call_timeout)

  @doc "Returns the runtime session's declarative windows."
  @spec windows(GenServer.server()) :: [GPUI.WindowSpec.t()]
  def windows(runtime), do: GenServer.call(runtime, :windows, @call_timeout)

  @doc "Returns the current authoritative session snapshot."
  @spec snapshot(GenServer.server()) :: {:ok, GPUI.Snapshot.t()} | {:error, error()}
  def snapshot(runtime) do
    GenServer.call(runtime, :snapshot, @call_timeout)
  end

  @doc "Returns the current authoritative session snapshot or raises when rendering fails."
  @spec snapshot!(GenServer.server()) :: GPUI.Snapshot.t()
  def snapshot!(runtime) do
    case snapshot(runtime) do
      {:ok, snapshot} -> snapshot
      {:error, reason} -> raise GPUI.Runtime.Error, operation: :snapshot, reason: reason
    end
  end

  @doc "Returns the bounded history of handled display events."
  @spec events(GenServer.server()) :: [map()]
  def events(runtime), do: GenServer.call(runtime, :events, @call_timeout)

  @doc "Drains display events, applies them to the session, and synchronizes the result."
  @spec drain_events(GenServer.server()) :: {:ok, [map()]} | {:error, error()}
  def drain_events(runtime), do: GenServer.call(runtime, :drain_events, @call_timeout)

  @doc "Adds a keyed declarative window and synchronizes it to the display."
  @spec open_window(GenServer.server(), GPUI.WindowSpec.t()) ::
          {:ok, pos_integer(), GPUI.Snapshot.t()} | {:error, GPUI.Session.topology_error()}
  def open_window(runtime, window),
    do: GenServer.call(runtime, {:open_window, window}, @call_timeout)

  @doc "Closes a declarative window by key or session ID and synchronizes the display."
  @spec close_window(GenServer.server(), GPUI.WindowSpec.key() | pos_integer()) ::
          {:ok, GPUI.Snapshot.t()} | {:error, GPUI.Session.topology_error()}
  def close_window(runtime, window),
    do: GenServer.call(runtime, {:close_window, window}, @call_timeout)

  @doc "Stores a session resource and synchronizes the resulting snapshot."
  @spec put_resource(GenServer.server(), String.Chars.t(), map()) :: :ok | {:error, error()}
  def put_resource(runtime, id, resource),
    do: GenServer.call(runtime, {:put_resource, id, resource}, @call_timeout)

  @doc """
  Stores many session resources (`id => resource`) and synchronizes the resulting snapshot
  once: an app's icon set installed in one step rather than a display update per icon.
  """
  @spec put_resources(GenServer.server(), %{optional(String.Chars.t()) => map()}) ::
          :ok | {:error, error()}
  def put_resources(runtime, resources) when is_map(resources),
    do: GenServer.call(runtime, {:put_resources, resources}, @call_timeout)

  @doc "Drops a session resource and synchronizes the resulting snapshot."
  @spec drop_resource(GenServer.server(), String.Chars.t()) :: :ok | {:error, error()}
  def drop_resource(runtime, id),
    do: GenServer.call(runtime, {:drop_resource, id}, @call_timeout)

  @doc """
  Opens a streamed image resource: live video or camera frames that every
  `<img raster={GPUI.ResourceRef.new(id, :raster)}>` shows in place, pushed with
  `GPUI.Stream.push/3` from any process without replacing a resource or rendering a view
  per frame (see `GPUI.Stream`).

  `opts` are the frames' default layout: `:format` (`:jpeg`, the default, `:rgba`,
  `:bgra`, `:nv12` or `:yuy2`), `:width` and `:height` (pixels, for raw formats) and
  `:stride` (bytes from one row to the next, for padded rows). The stream lives until
  `GPUI.Stream.close/1`, until its owner exits (the calling process, or the `:owner`
  pid) or until the runtime stops; opening an id that is streaming closes the old
  stream. Displays without streams return `{:error, :unsupported}`.
  """
  @spec stream_resource(GenServer.server(), String.Chars.t(), keyword()) ::
          {:ok, GPUI.Stream.t()} | {:error, term()}
  def stream_resource(runtime, id, opts \\ []),
    do:
      GenServer.call(
        runtime,
        {:display_call, :open_stream, [to_string(id), Keyword.put_new(opts, :owner, self())]},
        @call_timeout
      )

  @doc "Validates and dispatches one explicit typed event and synchronizes the resulting snapshot."
  @spec dispatch_event(GenServer.server(), map()) ::
          {:ok, map(), GPUI.Snapshot.t()} | {:error, error()}
  def dispatch_event(runtime, event),
    do: GenServer.call(runtime, {:dispatch_event, event}, @call_timeout)

  @doc """
  Delivers an OTP message to a window's root view and synchronizes the display.

  Returns once the display holds the view's new tree; a native window draws it on its
  next frame, and `await_frame/3` waits for that frame. `GPUI.Inspector` reads (`find`,
  `layout`, `aria_snapshot`, ...) wait for it themselves, so one made right after this
  returns sees what the view rendered.
  """
  @spec send_view(GenServer.server(), pos_integer(), term()) ::
          {:ok, GPUI.Snapshot.t()} | {:error, error()}
  def send_view(runtime, window_id, message),
    do: GenServer.call(runtime, {:send_view, window_id, message}, @call_timeout)

  @doc "Rerenders every window from its current module and assigns, then synchronizes the display."
  @spec refresh(GenServer.server()) :: {:ok, GPUI.Snapshot.t()} | {:error, error()}
  def refresh(runtime), do: GenServer.call(runtime, :refresh, @call_timeout)

  @doc "Injects an event into the active display queue without dispatching it immediately."
  @spec inject_event(GenServer.server(), map()) :: {:ok, term()} | {:error, error()}
  def inject_event(runtime, event),
    do: GenServer.call(runtime, {:inject_event, event}, @call_timeout)

  @doc "Requests a display frame for the current snapshot without changing application state."
  @spec request_frame(GenServer.server()) :: :ok | {:error, error()}
  def request_frame(runtime), do: GenServer.call(runtime, :request_frame, @call_timeout)

  @doc "Subscribes the calling process to synchronized runtime updates."
  @spec subscribe(GenServer.server()) :: :ok
  def subscribe(runtime), do: GenServer.call(runtime, :subscribe, @call_timeout)

  @doc """
  Subscribes the calling process to synchronized runtime updates and returns, in the same
  step, the current snapshot and revision: every update received after it is newer.
  """
  @spec subscribe_snapshot(GenServer.server()) ::
          {:ok, GPUI.Snapshot.t(), non_neg_integer()} | {:error, error()}
  def subscribe_snapshot(runtime),
    do: GenServer.call(runtime, :subscribe_snapshot, @call_timeout)

  @doc "Unsubscribes the calling process from runtime updates."
  @spec unsubscribe(GenServer.server()) :: :ok
  def unsubscribe(runtime), do: GenServer.call(runtime, :unsubscribe, @call_timeout)

  @doc """
  A window's layout in its last complete frame, from the display (see `GPUI.Inspector`):
  a tree synchronized just now is in it once `await_frame/3` returns.
  """
  @spec inspect_layout(GenServer.server(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def inspect_layout(runtime, window_id),
    do: GenServer.call(runtime, {:display_call, :inspect_layout, [window_id]}, @call_timeout)

  @doc "A window's place on screen from the display (see `GPUI.Inspector.windows/1`)."
  @spec inspect_window(GenServer.server(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def inspect_window(runtime, window_id),
    do: GenServer.call(runtime, {:display_call, :inspect_window, [window_id]}, @call_timeout)

  @doc """
  A window's pixels as PNG, rendered by the display from the window's last frame (no
  screen capture, so the window may be covered): `%{png:, width:, height:, scale:}` with
  the size in pixels. `rect: {x, y, width, height}` (window points) crops the capture.
  Displays without capture return `{:error, :unsupported}`.
  """
  @spec capture_window(GenServer.server(), pos_integer(), keyword()) ::
          {:ok, %{png: binary(), width: pos_integer(), height: pos_integer(), scale: float()}}
          | {:error, term()}
  def capture_window(runtime, window_id, opts \\ []),
    do:
      GenServer.call(
        runtime,
        {:display_call, :capture_window, [window_id, opts]},
        @capture_timeout
      )

  @doc """
  The display's native UI while inspection is on: menus, file prompts and what the app
  opened (see `c:GPUI.Display.native_ui/2` and `GPUI.Inspector`).
  """
  @spec native_ui(
          GenServer.server(),
          :describe
          | :clear_answers
          | :take_opened
          | :take_answered
          | {:queue_answer, [String.t()] | :cancel}
        ) ::
          {:ok, map()} | {:error, term()}
  def native_ui(runtime, request),
    do: GenServer.call(runtime, {:display_call, :native_ui, [request]}, @call_timeout)

  @doc """
  The display's animation clock (see `c:GPUI.Display.clock/2` and `GPUI.Inspector.clock/3`).
  Displays without one return `{:error, :unsupported}`.
  """
  @spec clock(GenServer.server(), GPUI.Display.clock_request()) ::
          {:ok, map()} | {:error, term()}
  def clock(runtime, request),
    do: GenServer.call(runtime, {:display_call, :clock, [request]}, @capture_timeout)

  @doc """
  The app's environment: UI scale, system text size, appearance and clipboard (see
  `c:GPUI.Display.environment/2` and `GPUI.Inspector`). Displays without it return
  `{:error, :unsupported}`.
  """
  @spec environment(GenServer.server(), GPUI.Display.environment_request()) ::
          {:ok, map()} | {:error, term()}
  def environment(runtime, request),
    do: GenServer.call(runtime, {:display_call, :environment, [request]}, @capture_timeout)

  @doc """
  A window's frame times since its `since`th frame and the process's resident memory (see
  `c:GPUI.Display.frame_times/3` and `GPUI.Inspector.perf/2`). Displays that don't time
  frames return `{:error, :unsupported}`.
  """
  @spec frame_times(GenServer.server(), pos_integer(), non_neg_integer()) ::
          {:ok, map()} | {:error, term()}
  def frame_times(runtime, window_id, since \\ 0),
    do:
      GenServer.call(
        runtime,
        {:display_call, :frame_times, [window_id, since]},
        @call_timeout
      )

  @doc """
  A window as the operating system's accessibility API shows it to screen readers (see
  `c:GPUI.Display.os_accessibility/2` and `GPUI.Inspector.os_a11y/2`). Displays without
  it return `{:error, :unsupported}`.
  """
  @spec os_accessibility(GenServer.server(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def os_accessibility(runtime, window_id),
    do:
      GenServer.call(
        runtime,
        {:display_call, :os_accessibility, [window_id]},
        @capture_timeout
      )

  @doc """
  Real platform input (what a person does in the windows) the display observed (see
  `c:GPUI.Display.observe_input/2` and `GPUI.Inspector.record_start/2`). Displays without
  it return `{:error, :unsupported}`.
  """
  @spec observe_input(GenServer.server(), :start | :drain | :stop) ::
          {:ok, [map()]} | {:error, term()}
  def observe_input(runtime, action) when action in [:start, :drain, :stop],
    do: GenServer.call(runtime, {:display_call, :observe_input, [action]}, @call_timeout)

  @doc "Dispatches real pointer or key input into a window (see `GPUI.Inspector`)."
  @spec inject_input(GenServer.server(), pos_integer(), map()) :: :ok | {:error, term()}
  def inject_input(runtime, window_id, input),
    do: GenServer.call(runtime, {:display_call, :inject_input, [window_id, input]}, @call_timeout)

  @doc """
  Takes keyboard focus away from whatever has it in `window` (its key or id), as Esc
  does: the window's plain-key shortcuts (Space, Enter) reach the window again instead of
  a focused button. Asynchronous, so a view's callbacks can call it too; it takes effect
  after the event being handled. Does nothing for an unknown window or on a display that
  takes no input.
  """
  @spec blur(GenServer.server(), GPUI.WindowSpec.key() | pos_integer()) :: :ok
  def blur(runtime, window) when is_binary(window) or (is_integer(window) and window > 0),
    do: GenServer.cast(runtime, {:blur, window})

  @doc """
  Has screen readers announce `text` once in `window` (its key or id), without a live
  region in the template: for a message that appears and goes (an error box rendered
  only while there is a problem), which a live region doesn't announce as it appears.
  `politeness` is `:polite` (default: after what the screen reader is saying) or
  `:assertive` (interrupting it). Announcing the same text again announces it again.

  The window's display presents it (the native display as a live region of its own
  that the platform's screen reader bridge announces as it appears: VoiceOver,
  Narrator/NVDA, Orca); subscribers get it in the next update's `announcements`
  (`GPUI.Runtime.Update`), and the inspector's `announcements` record it. Asynchronous,
  so a view's callbacks can call it too; does nothing for an unknown window.
  """
  @spec announce(
          GenServer.server(),
          GPUI.WindowSpec.key() | pos_integer(),
          String.t(),
          :polite | :assertive
        ) :: :ok
  def announce(runtime, window, text, politeness \\ :polite)
      when (is_binary(window) or (is_integer(window) and window > 0)) and is_binary(text) and
             text != "" and politeness in [:polite, :assertive],
      do: GenServer.cast(runtime, {:announce, window, text, politeness})

  @impl GenServer
  def init(opts) do
    app = Keyword.fetch!(opts, :app)
    identity = GPUI.Application.identity(app)
    display_module = Keyword.get(opts, :display, GPUI.Display.Native)
    display_opts = Keyword.get(opts, :display_opts, [])

    # The application module lets the display find the identity's icon in its OTP app.
    display_opts =
      if identity,
        do:
          display_opts
          |> Keyword.put_new(:application_identity, identity)
          |> Keyword.put_new(:application, app),
        else: display_opts

    with {:ok, poll_interval} <- GPUI.Display.Polling.interval(opts),
         {:ok, session} <-
           GPUI.Session.start_link(
             app: app,
             args: Keyword.get(opts, :args, [])
           ),
         {:ok, display} <- start_display(display_module, display_opts),
         :ok <- sync_initial_snapshot(display_module, display, session) do
      state = %{
        application: app,
        identity: identity,
        session: session,
        display: display,
        display_module: display_module,
        events: [],
        poll_interval: poll_interval,
        revision: 0,
        subscribers: %{},
        unsynchronized?: false
      }

      schedule_poll(state)
      GPUI.Inspector.Server.maybe_start(self(), app)
      {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    stop_child(state.display)
    stop_child(state.session)
  end

  @impl GenServer
  def handle_call(:info, _from, state) do
    windows = GPUI.Session.windows(state.session)

    {:reply,
     %{
       application: state.application,
       identity: state.identity,
       session: state.session,
       display: state.display_module,
       windows: length(windows),
       revision: state.revision,
       synchronized?: not state.unsynchronized?
     }, state}
  end

  def handle_call(:windows, _from, state),
    do: {:reply, GPUI.Session.windows(state.session), state}

  def handle_call(:snapshot, _from, state),
    do: {:reply, GPUI.Session.snapshot(state.session), state}

  def handle_call(:events, _from, state), do: {:reply, Enum.reverse(state.events), state}

  def handle_call(:subscribe, {pid, _tag}, state) do
    subscribers = GPUI.Runtime.Subscriptions.subscribe(state.subscribers, pid)
    {:reply, :ok, %{state | subscribers: subscribers}}
  end

  def handle_call(:subscribe_snapshot, {pid, _tag}, state) do
    subscribers = GPUI.Runtime.Subscriptions.subscribe(state.subscribers, pid)

    reply =
      case GPUI.Session.snapshot(state.session) do
        {:ok, snapshot} -> {:ok, snapshot, state.revision}
        {:error, _reason} = error -> error
      end

    {:reply, reply, %{state | subscribers: subscribers}}
  end

  def handle_call(:unsubscribe, {pid, _tag}, state) do
    subscribers = GPUI.Runtime.Subscriptions.unsubscribe(state.subscribers, pid)
    {:reply, :ok, %{state | subscribers: subscribers}}
  end

  def handle_call({:open_window, window}, _from, state) do
    case GPUI.Session.open_window(state.session, window) do
      {:ok, id, snapshot} ->
        case sync_display(state, snapshot) do
          :ok ->
            state =
              state
              |> GPUI.Runtime.Subscriptions.publish_update(self(), [], snapshot)
              |> mark_synchronized(snapshot)

            {:reply, {:ok, id, snapshot}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, mark_unsynchronized(state)}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:close_window, window}, _from, state) do
    state.session
    |> GPUI.Session.close_window(window)
    |> synchronized_snapshot_reply(state)
  end

  def handle_call({:put_resource, id, resource}, _from, state) do
    :ok = GPUI.Session.put_resource(state.session, id, resource)
    {reply, state} = sync_and_publish(state)
    {:reply, reply, state}
  end

  def handle_call({:put_resources, resources}, _from, state) do
    :ok = GPUI.Session.put_resources(state.session, resources)
    {reply, state} = sync_and_publish(state)
    {:reply, reply, state}
  end

  def handle_call({:drop_resource, id}, _from, state) do
    :ok = GPUI.Session.drop_resource(state.session, id)
    {reply, state} = sync_and_publish(state)
    {:reply, reply, state}
  end

  def handle_call({:dispatch_event, event}, _from, state) do
    case GPUI.Session.dispatch_event(state.session, event) do
      {:ok, handled, snapshot} ->
        case sync_display(state, snapshot) do
          :ok ->
            state =
              state
              |> GPUI.Runtime.Subscriptions.publish_update(self(), [handled], snapshot)
              |> record_events([handled])
              |> mark_synchronized(snapshot)

            {:reply, {:ok, handled, snapshot}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, mark_unsynchronized(state)}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:send_view, window_id, message}, _from, state) do
    state.session
    |> GPUI.Session.send_view(window_id, message)
    |> log_update_failure()
    |> synchronized_snapshot_reply(state)
  end

  def handle_call(:refresh, _from, state) do
    state.session
    |> GPUI.Session.refresh()
    |> synchronized_snapshot_reply(state)
  end

  def handle_call(:drain_events, _from, state) do
    case drain_display_events(state) do
      {:ok, handled, state} -> {:reply, {:ok, handled}, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:inject_event, event}, _from, state) do
    reply =
      case GPUI.Display.Support.inject(state.display_module, state.display, event) do
        {:ok, _value} = success -> success
        {:error, reason} -> {:error, {:display_inject_failed, reason}}
      end

    {:reply, reply, state}
  end

  def handle_call(:request_frame, _from, state) do
    case GPUI.Session.snapshot(state.session) do
      {:ok, snapshot} -> {:reply, sync_display(state, snapshot), state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:await_frame, window_id, timeout}, from, state) do
    :ok =
      GPUI.Display.Support.reply_after_frame(
        state.display_module,
        state.display,
        window_id,
        timeout,
        from
      )

    {:noreply, state}
  end

  def handle_call({:frame_token, window_id}, from, state) do
    :ok =
      GPUI.Display.Support.reply_from_display(
        state.display_module,
        state.display,
        :frame_token,
        [window_id],
        from
      )

    {:noreply, state}
  end

  def handle_call({:display_call, callback, args}, from, state)
      when callback in @display_calls do
    :ok =
      GPUI.Display.Support.reply_from_display(
        state.display_module,
        state.display,
        callback,
        args,
        from
      )

    {:noreply, state}
  end

  def handle_call({:await_frame_after, window_id, generation, timeout}, from, state) do
    :ok =
      GPUI.Display.Support.reply_from_display(
        state.display_module,
        state.display,
        :await_frame_after,
        [window_id, generation, timeout],
        from
      )

    {:noreply, state}
  end

  @impl GenServer
  def handle_cast({:blur, window}, state) do
    with %{id: window_id} <-
           state.session
           |> GPUI.Session.windows()
           |> Enum.find(&(&1.id == window or &1.key == window)),
         true <- function_exported?(state.display_module, :inject_input, 3) do
      {display_module, display} = {state.display_module, state.display}
      input = %{kind: "blur", x: 0, y: 0}
      {:ok, _pid} = Task.start(fn -> display_module.inject_input(display, window_id, input) end)
    end

    {:noreply, state}
  end

  def handle_cast({:announce, window, text, politeness}, state) do
    with %{id: window_id} <-
           state.session
           |> GPUI.Session.windows()
           |> Enum.find(&(&1.id == window or &1.key == window)),
         {:ok, snapshot} <- GPUI.Session.snapshot(state.session) do
      if function_exported?(state.display_module, :announce, 4) do
        {display_module, display} = {state.display_module, state.display}

        {:ok, _pid} =
          Task.start(fn -> display_module.announce(display, window_id, text, politeness) end)
      end

      announcement = %{window: window_id, text: text, politeness: politeness}

      {:noreply,
       GPUI.Runtime.Subscriptions.publish_update(state, self(), [], snapshot, [announcement])}
    else
      _unknown -> {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, monitor, :process, pid, _reason}, state) do
    subscribers = GPUI.Runtime.Subscriptions.remove_down(state.subscribers, pid, monitor)
    {:noreply, %{state | subscribers: subscribers}}
  end

  def handle_info(:retry_display_sync, state) do
    state = retry_unsynchronized(state)
    if state.unsynchronized?, do: schedule_sync_retry()
    {:noreply, state}
  end

  def handle_info(:poll_display, state) do
    state = retry_unsynchronized(state)

    state =
      case drain_display_events(state) do
        {:ok, _handled, state} -> state
        {:error, _reason, state} -> state
      end

    schedule_poll(state)
    {:noreply, state}
  end

  defp start_display(display_module, display_opts) do
    case GPUI.Display.Support.start(display_module, display_opts) do
      {:ok, display} -> {:ok, display}
      {:error, reason} -> {:error, {:display_start_failed, reason}}
    end
  end

  defp sync_initial_snapshot(display_module, display, session) do
    with {:ok, snapshot} <- GPUI.Session.snapshot(session),
         :ok <- GPUI.Display.Support.sync_snapshot(display_module, display, snapshot) do
      :ok
    else
      {:error, reason} -> {:error, {:display_sync_failed, reason}}
    end
  end

  defp stop_child(child) do
    if Process.alive?(child), do: GenServer.stop(child)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defp synchronized_snapshot_reply({:ok, snapshot}, state) do
    case sync_display(state, snapshot) do
      :ok ->
        state =
          state
          |> GPUI.Runtime.Subscriptions.publish_update(self(), [], snapshot)
          |> mark_synchronized(snapshot)

        {:reply, {:ok, snapshot}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, mark_unsynchronized(state)}
    end
  end

  defp synchronized_snapshot_reply({:error, _reason} = error, state),
    do: {:reply, error, state}

  # An idle poll drains nothing: skip the session, which would otherwise render every
  # window only for the snapshot to be dropped.
  defp drain_display_events(state) do
    case GPUI.Display.Support.drain(state.display_module, state.display) do
      {:ok, []} -> {:ok, [], state}
      {:ok, events} -> apply_display_events(state, events)
      {:error, reason} -> {:error, {:display_drain_failed, reason}, state}
    end
  end

  defp apply_display_events(state, events) do
    case GPUI.Session.dispatch_events(state.session, events) do
      {:ok, handled, snapshot} ->
        synchronize_display_events(state, handled, snapshot)

      {:error, reason} = error ->
        log_update_failure(error)
        {:error, reason, state}
    end
  end

  # Polls and `drain_events/1` callers drop these errors, `send_view/3` callers may ignore
  # them, and a failed event handler only marks its event, so the discarded update would
  # look like a lost input. Logging puts it in `GPUI.Inspector.Log`, the inspector's
  # health counts and the errors of a smoke-flow step.
  defp log_update_failure({:error, {:render_failed, reason, stacktrace}} = result) do
    Logger.error(
      "GPUI discarded a view update because rendering failed:\n" <>
        Exception.format(:error, reason, stacktrace)
    )

    result
  end

  defp log_update_failure(
         {:error, {:callback_failed, module, callback, reason, stacktrace}} = result
       ) do
    Logger.error(
      "GPUI discarded a view update because #{inspect(module)}.#{callback} failed:\n" <>
        Exception.format(:error, reason, stacktrace)
    )

    result
  end

  defp log_update_failure({:error, {:invalid_callback_return, module, callback, value}} = result) do
    Logger.error(
      "GPUI discarded a view update because #{inspect(module)}.#{callback} returned " <>
        inspect(value, limit: 5, printable_limit: 200)
    )

    result
  end

  defp log_update_failure(result), do: result

  defp synchronize_display_events(state, handled, snapshot) do
    state = record_events(state, handled)

    case sync_display(state, snapshot) do
      :ok ->
        state =
          state
          |> GPUI.Runtime.Subscriptions.publish_update(self(), handled, snapshot)
          |> mark_synchronized(snapshot)

        {:ok, handled, state}

      {:error, reason} ->
        {:error, reason, mark_unsynchronized(state)}
    end
  end

  defp record_events(state, []), do: state

  defp record_events(state, handled) do
    # A handler that raised leaves its window's state as it was; say so.
    for %{error: reason} <- handled, do: log_update_failure({:error, reason})

    events = handled |> Enum.reverse(state.events) |> Enum.take(@event_history_limit)
    %{state | events: events}
  end

  defp sync_and_publish(state) do
    case GPUI.Session.snapshot(state.session) do
      {:ok, snapshot} ->
        case sync_display(state, snapshot) do
          :ok ->
            state =
              state
              |> GPUI.Runtime.Subscriptions.publish_update(self(), [], snapshot)
              |> mark_synchronized(snapshot)

            {:ok, state}

          {:error, _reason} = error ->
            {error, mark_unsynchronized(state)}
        end

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp retry_unsynchronized(%{unsynchronized?: false} = state), do: state

  defp retry_unsynchronized(state) do
    case GPUI.Session.snapshot(state.session) do
      {:ok, snapshot} ->
        case sync_display(state, snapshot) do
          :ok ->
            state
            |> GPUI.Runtime.Subscriptions.publish_update(self(), [], snapshot)
            |> mark_synchronized(snapshot)

          {:error, _reason} ->
            state
        end

      {:error, _reason} ->
        state
    end
  end

  defp mark_unsynchronized(state) do
    schedule_sync_retry()
    %{state | unsynchronized?: true}
  end

  defp mark_synchronized(state, _snapshot), do: %{state | unsynchronized?: false}

  defp schedule_sync_retry do
    Process.send_after(self(), :retry_display_sync, @sync_retry_interval)
    :ok
  end

  defp sync_display(state, snapshot) do
    case GPUI.Display.Support.sync_snapshot(state.display_module, state.display, snapshot) do
      :ok ->
        :ok

      {:error, reason} ->
        # Logged once as the display falls behind (retries stay quiet), so a tree the
        # display rejects (one nested too deep, say) shows in `GPUI.Inspector.Log`.
        unless state.unsynchronized? do
          Logger.error(
            "GPUI display rejected a view update and keeps showing the previous one: " <>
              inspect(reason, limit: 5, printable_limit: 200)
          )
        end

        {:error, {:display_sync_failed, reason}}
    end
  end

  defp schedule_poll(%{poll_interval: nil}), do: :ok

  defp schedule_poll(%{poll_interval: interval}) do
    Process.send_after(self(), :poll_display, interval)
    :ok
  end
end
