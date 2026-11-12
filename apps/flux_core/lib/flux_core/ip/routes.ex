defmodule FluxCore.IP.Routes do
  @moduledoc """
  The IP route table, which is also the IP → callsign map ("ARP cache"), as in
  FlexNet/32: each entry maps a destination prefix to the AX.25 station that
  fronts it (callsign + digipeater path + port) and a mode (`:ui` datagram or
  `:vc` virtual circuit).

  * **Lookup** is longest-prefix match; a `default` entry (`0.0.0.0/0`) catches
    everything else, like the original's `0.0.0.0` entry.
  * **Learning**: a received IP datagram teaches *source IP → source callsign*
    (a /32, in the mode it arrived in), as the original does, but only for
    sources inside the **learn table** (`[[ip.learn]]`; default 44.0.0.0/9 and
    44.128.0.0/10, the AMPRNet blocks; 44.192.0.0/10 is no longer AMPRNet).
    Configured routes are `kind = "permanent"` by default, the original's
    permanent entries: learning never overwrites them, and (FluxNet's choice)
    no learned host route is added under one that covers the address.
    `kind = "manual"` routes are the original's manual entries: a starting
    point that learning replaces (and adds host routes under) like learned
    ones. Learning fills gaps and refreshes learned entries.
  * Learned entries do not age, as in the original (where only placeholder
    entries are evicted, oldest first; FluxNet has none). FluxNet keeps at
    most `max_learned` learned entries and drops the least recently used
    beyond that, a safety limit of its own.
  """
  alias FluxCore.AX25.Address
  alias FluxCore.IP.Prefix

  @default_learn [
    %{prefix: {44 * 0x1000000, 9}, note: "AMPRNet"},
    %{prefix: {44 * 0x1000000 + 0x800000, 10}, note: "AMPRNet"}
  ]

  defstruct entries: %{}, learn: @default_learn, max_learned: 1000

  @type entry :: %{
          prefix: Prefix.t(),
          via: Address.t(),
          digis: [Address.t()],
          port: non_neg_integer(),
          mode: :ui | :vc,
          vj: boolean(),
          kind: :permanent | :manual | :learned,
          used_at: integer()
        }
  @type t :: %__MODULE__{}

  @doc "The built-in learn table (used when the config has no `[[ip.learn]]`)."
  def default_learn, do: @default_learn

  @doc """
  A table from configured routes and a learn table. A configured route is
  `:permanent` (the default; learning never replaces it) or `:manual` (a
  starting entry that learning replaces like a learned one).
  """
  @spec new([map()], [map()] | nil, keyword()) :: t()
  def new(routes, learn \\ nil, opts \\ []) do
    entries =
      for r <- routes, into: %{} do
        {r.prefix,
         Map.merge(%{digis: [], port: 0, mode: :ui, vj: false, used_at: 0}, r)
         |> Map.put(:kind, Map.get(r, :kind, :permanent))}
      end

    %__MODULE__{
      entries: entries,
      learn: learn || @default_learn,
      max_learned: Keyword.get(opts, :max_learned, 1000)
    }
  end

  @doc "The entry for `ip`: the longest matching prefix, `nil` if none (not even a default)."
  @spec lookup(t(), Prefix.addr()) :: entry() | nil
  def lookup(%__MODULE__{entries: e}, ip) do
    e
    |> Map.values()
    |> Enum.filter(&Prefix.member?(&1.prefix, ip))
    |> Enum.max_by(fn %{prefix: {_, len}} -> len end, fn -> nil end)
  end

  @doc "Is `ip` inside the learn table?"
  @spec learnable?(t(), Prefix.addr()) :: boolean()
  def learnable?(%__MODULE__{learn: l}, ip), do: Enum.any?(l, &Prefix.member?(&1.prefix, ip))

  @doc """
  Learn `ip` → `via` (with the reply path `digis`, on `port`, heard in `mode`)
  at time `now`. A no-op outside the learn table or where a configured route
  covers `ip`.
  """
  @spec learn(
          t(),
          Prefix.addr(),
          Address.t(),
          [Address.t()],
          non_neg_integer(),
          :ui | :vc,
          integer()
        ) ::
          t()
  def learn(%__MODULE__{} = t, ip, via, digis, port, mode, now) do
    covered? =
      t.entries
      |> Map.values()
      |> Enum.any?(&(&1.kind == :permanent and Prefix.member?(&1.prefix, ip)))

    if covered? or not learnable?(t, ip) do
      t
    else
      e = %{
        prefix: {ip, 32},
        via: via,
        digis: digis,
        port: port,
        mode: mode,
        vj: false,
        kind: :learned,
        used_at: now
      }

      prune(%{t | entries: Map.put(t.entries, {ip, 32}, e)})
    end
  end

  defp prune(t) do
    learned = for {k, %{kind: :learned} = e} <- t.entries, do: {k, e.used_at}

    if length(learned) <= t.max_learned do
      t
    else
      {oldest, _} = Enum.min_by(learned, &elem(&1, 1))
      %{t | entries: Map.delete(t.entries, oldest)}
    end
  end

  @doc """
  Add or replace the entry for `route.prefix` (a configured route, from
  `FluxCore.IP.Config.parse_route/1`): it takes the place of whatever entry
  had that prefix, learned or configured.
  """
  @spec put(t(), map()) :: t()
  def put(%__MODULE__{} = t, %{prefix: p} = route) do
    e =
      %{digis: [], port: 0, mode: :ui, vj: false, used_at: 0, kind: :permanent}
      |> Map.merge(Map.delete(route, :warnings))

    %{t | entries: Map.put(t.entries, p, e)}
  end

  @doc "Remove the entry for `prefix` (any kind); a no-op if there is none."
  @spec delete(t(), Prefix.t()) :: t()
  def delete(%__MODULE__{} = t, prefix), do: %{t | entries: Map.delete(t.entries, prefix)}

  @doc "The entry for exactly `prefix`, or nil."
  @spec get(t(), Prefix.t()) :: entry() | nil
  def get(%__MODULE__{entries: e}, prefix), do: Map.get(e, prefix)

  @doc "All entries, most specific first (for display)."
  @spec entries(t()) :: [entry()]
  def entries(%__MODULE__{entries: e}),
    do: e |> Map.values() |> Enum.sort_by(fn %{prefix: {n, l}} -> {-l, n} end)
end
