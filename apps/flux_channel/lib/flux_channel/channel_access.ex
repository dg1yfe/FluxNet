defmodule FluxChannel.ChannelAccess do
  @moduledoc """
  Host-side channel access, modelled on **FlexNet's kernel** (2002
  `flexnet.dll`, analysis repo `l2-engine.md` "Channel access (L1)"). A pure
  state machine; `FluxChannel.TxQueue` drives it for a transport.

  FlexNet's kernel decides when a port may transmit. It is **not** KISS-style
  p-persistence (there is no P byte): it is **DCD-gated deferral with a random
  backoff**, sized by the driver's TX delay and by the number of stations
  heard on the port. Its parameters are not user settings; they derive from the
  driver's TX delay and *scale*.

  ## The gate (`ca_tx_permitted` `0x10008180`)
  Deny while
    * the TX of the current burst has started but the modem shows DCD instead of
      our own PTT: back off (`ca_backoff`), deny;
    * the backoff timer runs;
    * the burst is too long: `sent_bytes * (scale >>> 4) / 480 >= 0x6F`;
    * (AS296 only, not in FlexNet: the modem says "not ready").
  Then **allow** on a duplex port, or when neither DCD nor "RX announced" is
  set; otherwise set the backoff timer to the *busy wait* and deny.

  ## Timers (`ca_backoff` `0x10008020`, `ca_set_station_load` `0x100084e0`)
    * **slot** = the driver's TX delay in ms (`get_txdelay` x 10 ms);
    * **base wait** = `scale * 6 + 1000` ms, at most 2550, and only once at
      least one station has been heard on the port (else 0);
    * **busy wait** = `slot * (n - 1)`, at most 2500, n = stations heard;
    * **backoff**: half duplex `slot * (1..4 random) + base`; duplex
      `slot * 2 + 100`. It also runs **after every own burst**, so a port waits
      at least the base time between bursts.
    * **scale** is the driver's cmd 0x0D: `6144 / (baud / 100)` for KISS and
      6PACK (so 64 at 9600 Bd: base 1384 ms); AS296 64 / 128 / 512 by mode.
      It is halved on a duplex port.
    * A frame received while our burst has just started backs off on a half
      duplex port (`ca_on_rx_frame` `0x10008300`).

  ## Heard stations (`l2_heard_station_add` `0x10007630`)
  Per port, by the 6-character call (SSID ignored), at most 100, each kept
  180 s after it was last heard. Each received frame enters the station it was
  heard from (the source, or the last digi that repeated it) and, except for
  SABM, DISC and UI frames and our own calls, its next hop (the destination,
  or the first digi that has not repeated it).

  ## Not modelled
    * the kernel's flag `+0x19` (what sets it is unknown) and the pause of the
      backoff timer it controls;
    * the turn/PTT machine (DAMA master?) and the port mode bits other than
      duplex (`l2-engine.md` open items).

  _TODO: verify_: everything here is read from the **2002** kernel; the 2000
  kernel's channel access is not analysed yet.
  """

  import Bitwise

  @base_max 2550
  @busy_max 2500
  @burst_limit 0x6F
  @heard_max 100
  @heard_ttl_ms 180_000
  # How often to look again while only DCD (no timer) holds us: the kernel's
  # main loop runs every 10 ms.
  @poll_ms 10

  defstruct slot_ms: 0,
            scale: 0,
            duplex: false,
            own: MapSet.new(),
            heard: %{},
            dcd: false,
            ptt: false,
            rx_announced: false,
            busy: false,
            backoff_until: nil,
            in_burst: false,
            burst_bytes: 0

  @type t :: %__MODULE__{}

  @doc """
  Options:
    * `:txd` — the driver's TX delay in 10 ms units (the slot); default 0
    * `:scale` — the driver's scale (see moduledoc), or `:baud` to derive it
      as `6144 / (baud / 100)`; default 0
    * `:duplex` — default false
    * `:own_calls` — this station's calls, never counted as heard next hops
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    duplex = Keyword.get(opts, :duplex, false)

    scale =
      case {Keyword.get(opts, :scale), Keyword.get(opts, :baud)} do
        {s, _} when is_integer(s) -> s
        {_, b} when is_integer(b) and b >= 100 -> scale_for_baud(b)
        _ -> 0
      end

    %__MODULE__{
      slot_ms: 10 * Keyword.get(opts, :txd, 0),
      scale: if(duplex, do: scale >>> 1, else: scale),
      duplex: duplex,
      own: opts |> Keyword.get(:own_calls, []) |> Enum.map(&base_call/1) |> MapSet.new()
    }
  end

  @doc "The KISS/6PACK drivers' scale (cmd 0x0D): `6144 / (baud / 100)`."
  @spec scale_for_baud(pos_integer()) :: non_neg_integer()
  def scale_for_baud(baud), do: div(6144, max(div(baud, 100), 1))

  @doc "Change the TX delay (10 ms units)."
  @spec set_txd(t(), non_neg_integer()) :: t()
  def set_txd(ca, txd), do: %{ca | slot_ms: 10 * txd}

  @doc "Update the modem's channel state (`:dcd`, `:ptt`, `:rx_announced`, `:busy`)."
  @spec update(t(), keyword()) :: t()
  def update(ca, flags), do: struct(ca, Keyword.take(flags, [:dcd, :ptt, :rx_announced, :busy]))

  @doc "Stations heard on the port now."
  @spec heard_count(t(), integer()) :: non_neg_integer()
  def heard_count(ca, now), do: Enum.count(ca.heard, fn {_c, t} -> now - t < @heard_ttl_ms end)

  @doc "Base wait in ms (0 until a station has been heard)."
  @spec base_wait(t(), integer()) :: non_neg_integer()
  def base_wait(ca, now) do
    if heard_count(ca, now) == 0, do: 0, else: min(ca.scale * 6 + 1000, @base_max)
  end

  @doc "Busy wait in ms."
  @spec busy_wait(t(), integer()) :: non_neg_integer()
  def busy_wait(ca, now), do: min(ca.slot_ms * max(heard_count(ca, now) - 1, 0), @busy_max)

  @doc """
  A received frame (`FluxCore.AX25.Frame`): enter its stations in the heard
  list; back off if our half-duplex burst had just started. `rand` is a random
  integer (`:rand.uniform/1`-style; injectable for tests).
  """
  @spec on_rx(t(), FluxCore.AX25.Frame.t(), integer(), integer()) :: t()
  def on_rx(ca, frame, now, rand) do
    ca = ca |> heard(heard_from(frame), now) |> heard(next_hop(ca, frame), now)
    if ca.in_burst and not ca.duplex, do: backoff(ca, now, rand), else: ca
  end

  defp heard(ca, nil, _now), do: ca

  defp heard(ca, call, now) do
    heard = ca.heard |> Map.reject(fn {_c, t} -> now - t >= @heard_ttl_ms end)

    if Map.has_key?(heard, call) or map_size(heard) < @heard_max,
      do: %{ca | heard: Map.put(heard, call, now)},
      else: %{ca | heard: heard}
  end

  defp heard_from(%{digis: digis, src: src}) do
    case digis |> Enum.filter(&FluxCore.AX25.Address.repeated?/1) |> List.last() do
      nil -> base_call(src)
      d -> base_call(d)
    end
  end

  defp next_hop(_ca, %{type: t}) when t in [:sabm, :disc, :ui], do: nil

  defp next_hop(ca, %{digis: digis, dest: dest}) do
    hop =
      case Enum.find(digis, &(not FluxCore.AX25.Address.repeated?(&1))) do
        nil -> base_call(dest)
        d -> base_call(d)
      end

    if MapSet.member?(ca.own, hop), do: nil, else: hop
  end

  defp base_call(%FluxCore.AX25.Address{call: c}), do: c |> String.slice(0, 6) |> String.upcase()

  defp base_call(s) when is_binary(s),
    do: s |> String.split("-") |> hd() |> String.slice(0, 6) |> String.upcase()

  @doc """
  May the next frame go now? `{:ok, ca}`, or `{:wait, ms, ca}` (look again
  after `ms`). `rand` as in `on_rx/4`.
  """
  @spec permit(t(), integer(), integer()) :: {:ok, t()} | {:wait, pos_integer(), t()}
  def permit(ca, now, rand) do
    cond do
      ca.in_burst and ca.dcd and not ca.ptt ->
        # Someone else's carrier where ours should be: abandon the burst.
        ca = end_burst(ca, now, rand)
        {:wait, remaining(ca, now), ca}

      ca.backoff_until != nil and now < ca.backoff_until ->
        {:wait, remaining(ca, now), ca}

      burst_load(ca) >= @burst_limit ->
        # The burst is long enough: end it (and back off) before the next.
        ca = end_burst(ca, now, rand)
        {:wait, remaining(ca, now), ca}

      ca.busy ->
        {:wait, @poll_ms, ca}

      ca.duplex or not (ca.dcd or ca.rx_announced) ->
        {:ok, %{ca | backoff_until: nil}}

      true ->
        bw = busy_wait(ca, now)
        {:wait, max(bw, @poll_ms), %{ca | backoff_until: now + bw}}
    end
  end

  @doc "A frame of `bytes` went out as part of the current burst."
  @spec sent(t(), non_neg_integer()) :: t()
  def sent(ca, bytes), do: %{ca | in_burst: true, burst_bytes: ca.burst_bytes + bytes}

  @doc "The burst is over (the queue ran dry): back off before the next."
  @spec end_burst(t(), integer(), integer()) :: t()
  def end_burst(%{in_burst: false} = ca, _now, _rand), do: ca

  def end_burst(ca, now, rand),
    do: backoff(%{ca | in_burst: false, burst_bytes: 0}, now, rand)

  @doc "Start the backoff timer (`ca_backoff`)."
  @spec backoff(t(), integer(), integer()) :: t()
  def backoff(ca, now, rand) do
    ms =
      if ca.duplex,
        do: ca.slot_ms * 2 + 100,
        else: ca.slot_ms * (rem(abs(rand), 4) + 1) + base_wait(ca, now)

    %{ca | backoff_until: now + ms}
  end

  defp remaining(%{backoff_until: nil}, _now), do: @poll_ms
  defp remaining(%{backoff_until: t}, now), do: max(t - now, 1)

  defp burst_load(ca), do: div(ca.burst_bytes * (ca.scale >>> 4), 480)
end
