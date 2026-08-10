defmodule Mix.Tasks.Flux.Rawfd do
  @shortdoc "Build the flux_rawfd privileged fd-passing helper into priv/"
  @moduledoc """
  Build the `flux_rawfd` helper (the privileged bit that opens the AXIP raw
  socket) and copy it into `apps/flux_channel/priv/flux_rawfd`, where
  `FluxChannel.RawFd` finds it and a `mix release` bundles it.

      mix flux.rawfd

  The build is unprivileged. Grant the resulting binary the raw-socket privilege
  at install time — it is the only component that needs it:

      Linux:  sudo setcap cap_net_raw+ep <priv>/flux_rawfd
      macOS:  sudo chown root <priv>/flux_rawfd && sudo chmod u+s <priv>/flux_rawfd

  Requires a Rust toolchain (`cargo`).
  """
  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    if match?({:win32, _}, :os.type()) do
      Mix.raise(
        "flux_rawfd is Unix-only (it passes a raw-socket fd over an AF_UNIX socket via " <>
          "SCM_RIGHTS, which Windows lacks). AXIP is not available on Windows; use AXUDP or " <>
          "KISS instead. The rest of FluxNet builds and runs on Windows normally."
      )
    end

    root = umbrella_root()
    crate = Path.join([root, "sidecar", "flux_rawfd"])
    priv = Path.join([root, "apps", "flux_channel", "priv"])
    dst = Path.join(priv, "flux_rawfd")

    unless System.find_executable("cargo") do
      Mix.raise("cargo not found — a Rust toolchain is required to build flux_rawfd")
    end

    Mix.shell().info("Building flux_rawfd (cargo build --release)…")
    {out, code} = System.cmd("cargo", ["build", "--release"], cd: crate, stderr_to_stdout: true)
    if code != 0, do: Mix.raise("cargo build failed:\n#{out}")

    src = Path.join([crate, "target", "release", "flux_rawfd"])
    File.mkdir_p!(priv)
    File.cp!(src, dst)
    File.chmod!(dst, 0o755)

    Mix.shell().info("Built #{dst}")

    Mix.shell().info("""

    Grant it the raw-socket privilege (only this binary needs it):
      Linux:  sudo setcap cap_net_raw+ep #{dst}
      macOS:  sudo chown root #{dst} && sudo chmod u+s #{dst}
    """)
  end

  # Walk up from the current directory to the umbrella root (where sidecar/ lives).
  defp umbrella_root do
    find_up(File.cwd!()) ||
      Mix.raise("could not locate sidecar/flux_rawfd/ from #{File.cwd!()}")
  end

  defp find_up(dir) do
    cond do
      File.exists?(Path.join([dir, "sidecar", "flux_rawfd", "Cargo.toml"])) -> dir
      Path.dirname(dir) == dir -> nil
      true -> find_up(Path.dirname(dir))
    end
  end
end
