defmodule GPUI.Runtime.Update do
  @moduledoc """
  A synchronized runtime update delivered to `GPUI.Runtime` subscribers.

  `revision` increases monotonically within one runtime. `events` contains the
  normalized events handled to produce `snapshot`. `announcements` are the one-off
  screen reader announcements made since the last update (`GPUI.Runtime.announce/4`):
  `%{window: id, text: text, politeness: :polite | :assertive}`.
  """

  @enforce_keys [:revision, :events, :snapshot]
  defstruct [:revision, :events, :snapshot, announcements: []]

  @type announcement :: %{
          window: pos_integer(),
          text: String.t(),
          politeness: :polite | :assertive
        }

  @type t :: %__MODULE__{
          revision: pos_integer(),
          events: [GPUI.Event.payload()],
          snapshot: GPUI.Snapshot.t(),
          announcements: [announcement()]
        }
end
