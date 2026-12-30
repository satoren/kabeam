defmodule Kabeam.WatchTest do
  use ExUnit.Case, async: true

  alias Kabeam.Watch

  test "a crash belongs to its input, also if a parent ends before its child is known" do
    watch = Watch.start()
    [input, child, grandchild] = for _ <- 1..3, do: spawn(fn -> :ok end)
    start = {:erlang, :apply, []}
    crash = {%RuntimeError{message: "later"}, []}

    # The order on a busy machine.
    for message <- [
          {:input, input, "data"},
          {:trace, input, :spawn, child, start},
          {:trace, input, :exit, :normal},
          {:trace, child, :spawned, input, start},
          {:trace, child, :spawn, grandchild, start},
          {:trace, child, :exit, :normal},
          {:trace, grandchild, :spawned, child, start},
          {:trace, grandchild, :exit, crash}
        ],
        do: send(watch, message)

    Watch.sync(watch)
    assert_received {Kabeam.Stray, [^input], {:exit, ^crash}, "data"}
    Watch.stop(watch)
  end
end
