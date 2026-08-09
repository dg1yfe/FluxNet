defmodule FluxCore.Config do
  @moduledoc """
  FluxNet station configuration, loaded from a user-editable **TOML** file.

  Holds station identity, the channel transport, timing, and a default digipeater
  path — so a station can run from a config file instead of long CLI invocations.
  Read-only (the user hand-edits it); machine-written state uses `FluxCore.Store`.

  Precedence when the client assembles its settings: struct defaults < TOML file
  < CLI flags (`merge/2`).

  ## Example (`station.toml`)
      mycall = "N0CALL-1"
      path   = ["DB0REL-1"]

      [transport]
      type = "tcp"        # or "serial"
      host = "127.0.0.1"
      port = 8001

      [timing]
      t1 = 3000
      t3 = 180000
      n2 = 4
  """

  defstruct mycall: "N0CALL",
            transport: :tcp,
            host: "127.0.0.1",
            port: 8001,
            serial: nil,
            speed: 9600,
            t1: 3_000,
            t3: 180_000,
            t1_max: 30_000,
            n2: 4,
            path: [],
            monitor: false,
            digipeat: false,
            data_dir: nil

  @type t :: %__MODULE__{}

  @doc "A config with all defaults."
  @spec defaults() :: t()
  def defaults, do: %__MODULE__{}

  @doc "Load and parse a TOML config file into a `%Config{}`."
  @spec load(Path.t()) :: {:ok, t()} | {:error, term()}
  def load(path) do
    case Toml.decode_file(path) do
      {:ok, map} -> {:ok, from_map(map)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Build a `%Config{}` from a decoded (string-keyed) map, flattening the optional
  `[transport]` and `[timing]` sections over the defaults. Unknown keys ignored.
  """
  @spec from_map(map()) :: t()
  def from_map(map) when is_map(map) do
    d = defaults()
    transport = section(map, "transport")
    timing = section(map, "timing")
    serial = get(transport, "serial", d.serial)

    %__MODULE__{
      mycall: get(map, "mycall", d.mycall),
      transport: transport_type(get(transport, "type", nil), serial),
      host: get(transport, "host", d.host),
      port: get(transport, "port", d.port),
      serial: serial,
      speed: get(transport, "speed", d.speed),
      t1: get(timing, "t1", d.t1),
      t3: get(timing, "t3", d.t3),
      t1_max: get(timing, "t1_max", d.t1_max),
      n2: get(timing, "n2", d.n2),
      path: get(map, "path", d.path),
      monitor: get(map, "monitor", d.monitor),
      digipeat: get(map, "digipeat", d.digipeat),
      data_dir: get(map, "data_dir", d.data_dir)
    }
  end

  @doc """
  Apply CLI keyword overrides onto a config (only present, non-nil keys that
  name a struct field). CLI flags win over the file.
  """
  @spec merge(t(), keyword()) :: t()
  def merge(%__MODULE__{} = config, overrides) do
    Enum.reduce(overrides, config, fn {k, v}, acc ->
      if not is_nil(v) and Map.has_key?(acc, k), do: Map.put(acc, k, v), else: acc
    end)
  end

  # ---- helpers ----------------------------------------------------------------
  defp section(map, key) do
    case Map.get(map, key) do
      m when is_map(m) -> m
      _ -> %{}
    end
  end

  defp get(map, key, default), do: Map.get(map, key, default)

  defp transport_type("serial", _serial), do: :serial
  defp transport_type("tcp", _serial), do: :tcp
  # No explicit type: infer serial if a device was given, else TCP.
  defp transport_type(_other, serial) when is_binary(serial), do: :serial
  defp transport_type(_other, _serial), do: :tcp
end
