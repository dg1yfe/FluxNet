defmodule FluxCore.StoreTest do
  use ExUnit.Case, async: true
  alias FluxCore.Store

  setup do
    dir = Path.join(System.tmp_dir!(), "fluxnet_store_test_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  test "save then load round-trips a map", %{dir: dir} do
    data = %{"routes" => [%{"call" => "DB0ABC", "hops" => 2}], "count" => 1}
    assert :ok = Store.save("routes.json", data, dir)
    assert {:ok, ^data} = Store.load("routes.json", nil, dir)
  end

  test "missing file returns the default", %{dir: dir} do
    assert {:ok, nil} = Store.load("nope.json", nil, dir)
    assert {:ok, %{}} = Store.load("nope.json", %{}, dir)
  end

  test "write is atomic (no leftover .tmp)", %{dir: dir} do
    assert :ok = Store.save("x.json", %{"a" => 1}, dir)
    refute File.exists?(Store.path("x.json", dir) <> ".tmp")
    assert File.exists?(Store.path("x.json", dir))
  end

  test "save overwrites cleanly", %{dir: dir} do
    Store.save("x.json", %{"v" => 1}, dir)
    Store.save("x.json", %{"v" => 2}, dir)
    assert {:ok, %{"v" => 2}} = Store.load("x.json", nil, dir)
  end

  test "creates the data directory if absent", %{dir: dir} do
    nested = Path.join(dir, "deep/er")
    refute File.dir?(nested)
    assert :ok = Store.save("x.json", %{"ok" => true}, nested)
    assert {:ok, %{"ok" => true}} = Store.load("x.json", nil, nested)
  end

  describe "data_dir/0" do
    test "honours $FLUXNET_DATA when set" do
      System.put_env("FLUXNET_DATA", "/tmp/fluxnet-env-test")
      assert Store.data_dir() == "/tmp/fluxnet-env-test"
    after
      System.delete_env("FLUXNET_DATA")
    end
  end
end
