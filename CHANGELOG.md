# Changelog

## Unreleased

- Mutating inputs takes about half as long, if they are short. With very fast targets, that is up to 1.4 times as many runs per second.
- Trying compared values and looking for new files in a large corpus take less time.

## 0.7.0

- `mix fuzz.run --isolate` saves the input that takes down the whole VM, such as by a crash in a NIF.
- A process that is not linked to the target and exceeds `--memory` is reported. Before, it was killed without a finding. Heap blowups in processes that the target starts have a stack trace.
- If an application that `setup/0` started is still busy after an input that hangs, it is started again. Before, every other input hung as well, and the finding was minimized to an input that did not cause it.
- `unlinked: true` in the options of a target reports crashes of processes that are not linked.
- Replaying the input of a process leak fails until it is fixed. For an atom leak, it says that this cannot be checked.
- Comparisons in the patterns and guards of anonymous functions, `receive`, `try`, `maybe` and comprehensions are recorded, too.
- `andalso` and `orelse` in Erlang count as branches.
- Applications that `setup/0` started are stopped at the end.
- Modules are instrumented in parallel, so fuzzing many of them starts sooner.
- Counting branches adds less code, so modules are instrumented faster, above all those with thousands of clauses, such as generated tables.
- The target starts with a larger heap. With fast targets, that is up to 1.4 times as many runs per second.
- A timeout is only reported if it happens again, with the same input or in the same place. Before, a machine that was busy for a moment could end the session.
- With slow targets, shortening inputs could take most of the time instead of a quarter. That and measuring the time of an input again are limited now.
- With `--keep-going` and `--max-time`, minimizing a finding takes at most a tenth of the time. Before, two hangs could take 40 seconds of a minute.
- A hang is no longer now and then reported at a function that calls the loop, instead of at the loop itself.
- Findings can be replayed by several processes at the same time. Before, one that ended could take the memory limit from the others, or fail.

## 0.6.0

- If a server that `setup/0` started is still busy after an input that hangs, `setup/0` runs again. Before, a server that was still busy let every other input hang as well, and the finding was minimized to an input that did not cause it.
- `--memory` also limits the processes that a target starts.
- Processes that a target leaves behind are reported as a process leak.
- Atoms that the code matches or compares with are used as a dictionary.
- New mutations: change binary and decimal numbers, repeat a part many times, and leave out large parts.
- New inputs are shortened before they are kept.
- Trying compared values takes at most an eighth of the time.
- Branches are counted and collected faster.

## 0.5.0

- Comparisons in patterns and guards are recorded, too.
- `mix fuzz.run --all` fuzzes every target.
- `{:app, name}` in `:instrument` stands for all modules of an application.
- The memory limit includes large binaries, from OTP 27 on.
- The options of a target are evaluated once, not for every input.

## 0.4.0

- `Kabeam.Replay` replays saved inputs in `mix test`.
- Values that are only known at runtime, such as checksums, are taken from comparisons in the code.

## 0.3.0

- With `--jobs` and `--keep-going`, each bug is reported once.
- A module in `:instrument` that does not exist is an error.
- A worker that exits just as it is told to stop no longer crashes `--jobs`.

## 0.2.0

- `describe/1` explains a finding.
- Fast and small inputs are mutated more often.
- Hangs and heap blowups are minimized, and hangs are told apart by the loop that they are in.
- Seeds are read from `fuzz/seeds/NAME`.
- `fuzz/support/` is compiled before the target.

## 0.1.0

- First release.
