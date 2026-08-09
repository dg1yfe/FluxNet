defmodule FluxCore.L2.Link do
  @moduledoc """
  An AX.25 connected-mode Layer-2 link as an OTP `gen_statem` — one process per
  link (the isolated, supervised replacement for the original's fixed QSO/LCB
  table). This is the modern expression of the reversed `l2_event` FSM.

  Minimal but faithful (AX.25 v2.0, modulo-8): SABM/UA/DISC/DM handshake,
  I-frames with V(S)/V(R)/V(A) sequencing, RR acknowledgement, a `k`-frame send
  window, and T1 retransmission up to N2 attempts. Deliberately out of scope for
  this MVP: REJ/RNR/SREJ recovery, the T3 keepalive, digipeater paths, and
  extended (modulo-128) sequencing.

  ## States
  `:disconnected` → `:awaiting_connection` → `:connected` → `:awaiting_release`.

  ## Owner notifications
  The owner process receives `{:l2, link_pid, event}` where event is
  `:connected`, `{:data, binary}`, or `{:disconnected, reason}`.

  ## Config (`start_link/1` opts)
    * `:local` / `:remote` — callsign strings `"CALL[-SSID]"` (required)
    * `:tx` — 1-arity fun sending on-air bytes to the channel (required)
    * `:owner` — pid for notifications (default: caller)
    * `:t1` — retransmit timeout ms (default 3000); `:n2` — max tries (default 4)
  """
  @behaviour :gen_statem
  alias FluxCore.AX25.{Address, Frame}

  @default_t1 3_000
  @default_n2 4
  @window 4

  # Non-nil defaults give the compiler's type checker real field types (init/1
  # always overwrites local/remote/tx/owner/t1/n2 with the caller's values).
  defstruct local: %Address{},
            remote: %Address{},
            tx: &Function.identity/1,
            owner: nil,
            t1: @default_t1,
            n2: @default_n2,
            vs: 0,
            vr: 0,
            va: 0,
            retries: 0,
            unacked: [],
            sendq: :queue.new()

  # ---- public API --------------------------------------------------------------
  def start_link(opts), do: :gen_statem.start_link(__MODULE__, opts, [])
  def connect(link), do: :gen_statem.cast(link, :connect)
  def send_data(link, data) when is_binary(data), do: :gen_statem.cast(link, {:send, data})
  def disconnect(link), do: :gen_statem.cast(link, :disconnect)
  @doc "Feed a received on-air AX.25 frame (called by the channel)."
  def deliver(link, bytes) when is_binary(bytes), do: :gen_statem.cast(link, {:rx, bytes})
  def state(link), do: :gen_statem.call(link, :state)

  # ---- gen_statem --------------------------------------------------------------
  @impl true
  def callback_mode, do: :state_functions

  @impl true
  def init(opts) do
    data = %__MODULE__{
      local: Address.parse(Keyword.fetch!(opts, :local)),
      remote: Address.parse(Keyword.fetch!(opts, :remote)),
      tx: Keyword.fetch!(opts, :tx),
      owner: Keyword.get(opts, :owner, self()),
      t1: Keyword.get(opts, :t1, @default_t1),
      n2: Keyword.get(opts, :n2, @default_n2)
    }

    {:ok, :disconnected, data}
  end

  # =============================== disconnected =================================
  def disconnected(:cast, :connect, data) do
    data = %{reset(data) | retries: 0}
    tx(data, Frame.sabm())
    {:next_state, :awaiting_connection, data, [arm_t1(data)]}
  end

  def disconnected(:cast, {:rx, bytes}, data) do
    case Frame.decode(bytes) do
      {:ok, %Frame{type: :sabm} = f} ->
        d = reset(data)
        tx(d, Frame.ua(f.pf))
        notify(d, :connected)
        {:next_state, :connected, d}

      {:ok, %Frame{type: :disc} = f} ->
        tx(data, Frame.dm(f.pf))
        {:keep_state, data}

      _ ->
        {:keep_state, data}
    end
  end

  def disconnected({:call, from}, :state, data),
    do: {:keep_state, data, [{:reply, from, :disconnected}]}

  def disconnected(_type, _event, data), do: {:keep_state, data}

  # ============================ awaiting_connection ============================
  def awaiting_connection(:cast, {:rx, bytes}, data) do
    case Frame.decode(bytes) do
      {:ok, %Frame{type: :ua}} ->
        # entering :connected auto-cancels the awaiting_connection state_timeout
        notify(data, :connected)
        {:next_state, :connected, data}

      {:ok, %Frame{type: :dm}} ->
        notify(data, {:disconnected, :refused})
        {:next_state, :disconnected, data}

      {:ok, %Frame{type: :sabm} = f} ->
        # SABM collision: accept and connect.
        d = reset(data)
        tx(d, Frame.ua(f.pf))
        notify(d, :connected)
        {:next_state, :connected, d}

      _ ->
        {:keep_state, data}
    end
  end

  def awaiting_connection(:state_timeout, :t1, data) do
    if data.retries + 1 >= data.n2 do
      notify(data, {:disconnected, :timeout})
      {:next_state, :disconnected, data}
    else
      d = %{data | retries: data.retries + 1}
      tx(d, Frame.sabm())
      {:keep_state, d, [arm_t1(d)]}
    end
  end

  def awaiting_connection(:cast, :disconnect, data),
    do: {:next_state, :disconnected, data}

  def awaiting_connection({:call, from}, :state, data),
    do: {:keep_state, data, [{:reply, from, :awaiting_connection}]}

  def awaiting_connection(_type, _event, data), do: {:keep_state, data}

  # ================================ connected ==================================
  def connected(:cast, {:send, payload}, data) do
    data = %{data | sendq: :queue.in(payload, data.sendq)} |> flush_sendq()
    {:keep_state, data, t1_action(data)}
  end

  def connected(:cast, {:rx, bytes}, data) do
    case Frame.decode(bytes) do
      {:ok, frame} -> rx_connected(frame, data)
      {:error, _} -> {:keep_state, data}
    end
  end

  def connected(:cast, :disconnect, data) do
    tx(data, Frame.disc())
    {:next_state, :awaiting_release, %{data | retries: 0}, [arm_t1(data)]}
  end

  def connected(:state_timeout, :t1, data) do
    if data.retries + 1 >= data.n2 do
      notify(data, {:disconnected, :timeout})
      {:next_state, :disconnected, reset(data)}
    else
      d = %{data | retries: data.retries + 1}
      # retransmit all outstanding I-frames
      Enum.each(d.unacked, fn {ns, info} ->
        tx(d, Frame.info(ns, d.vr, info))
      end)

      {:keep_state, d, [arm_t1(d)]}
    end
  end

  def connected({:call, from}, :state, data),
    do: {:keep_state, data, [{:reply, from, :connected}]}

  def connected(_type, _event, data), do: {:keep_state, data}

  # ============================= awaiting_release ==============================
  def awaiting_release(:cast, {:rx, bytes}, data) do
    case Frame.decode(bytes) do
      {:ok, %Frame{type: type}} when type in [:ua, :dm] ->
        notify(data, {:disconnected, :local})
        {:next_state, :disconnected, data}

      {:ok, %Frame{type: :disc} = f} ->
        tx(data, Frame.ua(f.pf))
        notify(data, {:disconnected, :local})
        {:next_state, :disconnected, data}

      _ ->
        {:keep_state, data}
    end
  end

  def awaiting_release(:state_timeout, :t1, data) do
    if data.retries + 1 >= data.n2 do
      notify(data, {:disconnected, :timeout})
      {:next_state, :disconnected, data}
    else
      d = %{data | retries: data.retries + 1}
      tx(d, Frame.disc())
      {:keep_state, d, [arm_t1(d)]}
    end
  end

  def awaiting_release({:call, from}, :state, data),
    do: {:keep_state, data, [{:reply, from, :awaiting_release}]}

  def awaiting_release(_type, _event, data), do: {:keep_state, data}

  # ---- connected-state receive handling ---------------------------------------
  defp rx_connected(%Frame{type: :i, ns: ns, nr: nr, info: info, pf: pf}, data) do
    data = ack(data, nr)

    data =
      if ns == data.vr do
        notify(data, {:data, info})
        %{data | vr: rem(data.vr + 1, 8)}
      else
        # out-of-sequence: re-acknowledge our current V(R) (MVP: no REJ)
        data
      end

    tx(data, Frame.rr(data.vr, false, pf))
    data = flush_sendq(data)
    {:keep_state, data, t1_action(data)}
  end

  defp rx_connected(%Frame{type: type, nr: nr}, data) when type in [:rr, :rnr] do
    data = ack(data, nr) |> flush_sendq()
    {:keep_state, data, t1_action(data)}
  end

  defp rx_connected(%Frame{type: :disc, pf: pf}, data) do
    tx(data, Frame.ua(pf))
    notify(data, {:disconnected, :remote})
    {:next_state, :disconnected, reset(data)}
  end

  defp rx_connected(%Frame{type: :sabm, pf: pf}, data) do
    # remote re-established: reset sequence state and ack
    d = reset(data)
    tx(d, Frame.ua(pf))
    {:keep_state, d}
  end

  defp rx_connected(%Frame{type: :dm}, data) do
    notify(data, {:disconnected, :remote})
    {:next_state, :disconnected, reset(data)}
  end

  defp rx_connected(_frame, data), do: {:keep_state, data}

  # ---- helpers ----------------------------------------------------------------
  # Send as many queued I-frames as the window allows.
  defp flush_sendq(data) do
    if outstanding(data) < @window and not :queue.is_empty(data.sendq) do
      {{:value, payload}, q} = :queue.out(data.sendq)
      ns = data.vs
      tx(data, Frame.info(ns, data.vr, payload))

      %{data | sendq: q, vs: rem(data.vs + 1, 8), unacked: data.unacked ++ [{ns, payload}]}
      |> flush_sendq()
    else
      data
    end
  end

  # Process an incoming N(R): drop acknowledged frames, advance V(A).
  defp ack(data, nr) do
    n = rem(nr - data.va + 8, 8)
    {_dropped, rest} = Enum.split(data.unacked, n)
    %{data | va: nr, unacked: rest, retries: 0}
  end

  defp outstanding(%{vs: vs, va: va}), do: rem(vs - va + 8, 8)

  defp reset(data),
    do: %{data | vs: 0, vr: 0, va: 0, retries: 0, unacked: [], sendq: :queue.new()}

  defp arm_t1(data), do: {:state_timeout, data.t1, :t1}

  # No outstanding frames → cancel T1; otherwise (re)arm it.
  defp t1_action(data) do
    if data.unacked == [], do: [{:state_timeout, :infinity, :t1}], else: [arm_t1(data)]
  end

  defp tx(%__MODULE__{tx: send_fun} = data, %Frame{} = f) when is_function(send_fun, 1) do
    bytes = Frame.encode(%{f | dest: data.remote, src: data.local})
    send_fun.(bytes)
    :ok
  end

  defp notify(data, msg), do: send(data.owner, {:l2, self(), msg})
end
