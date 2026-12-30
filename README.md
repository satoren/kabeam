# kabeam

A coverage-guided fuzzer for Elixir and Erlang, in the style of cargo fuzz. It has no runtime dependencies. This is an early version.

The name is *kabi* (カビ, Japanese for mold, which is fuzzy) + BEAM, the Erlang virtual machine.

## Usage

Add it to the `mix.exs` of the project you want to fuzz:

```elixir
{:kabeam, "~> 0.6", only: [:dev, :test], runtime: false}
```

```sh
mix fuzz.add parser            # creates fuzz/parser.exs
mix fuzz.run parser            # runs until the first finding
mix fuzz.run parser --max-time 60 --keep-going
mix fuzz.run parser fuzz/artifacts/parser/error-xxxx   # replays an input
```

A target looks like this:

```elixir
defmodule Fuzz.Parser do
  use Kabeam.Target, instrument: [MyApp.Parser], allow: [ArgumentError]

  @impl true
  def fuzz(data), do: MyApp.Parser.parse(data)
end
```

Start servers or applications that the code needs in an optional `setup/0`. If an input crashes a server that `setup/0` started with `start_link`, the input is reported and `setup/0` runs again. If such a server is still busy after an input that hangs, it is started again, too. So are the applications that `setup/0` started, if one of them is still busy.

A crash in a process that the code starts without a link is only logged by default, as some code does that on purpose. To report it, add `unlinked: true` to the options of the target. That includes crashes that the code handles with a monitor, but not those of processes that a server or supervisor from `setup/0` starts.

### Files

| Path | Contents | In git? |
|---|---|---|
| `fuzz/parser.exs` | The target | yes |
| `fuzz/parser.dict` | Its [dictionary](#dictionaries), optional | yes |
| `fuzz/support/` | Code that targets share. All `.ex` and `.exs` files are compiled before the target, in any order | yes |
| `fuzz/seeds/parser/` | Your seeds, under any file name. kabeam only reads them | yes |
| `fuzz/corpus/parser/` | Inputs that kabeam found | as you like |
| `fuzz/artifacts/parser/` | Failing inputs | yes, with [regression tests](#regression-tests) |

### Commands

| Command | What it does |
|---|---|
| `mix fuzz.add NAME` | Creates a target |
| `mix fuzz.list` | Lists the targets and the number of saved inputs |
| `mix fuzz.run NAME` | Fuzzes |
| `mix fuzz.run --all --max-time 60` | Fuzzes every target for this many seconds |
| `mix fuzz.run NAME FILE_OR_DIR...` | Runs saved inputs without mutation, to reproduce a finding or as a regression test |
| `mix fuzz.tmin NAME FILE` | Shrinks a failing input, including hangs and heap blowups |
| `mix fuzz.cmin NAME` | **Deletes** files in `fuzz/corpus/NAME` that add no coverage. Seeds are kept |
| `mix fuzz.coverage NAME` | Shows the lines of the branches that the seeds and the corpus do not reach |

`mix fuzz.run NAME --jobs 4` fuzzes in four OS processes that share the corpus. The first finding stops all of them. With `--keep-going`, they go on, and only the first process that finds a bug minimizes and reports it.

If the code uses a NIF, add `--isolate`. A crash in a NIF takes down the whole VM, so this fuzzes in a VM of its own, and saves the input that it was running as `vm_crash-...`. Very fast targets get slower. With `--jobs` and `--keep-going`, the other processes go on.

See `mix help fuzz.run` and so on for the options.

### Dependencies

By default, only the modules of your own application guide the fuzzer. To look into a dependency as well, name the applications:

```elixir
use Kabeam.Target, instrument: [{:app, :my_app}, {:app, :jason}]
```

### Regression tests

To replay the saved inputs of all targets in `mix test`, add one test file:

```elixir
# test/fuzz_test.exs
defmodule MyApp.FuzzTest do
  use ExUnit.Case
  use Kabeam.Replay
end
```

It runs the files in `fuzz/seeds/` and `fuzz/artifacts/`, so commit the artifacts of the bugs that you find. The test fails until the bug is fixed, and again if it comes back. See `Kabeam.Replay` for options, such as `timeout: 100`.

### Scheduled fuzzing

`mix fuzz.run --all --max-time 60` fuzzes each target for a minute, one after the other. It fails at the end if there was a finding. With GitHub Actions, for example:

```yaml
on:
  schedule:
    - cron: "17 3 * * *"
  workflow_dispatch:

permissions:
  contents: read

jobs:
  fuzz:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: erlef/setup-beam@v1
        with:
          elixir-version: "1.20"
          otp-version: "29"
      - run: mix deps.get
      # Go on from the inputs of the last run.
      - uses: actions/cache/restore@v6
        with:
          path: fuzz/corpus
          key: fuzz-corpus-${{ github.run_id }}-${{ github.run_attempt }}
          restore-keys: fuzz-corpus-
      - run: mix fuzz.run --all --max-time 300 --jobs 4
      # Also after a finding, or the next run would start from the same inputs again.
      - uses: actions/cache/save@v6
        if: always()
        with:
          path: fuzz/corpus
          key: fuzz-corpus-${{ github.run_id }}-${{ github.run_attempt }}
      - uses: actions/upload-artifact@v7
        if: failure()
        with:
          name: fuzz-artifacts
          path: fuzz/artifacts
```

### Erlang

Erlang modules in a Mix project (`src/*.erl`) are instrumented like Elixir ones. The target itself is written in Elixir:

```elixir
defmodule Fuzz.Parser do
  use Kabeam.Target, instrument: [:my_parser]

  @impl true
  def fuzz(data), do: :my_parser.parse(data)
end
```

There is no rebar3 plugin, so a project that only uses rebar3 needs a `mix.exs` to run the tasks.

### Dictionaries

`fuzz/parser.dict` is read automatically. Use `--dict FILE` for another file. The format is that of AFL and libFuzzer:

```
# comment
"SELECT"
magic="\x89PNG\r\n"
```

### Code that does not take a binary

`Kabeam.Data` reads integers, strings, lists and more from the bytes:

```elixir
def fuzz(data) do
  {limit, data} = Kabeam.Data.integer(data, 1..100)
  {name, _} = Kabeam.Data.string(data, 20)
  MyApp.Search.run(name, limit: limit)
end
```

The bytes of a finding then say little. Define `describe/1` to have it printed in your terms, by `fuzz.run` and `fuzz.tmin`:

```elixir
def fuzz(data), do: data |> edits() |> MyApp.Buffer.apply_all()

@impl true
def describe(data), do: edits(data)   # a string, or any term to inspect
```

## How it works

1. It reads the Erlang abstract code from the debug info of each BEAM file, inserts a counter at the start of every clause, and replaces the module in memory.
2. String and integer literals in the code, and atoms that it matches or compares with, serve as a dictionary.
3. Inputs that reach a new branch, or run one a very different number of times, are kept in the corpus and mutated. Parts that they do not need for that, or for the other branches that they reach, are left out first. Fast and small ones are mutated more often.
4. It records what the code compares, such as with `==`, `<`, `String.starts_with?/2` or `Map.get/2`, and in patterns and guards. Where one side is found in the input, it is replaced by the other. This gets past checksums and other values that are only known at runtime.
5. It detects exceptions, exits, throws, hangs, heap blowups, and leaks of atoms and processes, and saves the input. Inputs are minimized first, for up to a minute, or 20 seconds for hangs and heap blowups. With `--keep-going` and `--max-time`, each one gets at most a tenth of the time, so that other bugs can be found. If that is not enough, it prints the `mix fuzz.tmin` command that continues.

## What is reported

- Exceptions of the same kind at the same place in the instrumented modules are reported once, as one bug. For a hang, the function that loops counts, or all functions of the recursion. So two hangs in the same recursion are reported as one until the first is fixed. The same goes for heap blowups that have a function in common.
- An atom leak is reported after 10,000 new atoms, and a process leak when 10,000 processes that the target started are left and do not end within 10 seconds. A leak stops the run even with `--keep-going`, because going on would fill a table of the VM and kill it.
- `--memory` is a limit for each process on its own: that of the input, and those that it starts, but not what `setup/0` and its supervisors start. Large binaries, which live outside the heap, only count for the process of the input, and from OTP 27 on. 0 is no limit.

## Limitations

- Modules of kernel, stdlib and compiler, and those that load a NIF, are not instrumented, because the VM cannot replace them safely.
- Conditions inside guards do not count as branches of their own.
- An input that takes down the whole VM is only saved with `--isolate`, and is not minimized.
- A heap blowup in the process of the input leaves no stack trace, so only the first one per run is reported.
- A process that is not linked can fail while later inputs run. If the process that started it has ended by then, it may not be known which input it comes from, and the current one is reported.
- After a hang, an application that ran before `setup/0`, as in `mix test`, is not started again. If it is still busy, other inputs hang as well. If the target catches the timeout of a call itself, the hang is only noticed when a later input fails because of it.
- An atom leak cannot be checked by replaying its input, as that makes the same atoms again.

## Development

```sh
mix test
mix deps.get && mix docs   # writes the documentation to doc/
```

To release, set `@version` in `mix.exs`, name the version in `CHANGELOG.md`, merge that into `main`, and push a tag:

```sh
git tag v0.6.0 && git push origin v0.6.0
```

The release workflow runs the tests and publishes to Hex. It needs no key: the package on hex.pm has a workload identity for this repository, `release.yml` and the `hex` environment. If the package requires approval, a maintainer then approves the staged release on hex.pm.

## License

[Apache License 2.0](LICENSE)
