defmodule FluxCore.IP.Fragment do
  @moduledoc """
  RFC 791 fragmentation, as FlexNet/32 does for datagram (UI) mode: each
  fragment at most `max` bytes (256 on AX.25), fragment payload a multiple of
  8, MF on every fragment but the last (the last keeps the original's MF, so a
  fragment can be fragmented again), offsets accumulated from the original's.

  Options: only options with the "copied" flag (bit 0x80 of the type) go into
  the fragments after the first, as RFC 791 says. With `copy_all_options:
  true` every fragment gets all of them, as the original does (for datagrams
  without options both are the same).
  """
  alias FluxCore.IP.Packet

  @doc """
  `{:ok, [datagram]}` (one element if it already fits), `{:error, :df}` if it
  needs fragmenting but has DF set, or `{:error, reason}` for a bad datagram.
  """
  @spec fragment(binary(), pos_integer(), keyword()) :: {:ok, [binary()]} | {:error, atom()}
  def fragment(datagram, max \\ 256, opts \\ []) do
    with {:ok, h, payload} <- Packet.parse(datagram) do
      cond do
        h.total_length <= max -> {:ok, [binary_part(datagram, 0, h.total_length)]}
        h.df -> {:error, :df}
        true -> split(h, payload, max, Keyword.get(opts, :copy_all_options, false))
      end
    end
  end

  defp split(h, payload, max, copy_all?) do
    first_opts = Packet.options(h)
    later_opts = if copy_all?, do: first_opts, else: copied_options(first_opts)

    if max - 20 - byte_size(first_opts) < 8 or max - 20 - byte_size(later_opts) < 8 do
      {:error, :too_small}
    else
      {:ok, do_split(h, payload, max, 0, first_opts, later_opts, [])}
    end
  end

  defp do_split(h, payload, max, done, opts, later_opts, acc) do
    room = Bitwise.band(max - 20 - byte_size(opts), Bitwise.bnot(7))
    last? = byte_size(payload) - done <= room
    n = if last?, do: byte_size(payload) - done, else: room
    data = binary_part(payload, done, n)
    mf = if last?, do: h.mf, else: true

    hdr =
      Packet.build_header(h, opts, 20 + byte_size(opts) + n, false, mf, h.offset + div(done, 8))

    acc = [hdr <> data | acc]

    if last?,
      do: Enum.reverse(acc),
      else: do_split(h, payload, max, done + n, later_opts, later_opts, acc)
  end

  # RFC 791 option list: EOL (0) and NOP (1) are single bytes; others are
  # {type, length, data}. Keep only the "copied" ones, padded to 4 bytes.
  @doc false
  def copied_options(opts), do: opts |> keep_copied(<<>>) |> pad4()

  defp keep_copied(<<0, _::binary>>, acc), do: acc
  defp keep_copied(<<1, rest::binary>>, acc), do: keep_copied(rest, acc)

  defp keep_copied(<<type, len, _::binary>> = bin, acc) when len >= 2 and byte_size(bin) >= len do
    <<opt::binary-size(^len), rest::binary>> = bin
    acc = if Bitwise.band(type, 0x80) != 0, do: acc <> opt, else: acc
    keep_copied(rest, acc)
  end

  defp keep_copied(_, acc), do: acc

  defp pad4(bin) do
    case rem(byte_size(bin), 4) do
      0 -> bin
      r -> bin <> :binary.copy(<<0>>, 4 - r)
    end
  end
end
