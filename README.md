# Smart Build

Smart Build puts heavy builds in a queue, so several terminals and coding agents can share one computer without slowing it to a crawl.

[Website](https://paretocybernetics.com/projects/smart-build/) · [Guide](docs/guide.md) · [Releases](https://github.com/michael-berardi/smart-build/releases) · [Changelog](CHANGELOG.md)

When five agents start five builds at once, everything slows down, and so do the builds. Taking turns keeps your computer usable while they work.

Put `smart-build --` in front of a build or test command. It waits for its turn, then runs as usual. A few builds run at once, but never two in the same project folder.

## Install

You need macOS 13 or newer, or Linux on a 64-bit Intel, AMD or ARM processor. On Windows, use the Windows Subsystem for Linux (WSL).

```sh
curl -fsSL https://github.com/michael-berardi/smart-build/releases/latest/download/install.sh | sh
```

It is one small program of about 400 KB. Nothing keeps running in the background.

## First use

```sh
smart-build -- npm run build
smart-build -- cargo build --release
smart-build status
```

You see the output of your command and get its exit status. While it waits, Smart Build says so. `smart-build status` shows what is running and what is waiting.

## What it does

- **Limits builds to what your computer can handle.** It looks at your processors and memory, and you can set the limit yourself.
- **Keeps the order fair.** Builds run in the order they arrive. If one has to wait for its project, the next one can go ahead.
- **Avoids double work.** With `--coalesce`, two agents that ask for the same build in the same folder while it is waiting share one run.
- **Cleans up.** If you stop a build or it runs out of time, everything it started is stopped too, except programs that detach themselves.
- **Recovers from crashes.** A crash never leaves the line stuck.

Use it for builds, full test runs, packaging and deploys. Do not use it for development servers or file watchers. They never finish, so they would hold their place forever.

[All options and exit codes](docs/guide.md#use) · [How it works](docs/DESIGN.md)

## Use it with agents

Give your agent [this skill](skills/smart-build/SKILL.md), or tell it to put `smart-build --` in front of heavy commands.

## Privacy

- No telemetry, and Smart Build makes no network requests while it runs a build.
- In a terminal, the status and version commands check for a new version at most once a day. Set `SMART_BUILD_NO_UPDATE_CHECK=1` to turn that off.
- A private folder keeps a log of the commands you ran and how long they took.
- [PRIVACY.md](PRIVACY.md) has the details.

## License

[MIT](LICENSE). See [Contributing](CONTRIBUTING.md) and [Security](SECURITY.md). Smart Build is part of [Pareto Cybernetics](https://paretocybernetics.com/projects/smart-build/).
