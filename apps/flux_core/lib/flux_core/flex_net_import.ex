defmodule FluxCore.FlexNetImport do
  @moduledoc """
  Import an existing FlexNet install's config into a FluxNet `station.toml`.

  FlexNet keeps its live config in the **Windows registry** — the kernel reads
  `HKLM\\Software\\FlexNet\\Drv32\\Channel <N>` at boot to load each channel's
  driver DLL and its parameters (FLEXCTL is just the editor; there is no separate
  "config file"). This module reads those channels and maps each to a FluxNet
  `[[port]]`, so migrating from FlexNet to FluxNet on the same PC carries the ports
  and their params across.

  The mapping (`to_toml/1`) is **pure** — it takes the decoded channels, so it is
  fully testable off-Windows; only `read_registry/0` touches the registry (and only
  on Windows). Drivers with a clean FluxNet equivalent map directly; the rest are
  emitted as review comments (nothing is silently dropped):

    * `6PACK.DLL` → `type = "sixpack"` (Port→serial, COM Baudrate→speed, TxDelays→txd)
    * `KISS.DLL`  → `type = "serial"`  (Port→serial, Baudrate→speed, `Mode`&0x2→`crc="rmnc"`)
    * `axip.dll`  → `type = "axudp"`   (bind `Port` + `Destinations[]`/`Destination Ports[]` → `peers`)
    * `PR430.DLL` (soundcard), `ipx.dll` (obsolete), the node (`flxnod32`) → comments

  The output is a starting point to review, not a silent takeover — always writes
  a `mycall` placeholder and never overwrites an existing `station.toml`.
  """

  @doc "Read the registry (Windows) and render a `station.toml`, or `{:error, reason}`."
  @spec run() :: {:ok, String.t()} | {:error, term()}
  def run do
    case read_registry() do
      {:ok, []} -> {:error, :no_flexnet}
      {:ok, channels} -> {:ok, to_toml(channels)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Render a `station.toml` from decoded channels — each `%{channel: n, values: map}`
  (value names as in the registry: `"DLL"`, `"Port"`, `"COM Baudrate"`, …). Pure.
  """
  @spec to_toml([map()]) :: String.t()
  def to_toml(channels) do
    mapped = Enum.map(channels, &map_channel/1)
    ports = for {:port, p} <- mapped, do: port_block(p)
    notes = for {:note, n} <- mapped, do: "# " <> n

    IO.iodata_to_binary([header(), "\n", Enum.intersperse(ports, "\n"), notes_section(notes)])
  end

  @doc """
  Read the registry into `[%{channel, values}]` (Windows only). `{:error,
  :not_windows}` elsewhere; `{:ok, []}` when no FlexNet config is present.
  """
  @spec read_registry() :: {:ok, [map()]} | {:error, term()}
  def read_registry do
    if match?({:win32, _}, :os.type()), do: read_win32(), else: {:error, :not_windows}
  end

  @doc """
  Convenience entry point for the installer / release `eval`: import the registry
  into `path` (default `$FLUXNET_CONFIG` or `./station.toml`), **without**
  overwriting an existing file. Prints what it did.
  """
  @spec cli_import(Path.t()) :: :ok
  def cli_import(path \\ default_path()) do
    cond do
      File.exists?(path) ->
        IO.puts("station.toml already exists at #{path}; not overwriting.")

      true ->
        case run() do
          {:ok, toml} ->
            File.write!(path, toml)
            IO.puts("Imported FlexNet config -> #{path}")

          {:error, :no_flexnet} ->
            IO.puts("No FlexNet config in the registry; nothing imported.")

          {:error, :not_windows} ->
            IO.puts("Registry import is Windows-only.")

          {:error, reason} ->
            IO.puts("Import failed: #{inspect(reason)}")
        end
    end

    :ok
  end

  defp default_path,
    do: System.get_env("FLUXNET_CONFIG") || Path.join(File.cwd!(), "station.toml")

  # ---- registry (Windows) -----------------------------------------------------
  defp read_win32 do
    {:ok, reg} = :win32reg.open([:read])

    try do
      {:ok, for(n <- 0..15, ch = read_channel(reg, n), do: ch)}
    after
      :win32reg.close(reg)
    end
  rescue
    e -> {:error, {:registry, Exception.message(e)}}
  catch
    kind, e -> {:error, {:registry, {kind, e}}}
  end

  defp read_channel(reg, n) do
    key = ~c"\\hklm\\SOFTWARE\\FlexNet\\Drv32\\Channel #{n}"

    with :ok <- :win32reg.change_key(reg, key),
         {:ok, vals} <- :win32reg.values(reg) do
      %{channel: n, values: Map.new(vals, fn {k, v} -> {to_string(k), reg_value(v)} end)}
    else
      _ -> nil
    end
  end

  defp reg_value(v) when is_list(v), do: to_string(v)
  defp reg_value(v), do: v

  # ---- mapping (pure) ---------------------------------------------------------
  defp map_channel(%{channel: n, values: v}) do
    case dll_name(v) do
      d when d in ["6pack.dll", "6pack"] ->
        {:port, sixpack_port(n, v)}

      d when d in ["kiss.dll", "kiss"] ->
        {:port, kiss_port(n, v)}

      d when d in ["axip.dll", "axip"] ->
        {:port, axip_port(n, v)}

      "pr430.dll" ->
        {:note,
         "channel #{n}: PR430 soundcard modem — no direct FluxNet transport; add a soundmodem/KISS [[port]] by hand"}

      "ipx.dll" ->
        {:note, "channel #{n}: ipx.dll (obsolete IPX) — out of scope, skipped"}

      d when d in ["flxnod32.dll", "flxnod32"] ->
        {:note,
         "channel #{n}: node/digipeater (flxnod32) — enable with a [node] section (set the node callsign)"}

      "" ->
        {:note, "channel #{n}: no driver — skipped"}

      other ->
        {:note, "channel #{n}: unrecognised driver #{inspect(other)} — map by hand"}
    end
  end

  defp sixpack_port(n, v) do
    %{
      id: n,
      type: "sixpack",
      serial: str(v, "Port"),
      speed: int(v, "COM Baudrate"),
      channel: 0,
      txd: txdelay(v),
      note:
        "6PACK on #{str(v, "Port") || "COM?"} (ring of #{int(v, "Channels") || 1} TNC[s]); channel/txd may need per-ring tuning"
    }
  end

  defp kiss_port(n, v) do
    base = %{id: n, type: "serial", serial: str(v, "Port"), speed: int(v, "Baudrate")}

    case kiss_crc(v) do
      nil -> Map.put(base, :note, "KISS TNC on serial")
      crc -> base |> Map.put(:crc, crc) |> Map.put(:note, "KISS TNC on serial (RMNC KISS-CRC)")
    end
  end

  # FlexNet's KISS `Mode` is a REG_DWORD bitfield; bit 0x2 turns on the RMNC KISS-CRC
  # (DK7WJ "RKISS": CRC-16/CCITT, 0x20 frame marker). No other bit is used by the driver,
  # and there is no SMACK path. -> FluxNet `crc = "rmnc"`, else plain KISS.
  defp kiss_crc(v) do
    case int(v, "Mode") do
      m when is_integer(m) and Bitwise.band(m, 2) != 0 -> "rmnc"
      _ -> nil
    end
  end

  # axip.dll's peers ARE in the same Drv32\Channel key (verified in the RE): a local
  # bind `Port` plus the parallel per-channel arrays Destinations[] (u32 IPv4) and
  # `Destination Ports` (big-endian u16). Peer i is live iff its IP and port are both
  # non-zero. NB: `Port` here is a 2-byte BE bind port, NOT a COM string as it is for
  # 6PACK/KISS -- interpret each value in the context of its driver.
  defp axip_port(n, v) do
    peers = axip_peers(v)

    base =
      case axip_bind_port(v) do
        nil -> %{id: n, type: "axudp"}
        p -> %{id: n, type: "axudp", port: p}
      end

    case peers do
      [] ->
        Map.put(
          base,
          :note,
          "axip.dll -> AXUDP: no configured peers in the registry; add peers = [\"host:port\"] by hand"
        )

      _ ->
        base
        |> Map.put(:peers, peers)
        |> Map.put(
          :note,
          "axip.dll -> AXUDP (#{length(peers)} peer[s]); per-peer Modes[] not carried (semantics undecoded)"
        )
    end
  end

  # `Port` for axip is REG_BINARY, 2 bytes big-endian (the stored htons() result).
  defp axip_bind_port(v) do
    case Map.get(v, "Port") do
      <<p::16-big>> -> p
      _ -> nil
    end
  end

  defp axip_peers(v) do
    count = int(v, "Channels") || 0
    ips = chunk(Map.get(v, "Destinations"), 4)
    ports = chunk(Map.get(v, "Destination Ports"), 2)
    limit = if count > 0, do: count, else: min(length(ips), length(ports))

    Enum.zip(ips, ports)
    |> Enum.take(limit)
    |> Enum.flat_map(fn {ip, port} ->
      case {ipv4(ip), be16(port)} do
        {addr, p} when is_binary(addr) and is_integer(p) and p > 0 and addr != "0.0.0.0" ->
          ["#{addr}:#{p}"]

        _ ->
          []
      end
    end)
  end

  defp chunk(bin, size) when is_binary(bin), do: for(<<c::binary-size(^size) <- bin>>, do: c)
  defp chunk(_bin, _size), do: []

  defp ipv4(<<a, b, c, d>>), do: "#{a}.#{b}.#{c}.#{d}"
  defp ipv4(_), do: nil

  defp be16(<<p::16-big>>), do: p
  defp be16(_), do: nil

  # ---- TOML rendering ---------------------------------------------------------
  defp header do
    """
    # station.toml — imported from a FlexNet install's Windows registry
    # (HKLM\\Software\\FlexNet\\Drv32). REVIEW before use: set your callsign, add any
    # AXUDP/AXIP peers, and sanity-check per-port params. One [[port]] per FlexNet
    # channel; drivers with no FluxNet equivalent are listed as comments below.
    # Generated by `mix flux.import_flexnet`.
    mycall = "N0CALL-1"   # TODO: set your callsign
    """
  end

  defp port_block(p) do
    first = "[[port]]" <> if(p[:note], do: "   # #{p.note}", else: "")

    fields =
      [
        "id = #{p.id}",
        kv("type", p[:type]),
        kv("serial", p[:serial]),
        kv("speed", p[:speed]),
        kv("crc", p[:crc]),
        kv("port", p[:port]),
        kv("channel", p[:channel]),
        kv("txd", p[:txd]),
        peers_kv(p[:peers])
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join([first | fields], "\n") <> "\n"
  end

  defp notes_section([]), do: []

  defp notes_section(notes),
    do: [
      "\n# --- channels not auto-mapped (map by hand) ---\n",
      Enum.intersperse(notes, "\n"),
      "\n"
    ]

  defp kv(_k, nil), do: nil
  defp kv(k, v) when is_integer(v), do: "#{k} = #{v}"
  defp kv(k, v) when is_binary(v), do: ~s(#{k} = "#{v}")

  defp peers_kv(nil), do: nil
  defp peers_kv([]), do: nil

  defp peers_kv(peers) when is_list(peers),
    do: "peers = [" <> Enum.map_join(peers, ", ", &~s("#{&1}")) <> "]"

  # ---- value helpers ----------------------------------------------------------
  defp dll_name(v),
    do: (str(v, "DLL") || "") |> String.split(~r{[\\/]}) |> List.last() |> String.downcase()

  defp str(v, k) do
    case Map.get(v, k) do
      s when is_binary(s) and s != "" -> s
      c when is_list(c) -> to_string(c)
      _ -> nil
    end
  end

  defp int(v, k) do
    case Map.get(v, k) do
      i when is_integer(i) -> i
      s when is_binary(s) -> with {n, _} <- Integer.parse(s), do: n, else: (_ -> nil)
      _ -> nil
    end
  end

  defp txdelay(v) do
    case Map.get(v, "TxDelays") do
      <<b, _::binary>> -> b
      [b | _] -> b
      _ -> nil
    end
  end
end
