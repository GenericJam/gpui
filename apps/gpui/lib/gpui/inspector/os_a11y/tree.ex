defmodule GPUI.Inspector.OSA11y.Tree do
  @moduledoc """
  What a platform reader returns (`GPUI.Inspector.OSA11y.read/1`): the `platform`
  (`"windows"`, `"linux"`, `"macos"`), its `api` (`"uia"`, `"atspi"`, `"ax"`) and
  `api_name` for messages, the window's `name`, the `nodes` under the window, whether
  `focus` is reported in the window (`true`, or the reason it isn't) and the
  `equivalent_roles`: inspector roles the platform gives the role of another, with the
  roles that stand in for each.
  """

  @enforce_keys [:platform, :api, :api_name, :name, :nodes, :focus, :equivalent_roles]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          platform: String.t(),
          api: String.t(),
          api_name: String.t(),
          name: String.t() | nil,
          nodes: [GPUI.Inspector.OSA11y.tree_node()],
          focus: true | String.t(),
          equivalent_roles: %{String.t() => [String.t()]}
        }
end
