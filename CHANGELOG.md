# Changelog

## Unreleased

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
