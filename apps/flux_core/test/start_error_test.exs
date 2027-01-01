defmodule FluxCore.StartErrorTest do
  use ExUnit.Case, async: true

  alias FluxCore.{Config, StartError}

  @moduletag :tmp_dir

  defp env(dir), do: %{"FLUXNET_CONFIG" => Path.join(dir, "station.toml")}

  test "a station that cannot start leaves the reason next to its config", %{tmp_dir: dir} do
    path = Path.join(dir, "last-error.txt")

    assert StartError.report(~s(mycall = "N0CALLX-1" is not a callsign), env(dir)) == path
    text = File.read!(path)
    assert text =~ "FluxNet did not start."
    assert text =~ ~s(mycall = "N0CALLX-1" is not a callsign)
    assert text =~ "station.toml"

    assert :ok = StartError.clear(env(dir))
    refute File.exists?(path)
  end

  test "with the config folder read-only it goes to LOCALAPPDATA", %{tmp_dir: dir} do
    # a file where the config's folder should be: nothing can be written "in" it
    blocker = Path.join(dir, "program_files")
    File.write!(blocker, "")

    env = %{
      "FLUXNET_CONFIG" => Path.join(blocker, "station.toml"),
      "LOCALAPPDATA" => Path.join(dir, "local")
    }

    fallback = Path.join([dir, "local", "FluxNet", "last-error.txt"])
    assert StartError.report("no", env) == fallback
    assert File.read!(fallback) =~ "no"

    assert :ok = StartError.clear(env)
    refute File.exists?(fallback)
  end

  test "without a config file nothing is written" do
    assert StartError.paths(%{}) == []
    assert StartError.report("x", %{}) == nil
  end

  test "a config error reads as the sentence it is, without quoting" do
    path = Path.join(System.tmp_dir!(), "fluxnet-#{System.unique_integer([:positive])}.toml")
    File.write!(path, ~s(mycall = "N0CALLX-1"\n))
    on_exit(fn -> File.rm(path) end)

    error = assert_raise RuntimeError, fn -> Config.from_env(%{"FLUXNET_CONFIG" => path}) end
    assert error.message =~ ~s(mycall = "N0CALLX-1" is not a callsign)
  end

  test "a failed child is named with its reason, without the supervisors around it" do
    reason =
      {:shutdown,
       {:failed_to_start_child, FluxStation,
        {:shutdown, {:failed_to_start_child, :web, :eaddrinuse}}}}

    assert StartError.describe(reason) =~ ":web: a network port is already in use"

    assert StartError.describe({%ArgumentError{message: "bad port"}, []}) == "bad port"
  end

  test "a warning says that the station runs, and each is written once", %{tmp_dir: dir} do
    path = Path.join(dir, "last-error.txt")

    assert StartError.warn("no FlexNet API", env(dir)) == path
    assert StartError.warn("no console", env(dir)) == path
    assert StartError.warn("no FlexNet API", env(dir)) == path
    text = File.read!(path)
    assert String.split(text, ["\r\n", "\n"]) |> hd() =~ "FluxNet is running, with a warning."
    refute text =~ "did not start"
    assert length(String.split(text, "no FlexNet API")) == 2
    assert text =~ "no console"

    # the next start removes it
    assert :ok = StartError.clear(env(dir))
    refute File.exists?(path)
  end

  test "a warning goes to LOCALAPPDATA too if the config folder is read-only", %{tmp_dir: dir} do
    blocker = Path.join(dir, "program_files")
    File.write!(blocker, "")

    env = %{
      "FLUXNET_CONFIG" => Path.join(blocker, "station.toml"),
      "LOCALAPPDATA" => Path.join(dir, "local")
    }

    fallback = Path.join([dir, "local", "FluxNet", "last-error.txt"])
    assert StartError.warn("no FlexNet API", env) == fallback
    assert File.read!(fallback) =~ "no FlexNet API"
  end

  test "a warning without a config file is not written" do
    assert StartError.warn("x", %{}) == nil
  end
end
