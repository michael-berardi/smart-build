# Smart Build

[![Latest release](https://img.shields.io/github/v/release/michael-berardi/smart-build?style=flat-square&label=release)](https://github.com/michael-berardi/smart-build/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-green?style=flat-square)](LICENSE)
[![Written in Clack](https://img.shields.io/badge/written_in-Clack-555?style=flat-square)](clack.toml)
[![Dependencies](https://img.shields.io/badge/dependencies-0_%C2%B7_no_daemon-555?style=flat-square)](#how-it-works)

**Run heavy builds across terminals and coding agents without grinding your machine to a halt.**

[Install](#install) · [Use](#use) · [When to use it](#when-to-use-it) · [How it works](#how-it-works) · [Privacy](#privacy)

A per-user queue for heavy builds and tests on macOS and Linux. Use it when several
terminals or coding agents share a machine: cap concurrent builds, serialize each
Git work tree, and share identical queued commands with `--coalesce`.

One native program of about 400 KB: no runtime, no dependencies, no daemon. Commands you do not wrap are not
queued. Windows users need WSL.

## Install

On macOS or Linux (including WSL):

```sh
curl -fsSL https://github.com/michael-berardi/smart-build/releases/latest/download/install.sh | sh
```

The installer picks the program for your machine (macOS 13+ on Apple silicon or Intel, Linux on x86_64 or arm64),
checks its SHA-256 and proves it runs before replacing anything. It also upgrades 0.x installs in place. Update with
`smart-build update`; follow its PATH instructions. See [location overrides](scripts/install.sh).

On Windows, this PowerShell command prints WSL setup instructions and returns an
error; it does not install a native Windows build:

```powershell
irm https://github.com/michael-berardi/smart-build/releases/latest/download/install.ps1 | iex
```

Versions 0.x could also be installed with uv or pipx. 1.0 is not a Python package: run `uv tool uninstall smart-build`
or `pipx uninstall smart-build` first, then the installer above.

### From source

With [Clack](https://github.com/michael-berardi/clack) 0.5.2 or newer and a C compiler, from a checkout:

```sh
clack build --release .          # writes .clack-out/smart-build
```

## Updates

On a terminal, `smart-build status` and `smart-build --version` say when a newer release exists.
`smart-build update` installs it after a checksum check. Wrapped builds never check and never print a
notice. Automatic updates are off until you run `smart-build update --auto on`.
See [docs/updates.md](docs/updates.md).

## Use

```sh
smart-build -- make
smart-build -- npm run build
smart-build -- cargo build --release
smart-build --weight 2 --timeout 30m -- ./scripts/release.sh
smart-build status
smart-build stats --since 24h
```

Output and exit status pass through. Status lists running and waiting builds;
stats summarizes completed builds and waits of at least one second. Both accept
`--json`. An even-sized set of waits uses the average of its middle pair as the median.
`--since 0` includes no events older than the current instant.

On a terminal, prompts and job-control signals reach the command. Interrupts and
timeouts stop its process group before releasing the slot. Detached daemons are not
stopped. A guard also stops the group if the wrapper dies; after SIGKILL a slot may
be reused before that cleanup finishes.

### Options

| Option | Default | What it does |
|---|---|---|
| `--slots N` | auto | Builds that may run at once on the machine: one per 4 CPUs and per 8 GiB of memory, between 1 and 8. |
| `--weight N` | 1 | Slots this build takes. Give a release build or a big link step 2. |
| `--project NAME` | none | An extra name to serialize on. The directory and its Git work tree are always used. |
| `--cwd DIR` | current | Directory to run the command in. |
| `--memory-floor SIZE` | auto | Hold a build while less memory than this is free and another build is running. Auto is 10% of memory, at most 4 GiB. `0` turns it off. |
| `--coalesce` | off | If an identical command for the same directory is already waiting, wait for it and share its output and exit status. |
| `--jobs auto\|N` | off | Set `CARGO_BUILD_JOBS`, `CMAKE_BUILD_PARALLEL_LEVEL` and `GOFLAGS=-p=N` for the command when they are unset. `auto` is this build's share of the CPUs. |
| `--timeout DURATION` | none | Stop the command after this long and exit 124. |
| `--max-wait DURATION` | none | Give up with exit 75 if the build has not started by then. `--no-wait` is `--max-wait 0`. |
| `--grace DURATION` | 10s | Time between SIGTERM and SIGKILL when stopping a command. |
| `--dry-run` | | Wait for a turn, report it and exit without running anything. |
| `-q`, `--quiet` | | Print only errors. |

Durations take `90`, `90s`, `30m` or `2h`. Sizes take `512M` or `4G`. Set machine-wide defaults with
`SMART_BUILD_SLOTS`, `SMART_BUILD_MEMORY_FLOOR` and `SMART_BUILD_COALESCE=1`. Every caller on the machine should agree
on the slot count, so set `SMART_BUILD_SLOTS` in your shell profile rather than passing different `--slots` values.

### Exit status

The command's own status. Otherwise `124` timed out, `75` no turn within `--max-wait`, `2` refused (the message says
why, for example a missing `--cwd`), `126`/`127` the command could not be run, and `128+N` when the command died of
signal N. When Smart Build itself is interrupted, or Ctrl-C ends the command, Smart Build ends by that same signal, so
a shell loop around it stops as it would without Smart Build.

If Smart Build stopped parallel agents from thrashing your CPU, starring the repo helps others find it. Rough edges → [open an issue](https://github.com/michael-berardi/smart-build/issues).

## When to use it

Wrap commands that need a lot of CPU or memory for a while: production builds (`next build`, `astro build`,
`vite build`, `cargo build --release`), full test suites, large type checks, packaging and deploys. Do not wrap
dev servers or watchers. They never finish, so they would hold a slot forever.

Build scripts can call `smart-build` again inside a wrapped command. A nested call runs straight away inside its
parent's turn, taking no further locks, instead of queueing behind itself.

### Coalescing duplicate builds

Agents and editors often ask for the same build several times while one is already waiting. With `--coalesce`,
the second and later callers attach to the first identical command (same arguments, same directory) that has not
started yet. They print its output as it runs and exit with its status. A build that is already running is never
shared, because it may have started before your latest change. If the first caller interrupts its build, the
others run it themselves, and say so on stderr when they had already printed part of the output. Followers keep their own `--max-wait` and `--timeout`, and get stdout and stderr
separately.

With `--coalesce`, every build's output goes through a pipe and its stdin is closed, even when nobody joins it,
because a later caller may still join. (Two exceptions keep both: a call nested
inside another build, and a caller that runs a build itself after the one it shared stopped.) Programs that color only on a terminal print plain text, and the build cannot
prompt. Leave it off for interactive work. If the command leaves something running that still writes to its output,
the build keeps its turn and waits for that output, but for no longer than ten seconds or the `--timeout`.

## Agents and embedding

Copy [the skill](skills/smart-build/SKILL.md) into your agent's skills folder, or tell
it to prefix heavy commands with `smart-build --` and keep `--max-wait` shorter than
its own tool timeout. Do not wrap dev servers or watchers.

Programs embed the queue by running `smart-build -- <command>`. See [the design](docs/DESIGN.md)
for locking, nesting, process supervision and limits.

## How it works

Every invocation owns a ticket: a lock file it keeps locked for its whole life, and a small JSON record. Ticket names
start with an arrival number, so sorting them gives the queue order. A build first takes the lock for its project,
then waits until no earlier ticket is ahead of it and enough slot files are free to lock. The kernel releases all of
a process's locks when it exits, so the queue never needs cleaning after a crash.

The command runs in its own process group. A small guard process leads that group and watches a pipe from Smart
Build; if Smart Build dies, even by SIGKILL, the guard stops the group. More detail is in
[docs/DESIGN.md](docs/DESIGN.md).

State lives in `$XDG_STATE_HOME/smart-build` (normally `~/.local/state/smart-build`), created readable only by you;
Smart Build refuses a state folder that another user owns or can write to. Set
`SMART_BUILD_STATE_DIR` to move it. It must be on a local disk, because file locks are unreliable on network file
systems. Each user on a machine has their own queue.

## Privacy

No telemetry, and wrapped builds make no network connections. On a terminal, `status` and `--version` fetch the
public latest-release record at most once a day. The request is anonymous and can be turned off with
`SMART_BUILD_NO_UPDATE_CHECK=1`. The state folder keeps the commands Smart Build ran, with their directories,
timings and exit status. Details are in [PRIVACY.md](PRIVACY.md).

## Development

```sh
clack build --release . && clack test .
python3 -m unittest discover -s tests   # drives the built program; Python is needed only here
./scripts/test-linux.sh       # requires Docker; may start Colima
./scripts/test-install.sh     # macOS, Ubuntu and PowerShell; requires Docker
python3 bench/compare.py      # isolated synthetic workloads
```

Tests use temporary state directories. Set `TMPDIR` to keep fixtures in a chosen
location. See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE).

---

**Works well with** [TrimReaper](https://github.com/michael-berardi/TrimReaper) (safe agent disk cleanup) · [Gauss](https://github.com/michael-berardi/gauss) (minimal harness) · [Steak Pi](https://github.com/michael-berardi/steak-pi) (Pi subagents) · [All projects →](https://github.com/michael-berardi)

Part of [Pareto Cybernetics](https://paretocybernetics.com/projects/smart-build/): free, private, open-source tools for working with AI agents.
