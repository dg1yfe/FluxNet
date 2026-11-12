defmodule FluxChannel.ChannelAccess do
  @moduledoc """
  Host-side channel access with the same observable behaviour as **FlexNet's
  kernel** (FlexNet/32, both the 2000 and the 2002 kernel). A pure state
  machine; `FluxChannel.TxQueue` drives it for a transport.

  FlexNet's kernel decides when a port may transmit. It is **not** KISS-style
  p-persistence (there is no P byte): it is **DCD-gated deferral with a random
  backoff**, sized by the driver's TX delay and by the number of stations
  heard on the port. Its parameters are not user settings; they derive from the
  driver's TX delay and *scale*.

  ## The gate
  Deny while
    * the TX of the current burst has started but the modem shows DCD instead of
      our own PTT: back off, deny;
    * the backoff timer runs;
    * the burst is too long: `sent_bytes * (scale >>> 4) / 480 > 0x6E`;
    * the driver reports **calibrating** (`ch_state & 0x04`; no FluxNet
      transport sends a calibration yet, so nothing sets it today);
    * (AS296 only, not in FlexNet: the modem says "not ready").
  Then **allow** on a duplex port, or when neither DCD nor "RX announced" is
  set; otherwise set the backoff timer to the *busy wait*, clear the random
  backoff flag, and deny.

  ## Timers
    * **slot** = the driver's TX delay in ms (`get_txdelay` x 10 ms);
    * **base wait** = `scale * 6 + 1000` ms, at most 2550. It is 0 only
      **until the first station is heard** on the port; it does not drop back
      to 0 when the heard list ages out;
    * **busy wait** = `slot * (n - 1)`, at most 2500, n = stations heard;
    * **backoff**: half duplex `slot * (1..4 random) + base`; duplex
      `slot * 2 + 100`. It also runs **after every own burst**, so a port waits
      at least the base time between bursts.
    * **scale** is the driver's cmd 0x0D: `6144 / (baud / 100)` for KISS and
      6PACK (so 64 at 9600 Bd: base 1384 ms); AS296 64 / 128 / 512 by mode.
      It is halved on a duplex port.
    * **The random-backoff flag**: the half-duplex backoff sets it. While it
      is set, the backoff timer **pauses while DCD is up**. A received frame
      clears it and shortens the remaining wait to the busy wait, if that is
      shorter; the gate's busy-wait path clears it too.
    * A frame received while our burst has just started backs off on a half
      duplex port (2002 kernel).

  ## Heard stations
  Per port, by the 6-character call (SSID ignored), at most 100, each kept
  180 s after it was last heard. Each received frame enters the station it was
  heard from (the source, or the last digi that repeated it) and, except for
  SABM, DISC and UI frames and our own calls, its next hop (the destination,
  or the first digi that has not repeated it).

  ## Duplex
  `:duplex` is the port's configured Full Duplex mode (FlexNet's `d`, bit
  `0x80`). FlexNet also treats ports whose driver reports `ch_state` bit
  `0x08` (IPX, LOOP, APPL) as duplex for channel access only; `get_chmode` and
  FLEXCTL never show `d` for them. FluxNet has no such driver behind channel
  access (AXUDP/AXIP do not use it), and its FlexNet-API `get_chmode` is not
  derived from this module, so there is nothing to mirror.

  ## 2000 vs 2002
  Both kernels share the design and the constants (gate, base and busy wait,
  1-4 slots, burst limit `0x6E`, the per-port queue). Where they differ (the
  DCD-at-burst-start abandon, the RX backoff at burst start, the duplex
  post-burst wait, the 100 ms state-1 timeout), this module follows the
  **2002** kernel. No 2000 profile is built.

  ## Turns
  A port with mode `s` is denied while `FluxChannel.Turns` says it is outside
  its transmitter turn (`turn_blocked`); queued frames wait.

  ## DAMA
  The master's poll scheduler and the slave port's gate are
  `FluxChannel.Dama`, ahead of this module: frames it holds do not reach the
  queue. A DAMA burst (the master's poll, a slave's answer to one) goes out
  without CSMA: `dama_now/4` with `true` clears the backoff and lets frames
  pass without the DCD and burst-length checks until it is called with
  `false`, which ends the burst as usual. The master's poll timer reads the
  L1 state this module reports (`FluxChannel.PortMode.l1/1`).
  """

  import Bitwise

  @base_max 2550
  @busy_max 2500
  # The gate denies once the burst load exceeds 0x6E (both kernels).
  @burst_limit 0x6F
  @heard_max 100
  @heard_ttl_ms 180_000
  # How often to look again while only DCD (no timer) holds us: the kernel's
  # main loop runs every 10 ms.
  @poll_ms 10

  defstruct slot_ms: 0,
            scale: 0,
            # the driver's scale as given (not halved for duplex): DAMA's formulas
            driver_scale: 0,
            # a DAMA burst in progress: no CSMA (dama_now/4)
            dama_now: false,
            duplex: false,
            own: MapSet.new(),
            heard: %{},
            dcd: false,
            ptt: false,
            rx_announced: false,
            busy: false,
            calibrating: false,
            backoff_until: nil,
            # +0x19: the running backoff is the random (half-duplex) one
            rand_backoff: false,
            # when the backoff timer was paused (DCD while rand_backoff), or nil
            paused_at: nil,
            # the base wait applies once any station has been heard
            base_active: false,
            in_burst: false,
            burst_bytes: 0,
            # port mode s: outside our transmitter turn (FluxChannel.Turns)
            turn_blocked: false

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
      driver_scale: scale,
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

  @doc """
  Update the modem's channel state (`:dcd`, `:ptt`, `:rx_announced`,
  `:calibrating`, `:busy`) at monotonic time `now` (ms; it pauses or resumes
  a random backoff on a DCD change).
  """
  @spec update(t(), keyword(), integer()) :: t()
  def update(ca, flags, now) do
    ca
    |> struct(Keyword.take(flags, [:dcd, :ptt, :rx_announced, :calibrating, :busy]))
    |> sync_pause(now)
  end

  # The kernel counts the backoff down except while DCD is up during a random
  # backoff (half duplex). Kept as an absolute deadline plus the pause start.
  defp sync_pause(ca, now) do
    pause? = ca.rand_backoff and ca.dcd and not ca.duplex and ca.backoff_until != nil

    cond do
      pause? and ca.paused_at == nil ->
        %{ca | paused_at: now}

      not pause? and ca.paused_at != nil ->
        %{ca | backoff_until: ca.backoff_until + (now - ca.paused_at), paused_at: nil}

      true ->
        ca
    end
  end

  # The backoff deadline as of `now` (a paused timer has not counted down).
  defp deadline(%{backoff_until: nil}, _now), do: nil
  defp deadline(%{paused_at: nil, backoff_until: t}, _now), do: t
  defp deadline(%{paused_at: p, backoff_until: t}, now), do: t + (now - p)

  @doc "Stations heard on the port now."
  @spec heard_count(t(), integer()) :: non_neg_integer()
  def heard_count(ca, now), do: Enum.count(ca.heard, fn {_c, t} -> now - t < @heard_ttl_ms end)

  @doc "Base wait in ms (0 until the first station has been heard, then for good)."
  @spec base_wait(t()) :: non_neg_integer()
  def base_wait(ca), do: if(ca.base_active, do: min(ca.scale * 6 + 1000, @base_max), else: 0)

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
    ca = if ca.rand_backoff, do: shorten_to_busy_wait(ca, now), else: ca
    if ca.in_burst and not ca.duplex, do: backoff(ca, now, rand), else: ca
  end

  # +0x19 set: clear it and cut the remaining wait to the busy wait if shorter.
  defp shorten_to_busy_wait(ca, now) do
    left = (deadline(ca, now) || now) - now

    %{
      ca
      | rand_backoff: false,
        paused_at: nil,
        backoff_until: now + min(max(left, 0), busy_wait(ca, now))
    }
  end

  defp heard(ca, nil, _now), do: ca

  defp heard(ca, call, now) do
    heard = ca.heard |> Map.reject(fn {_c, t} -> now - t >= @heard_ttl_ms end)

    if Map.has_key?(heard, call) or map_size(heard) < @heard_max,
      do: %{ca | heard: Map.put(heard, call, now), base_active: true},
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
  def permit(%{dama_now: true} = ca, _now, _rand) do
    if ca.calibrating or ca.busy, do: {:wait, @poll_ms, ca}, else: {:ok, ca}
  end

  def permit(ca, now, rand) do
    cond do
      ca.in_burst and ca.dcd and not ca.ptt ->
        # Someone else's carrier where ours should be: abandon the burst.
        ca = end_burst(ca, now, rand)
        {:wait, remaining(ca, now), ca}

      deadline(ca, now) != nil and now < deadline(ca, now) ->
        {:wait, remaining(ca, now), ca}

      burst_load(ca) >= @burst_limit ->
        # The burst is long enough: end it (and back off) before the next.
        ca = end_burst(ca, now, rand)
        {:wait, remaining(ca, now), ca}

      ca.calibrating or ca.busy ->
        {:wait, @poll_ms, ca}

      ca.turn_blocked ->
        # an `s` port outside its turn (FluxChannel.Turns): the frame waits
        {:wait, 100, ca}

      ca.duplex or not (ca.dcd or ca.rx_announced) ->
        {:ok, %{ca | backoff_until: nil, rand_backoff: false, paused_at: nil}}

      true ->
        bw = busy_wait(ca, now)

        {:wait, max(bw, @poll_ms),
         %{ca | backoff_until: now + bw, rand_backoff: false, paused_at: nil}}
    end
  end

  @doc """
  A DAMA burst starts (`true`: no backoff, no DCD or burst-length checks) or
  ends (`false`: the burst ends as any other).
  """
  @spec dama_now(t(), boolean(), integer(), integer()) :: t()
  def dama_now(ca, true, _now, _rand),
    do: %{ca | dama_now: true, backoff_until: nil, rand_backoff: false, paused_at: nil}

  def dama_now(ca, false, now, rand), do: end_burst(%{ca | dama_now: false}, now, rand)

  @doc "A frame of `bytes` went out as part of the current burst."
  @spec sent(t(), non_neg_integer()) :: t()
  def sent(ca, bytes), do: %{ca | in_burst: true, burst_bytes: ca.burst_bytes + bytes}

  @doc "The burst is over (the queue ran dry): back off before the next."
  @spec end_burst(t(), integer(), integer()) :: t()
  def end_burst(%{in_burst: false} = ca, _now, _rand), do: ca
  # inside a DAMA burst the frames keep coming one by one: no backoff between
  def end_burst(%{dama_now: true} = ca, _now, _rand), do: ca

  def end_burst(ca, now, rand),
    do: backoff(%{ca | in_burst: false, burst_bytes: 0}, now, rand)

  @doc "Start the backoff timer."
  @spec backoff(t(), integer(), integer()) :: t()
  def backoff(ca, now, rand) do
    if ca.duplex do
      %{ca | backoff_until: now + ca.slot_ms * 2 + 100, rand_backoff: false, paused_at: nil}
    else
      ms = ca.slot_ms * (rem(abs(rand), 4) + 1) + base_wait(ca)
      sync_pause(%{ca | backoff_until: now + ms, rand_backoff: true, paused_at: nil}, now)
    end
  end

  # While paused, look again soon: DCD can drop at any time (a status update
  # also drains the queue at once).
  defp remaining(%{paused_at: p}, _now) when p != nil, do: @poll_ms

  defp remaining(ca, now) do
    case deadline(ca, now) do
      nil -> @poll_ms
      t -> max(t - now, 1)
    end
  end

  defp burst_load(ca), do: div(ca.burst_bytes * (ca.scale >>> 4), 480)
end
