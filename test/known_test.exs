defmodule Kabeam.KnownTest do
  use ExUnit.Case, async: true

  alias Kabeam.Known

  @moduletag :tmp_dir

  test "without a directory, only its own signatures count" do
    assert {true, known} = Known.add(Known.new(nil), :a)
    assert {false, known} = Known.add(known, :a)
    assert {true, _} = Known.add(known, :b)
    assert {true, _} = Known.add(Known.new(nil), :a)
  end

  test "signatures are shared through the directory", %{tmp_dir: dir} do
    {one, two} = {Known.new(dir), Known.new(dir)}
    assert {true, one} = Known.add(one, {:error, :a})
    assert {true, two} = Known.add(two, {:error, :b})
    assert {false, _} = Known.add(one, {:error, :b})
    assert {false, _} = Known.add(two, {:error, :a})
  end

  test "hangs are compared with Runner.same?/2", %{tmp_dir: dir} do
    assert {true, _} = Known.add(Known.new(dir), {:timeout, [:f, :g]})
    assert {false, known} = Known.add(Known.new(dir), {:timeout, [:g, :h]})
    assert {true, _} = Known.add(known, {:timeout, [:h]})
  end
end
