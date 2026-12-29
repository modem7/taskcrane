# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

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

[0.3.1]: https://github.com/modem7/taskcrane/releases/tag/v0.3.1
[0.3.0]: https://github.com/modem7/taskcrane/releases/tag/v0.3.0
[0.2.0]: https://github.com/modem7/taskcrane/releases/tag/v0.2.0
