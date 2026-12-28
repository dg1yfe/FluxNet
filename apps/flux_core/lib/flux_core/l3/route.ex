defmodule FluxCore.L3.Route do
  @moduledoc """
  One L3 route: how to reach `dest`.

    * `dest`      — destination callsign (`"CALL[-SSID]"`, normalised)
    * `next_hop`  — the neighbour callsign to forward to, or `:local` if we own/reach it directly
    * `cost`      — accumulated metric (smaller is better; unit-agnostic — the FlexNet model uses an
      RTT-derived cost in 100 ms units, but the engine does not care about the unit)
    * `updated_at`— monotonic ms when last learned/refreshed (drives aging; `:local` never ages out)
  """
  defstruct [:dest, :max_ssid, :next_hop, :cost, :updated_at]

  @type t :: %__MODULE__{
          dest: String.t(),
          max_ssid: 0..15 | nil,
          next_hop: String.t() | :local,
          cost: non_neg_integer(),
          updated_at: integer()
        }
end
