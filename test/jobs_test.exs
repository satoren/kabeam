defmodule Kabeam.JobsTest do
  # Runs `mix` in a project of its own, as a user would.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  setup_all do
    dir = Path.expand("../tmp/jobs_project", __DIR__)
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(Path.join(dir, "fuzz"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Sample.MixProject do
      use Mix.Project

      def project do
        [app: :sample, version: "0.1.0", deps: [{:kabeam, path: #{inspect(Path.expand("..", __DIR__))}}]]
      end
    end
    """)

    File.write!(Path.join(dir, "lib/sample.ex"), """
    defmodule Sample do
      def bug(<<"FU", _::binary>>), do: raise("bug")
      def bug(_), do: :ok
      def bugs("A" <> _), do: raise("a")
      def bugs("B" <> _), do: raise("b")
      def bugs("C" <> _), do: Process.sleep(:infinity)
      def bugs(_), do: :ok
      def halt("H" <> _), do: System.halt(3)
      def halt(_), do: :ok
      def zero("H" <> _), do: System.halt(0)
      def zero(_), do: :ok
      def fine(data), do: byte_size(data)
    end
    """)

    for {name, call} <- [
          bug: "bug(data)",
          bugs: "bugs(data)",
          halt: "halt(data)",
          fine: "fine(data)"
        ] do
      File.write!(Path.join(dir, "fuzz/#{name}.exs"), """
      defmodule Fuzz.#{Macro.camelize("#{name}")} do
        use Kabeam.Target
        def fuzz(data), do: Sample.#{call}
      end
      """)
    end

    assert {_, 0} = mix(dir, ["compile"])
    {:ok, dir: dir}
  end

  # A worker that is told to stop while it minimizes leaves the original input behind, so
  # what one test finds must not count in the next one.
  setup %{dir: dir} do
    for name <- ["seeds", "corpus", "artifacts"], do: File.rm_rf!(Path.join([dir, "fuzz", name]))
    :ok
  end

  defp mix(dir, args),
    do: System.cmd("mix", args, cd: dir, env: [{"MIX_ENV", "dev"}], stderr_to_stdout: true)

  test "the first finding stops all workers", %{dir: dir} do
    assert {out, 1} = mix(dir, ["fuzz.run", "bug", "--jobs", "3", "--seed", "1"])
    assert out =~ ~r/^\[\d\] FOUND error/m
    assert Path.wildcard(Path.join(dir, "fuzz/artifacts/bug/error-*")) != []
  end

  test "keep-going: each bug is reported by one worker, and again in the next run", %{dir: dir} do
    # All workers start with these, so they find the bugs at the same time.
    File.mkdir_p!(Path.join(dir, "fuzz/seeds/bugs"))
    for bug <- ~w(A B C), do: File.write!(Path.join(dir, "fuzz/seeds/bugs/#{bug}"), bug <> "xxxx")
    args = ~w(fuzz.run bugs --jobs 4 --keep-going --runs 2000 --timeout 50)

    for _ <- 1..2 do
      assert {out, 1} = mix(dir, args)
      kinds = for [_, kind] <- Regex.scan(~r/^\[\d\] FOUND (\w+)/m, out), do: kind
      assert Enum.sort(kinds) == ["error", "error", "timeout"], out
      assert length(Path.wildcard(Path.join(dir, "fuzz/artifacts/bugs/*"))) == 3
      assert Path.wildcard(Path.join(dir, "_build/dev/kabeam/*")) == []
    end
  end

  test "runs are split, and no finding is success", %{dir: dir} do
    assert {out, 0} = mix(dir, ["fuzz.run", "fine", "--jobs", "3", "--runs", "1000"])
    runs = for [_, runs] <- Regex.scan(~r/^\[\d\] #(\d+) cov:/m, out), do: String.to_integer(runs)
    assert Enum.sort(runs) == [333, 333, 334]
  end

  test "a worker that is just exiting when it is told to stop", %{dir: dir, tmp_dir: tmp_dir} do
    # Worker 2 no longer reads when worker 1 fails, so telling it to stop gives EPIPE.
    fake = Path.join(tmp_dir, "mix")

    File.write!(fake, """
    #!/bin/sh
    if [ "$1" = 1 ]; then sleep 1; exit 1; fi
    exec 0<&-
    sleep 2
    """)

    File.chmod!(fake, 0o755)

    code = """
    System.put_env("PATH", #{inspect(tmp_dir)} <> ":" <> System.get_env("PATH"))
    IO.inspect(Kabeam.Jobs.run([{1, ["1"]}, {2, ["2"]}], false), label: "failed")
    """

    assert {out, 0} = mix(dir, ["run", "-e", code])
    assert out =~ "failed: true"
    assert Path.wildcard(Path.join(dir, "_build/dev/kabeam/*")) == []
  end

  test "a VM that dies is reported", %{dir: dir} do
    assert {out, 1} = mix(dir, ["fuzz.run", "halt", "--jobs", "2", "--seed", "1"])
    assert out =~ "worker died with status 3"
  end

  test "--isolate saves the input that takes down the VM", %{dir: dir} do
    # Not for the tests of `--all`.
    zero = Path.join(dir, "fuzz/zero.exs")
    on_exit(fn -> File.rm(zero) end)

    File.write!(zero, """
    defmodule Fuzz.Zero do
      use Kabeam.Target
      def fuzz(data), do: Sample.zero(data)
    end
    """)

    for {name, args} <- [{"halt", []}, {"zero", []}, {"halt", ["--jobs", "2", "--keep-going"]}] do
      File.rm_rf!(Path.join(dir, "fuzz/artifacts"))
      args = ["fuzz.run", name, "--isolate", "--seed", "1", "--max-time", "60"] ++ args
      assert {out, 1} = mix(dir, args)
      assert out =~ ~r/^\[\d\] FOUND vm_crash: /m
      assert [path | _] = Path.wildcard(Path.join(dir, "fuzz/artifacts/#{name}/vm_crash-*"))
      assert "H" <> _ = File.read!(path)
    end

    # A finding, and nothing at all.
    assert {out, 1} = mix(dir, ~w(fuzz.run bug --isolate --jobs 2 --seed 1))
    assert out =~ "FOUND error"
    refute out =~ "vm_crash"
    assert {out, 0} = mix(dir, ~w(fuzz.run fine --isolate --runs 100))
    assert out =~ "#100 cov:"
    refute out =~ "vm_crash"
  end

  test "--all goes on after a target that fails", %{dir: dir} do
    assert {out, 1} = mix(dir, ~w(fuzz.run --all --runs 20000 --seed 1 --timeout 50))
    assert out =~ ~r/^\[bug\] FOUND error/m
    assert out =~ ~r/^\[bugs\] FOUND /m
    assert out =~ ~r/^\[fine\] #20000 cov:/m
    assert out =~ "[halt] ** worker died with status 3"
    assert out =~ "4 targets, 3 failed\nFailed: bug, bugs, halt\n"
  end

  test "--all with --jobs, and mistakes", %{dir: dir} do
    assert {out, 1} = mix(dir, ~w(fuzz.run --all --runs 100 --jobs 2))
    assert out =~ ~r/^\[fine 1\] #50 cov:/m
    assert out =~ ~r/^\[fine 2\] #50 cov:/m

    assert {out, 1} = mix(dir, ~w(fuzz.run --all))
    assert out =~ "--all needs --max-time or --runs"
    assert {out, 1} = mix(dir, ~w(fuzz.run bug --all --runs 1))
    assert out =~ "Usage:"
  end
end
