defmodule FluxCore.L2.BusyLimits do
  @moduledoc """
  When the owner of a link says it is busy (`FluxCore.L2.Link.set_busy/2`):
  at `high` I-frames waiting for whoever takes the data, and ready again at
  `low`. One place for all owners.

    * `:node` — the other side of a joined or onward connection
    * `:hostmode` — received data a host-mode program has not fetched with `G`
    * `:flexnet_app` — received frames a FlexNet application has not read
      (FlexNet's own numbers)
  """
  @limits %{node: {24, 8}, hostmode: {24, 8}, flexnet_app: {200, 100}}

  @type kind :: :node | :hostmode | :flexnet_app

  @doc "`{high, low}` for `kind`."
  @spec limits(kind()) :: {pos_integer(), non_neg_integer()}
  def limits(kind), do: Map.fetch!(@limits, kind)

  @doc "Busy or not with `waiting` frames, given whether it was (`busy?`)."
  @spec busy?(boolean(), non_neg_integer(), kind()) :: boolean()
  def busy?(busy?, waiting, kind) do
    {high, low} = limits(kind)

    cond do
      waiting >= high -> true
      waiting <= low -> false
      true -> busy?
    end
  end
end
