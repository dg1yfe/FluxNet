defmodule FluxChannel.AS296 do
  @moduledoc """
  The AATiS **AS296** USB packet modem (and, untested, the AS607) as a FluxNet
  channel. The modem is a USB HID device speaking **RMNC CRC-KISS** in 8-byte
  reports, compatible with the behaviour of FlexNet/32's `as296.dll`. This
  module spawns the
  `flux_as296` sidecar as an Erlang Port (`packet: 4`, protocol in
  `FluxChannel.AS296.Protocol`); the sidecar does the HID I/O, the
  configuration report, the status demux and the reopen after an unplug. Here:
  KISS framing (`FluxChannel.KISS`, `:rmnc`), routing to links, the monitor
  tap, and **host-side channel access** (`FluxChannel.TxQueue` /
  `FluxChannel.ChannelAccess`) from the modem's DCD/PTT bits, as FlexNet's
  kernel does for `as296.dll` (the driver itself does none).

  The same contract as `FluxChannel.KISS.Serial`: `send_frame/2`, `attach/4`,
  `monitor/2`; plus `info/1` for the web console.

  ## Options (`start_link/1`)
    * `:executable` — path to `flux_as296` (required)
    * `:mode` — 0..6: 0 TX/RX 9k6 (default), 1 TX 9k6/RX 1k2, 2 TX 1k2/RX 9k6,
      3 TX/RX 1k2, 4 TX/RX 4k8, 5 RX POCSAG, 6 RX POCSAG inverted (receive only)
    * `:txd9600`, `:txd4800`, `:txd1200` — TX delays in 10 ms units (defaults
      12, 16, 25: `as296.dll`'s). The mode's TX rate picks the one in use; it is
      also channel access's slot.
    * `:pid` — USB product ID (default `0x0296`; `0x0607` = AS607, untested)
    * `:usb_serial` or `:hid_path` — pick one modem when several are attached
    * `:duplex` — skip carrier sense (FlexNet's duplex port mode; default false)
    * `:own_calls` — this station's calls (channel access's heard list)
    * `:own_shim` — this station runs `flux_flexapi` (so the FlexNet presence
      mutex may be ours; default false)
    * `:refuse_on_flexnet` — refuse to open while an original FlexNet kernel
      runs (Windows; default false = warn)
    * `:env` — extra environment for the sidecar (tests: `FLUX_AS296_FAKE`)
    * `:rand` — random source for channel access (tests)
    * `:status_stale_ms` — DCD/PTT/not-ready older than this, with no status
      report since, are dropped (default 10 000; _TODO: verify_ the modem's
      status rate)
    * `:busy_hold_ms` — the longest the not-ready bit holds TX (default 10 000;
      the device's NAK paces writes after that)
    * `:retry` — timing of the helper's restarts (`FluxCore.AddOn`)
    * `:name`

  A sidecar that is missing or ends does not take the channel with it: the port
  is down, frames wait, one warning is given and the sidecar is started again
  now and then.

  ## Status reports
  The sidecar recognises a status report only as a whole, aligned 8-byte input
  report (bytes 0, 1, 7 = `C0 21 … C0`), as the original hosts do; the RX byte
  stream is never scanned for it. DCD with our own PTT is our own carrier, not
  another station's (see `FluxChannel.ChannelAccess`). Because the modem's
  status rate is unknown, a DCD or not-ready flag that no status report has
  confirmed for `:status_stale_ms` is dropped, so a missed "clear" cannot block
  TX for good; a not-ready bit holds TX at most `:busy_hold_ms`.

  The configuration is sent at every open (and resent by the sidecar if the
  firmware version byte changes while open). A USB suspend/resume keeps mode
  and TX delays on the device, so nothing is resent for it, as the original
  hosts behave.

  Needs real hardware to confirm (_TODO: verify_): the status rate and bit
  meanings (DCD `0x04`, PTT `0x08`, not-ready `0x02`), USB throughput at 9600 Bd,
  POCSAG frame contents, the meaning of the config report's `02` bytes.
  """
  @behaviour FluxChannel
  use GenServer
  import Bitwise
  require Logger

  alias FluxChannel.{KISS, TxQueue}
  alias FluxChannel.AS296.Protocol
  alias FluxCore.AddOn
  alias FluxCore.AX25.Address
  alias FluxCore.Config

  @what "[as296] the AS296 modem port"
  @status_dcd 0x04
  @status_ptt 0x08
  @status_busy 0x02
  # How long to wait after a "not ready" TX_DONE before trying again.
  @busy_retry_ms 20
  @status_check_ms 1_000
  # A KISS remainder larger than this is junk (no FEND for a long time).
  @buf_max 4096
  @mode_names %{
    0 => "TX/RX 9k6",
    1 => "TX 9k6 / RX 1k2",
    2 => "TX 1k2 / RX 9k6",
    3 => "TX/RX 1k2",
    4 => "TX/RX 4k8",
    5 => "RX POCSAG 1k2",
    6 => "RX POCSAG inverted"
  }

  # ---- API ---------------------------------------------------------------------
  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @impl FluxChannel
  def send_frame(channel, ax25) when is_binary(ax25),
    do: FluxChannel.PortMode.send(channel, ax25, &GenServer.cast(channel, {:tx, &1}))

  @impl FluxChannel
  def attach(channel, local, remote, link),
    do: GenServer.call(channel, {:attach, key(local, remote), link})

  @doc "Subscribe `pid` to this channel's frames (see `FluxChannel.Monitor`)."
  def monitor(channel, pid), do: FluxChannel.Monitor.subscribe(channel, pid)

  @doc """
  The channel's state: `%{device: :up | :down | :refused, info:, mode:,
  fw_version:, dcd:, ptt:, busy:, queued:}`.
  """
  def info(channel), do: GenServer.call(channel, :info)

  @doc "Change the TX delays (10 ms units) at run time."
  def set_txd(channel, t9600, t4800, t1200),
    do: GenServer.cast(channel, {:set_txd, t9600, t4800, t1200})

  @doc "The mode's display name."
  def mode_name(m), do: Map.get(@mode_names, m, "mode #{m}")

  @doc """
  `as296.dll`'s scale (driver cmd 0x0D) by mode: 0x40
  for mode 0, 0x80 for mode 4, 0x200 for all others. FlexNet's channel access
  sizes its base wait from it.
  """
  def scale(0), do: 0x40
  def scale(4), do: 0x80
  def scale(_), do: 0x200

  @doc "The TX delay (10 ms units) for the mode's TX rate (`as296.dll` cmd 0x13)."
  def txd_for_mode(m, t9600, _t4800, _t1200) when m in [0, 1], do: t9600
  def txd_for_mode(4, _t9600, t4800, _t1200), do: t4800
  def txd_for_mode(_m, _t9600, _t4800, t1200), do: t1200

  # ---- GenServer ---------------------------------------------------------------
  @impl GenServer
  def init(opts) do
    FluxChannel.PortMode.put(self(), Keyword.get(opts, :port_mode, 0))
    FluxChannel.Turns.register(self())
    # the sidecar ends through handle_info, whatever closes its port
    Process.flag(:trap_exit, true)
    {:ok, open_sidecar(new_state(Keyword.fetch!(opts, :executable), opts))}
  end

  defp open_sidecar(%{exe: exe} = s) do
    if is_binary(exe) and File.exists?(exe) do
      port =
        Port.open(
          {:spawn_executable, exe},
          [:binary, :exit_status, :hide, {:packet, 4}, {:env, s.env}]
        )

      {t96, t48, t12} = s.txd
      cfg = [txd9600: t96, txd4800: t48, txd1200: t12] ++ s.cfg
      AddOn.command(port, Protocol.config(cfg))
      retry = AddOn.up(s.retry)
      AddOn.watch(retry)
      %{s | port: port, info: "starting", retry: retry}
    else
      sidecar_down(s, "the helper #{inspect(exe)} is missing")
    end
  rescue
    error -> sidecar_down(s, Exception.message(error))
  end

  # the port is down until a new sidecar runs; queued frames wait
  defp sidecar_down(s, cause) do
    {delay, tell?, retry} = AddOn.failed(s.retry)

    retry =
      if tell? do
        AddOn.tell(
          retry,
          @what,
          cause,
          "Check `executable` in its [[port]] (or FLUXNET_AS296) and that no virus " <>
            "scanner blocks flux_as296."
        )
      else
        retry
      end

    Process.send_after(self(), :reopen, delay)

    tq =
      s.tq
      |> TxQueue.retry(@busy_retry_ms)
      |> TxQueue.set_state(dcd: false, ptt: false, busy: false)

    %{s | port: nil, device: :down, info: cause, tq: tq, buf: <<>>, retry: retry}
  end

  defp new_state(exe, opts) do
    mode = Keyword.get(opts, :mode, 0)

    unless mode in 0..6 do
      raise ArgumentError, "AS296 mode must be 0..6, got #{inspect(mode)}"
    end

    txd =
      {txd(opts, :txd9600, Config.default_txd(9600)),
       txd(opts, :txd4800, Config.default_txd(4800)),
       txd(opts, :txd1200, Config.default_txd(1200))}

    {t96, t48, t12} = txd

    cfg = [
      mode: mode,
      pid: Keyword.get(opts, :pid, 0x0296),
      usb_serial: opts[:usb_serial],
      hid_path: opts[:hid_path],
      own_shim: Keyword.get(opts, :own_shim, false),
      refuse_on_flexnet: Keyword.get(opts, :refuse_on_flexnet, false)
    ]

    env = for {k, v} <- Keyword.get(opts, :env, []), do: {to_charlist(k), to_charlist(v)}

    tq =
      TxQueue.new(
        [
          txd: txd_for_mode(mode, t96, t48, t12),
          scale: scale(mode),
          duplex: Keyword.get(opts, :duplex, false),
          own_calls: Keyword.get(opts, :own_calls, [])
        ],
        Keyword.take(opts, [:rand])
      )

    %{
      exe: exe,
      cfg: cfg,
      env: env,
      retry: AddOn.retry(Keyword.get(opts, :retry, [])),
      port: nil,
      mode: mode,
      txd: txd,
      buf: <<>>,
      routes: %{},
      tq: tq,
      device: :down,
      info: "starting",
      fw_version: nil,
      status: 0,
      status_at: nil,
      busy_since: nil,
      status_stale_ms: Keyword.get(opts, :status_stale_ms, 10_000),
      busy_hold_ms: Keyword.get(opts, :busy_hold_ms, 10_000),
      check_ms: Keyword.get(opts, :status_check_ms, @status_check_ms),
      warned_rx_only: false
    }
  end

  defp txd(opts, k, default) do
    case Keyword.get(opts, k, default) do
      v when is_integer(v) and v in 0..255 -> v
      _ -> default
    end
  end

  @impl GenServer
  def handle_call({:attach, k, link}, _from, s),
    do: {:reply, :ok, %{s | routes: Map.put(s.routes, k, link)}}

  def handle_call(:info, _from, s) do
    ca = s.tq.ca

    {:reply,
     %{
       device: s.device,
       info: s.info,
       mode: s.mode,
       fw_version: s.fw_version,
       dcd: ca.dcd,
       ptt: ca.ptt,
       busy: ca.busy,
       queued: TxQueue.len(s.tq)
     }, s}
  end

  @impl GenServer
  def handle_cast({:tx, _ax25}, %{mode: m} = s) when m in [5, 6] do
    unless s.warned_rx_only,
      do: Logger.warning("[as296] #{mode_name(m)} is receive only; frames are not sent")

    {:noreply, %{s | warned_rx_only: true}}
  end

  def handle_cast({:tx, ax25}, s), do: {:noreply, kick(%{s | tq: TxQueue.enqueue(s.tq, ax25)})}

  def handle_cast({:set_txd, a, b, c}, s) do
    if s.port, do: AddOn.command(s.port, Protocol.set_txd(a, b, c))
    tq = TxQueue.set_txd(s.tq, txd_for_mode(s.mode, a, b, c))
    {:noreply, %{s | txd: {a, b, c}, tq: tq}}
  end

  @impl GenServer
  def handle_info({port, {:data, body}}, %{port: port} = s),
    do: {:noreply, on_sidecar(Protocol.decode(body), s)}

  def handle_info({port, {:exit_status, status}}, %{port: port} = s),
    do: {:noreply, sidecar_down(s, "flux_as296 ended (#{inspect(status)})")}

  def handle_info({:EXIT, port, reason}, %{port: port} = s) do
    status = AddOn.exit_status(port, reason)
    {:noreply, sidecar_down(s, "flux_as296 ended (#{inspect(status)})")}
  end

  # a sidecar closed earlier; anything else that is linked takes us with it, as
  # it would without trapping exits
  def handle_info({:EXIT, from, _reason}, s) when is_port(from), do: {:noreply, s}
  def handle_info({:EXIT, _from, :normal}, s), do: {:noreply, s}
  def handle_info({:EXIT, _from, reason}, s), do: {:stop, reason, s}

  def handle_info(:reopen, %{port: nil} = s), do: {:noreply, open_sidecar(s)}

  def handle_info(:add_on_stable, s),
    do: {:noreply, %{s | retry: AddOn.recovered(s.retry, @what)}}

  # port mode s: in or out of our transmitter turn. It comes whether or not the
  # modem is there, so kick/1 decides about sending.
  def handle_info({:turn_blocked, b}, s),
    do: {:noreply, kick(%{s | tq: TxQueue.turn(s.tq, b)})}

  def handle_info({:dama_now, on?}, %{device: :up} = s),
    do: {:noreply, %{s | tq: TxQueue.dama_now(s.tq, on?, sender(s))}}

  def handle_info({:dama_now, _}, s), do: {:noreply, s}

  def handle_info({:tx_queue, :tick}, s), do: {:noreply, kick(%{s | tq: %{s.tq | timer: nil}})}

  # Re-apply the status with its age: drop a stale DCD/not-ready, end a long
  # not-ready hold. Runs while the device is up.
  def handle_info(:status_check, %{device: :up} = s) do
    Process.send_after(self(), :status_check, s.check_ms)
    {:noreply, kick(apply_status(s, now()))}
  end

  def handle_info(:status_check, s), do: {:noreply, s}

  def handle_info(_other, s), do: {:noreply, s}

  # ---- sidecar messages --------------------------------------------------------
  defp on_sidecar({:rx, bytes}, s) do
    {frames, rest} = KISS.deframe(s.buf <> bytes, :rmnc)
    rest = if byte_size(rest) > @buf_max, do: <<>>, else: rest
    # Only RMNC data frames (cmd 0x20, CRC checked); as296.dll drops the rest.
    Enum.reduce(for({0x20, p} <- frames, do: p), %{s | buf: rest}, &dispatch/2) |> kick()
  end

  defp on_sidecar({:status, version, st, _raw}, s) do
    if s.fw_version != version,
      do: Logger.info("[as296] modem firmware version byte #{version}")

    now = now()
    busy? = (st &&& @status_busy) != 0
    busy_since = if busy?, do: s.busy_since || now, else: nil
    s = %{s | fw_version: version, status: st, status_at: now, busy_since: busy_since}
    kick(apply_status(s, now))
  end

  defp on_sidecar({:device, :up, info}, s) do
    Logger.info("[as296] modem up: #{info} (#{mode_name(s.mode)})")
    Process.send_after(self(), :status_check, s.check_ms)
    kick(%{s | device: :up, info: info, status_at: now()})
  end

  defp on_sidecar({:device, state, info}, s) do
    if s.device == :up or s.info != info,
      do: Logger.warning("[as296] modem #{state}: #{info}")

    tq =
      s.tq
      |> TxQueue.retry(@busy_retry_ms)
      |> TxQueue.set_state(dcd: false, ptt: false, busy: false)

    %{s | device: state, info: info, tq: tq, buf: <<>>}
  end

  defp on_sidecar({:tx_done, :ok}, s), do: %{s | tq: TxQueue.done(s.tq, sender(s))}

  # "Not ready" (status bit 0x02): keep the frame; the gate waits for the bit to clear.
  defp on_sidecar({:tx_done, :busy}, s),
    do: %{s | tq: s.tq |> TxQueue.set_state(busy: true) |> TxQueue.retry(@busy_retry_ms)}

  defp on_sidecar({:tx_done, :receive_only}, s), do: %{s | tq: %{s.tq | in_flight: nil}}
  defp on_sidecar({:tx_done, _error}, s), do: %{s | tq: TxQueue.retry(s.tq, @busy_retry_ms)}

  defp on_sidecar({:log, level, text}, s) do
    Logger.log(level, "[as296] #{text}")
    s
  end

  defp on_sidecar({:unknown, body}, s) do
    Logger.debug("[as296] unknown sidecar message #{inspect(body)}")
    s
  end

  # The channel-access flags from the last status byte, given its age.
  defp apply_status(s, now) do
    st = s.status
    stale? = s.status_at != nil and now - s.status_at > s.status_stale_ms
    busy_held? = s.busy_since != nil and now - s.busy_since >= s.busy_hold_ms
    dcd = (st &&& @status_dcd) != 0 and not stale?
    ptt = (st &&& @status_ptt) != 0 and not stale?
    busy = (st &&& @status_busy) != 0 and not stale? and not busy_held?
    ca = s.tq.ca

    if (ca.dcd and not dcd and stale?) or (ca.busy and not busy and (stale? or busy_held?)),
      do:
        Logger.warning(
          "[as296] status #{inspect(st, base: :hex)} " <>
            if(stale?,
              do: "unconfirmed for #{s.status_stale_ms} ms",
              else: "not-ready for #{s.busy_hold_ms} ms"
            ) <> "; transmitting anyway"
        )

    %{s | tq: TxQueue.set_state(s.tq, dcd: dcd, ptt: ptt, busy: busy)}
  end

  defp now, do: System.monotonic_time(:millisecond)

  # ---- TX ------------------------------------------------------------------------
  # Drain the queue through channel access, but only while the modem is up.
  defp kick(%{device: :up} = s), do: %{s | tq: TxQueue.drain(s.tq, sender(s))}
  defp kick(s), do: s

  defp sender(%{port: port}) do
    fn ax25 ->
      AddOn.command(port, Protocol.tx(KISS.frame(ax25, :rmnc)))
      FluxChannel.Monitor.tx(ax25)
      :async
    end
  end

  # ---- routing + monitor (same as KISS.Serial) ----------------------------------
  defp dispatch(payload, s) do
    case FluxChannel.PortMode.decode(payload) do
      {:ok, f} ->
        FluxChannel.PortMode.dispatch(f, payload, s.routes)

        %{s | tq: TxQueue.heard(s.tq, f)}

      {:error, _} ->
        s
    end
  end

  defp key(local, remote), do: {normalize(local), normalize(remote)}
  defp normalize(call), do: call |> Address.parse() |> Address.to_string()
end
