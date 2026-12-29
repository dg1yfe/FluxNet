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
  fully testable off-Windows; only `read_registry/1` touches the registry (and only
  on Windows). Drivers with a clean FluxNet equivalent map directly; the rest are
  emitted as review comments (nothing is silently dropped):

    * `6PACK.DLL` → `type = "sixpack"` (Port→serial, COM Baudrate→speed, TxDelays→txd,
      Baudrates→baud, Modes bit 7→duplex). A stored TX delay is kept, 0 included;
      without one, `txd` is left out and the port takes FluxNet's default for its
      bit rate (`FluxCore.Config.default_txd/1`)
    * `as296.dll` → `type = "as296"` (Mode, TxD9600/TxD4800/TxD1200 1:1, with the DLL's
      defaults and clamps)
    * `KISS.DLL`  → `type = "serial"`  (Port→serial, Baudrate→speed, `Mode`&0x2→`crc="rmnc"`)
    * `axip.dll`  → `type = "axudp"`   (bind `Port` + `Destinations[]`/`Destination Ports[]` → `peers`)
    * `PR430.DLL` (soundcard), `ipx.dll` (obsolete), the node (`flxnod32`) → comments

  The output is a starting point to review, not a silent takeover — always writes
  a `mycall` placeholder and never overwrites an existing `station.toml`.

  ## Which registry view

  FlexNet/32 is a **32-bit** program. WOW64 redirects a 32-bit process's
  `HKLM\\Software` access to `HKLM\\SOFTWARE\\WOW6432Node\\…` (documented: Microsoft,
  "Registry Redirector"). So a FlexNet config written by 32-bit FLEXCTL on 64-bit
  Windows should land there. That is _inferred_: no real FLEXCTL has been run on
  64-bit Windows to confirm it. The FluxNet BEAM is 64-bit and
  reads the 64-bit view. `:win32reg` has no `KEY_WOW64_32KEY` option: OTP's
  `registry_drv.c` opens keys with plain `KEY_READ`/`KEY_WRITE`. So this module
  opens the `WOW6432Node` path **directly** as an ordinary key.
  Microsoft calls that location "reserved by the system" and advises against
  direct access ("may change"), so this is a pragmatic workaround, not a
  documented API. A config migrated by a 64-bit `regedit` import lands in the
  native path instead.

  **UAC virtualization (measured).** FLEXCTL is a legacy 32-bit program without
  a manifest, so when it runs **non-elevated** (the normal double-click case)
  Windows virtualizes its `HKLM` writes into the user's VirtualStore: the whole
  config lands in
  `HKCU\\Software\\Classes\\VirtualStore\\MACHINE\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32`,
  and a non-elevated kernel reads it back from there. Run elevated, it writes
  `HKLM\\SOFTWARE\\WOW6432Node\\FlexNet` and does not see the VirtualStore copy
  (measured with the original FlexNet/32 on Windows 11 ARM64).
  The VirtualStore is per user: the importer finds it for the user it runs as
  (the installer elevates the same user in admin-approval mode; another admin
  account has its own `HKCU`).

  `read_registry/1` therefore checks, in order (`registry_paths/0`):

    1. `HKCU\\Software\\Classes\\VirtualStore\\MACHINE\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32`
       (what a non-elevated FlexNet writes and uses; measured),
    2. `HKLM\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32` (the 32-bit view; elevated
       FlexNet; measured),
    3. `HKLM\\SOFTWARE\\FlexNet\\Drv32` (the native view; the only one on 32-bit
       Windows), and
    4. `HKCU\\Software\\Classes\\VirtualStore\\MACHINE\\SOFTWARE\\FlexNet\\Drv32`
       (the VirtualStore of a 32-bit Windows; _inferred_, not measured),

  and imports the first that has channels; the others with channels are
  reported (`also_found`). The chosen path is reported by
  `cli_import/2` and recorded in the TOML header. The selection
  (`select_source/1`) is pure, and the reader is injectable, so both are tested
  off-Windows.
  """

  alias FluxCore.Config

  @vstore_wow {"HKCU\\Software\\Classes\\VirtualStore\\MACHINE\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32",
               ~c"\\hkcu\\Software\\Classes\\VirtualStore\\MACHINE\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32"}
  @wow6432 {"HKLM\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32",
            ~c"\\hklm\\SOFTWARE\\WOW6432Node\\FlexNet\\Drv32"}
  @native {"HKLM\\SOFTWARE\\FlexNet\\Drv32", ~c"\\hklm\\SOFTWARE\\FlexNet\\Drv32"}
  @vstore_native {"HKCU\\Software\\Classes\\VirtualStore\\MACHINE\\SOFTWARE\\FlexNet\\Drv32",
                  ~c"\\hkcu\\Software\\Classes\\VirtualStore\\MACHINE\\SOFTWARE\\FlexNet\\Drv32"}

  @typedoc "A decoded FlexNet channel: `%{channel: n, values: %{name => value}}`."
  @type channel :: %{channel: non_neg_integer(), values: map()}

  @typedoc """
  A registry read: the channels, the path they came from (`nil` if none had
  any), and other searched paths that also had channels (not imported).
  """
  @type found :: %{channels: [channel()], source: String.t() | nil, also_found: [String.t()]}

  @doc """
  Read the registry (Windows) and render a `station.toml`. Returns the TOML and
  the registry path it came from, or `{:error, reason}` (`:no_flexnet` when no
  searched path has channels). `opts` are passed to `read_registry/1`.
  """
  @spec run(keyword()) :: {:ok, String.t(), String.t()} | {:error, term()}
  def run(opts \\ []) do
    case read_registry(opts) do
      {:ok, %{channels: []}} -> {:error, :no_flexnet}
      {:ok, %{channels: channels, source: source}} -> {:ok, to_toml(channels, source), source}
      {:error, _} = err -> err
    end
  end

  @doc """
  Render a `station.toml` from decoded channels — each `%{channel: n, values: map}`
  (value names as in the registry: `"DLL"`, `"Port"`, `"COM Baudrate"`, …). Pure.
  `source` is the registry path named in the header (default: the native path).
  """
  @spec to_toml([map()], String.t()) :: String.t()
  def to_toml(channels, source \\ elem(@native, 0)) do
    mapped = Enum.map(channels, &map_channel/1)
    ports = for {:port, p} <- mapped, do: port_block(p)
    notes = for {:note, n} <- mapped, do: "# " <> n

    IO.iodata_to_binary([
      header(source),
      "\n",
      Enum.intersperse(ports, "\n"),
      notes_section(notes)
    ])
  end

  @doc """
  The registry paths searched for FlexNet channels, in preference order, as
  `{display_path, win32reg_key}`: the user's VirtualStore copy of the 32-bit
  view, the 32-bit view (`WOW6432Node`), the native path, and the VirtualStore
  copy of the native path. See the moduledoc for why.
  """
  @spec registry_paths() :: [{String.t(), charlist()}]
  def registry_paths, do: [@vstore_wow, @wow6432, @native, @vstore_native]

  @doc """
  Read FlexNet's channels from the registry, checking every `registry_paths/0`
  entry, and pick one with `select_source/1`.

  `{:error, :not_windows}` off-Windows unless a reader is injected. Options:

    * `:reader` — `fn win32reg_key -> {:ok, [channel]} | {:error, term} end`, called
      once per searched path (default: the `:win32reg` reader). For tests.
  """
  @spec read_registry(keyword()) :: {:ok, found()} | {:error, term()}
  def read_registry(opts \\ []) do
    reader = Keyword.get(opts, :reader)

    cond do
      reader ->
        read_paths(reader)

      match?({:win32, _}, :os.type()) ->
        read_paths(&read_win32/1)

      true ->
        {:error, :not_windows}
    end
  end

  defp read_paths(reader) do
    registry_paths()
    |> Enum.map(fn {label, key} -> {label, reader.(key)} end)
    |> select_source()
  end

  @doc """
  Choose which registry read to import, from `[{display_path, read_result}]` in
  preference order: the **first path with channels** wins. Other paths that also
  had channels are listed in `also_found`. If no path has channels, a read error
  (if any) is returned. Otherwise the result is empty with `source: nil`. Pure.
  """
  @spec select_source([{String.t(), {:ok, [channel()]} | {:error, term()}}]) ::
          {:ok, found()} | {:error, term()}
  def select_source(reads) do
    with_channels = for {label, {:ok, [_ | _] = chs}} <- reads, do: {label, chs}

    case with_channels do
      [{label, chs} | rest] ->
        {:ok, %{channels: chs, source: label, also_found: Enum.map(rest, &elem(&1, 0))}}

      [] ->
        case Enum.find(reads, &match?({_, {:error, _}}, &1)) do
          {_label, {:error, _} = err} -> err
          nil -> {:ok, %{channels: [], source: nil, also_found: []}}
        end
    end
  end

  @doc """
  Convenience entry point for the installer / release `eval`: import the registry
  into `path`, **without** overwriting an existing file. Prints what it did,
  including the registry path it read. `opts` are passed to `read_registry/1`.

  `path` defaults to `$FLUXNET_IMPORT_TARGET`, then `$FLUXNET_CONFIG`, then
  `./station.toml`. The installer uses `FLUXNET_IMPORT_TARGET` with
  `FLUXNET_CONFIG` cleared, so the import never depends on the station config
  it is about to create; see `default_path/1`.
  """
  @spec cli_import(Path.t(), keyword()) :: :ok
  def cli_import(path \\ default_path(), opts \\ []) do
    if File.exists?(path) do
      IO.puts("station.toml already exists at #{path}; not overwriting.")
    else
      import_into(path, opts)
    end

    :ok
  end

  defp import_into(path, opts) do
    case read_registry(opts) do
      {:ok, %{channels: []}} ->
        IO.puts("No FlexNet config in the registry (checked #{searched()}); nothing imported.")

      {:ok, %{channels: channels, source: source, also_found: also}} ->
        File.write!(path, to_toml(channels, source))
        IO.puts("Imported FlexNet config from #{source} -> #{path}")

        for other <- also,
            do: IO.puts("Note: #{other} also has FlexNet channels; not imported.")

      {:error, :not_windows} ->
        IO.puts("Registry import is Windows-only.")

      {:error, reason} ->
        IO.puts("Import failed: #{inspect(reason)}")
    end
  end

  defp searched, do: Enum.map_join(registry_paths(), ", ", &elem(&1, 0))

  defp default_path, do: default_path(System.get_env())

  @doc """
  The target `cli_import/2` writes to when no path is given, from an environment
  map: `FLUXNET_IMPORT_TARGET`, else `FLUXNET_CONFIG`, else `./station.toml`.
  """
  @spec default_path(%{optional(String.t()) => String.t()}) :: Path.t()
  def default_path(env) do
    env["FLUXNET_IMPORT_TARGET"] || env["FLUXNET_CONFIG"] ||
      Path.join(File.cwd!(), "station.toml")
  end

  # ---- registry (Windows) -----------------------------------------------------
  # Read Channel 0..15 under `base` (a win32reg key). A missing key or channel is
  # simply absent, so a path with no FlexNet config reads as {:ok, []}.
  defp read_win32(base) do
    {:ok, reg} = :win32reg.open([:read])

    try do
      {:ok, for(n <- 0..15, ch = read_channel(reg, base, n), do: ch)}
    after
      :win32reg.close(reg)
    end
  rescue
    e -> {:error, {:registry, Exception.message(e)}}
  catch
    kind, e -> {:error, {:registry, {kind, e}}}
  end

  defp read_channel(reg, base, n) do
    key = base ++ ~c"\\Channel #{n}"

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
        # The channel's HF rate (Baudrates, u16 / 100) is FlexNet's only source
        # for it; missing or 0 disables the channel there. So such a channel is
        # not imported as a port.
        case u16_0(v, "Baudrates") do
          b when is_integer(b) and b > 0 ->
            {:port, sixpack_port(n, v)}

          _ ->
            {:note,
             "channel #{n}: 6PACK with no HF bit rate (Baudrates missing or 0): disabled in FlexNet, skipped"}
        end

      d when d in ["kiss.dll", "kiss"] ->
        {:port, kiss_port(n, v)}

      d when d in ["axip.dll", "axip"] ->
        {:port, axip_port(n, v)}

      d when d in ["as296.dll", "as296"] ->
        {:port, as296_port(n, v)}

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
      # REG_BINARY u16 per channel: Baudrates = HF baud / 100,
      # Modes bit 7 = duplex. Little-endian is _inferred_ (x86).
      baud: with(b when is_integer(b) and b > 0 <- u16_0(v, "Baudrates"), do: b * 100),
      duplex: with(m when is_integer(m) <- u16_0(v, "Modes"), do: Bitwise.band(m, 0x80) != 0),
      note:
        "6PACK on #{str(v, "Port") || "COM?"} (ring of #{int(v, "Channels") || 1} TNC[s]); channel/txd may need per-ring tuning"
    }
  end

  # as296.dll's configuration: REG_DWORD Mode/TxD9600/TxD4800/TxD1200,
  # read with the DLL's own defaults and clamps, including its bug: an
  # out-of-range TxD4800 falls back to 12 (the 9600 default), not 16.
  defp as296_port(n, v) do
    dword = fn k -> with(x when is_integer(x) <- v[k], do: x) end

    mode = with m when is_integer(m) and m in 0..6 <- dword.("Mode"), do: m, else: (_ -> 0)
    t = fn k, default, clamp_to -> clamp_txd(dword.(k), default, clamp_to) end

    %{
      id: n,
      type: "as296",
      mode: mode,
      txd9600: t.("TxD9600", Config.default_txd(9600), 12),
      txd4800: t.("TxD4800", Config.default_txd(4800), 12),
      txd1200: t.("TxD1200", Config.default_txd(1200), 25),
      note:
        "AATiS AS296 USB modem (mode #{mode}); needs the flux_as296 sidecar. " <>
          "Do not run FlexNet with as296.dll at the same time"
    }
  end

  defp clamp_txd(nil, default, _clamp_to), do: default
  defp clamp_txd(x, _default, clamp_to) when x > 255, do: clamp_to
  defp clamp_txd(x, _default, _clamp_to), do: x

  defp u16_0(v, k) do
    case v[k] do
      <<lo, hi, _::binary>> -> lo + hi * 256
      _ -> nil
    end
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
  defp header(source) do
    """
    # station.toml — imported from a FlexNet install's Windows registry
    # (#{source}). REVIEW before use: set your callsign, add any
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
        kv("mode", p[:mode]),
        kv("txd9600", p[:txd9600]),
        kv("txd4800", p[:txd4800]),
        kv("txd1200", p[:txd1200]),
        kv("baud", p[:baud]),
        kv("duplex", p[:duplex]),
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
  defp kv(k, v) when is_boolean(v), do: "#{k} = #{v}"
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
