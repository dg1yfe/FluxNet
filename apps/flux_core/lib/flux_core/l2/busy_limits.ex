defmodule FluxCore.L2.BusyLimits do
  @moduledoc """
  When a link says busy because of its owner: at `high` I-frames delivered and
  not yet taken, ready again at `low`. The link counts them itself (its
  `:rx_hold` option), so the limit holds however late the owner gets to its
  messages. One place for all owners.

    * `:node` — a side of a joined or onward connection: taken once the other
      side has acknowledged it
    * `:hostmode` — taken when a host-mode program fetches it with `G`
    * `:flexnet_app` — taken when a FlexNet application has read it
      (FlexNet's own numbers)
  """
  @limits %{node: {24, 8}, hostmode: {24, 8}, flexnet_app: {200, 100}}

  @type kind :: :node | :hostmode | :flexnet_app

  @doc "`{high, low}` for `kind`."
  @spec limits(kind()) :: {pos_integer(), non_neg_integer()}
  def limits(kind), do: Map.fetch!(@limits, kind)
end
