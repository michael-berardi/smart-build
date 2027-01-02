# Changelog

## 1.0.8 (2027-01-02)

### Changed

- Rebuilt on Clack 0.12.0. The commands work as before.

## 1.0.7 (2026-12-29)

### Changed

- Rebuilt on Clack 0.10.12. The commands work as before.

## 1.0.6 (2026-12-29)

### Changed

- Rebuilt on Clack 0.10.11. The commands work as before.

## 1.0.5 (2026-12-28)

### Changed

- Rebuilt on Clack 0.10.7. The commands work as before.

## 1.0.4 (2026-12-25)

### Changed

- Rebuilt on Clack 0.10.0. The commands work as before.

## 1.0.3 (2026-12-25)

### Changed

- Rebuilt on Clack 0.9.0. The commands work as before.

## 1.0.2 (2026-12-23)

- Rebuilt on Clack 0.6.1. Commands, output and the queue are the same.

## 1.0.1 (2026-12-22)

- Rebuilt on Clack 0.5.3. Commands, output and the queue are the same.

## 1.0.0 (2026-12-22)

Smart Build is now one native program written in [Clack](https://github.com/michael-berardi/clack). Python is no
longer needed. Commands, options, exit statuses, output, the state folder and the queue protocol are unchanged, so
0.x and 1.0 copies on one machine take turns in the same queue. (One exception, which 0.x copies on different Python
versions have among themselves: a project folder or `--project` name with a letter that is newer than that Python's
Unicode tables.)

### Changed
- The installer downloads a signed macOS program (Apple silicon and Intel, macOS 13+) or a static Linux program
  (x86_64 and arm64) instead of a Python wheel. It checks the SHA-256 and that the program runs before it replaces
  anything, and upgrades 0.x installs in place. `smart-build update` in 0.x installs from install.sh does the same.
- `smart-build update --rollback` right after the upgrade goes back to the 0.x copy.
- The update check runs `curl`.
- With `--coalesce`, `--timeout` also ends the wait for a reader that does not take the output, and for output of
  something the command left running.

### Fixed
- The command line kept in tickets and the event log masks every URL password, not only the first in an argument, also
  one without a user name or with an `@` in it, and a secret option that directly follows another one
  (`--auth --password=...`).
- `--coalesce` with a reader that has stopped reading (a paused pager, a full pipe) still honours `--timeout` and stop
  signals at once, and a reader that is only slow receives all output. The turn is given back before the reader has
  caught up, so a paused reader keeps no other build waiting. Up to 1 MiB of each stream waits for the reader before
  the command has to.
- Shared output that cannot be written, because the disk is full, is reported, still reaches the build's own caller
  complete, and is never passed off as the whole result to the others: they run the build themselves, and say so when
  they had already printed part of it. Shared output still in use is no longer removed after an hour without a change.
- A damaged or reset sequence counter lets no new build pass one that waits.
- With standard input, output or error closed by the caller, their numbers no longer go to lock files.
- Two installs of the same folder at once wait for each other.
- A failed or interrupted install or upgrade puts the earlier version back and leaves no files behind. A stop signal
  that arrives once the new version is in place comes too late to undo it. `smart-build update` passes a stop signal on
  to the installer and waits for it to end.

### Removed
- The Python package, with its `smart_build.queue.Lease` embedding API and the uv and pipx installs. Embed the queue
  by running `smart-build -- <command>`. uv and pipx copies keep working on 0.x; their `update` names the installer.

## 0.4.0 (2026-11-26)

- Update notices. On a terminal, `status` and `--version` say when a newer release exists, at most once a day
  per version. The two lines go to stderr and never appear in `--json` output or in a wrapped build.
- `smart-build update` installs the new release. An install.sh copy is updated by the release's own installer
  after its SHA-256 matches `SHA256SUMS`, and keeps the old version until the new one has run once
  (`update --rollback`). uv and pipx copies are updated by their package manager.
  `update --check`, `--skip`, `--auto on|off|status` and `--checks on|off` round it off.
- The check is one anonymous request to the public latest-release record, at most once every 24 hours, in a
  detached low-priority process. It is off outside a terminal, in CI, in coding agents and inside wrapped
  builds, and with `SMART_BUILD_NO_UPDATE_CHECK=1`. Automatic updates are off by default.
- New PRIVACY.md and docs/updates.md.
- Privacy: wrapped commands get `DO_NOT_TRACK=1`, `NEXT_TELEMETRY_DISABLED=1`, `ASTRO_TELEMETRY_DISABLED=1`,
  `HF_HUB_DISABLE_TELEMETRY=1` and `HOMEBREW_NO_ANALYTICS=1` by default; values set by the caller are kept.
- Queue tickets, status and the event log now mask common secret-looking command arguments and URL credentials.
- PRIVACY.md states the installer download, local storage, retention and deletion, and user-configured
  third parties. New `tests/test_privacy.py` guards against telemetry dependencies and checks private state files.
- Install and release scripts disable pip's version check and dependency analytics.

## 0.3.2 (2026-11-15)

- Stats now averages the middle pair for an even number of waits.
- `stats --since 0` excludes older events instead of returning all history.
- Tests isolate project fixtures even when temporary directories are inside a checkout.
- README uses a verified checkout install and clarifies per-user scope and process cleanup limits.

## 0.3.1 (2026-11-11)

- Windows: `install.ps1` no longer ends with `exit 1`, which closed the user's own PowerShell window under
  `irm ... | iex` before the WSL instructions could be read. It now throws an error (still non-zero under
  `-File`), and its body is a function so nothing is left behind in the session.
- `install.sh`: a home folder containing `|`, `&` or a backslash no longer breaks the rewrite of the venv script
  paths; the paths are escaped first.
- `install.sh` never overwrites a `smart-build` in the bin folder that it did not write (its shim now carries a
  marker comment; a 0.3.0 shim pointing into the tool home counts as its own). It says so in one line instead.

## 0.3.0 (2026-11-11)

- One-step installers. `scripts/install.sh` (macOS and Linux) downloads the release wheel, verifies its
  SHA-256 before installing anything, and installs it into a private venv under `~/.smart-build` with the
  `smart-build` command in `~/.local/bin`. No sudo, no shell profile edits, no dependencies fetched; re-running
  updates in place, and it finishes by running `smart-build --version`.
- Windows: Smart Build needs POSIX file locks and process-group signals, so there is no native Windows build.
  `scripts/install.ps1` explains that it runs under WSL, prints the one-step WSL command, and exits non-zero.
- `scripts/build-release.sh` builds the release assets (wheel, both installers, SHA256SUMS) deterministically;
  `scripts/test-install.sh` tests the installers on macOS, in an Ubuntu 24.04 container, and under PowerShell 7.
- README: the Install section leads with the one-liners and covers what is installed, where, updating and removing.

## 0.2.0 (2026-11-01)

- Neutrality: install instructions in the README and agent skill use a neutral `your-github-username` placeholder
  instead of a person's GitHub handle, so the shipped text names no person or project. The tool itself remains a
  generic build queue with no built-in model, provider or fallback choice.
- New `tests/test_neutrality.py`, modelled on Carl's neutrality test, scans the shipped source, skill, docs,
  benchmark and README for model ids and personal names and fails if one returns. LICENSE and package metadata
  keep legal attribution and are excluded, as are tests' synthetic fixtures.
- The Linux container test script now copies the shipped docs and benchmark alongside `src` and `tests`, so the
  neutrality scan runs in the container suite too.

## 0.1.1 (2026-10-16)

- Agent skill (`skills/smart-build/SKILL.md`) and an `AGENTS.md` / `CLAUDE.md` snippet in the README, so coding
  agents know when to use Smart Build, how to install it if it is missing, and how to read waits and exit codes.
- `uv tool install` and `uvx` documented as install routes alongside `pipx`.

## 0.1.0 (2026-10-16)

First public release.

- Machine-wide build slots, sized from CPUs and memory, with per-build weights.
- One build per project: the directory, its Git work tree and an optional `--project` name.
- Strict first-come-first-served order.
- Memory gate: holds a new build while memory is short and another build is running.
- `--coalesce`: identical queued builds run once and share output and exit status.
- Process-group supervision: the command gets the terminal, Ctrl-Z suspends the whole job, Ctrl-C ends a shell loop,
  SIGTERM and `--timeout` stop the whole group, and a guard process stops the build if Smart Build itself is killed.
- Signals the caller ignores (`nohup`, `&` in a script) stay ignored.
- `status` and `stats`, with `--json`.
- Nested calls run inside their parent's turn.
