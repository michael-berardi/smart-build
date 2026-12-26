# Smart Build

Let five coding agents build without bringing your computer to a crawl. One queue, one build per folder, no background service.

**One program of about 400 KB: add `smart-build --` to a command and it waits its turn.**

[Website](https://paretocybernetics.com/projects/smart-build/) · [Guide](docs/guide.md) · [Design](docs/DESIGN.md) · [Releases](https://github.com/michael-berardi/smart-build/releases) · [Changelog](CHANGELOG.md)

## Why Smart Build

Five agents starting five builds at once slow everything down, including the builds. Taking turns keeps your computer usable while they work.

| Without a queue | With Smart Build |
|---|---|
| Every build starts immediately | A limit based on processors and memory, or your own |
| Two builds collide in one project folder | Never two in the same folder |
| Agents repeat an identical build | Waiting duplicates can share one run |
| A stopped build leaves processes behind | Its process group is stopped with it |
| A crash leaves a stale lock | The system releases the locks |

## Install

You need macOS 13 or newer, or Linux on a 64-bit Intel, AMD or ARM processor. On Windows, use the Windows Subsystem for Linux (WSL).

```sh
curl -fsSL https://github.com/michael-berardi/smart-build/releases/latest/download/install.sh | sh
```

## First use

```sh
smart-build -- npm run build
smart-build -- cargo build --release
smart-build status
```

You see the output of your command and get its exit status. While it waits, Smart Build says so. The last command shows what is running and what is waiting.

## What you can do

- **Keep the order fair.** Builds run in the order they arrive. If one has to wait for its project, the next one can go ahead.
- **Give big jobs more room.** A release build can take two slots with `--weight 2`.
- **Share duplicate builds.** With `--coalesce`, two agents asking for the same waiting build in the same folder share one run.
- **Set deadlines.** Cap how long a command runs, or how long it may wait.
- **See where time goes.** `smart-build stats` summarizes completed builds and waits.
- **Teach your agent.** Give it [this skill](skills/smart-build/SKILL.md), or tell it to prefix heavy commands.

[All options and exit codes](docs/guide.md#use)

## Compatibility and limitations

- Use it for builds, full test runs, packaging and deploys.
- Do not wrap development servers or file watchers. They never finish, so they hold their place forever.
- Programs that detach themselves are not stopped with the build.
- Each user has a separate queue, stored on a local disk.

## Privacy

- No telemetry, and Smart Build makes no network requests while it runs a build.
- In a terminal, the status and version commands check for a new version at most once a day. Set `SMART_BUILD_NO_UPDATE_CHECK=1` to turn that off.
- A private folder keeps a log of the commands you ran and how long they took.
- [PRIVACY.md](PRIVACY.md) has the details.

## License

[MIT](LICENSE). See [Contributing](CONTRIBUTING.md) and [Security](SECURITY.md). Smart Build is part of [Pareto Cybernetics](https://paretocybernetics.com/projects/smart-build/).
