# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

The worker changes need a worker upgraded with `install.sh --upgrade`.

### Changed

- The clean-up also counts the disk as low with less than 5% of its inodes free, which many small files can use up first.
- A cache that a running container still has counts as in use: `cache clear` refuses it and no clean-up empties it. This goes by a new container label, `taskcrane-cache`, which `docker run` and `docker build` refuse as an option.
- `put` sends its time limit to the worker, as `exec` does. The limit covers the wait for another call, the pull and the unpacking, and `put` exits 124 when it runs out.
- In `/etc/taskcrane/limits`, `memory` above `4095p` and `pids` above `4194304` are refused: Docker or the kernel cannot apply them.
- A build is refused when the kernel does not have the cap that `build_memory` or `build_cpus` asks for.
- The message of a build that runs out of memory says that it may have been another build.
- `proxmox/create-worker.sh` warns when it runs without `--admin-key`: that VM can never be upgraded or uninstalled.

### Fixed

- After a key of the build cap is removed, your own limit on `app.slice` counts again. On a worker that had the cap under an earlier release, this can take a restart of the user manager, for example a reboot.
- `cpus` and `build_cpus` with more than 9 decimals work: the rest is cut off.
- A call's waits for Docker and systemd end with the call's own time limit.
- A job no longer waits while its project's cache is measured, and a job that is still removing files then no longer causes a "cannot measure the dependency cache" message. One that has just ended still can; the cache is kept.
- `end` tries up to 3 times, 1 second apart, when another call is removing the same containers, network or images.
- `--uninstall` removes the `at` jobs of `worker`. If the account was deleted by hand first, it also finds processes under the ids that the installer noted, and leaves containers of the machine's own Docker alone.
- A cache limit set after an installer run that broke off no longer gets a wrong file mode.
- `get`, and `--dest` on `run` and `docker`, fail on an archive from the worker that ends early or is broken, instead of unpacking part of it as a success.
- When the terminal closes (SIGHUP), `run` and a one-shot `docker` end their session, and the MCP server interrupts its calls. Under `nohup` they carry on as before.
- A one-shot `docker` that gets SIGTERM ends its session, as `run` does. For both, SIGTERM no longer interrupts that `end`, and a SIGTERM that the caller had set to be ignored stays ignored.
- The dependency cache key leaves out a user and password in an `origin` URL of the form `helper::https://...` too. Projects with such a URL get one new, empty cache.
- `put`, `run` and `docker` hold back a file that is reached through a chain of links passing through a `.ssh` folder, even if the chain ends elsewhere. `--include-secrets` sends it. The MCP server refuses a `project` or `src` that is such a chain, unless the call may and does ask with `include_secrets`.
- `put`, `run` and `docker` check each file again once it is open, and leave out and name one that was swapped for a link to outside the project, or to a secret, after it was chosen.

## [0.11.0] - 2027-01-01

The architecture check needs a worker upgraded with `install.sh --upgrade`.

### Added

- Several workers: name them in `[worker:NAME]` sections of your config file and pick one with `--worker NAME` or `--arch amd64|arm64` (or `LINUX_RUN_WORKER`, `LINUX_RUN_ARCH`). A session on a named worker has an id ending in `@NAME`, so later calls go to it. A setup with one `host` works as before.
- The worker's `status` reports its architecture, and `doctor` fails when it is not the one your config declares.
- An MCP server: `linux-run mcp` serves the commands as tools over stdio, for agents that speak the Model Context Protocol. A call may use only folders inside `--root`, and may send `.env*` files and `.ssh` folders only on a server started with `--allow-secrets`.

### Changed

- On Windows, Ctrl-Break now stops the client as Ctrl-C does, so `run` and a one-shot `docker` end their session.
- `put`, `run` and `docker` send only files that are inside the project folder: one reached through a linked folder or junction to elsewhere is left out and named.

## [0.10.0] - 2026-12-31

The worker changes need a worker upgraded with `install.sh --upgrade`.

### Added

- arm64 workers: the installer takes an arm64 machine as well as an amd64 one. It is tested in CI on GitHub's arm64 runners, not on a board or a cloud VM.

### Changed

- The job image is `ghcr.io/modem7/tooling-linux-worker:0.4.0`, which is built for amd64 and arm64. `install.sh --upgrade` replaces the old one in the worker's image list: if `LINUX_RUN_IMAGE` or `image` in a config file names `0.3.0`, change it.

## [0.9.0] - 2026-12-31

The worker changes need a worker upgraded with `install.sh --upgrade`.

### Added

- An optional log of the connections that the network filter blocks, off by default. A file of root's, `/etc/taskcrane/egress-log`, turns it on, and `journalctl -k` shows it. The addresses that jobs try are then in the worker's kernel log. See [Network access](README.md#network-access).
- Tests for the key's restrictions, the worker's checks of verbs, session ids and image names, links in an archive that `put` unpacks, and a container's root being `worker` outside it.

### Changed

- `doctor --line` names a project's config file by its path from the current folder, not its full path. `doctor --line --json` does the same; `doctor` still gives the full path.
- `exec` and `docker run` jobs are on a network of their session's own instead of Docker's default one. The installer gives Docker the address range `10.201.0.0/16` for these, enough for about 255 open sessions, unless a `daemon.json` or a `--default-address-pool` flag is there already (Docker's own ranges are enough for about 30). Jobs of new sessions are refused when the range is used up.
- The first run of the installer over an older worker restarts Docker to apply its new settings, with `--key` too, so running jobs stop.
- A name given with `docker build -t` is the session's own. `docker images` shows it as `tc.invalid/...`; `run`, `exec`, `put`, `FROM` and `COPY --from` find it by the name given. A name that another session uses is no longer refused.
- A new `tc.invalid/` name is refused, and so is a `-t` value that is not a valid name, before the build.
- After a build runs out of memory under `build_memory`, the call returns only when Docker answers again, since Docker can restart then. The wait is at most 30 seconds and ends with the call's time limit. The exit code stays the build's.
- systemd no longer gives up on a Docker daemon that stops more than 3 times in 60 seconds, which left it down until the owner acted: the installer turns that limit off.
- `RUN --mount=type=cache` folders are the session's own: they start empty, and a step with a mount that has no `id` is built again in each new session.

### Security

- Job code of one session could reach a service that another's job ran, and could give an image a name that another's `FROM` used. Both are closed for `exec` and `docker run` jobs and for names given with `-t`. What sessions still share is in the [threat model](docs/threat-model.md).
- The installer and the worker's scripts are hardened in how they find and run programs.

## [0.8.0] - 2026-12-30

The worker changes need a worker upgraded with `install.sh --upgrade`.

### Added

- The worker's owner can set the memory, CPUs, processes and longest time of a job in `/etc/taskcrane/limits`. The installer writes the file with every line commented out, and `--upgrade` keeps it.
- `build_memory` and `build_cpus` in that file set one cap for all builds together. It is off until set, and it also covers the Docker daemons.
- A failed `exec`, `docker run` or capped build that ran out of memory says so. The message is best effort.
- `status` reports `limits=ok` or `limits=off`, and `linux-run doctor` warns when the worker's Docker cannot apply limits.

### Changed

- `put` containers have the memory, CPU and process limits of `exec`.
- A `docker run --cpus` below 0.01 is raised to 0.01.
- `exec` and `docker run` containers are removed by the worker after the call instead of with `--rm`. If a call ends abnormally, a stopped container can stay until the session's next `docker run` or `build`, `end` or the clean-up.

### Fixed

- The worker removes a container's anonymous volumes, such as for an image's `VOLUME`, with the container. Volumes that v0.7.0 or earlier left are not removed.

## [0.7.0] - 2026-12-30

### Added

- An opt-in dependency cache: a folder on the worker for each project, at `/cache` in `exec` and `run` jobs, with the cache variables of pip, uv and npm set, so that a repeat job does not download everything again. Turn it on with `--cache` on `begin` or `run`, `LINUX_RUN_CACHE`, or `cache = yes` in your own config file; a project file can only turn it off. It needs a worker upgraded to this release: an older one runs the job without it and warns.
- `linux-run cache clear` empties this project's cache, and `cache clear --all` every one.
- `install.sh --cache-max-gb N` sets the size over which a project's cache is emptied (5 GB by default). It is not a disk limit while a job runs.
- CI installs the client and runs its tests on macOS. It has not been tried on a real Mac.

### Changed

- `run --c`, until now short for `--changed`, is refused as ambiguous, since `run` also has `--cache`.
- A `cache =` value in a config file, or a `LINUX_RUN_CACHE`, that is not yes or no is an error that stops every command that reads it, `end` included.

### Fixed

- An `ssh` built without GSSAPI no longer prints `Unsupported option "gssapidelegatecredentials"` on every call. The client now turns Kerberos delegation off with `-k`.

## [0.6.2] - 2026-12-30

### Security

- The client turns X11 forwarding off. A user whose SSH configuration had `ForwardX11 yes` offered their X display to the worker.
- The client no longer hands the worker Kerberos credentials, nor lets it change the host keys in your `known_hosts`, whatever your SSH configuration says.

### Added

- A threat model, `docs/threat-model.md`: what Taskcrane protects, what it does not, and the gaps planned to be closed.

## [0.6.1] - 2026-12-29

### Fixed

- `run`, and `docker` without `--id`, print the session id on stderr as soon as the session starts, so that you can `end` it by hand if the client is killed. stdout and `--json` output are unchanged.

## [0.6.0] - 2026-12-29

### Added

- `linux-run run` does a whole job in one call: `begin`, `put`, `exec`, `get` (with `--dest`) and `end`. It ends the session after a failure or Ctrl-C too.
- `--only PATTERN` and `--changed` on `run`, `get` and `docker` write only the chosen files.
- `--json` on `run`, `get` and `docker` prints one JSON object on stdout and sends the job's output to stderr.
- A Claude Code plugin that holds the skill and the client: `claude plugin install taskcrane --marketplace "modem7/taskcrane#v0.6.0"`. The skill is `taskcrane:linux-run`. If you used `install-skill`, delete `~/.claude/skills/linux-run` after installing the plugin.

### Fixed

- `get` stops with an error on an archive that claims more than it holds, instead of running without end or writing the same bytes again for each file.
- `get` skips sparse members of the archive and reports them, instead of writing a file of whatever size they claim. The worker's `tar` sends none.

## [0.5.0] - 2026-12-29

### Changed

- The client needs Python 3.12 or later (was 3.10): 3.10 has reached end of life. On a system whose own Python is older, such as Ubuntu 22.04 or Debian 12, `pipx` no longer installs it; `uv tool install` fetches a newer Python, but the agent skill runs the client with your own `python3`, which needs to be 3.12 or later too.

### Fixed

- The worker's hourly clean-up tries a failed image pull up to three times, 10 seconds apart (not again after a timeout), and reports why it failed, instead of dropping the error. It also says when it pulls nothing because the network filter is not loaded.

## [0.4.0] - 2026-12-29

### Added

- Settings can come from a user config file (`~/.config/linux-run/config.ini`, on Windows `%APPDATA%\linux-run\config.ini`) and, for `image` and `timeout`, from a project's `.linux-run.ini`. A project's image must be listed in `project_images` in the user file.
- `linux-run doctor` shows each setting and where it came from.
- `install.sh --upgrade` brings an installed worker to the new release, with the latest rootless Docker, and keeps its keys, network settings and added images.
- `install.sh --uninstall` removes a worker. The apt packages stay.
- The worker's `status` reports its release, and `linux-run doctor` warns when it differs from the client's.

### Changed

- `linux-run doctor --line` reports a failure before a warning, `linux-run doctor` fails on a bad image name, and an empty `LINUX_RUN_*` variable counts as unset.

## [0.3.1] - 2026-12-29

### Security

- On Windows the client no longer runs an `ssh`, `git` or `ssh-keygen` found in the current folder, or through an empty or relative `PATH` entry. Before, a program with one of those names in a cloned repository, or in files brought back by `get`, ran on your PC when you used the client from that folder. Linux and macOS are not changed. After upgrading, run `linux-run install-skill --force` to replace the copy your agent runs, and replace any copy you made by hand.

## [0.3.0] - 2026-12-29

### Added

- The client installs with one command (`uv tool install` or `pipx install`) as `linux-run`.
- `linux-run install-skill` copies the client and `SKILL.md` into a Claude Code skill folder.

## [0.2.0] - 2026-12-28

The first published release.

### Added

- The client, `client/linux_run.py` with its agent skill: sends a project to the worker, runs commands there in throwaway containers and brings the output back.
- The worker installer for Ubuntu 24.04 and 26.04 and Debian 13 (amd64), with a restricted SSH key, rootless Docker, a network filter that keeps jobs off the local network and an hourly clean-up.
- A script that creates a worker VM on Proxmox.

### Changed

- Relicensed from MIT to AGPL-3.0-or-later, with attribution terms in `NOTICE`. Versions before the change remain available under MIT.

[0.11.0]: https://github.com/modem7/taskcrane/releases/tag/v0.11.0
[0.10.0]: https://github.com/modem7/taskcrane/releases/tag/v0.10.0
[0.9.0]: https://github.com/modem7/taskcrane/releases/tag/v0.9.0
[0.8.0]: https://github.com/modem7/taskcrane/releases/tag/v0.8.0
[0.7.0]: https://github.com/modem7/taskcrane/releases/tag/v0.7.0
[0.6.2]: https://github.com/modem7/taskcrane/releases/tag/v0.6.2
[0.6.1]: https://github.com/modem7/taskcrane/releases/tag/v0.6.1
[0.6.0]: https://github.com/modem7/taskcrane/releases/tag/v0.6.0
[0.5.0]: https://github.com/modem7/taskcrane/releases/tag/v0.5.0
[0.4.0]: https://github.com/modem7/taskcrane/releases/tag/v0.4.0
[0.3.1]: https://github.com/modem7/taskcrane/releases/tag/v0.3.1
[0.3.0]: https://github.com/modem7/taskcrane/releases/tag/v0.3.0
[0.2.0]: https://github.com/modem7/taskcrane/releases/tag/v0.2.0
