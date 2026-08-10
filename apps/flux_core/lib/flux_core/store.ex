defmodule FluxCore.Store do
  @moduledoc """
  Atomic JSON persistence for FluxNet's machine-written state.

  State lives in a **data directory** (`$FLUXNET_DATA`, else `~/.fluxnet`). Each
  `save/3` writes to a temporary file and `rename`s it into place, so a reader
  never sees a half-written file (atomic on the same filesystem). Encoding is the
  built-in `JSON` — no dependency.

  This is the persistence foundation; its first consumer will be the future route
  table (see `docs/decisions.md` FD-10/FD-11). Store JSON-encodable maps/lists
  with string keys.
  """

  @doc "The data directory: `$FLUXNET_DATA`, else `~/.fluxnet` (else `.fluxnet`)."
  @spec data_dir() :: String.t()
  def data_dir do
    case System.get_env("FLUXNET_DATA") do
      nil -> Path.join(System.user_home() || ".", ".fluxnet")
      dir -> dir
    end
  end

  @doc "Absolute path of a stored file `name` within `dir`."
  @spec path(String.t(), String.t()) :: String.t()
  def path(name, dir \\ data_dir()), do: Path.join(dir, name)

  @doc """
  Persist `data` (a JSON-encodable map or list) to `name` in `dir`, atomically.
  """
  @spec save(String.t(), map() | list(), String.t()) :: :ok | {:error, term()}
  def save(name, data, dir \\ data_dir()) when is_map(data) or is_list(data) do
    with :ok <- File.mkdir_p(dir),
         target <- path(name, dir),
         tmp <- target <> ".tmp",
         :ok <- File.write(tmp, JSON.encode!(data)),
         :ok <- replace(tmp, target) do
      :ok
    end
  end

  # Atomically move `tmp` onto `target`. On POSIX `File.rename/2` replaces the
  # destination in one step; on Windows it fails when `target` already exists,
  # so fall back to remove-then-rename there (a narrow non-atomic window on
  # Windows only — acceptable for this machine-written state).
  defp replace(tmp, target) do
    case File.rename(tmp, target) do
      :ok ->
        :ok

      {:error, _} ->
        _ = File.rm(target)
        File.rename(tmp, target)
    end
  end

  @doc """
  Load `name` from `dir`. Returns `{:ok, decoded}`, `{:ok, default}` if the file
  does not exist, or `{:error, reason}` for any other read error.
  """
  @spec load(String.t(), term(), String.t()) :: {:ok, term()} | {:error, term()}
  def load(name, default \\ nil, dir \\ data_dir()) do
    case File.read(path(name, dir)) do
      {:ok, bin} -> {:ok, JSON.decode!(bin)}
      {:error, :enoent} -> {:ok, default}
      {:error, reason} -> {:error, reason}
    end
  end
end
