defmodule FluxCore.RuntimeConfigTest do
  # Evaluates the real config/runtime.exs, which reads the OS environment, so
  # this module sets env vars and must not run concurrently with other tests.
  use ExUnit.Case, async: false

  @runtime Path.expand("../../../config/runtime.exs", __DIR__)
  @vars ["FLUXNET_CONFIG", "RELEASE_COMMAND", "RELEASE_NAME"]

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})
    Enum.each(@vars, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)
  end

  test "a missing FLUXNET_CONFIG aborts a normal boot" do
    System.put_env("FLUXNET_CONFIG", "/no/such/station.toml")

    assert_raise RuntimeError, ~r/could not be loaded.*enoent/, fn ->
      Config.Reader.read!(@runtime)
    end
  end

  # The installer's FlexNet import: `fluxnet.bat eval ...cli_import()` while
  # FLUXNET_CONFIG names the station.toml it is about to write.
  test "a missing FLUXNET_CONFIG does not abort a release eval" do
    System.put_env("FLUXNET_CONFIG", "/no/such/station.toml")
    System.put_env("RELEASE_COMMAND", "eval")

    {config, stderr} =
      with_stderr(fn -> Config.Reader.read!(@runtime) end)

    refute get_in(config, [:flux_station, :station])
    assert stderr =~ "ignored for eval"
  end

  @tag :tmp_dir
  test "a valid FLUXNET_CONFIG becomes the station config", %{tmp_dir: dir} do
    path = Path.join(dir, "station.toml")
    File.write!(path, ~s(mycall = "DB0XYZ-1"\n))
    System.put_env("FLUXNET_CONFIG", path)

    assert %FluxCore.Config{mycall: "DB0XYZ-1"} =
             get_in(Config.Reader.read!(@runtime), [:flux_station, :station])
  end

  defp with_stderr(fun) do
    me = self()
    stderr = ExUnit.CaptureIO.capture_io(:stderr, fn -> send(me, {:result, fun.()}) end)
    assert_received {:result, result}
    {result, stderr}
  end
end
