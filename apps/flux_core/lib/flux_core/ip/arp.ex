defmodule FluxCore.IP.ARP do
  @moduledoc """
  ARP over AX.25 (RFC 826 with hardware type 3, AX.25; protocol `0xCC`; 7-byte
  hardware addresses in on-air callsign form, 4-byte IPv4), carried in frames
  with PID `0xCD`. 30 bytes: htype, ptype, hlen, plen, op, SHA, SPA, THA, TPA.

  Ops: 1 request, 2 reply; 3 and 4 (reverse request/reply, RFC 903).

  Interoperability with FlexNet/32's IP coupler (observed behaviour):
    * it answers requests for its host's IP (op 1 → 2) and op 3 whose THA is
      its gateway call (→ 4);
    * the THA of its replies is **not** meaningful (garbage), so a reply's THA
      is never read here;
    * it never sends requests and does not learn from ARP.
  """
  alias FluxCore.AX25.Address

  @htype_ax25 3
  @ptype_ip 0xCC

  @type t :: %{
          op: 1..4,
          sha: Address.t(),
          spa: FluxCore.IP.Prefix.addr(),
          tha: Address.t() | nil,
          tpa: FluxCore.IP.Prefix.addr()
        }

  @doc """
  Decode an ARP packet (≥ 30 bytes; trailing bytes ignored). The THA of a reply
  is returned as `nil` (not trusted).
  """
  @spec decode(binary()) :: {:ok, t()} | {:error, atom()}
  def decode(
        <<@htype_ax25::16, @ptype_ip::16, 7, 4, op::16, sha::binary-7, spa::32, tha::binary-7,
          tpa::32, _::binary>>
      )
      when op in 1..4 do
    tha = if op in [1, 3], do: addr(tha), else: nil
    {:ok, %{op: op, sha: addr(sha), spa: spa, tha: tha, tpa: tpa}}
  end

  def decode(_), do: {:error, :not_ax25_arp}

  @doc """
  Encode an ARP packet (30 bytes). The sender hardware address is written as
  FlexNet/32 writes it: the 6 shifted characters, then `(ssid << 1) | 1`
  (reserved bits clear, end bit set). The target hardware address is the
  given callsign in normal address form (`0x60 | ssid << 1`); FlexNet/32 leaves
  it unwritten, FluxNet fills it (with `tha_zero: true`: 7 zero bytes).
  """
  @spec encode(t(), keyword()) :: binary()
  def encode(%{op: op, sha: %Address{} = sha, spa: spa, tpa: tpa} = a, opts \\ []) do
    tha =
      case {opts[:tha_zero], a[:tha]} do
        {true, _} -> <<0::56>>
        {_, %Address{} = t} -> Address.encode(%Address{t | command: false, last: false})
        _ -> <<0::56>>
      end

    <<@htype_ax25::16, @ptype_ip::16, 7, 4, op::16>> <>
      sender_hw(sha) <> <<spa::32>> <> tha <> <<tpa::32>>
  end

  defp sender_hw(%Address{} = a) do
    <<call::binary-6, _ssid>> = Address.encode(%Address{a | command: false, last: false})
    call <> <<Bitwise.bor(Bitwise.bsl(a.ssid, 1), 1)>>
  end

  # Only the call and the SSID bits count (the reserved and last-address bits
  # differ between implementations).
  defp addr(seven), do: %Address{Address.decode(seven) | command: false, last: false}

  @doc """
  The answer to `req` for a station whose call is `own_call` and which answers
  for the IPs `own_ips`: op 1 for one of them → op 2; op 3 whose THA is
  `own_call` → op 4 (as FlexNet/32 does). `nil` if not for us.
  """
  @spec answer(t(), Address.t(), [FluxCore.IP.Prefix.addr()]) :: t() | nil
  def answer(%{op: 1, tpa: tpa} = req, own_call, own_ips) do
    if tpa in own_ips, do: reply(req, 2, own_call, tpa)
  end

  def answer(%{op: 3, tha: tha} = req, own_call, [ip | _]) do
    if tha != nil and same_call?(tha, own_call), do: reply(req, 4, own_call, ip)
  end

  def answer(_req, _own_call, _own_ips), do: nil

  defp reply(req, op, own_call, ip),
    do: %{op: op, sha: own_call, spa: ip, tha: req.sha, tpa: req.spa}

  defp same_call?(a, b), do: a.call == b.call and a.ssid == b.ssid
end
