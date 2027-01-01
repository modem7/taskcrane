# Taskcrane

[![CI](https://github.com/modem7/taskcrane/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/modem7/taskcrane/actions/workflows/ci.yml)
![Built for Claude Code](https://img.shields.io/badge/built%20for-Claude%20Code-D97757?logo=claude&logoColor=white)
[![Licence: AGPL v3](https://img.shields.io/github/license/modem7/taskcrane?label=licence)](LICENSE)
![Worker: Ubuntu 24.04 and 26.04, Debian 13](https://img.shields.io/badge/worker-Ubuntu%2024.04%20%7C%2026.04%20%7C%20Debian%2013-informational)
![PC: Windows and Linux](https://img.shields.io/badge/PC-Windows%20%7C%20Linux-informational)

A throwaway Linux box for Claude Code, over SSH. No Linux or Docker needed on your PC.

**Not a security sandbox.** Jobs have internet access. They cannot reach your local network unless you allow it.

Your coding agent sends a project to a Linux machine you own, runs a command there in a throwaway container and brings the output back. Ending the session removes its files, containers and built images; only a [dependency cache](#dependency-cache), off unless you turn it on, stays. The worker holds no secrets and needs no model credentials.

This is an early release. Install it only on a machine or VM used for nothing else: the installer changes it. It can [upgrade and uninstall](#upgrade-and-uninstall) a worker, though not in v0.3.1 or earlier.

**To install it,** follow the quick start for [Windows](#quick-start-windows) or [Linux](#quick-start-linux). If you prefer a step-by-step page, [gitmanual.com has one](https://gitmanual.com/modem7/taskcrane). It is a third-party site that uses AI to write its pages from this README, so it can be out of date: where the two differ, follow this README.

## How it works

On your PC, your agent runs the client (`client/linux_run.py`), which talks to the worker over SSH. The key can only run `taskcrane-shell`, which accepts `begin`, `put`, `exec`, `docker`, `get`, `end`, `cache-clear` and `status`. Jobs run in throwaway containers on rootless Docker, and a network filter set by root keeps them off your local network.

![Architecture. On your PC, a coding agent runs linux_run.py, which holds the SSH key and calls taskcrane-shell on the worker. The shell manages one work folder per session and drives rootless Docker, which starts throwaway job containers that mount that folder. Their traffic passes the taskcrane-egress filter: the internet is allowed, the local network is dropped unless you allow it. The worker holds no secrets and no model credentials.](docs/architecture.svg)

![One job. begin returns a session id; put sends the project, which is unpacked in a container with no network; exec or docker runs the work and returns output and exit code; get returns the work folder; end removes the session's containers and network, the images its docker calls built or pulled, and the work folder. The worker's job images, the Docker build cache and any dependency cache stay.](docs/job-sequence.svg)

## What you need

### Platforms: your PC and a worker

- **A worker:** an amd64 or arm64 machine or VM with a fresh Ubuntu 24.04 or 26.04, or Debian 13, that you can run commands on as root, with at least 20 GB of disk (with less than 10 GB or 5% of the inodes free, the hourly clean-up removes every unused image, all build cache and the dependency caches that no job uses). arm64 is not in v0.9.0 or earlier; it is tested in CI on GitHub's runners, not on a board or a cloud VM. On Proxmox, [a script makes the VM](#proxmox) (amd64 only).
- **A PC:** Python 3.12 or later, [uv](https://docs.astral.sh/uv/getting-started/installation/) or [pipx](https://pipx.pypa.io/) to install the client, Git, and an SSH client (current Windows has one built in). On Windows, `winget install Git.Git astral-sh.uv Python.Python.3.13` installs all three; open a new terminal afterwards. Linux and Windows are tested, Windows with the SSH client that comes with Git. macOS is tested in CI only: on a GitHub macOS runner, the client from the current source installs with uv and pipx and its tests pass. It has not been tried on a real Mac, and no job has been run from macOS to a worker. On a Mac, follow the Linux quick start.

## Quick start (Windows)

These are PowerShell commands. On Linux, use [the Linux quick start](#quick-start-linux).

**1. Make a key on your PC.** Press Enter twice for an empty passphrase: the client never prompts for one (with a passphrase, load the key into `ssh-agent`).

```powershell
New-Item -ItemType Directory -Force "$HOME\.ssh"
ssh-keygen -t ed25519 -f "$HOME\.ssh\taskcrane"
```

**2. Install the worker.** Copy `taskcrane.pub` (the public half only) to the worker, using a login you already have there:

```powershell
scp "$HOME\.ssh\taskcrane.pub" <user>@<worker-address>:
```

Then on the worker, as that user. If you are logged in as root (as on a Debian without `sudo`), leave `sudo` out:

```sh
sudo apt-get update && sudo apt-get install -y git
git clone --branch v0.11.0 https://github.com/modem7/taskcrane
sudo ./taskcrane/install.sh --key taskcrane.pub
cat /etc/ssh/ssh_host_ed25519_key.pub
```

The last command prints the worker's host key. You need it in the next step.

**3. Tell your PC about the worker.** Put your worker's address and the host key from step 2 into these two commands, then run them. They add to your SSH config and `known_hosts`. If your SSH config already has a `Host *` block, its settings override these, so move the new `Host taskcrane` block above it.

```powershell
Add-Content -Encoding ascii "$HOME\.ssh\config" @'

Host taskcrane
    HostName <worker-address>
    User worker
    IdentityFile ~/.ssh/taskcrane
    IdentitiesOnly yes
    StrictHostKeyChecking yes
'@
```

```powershell
Add-Content -Encoding ascii "$HOME\.ssh\known_hosts" "<worker-address> ssh-ed25519 AAAA..."
```

**4. Install the client and run a job.** With pipx, use `pipx install` with the same address, then `pipx ensurepath`.

```powershell
uv tool install git+https://github.com/modem7/taskcrane@v0.11.0
uv tool update-shell
```

Open a new terminal, so that `linux-run` is found. Then run a job from a small test folder (`put` sends the folder you are in, and warns that this one is not a git repository):

```powershell
New-Item -ItemType Directory -Force taskcrane-test
cd taskcrane-test
Set-Content hello.txt "hello from my PC"
$env:LINUX_RUN_HOST = "taskcrane"
$env:LINUX_RUN_IMAGE = "ghcr.io/modem7/tooling-linux-worker:0.4.0"
linux-run doctor
$id = linux-run begin
linux-run put $id --src .
linux-run exec $id -- cat hello.txt
linux-run end $id
```

`run` does the last four lines in one call and always ends the session (it is not in v0.5.0 or earlier):

```powershell
linux-run run --src . -- cat hello.txt
```

`doctor` names the first check that fails. The image has common build and test tools, and the installer has already pulled it (v0.9.0 and earlier pull `0.3.0`, so there `0.4.0` is pulled again in each session); without `LINUX_RUN_IMAGE` (or `image` in a [config file](#config-file)) jobs run in a bare `ubuntu:24.04`. To keep the two variables for new terminals:

```powershell
[Environment]::SetEnvironmentVariable("LINUX_RUN_HOST", "taskcrane", "User")
[Environment]::SetEnvironmentVariable("LINUX_RUN_IMAGE", "ghcr.io/modem7/tooling-linux-worker:0.4.0", "User")
```

**5. Give it to Claude Code.** Install it as a plugin or with `install-skill`, not both: with both, Claude Code lists the skill twice.

The plugin carries the skill and its own copy of the client, so Claude Code does not need the `linux-run` command from step 4, only Python 3.12 or later. Installing it this way needs Claude Code 2.1.292 or later:

```powershell
claude plugin install taskcrane --marketplace "modem7/taskcrane#v0.11.0"
```

The skill is `taskcrane:linux-run`. If you ran `install-skill` before, delete `~/.claude/skills/linux-run`. To upgrade, remove the marketplace (this uninstalls the plugin too), then install with the new tag:

```powershell
claude plugin marketplace remove taskcrane
```

```powershell
claude plugin install taskcrane --marketplace "modem7/taskcrane#vX.Y.Z"
```

Or without the plugin, this copies the client and its skill into `~/.claude/skills/linux-run`:

```powershell
linux-run install-skill
```

[`client/SKILL.md`](client/SKILL.md) lists every command and option. For other agents, see [Other agents](#other-agents).

If you have the `linux-run` command, upgrade it with `uv tool install --force` or `pipx install --force` and the new tag, whether or not you use the plugin. If you used `install-skill`, then run `linux-run install-skill --force` to refresh the skill. It replaces your changes to those two files.

## Quick start (Linux)

**1. Make a key on your PC.** Press Enter twice for an empty passphrase, or load the key into `ssh-agent`.

```sh
mkdir -p ~/.ssh
ssh-keygen -t ed25519 -f ~/.ssh/taskcrane
```

**2. Install the worker.** Copy the public key to it:

```sh
scp ~/.ssh/taskcrane.pub <user>@<worker-address>:
```

Then run the `sh` commands of [step 2 above](#quick-start-windows) on the worker, and keep the host key they print.

**3. Tell your PC about the worker.** Put in your worker's address and host key. If your SSH config already has a `Host *` block, its settings override these, so move the new `Host taskcrane` block above it.

```sh
cat >>~/.ssh/config <<'EOT'

Host taskcrane
    HostName <worker-address>
    User worker
    IdentityFile ~/.ssh/taskcrane
    IdentitiesOnly yes
    StrictHostKeyChecking yes
EOT
echo '<worker-address> ssh-ed25519 AAAA...' >>~/.ssh/known_hosts
```

**4. Install the client and run a job.** With pipx, use `pipx install` with the same address, then `pipx ensurepath`.

```sh
uv tool install git+https://github.com/modem7/taskcrane@v0.11.0
uv tool update-shell
```

Open a new terminal, so that `linux-run` is found. Then:

```sh
mkdir -p taskcrane-test
cd taskcrane-test
echo 'hello from my PC' >hello.txt
export LINUX_RUN_HOST=taskcrane
export LINUX_RUN_IMAGE=ghcr.io/modem7/tooling-linux-worker:0.4.0
linux-run doctor
id=$(linux-run begin)
linux-run put "$id" --src .
linux-run exec "$id" -- cat hello.txt
linux-run end "$id"
```

`run` does the last four lines in one call and always ends the session (it is not in v0.5.0 or earlier):

```sh
linux-run run --src . -- cat hello.txt
```

To keep the two variables, add the `export` lines to your shell profile.

**5. Give it to Claude Code**, as a plugin or with `install-skill`, not both. The notes on each, and how to upgrade the plugin, are in [step 5 for Windows](#quick-start-windows).

```sh
claude plugin install taskcrane --marketplace "modem7/taskcrane#v0.11.0"
```

Or without the plugin:

```sh
linux-run install-skill
```

## Upgrade and uninstall

`--upgrade` and `--uninstall` are not in v0.3.1 or earlier.

**Upgrade the worker.** On the worker, get the new release and run its installer, with its tag for `vX.Y.Z`:

```sh
git clone --branch vX.Y.Z https://github.com/modem7/taskcrane taskcrane-vX.Y.Z
sudo ./taskcrane-vX.Y.Z/install.sh --upgrade
```

[Behind a proxy](#behind-a-proxy), use `sudo --preserve-env=http_proxy,https_proxy,no_proxy`.

It needs a finished install, and no `--key`. Your keys, the filter setting, the setting for its log, the cache limit, the limits file, the allow list, the dependency caches and the images you added stay. The old release's job image in the list is replaced by the new one: if `LINUX_RUN_IMAGE` or `image` in a [config file](#config-file) names the old tag, change it. Rootless Docker is reinstalled at its latest version. Docker restarts, so running jobs stop. If it fails, run it again. Then upgrade the client, as in step 5 of the [quick start](#quick-start-windows): `linux-run doctor` warns when the two releases differ. A worker at v0.3.1 or older reports no release, so there is no warning for it. A [Proxmox](#proxmox) VM made without `--admin-key` has no login to do this with: make a new one.

**Uninstall the worker.** On the worker, from a release that has the option:

```sh
sudo ./install.sh --uninstall
```

It stops running jobs and removes the `worker` account with its `at` jobs, its home, images, build cache and dependency caches, the SSH key and settings for it, the network filter, the programs and `/etc/taskcrane`, with your image and allow lists, your limits file and the setting for the filter's log. The apt packages stay; it lists them. If it fails, run it again.

**Remove the client.** On your PC, run `uv tool uninstall taskcrane` (or `pipx uninstall taskcrane`), and delete the skill folder, `~/.claude/skills/linux-run`. For the plugin, run `claude plugin marketplace remove taskcrane`.

## Config file

The config file is not in v0.3.1 or earlier; until then use the two variables.

Instead of the two variables, you can keep the settings in a file:

```ini
[linux-run]
host = taskcrane
image = ghcr.io/modem7/tooling-linux-worker:0.4.0
```

On Windows it is `%APPDATA%\linux-run\config.ini`:

```powershell
New-Item -ItemType Directory -Force "$env:APPDATA\linux-run"
notepad "$env:APPDATA\linux-run\config.ini"
```

On Linux it is `~/.config/linux-run/config.ini` (`$XDG_CONFIG_HOME` is honoured):

```sh
mkdir -p ~/.config/linux-run
nano ~/.config/linux-run/config.ini
```

A project can have its own `.linux-run.ini`, with `image`, `timeout` and `cache = no` only, found from the current folder up to the Git root. Its image is used only if `project_images` in your own file names it, for example `project_images = python:3.12 ghcr.io/your-name/*`. A `*` matches any ending, so end such a pattern in `/*`.

An option beats a variable, a variable beats the project file, and the project file beats your file. Put comments on their own lines. A broken project file stops every command that reads it, `end` included. `linux-run doctor` shows each value and where it came from. [`client/SKILL.md`](client/SKILL.md#config-file) has all the rules.

### Several workers

This is not in v0.10.0 or earlier.

With more than one worker, such as an amd64 VM and an arm64 machine, name each in your own file (a project file cannot choose one):

```ini
[linux-run]
worker = vm

[worker:vm]
host = taskcrane
arch = amd64

[worker:pi]
host = taskcrane-pi
arch = arm64
```

`worker` is the default. Pick another for a call with `--worker pi` or `--arch arm64` before the verb, or with `LINUX_RUN_WORKER` or `LINUX_RUN_ARCH`; `LINUX_RUN_HOST`, if set, still wins over the file: unset it to use `LINUX_RUN_WORKER` or `LINUX_RUN_ARCH`, which are refused beside it. A session on a named worker has an id that ends in `@NAME`, so later calls go to the same one. `linux-run doctor` lists the workers and fails when the selected one is not the `arch` you declared (upgrade the worker so that it reports one). [`client/SKILL.md`](client/SKILL.md#several-workers) has all the rules.

## Dependency cache

The cache is not in v0.6.2 or earlier.

With it, a project's `exec` and `run` jobs share a folder on the worker, mounted at `/cache`, so a later job does not download the same dependencies again. `XDG_CACHE_HOME`, `PIP_CACHE_DIR`, `UV_CACHE_DIR` and `npm_config_cache` point into it (and `UV_LINK_MODE` is `copy`); a script can set others. `docker` builds and runs do not get it.

**It is off until you turn it on,** for one call with `--cache` (on `run`, or on `begin` for all the session's `exec` calls), or for every call with `LINUX_RUN_CACHE=1` or `cache = yes` in your own [config file](#config-file). A project's `.linux-run.ini` can only turn it off, with `cache = no`; `--no-cache` does so for one call.

```sh
linux-run run --cache --src . -- sh -c 'python3 -m venv /tmp/venv && /tmp/venv/bin/pip install -r requirements.txt'
linux-run cache clear          # this project's cache
linux-run cache clear --all    # every project's, on the selected worker
```

**Which cache a project gets.** It goes by the URL of the Git remote `origin`, without any user and password in a `scheme://` or `helper::scheme://` URL, so two clones of one URL share a cache, and an SSH and an HTTPS clone do not. Without Git or an `origin`, it goes by the folder's path. The folder is `--src` (default `.`), but the settings, a project file's `cache = no` included, still come from the current folder.

**Size.** Each project's cache has a limit, 5 GB unless the worker's owner sets another with `--cache-max-gb N` (a whole number of GB), on an install with `--key` or an `--upgrade`; later runs without the option keep it. A cache over the limit is emptied whole, not trimmed, after a job or by the hourly clean-up, and not while a job uses it. The limit is **not a disk limit**: a job can write more while it runs. With less than 10 GB or 5% of the inodes free, the clean-up empties every cache that no job uses (v0.11.0 and earlier go by free space only). A cache that a running container still has counts as used, so `cache clear` refuses it too.

**An image with a `USER` other than root** cannot write to `/cache`: `uv pip install` and `npm install` fail there, and pip works without keeping anything.

Jobs of the same project trust what is in its cache: see the [threat model](docs/threat-model.md#the-dependency-cache).

## Other agents

Any agent that can run commands can use the worker. Install the client as in step 4, set `LINUX_RUN_HOST` and `LINUX_RUN_IMAGE` as above, and paste this into the agent's instructions file, such as `AGENTS.md`:

```markdown
## Linux worker

When a task needs Linux or Docker and this machine cannot run it, use the Taskcrane worker.
The client is the `linux-run` command.

For one command, `linux-run run --src . -- <command>` does all five steps below and always
removes the session. Add `--dest <folder outside the project>` to fetch results, and `--changed`
to fetch only new and changed files. `run` is not in v0.5.0 or earlier: use the steps.
If the client is killed outright, it cannot remove the session: run `linux-run end <id>` with
the id it printed when it started.

1. `linux-run begin` prints a session id.
2. `linux-run put <id> --src .` sends the project.
3. `linux-run exec <id> -- <command>` runs one command in a throwaway container.
   For more than one (`a && b`), write a script and use `exec <id> -f <script>`.
4. `linux-run get <id> --dest <folder outside the project>` fetches the whole work folder,
   sources included. Only if you need results.
5. `linux-run end <id>` removes the session. Always run it, also after a failure.

For Docker, use `linux-run docker --src . -- build .`, not `exec`.

Never send secrets. `put` holds back only `.env*` files and `.ssh` folders, also when a chain of
links leads to or through one, and files that are really outside the project folder. It checks
again as it reads each file, but do not change the project meanwhile. It sends other untracked
files that git does not ignore, and outside a git repository everything else in the project
folder but `.git`.
Check the folder before `put`.

Jobs have internet access but no local network access unless the worker's owner allows it.
If a job needs a local host, ask; do not work around the block. The worker is not a sandbox
for untrusted code, and check what `get` brings back before running it.

`exec` and `run` exit with the command's code (`run` gives `get`'s if only the fetch failed); 124 means the time limit was hit (raise it with
`linux-run --timeout <seconds> exec ...`), and 255 can be ssh or the command.
Run `linux-run doctor` if a call fails. For other options and limits,
read https://github.com/modem7/taskcrane/blob/v0.11.0/client/SKILL.md.
```

## MCP server

This is not in v0.10.0 or earlier.

An agent that speaks the Model Context Protocol (MCP) can use the worker through tools, with or without a shell of its own. `linux-run mcp` serves them over stdio. Each tool call runs the command line, so its settings and refusals are the same.

Install the client as in step 4 and set up the worker as above. With Claude Code:

```sh
claude mcp add linux-run -- linux-run mcp
```

Many other clients read a JSON file like this:

```json
{
  "mcpServers": {
    "linux-run": {
      "command": "linux-run",
      "args": ["mcp", "--root", "/home/you/code", "--root", "/home/you/linux-out"]
    }
  }
}
```

Each `--root` folder must exist. On Windows, write the folders with forward slashes, such as `C:/Users/you/code`. A client may not pass your shell's variables on, so name the worker in your [config file](#config-file).

The tools are `run`, `begin`, `put`, `exec`, `get`, `end`, `docker`, `cache_clear` and `doctor`.

- **Folders.** A call may name only folders inside a `--root` (repeatable), as its `project`, `src` or `dest`. The first one is the default `project`, the folder the command runs in. Without `--root` it is the folder the server started in, which is refused if it is a drive, a home folder or a folder above one. So `dest` can be a second root outside your project, as `linux-out` is here. It cannot be in a `.git` folder or another git folder.
- **Secrets.** `.env*` files and `.ssh` folders are sent only if the server was started with `--allow-secrets` and the call asks with `include_secrets`. Without that, a call that sends files (`run`, `put`, and `docker` without `id`) is refused if its `project` or `src` is in a `.ssh` folder, or is reached by links through one.
- **Defaults.** `--host`, `--worker`, `--arch`, `--image`, `--timeout` and `--backend` before `mcp` apply to every call. A call's own `host`, `worker`, `arch`, `image` or `timeout` wins, and so does a session id that names its worker.
- **Results.** The last 30,000 characters of the output, and from `run`, `get` and `docker` also the [`--json` object](client/SKILL.md), with long lists of names cut and counted in `fetched_left_out` and `skipped_left_out`. A result is an error when the exit code is not 0.
- **Job output is data.** It can hold text written to mislead your agent.

The folder limit is not a sandbox. The [threat model](docs/threat-model.md#the-mcp-server) says what the server does and does not protect.

## Proxmox

`proxmox/create-worker.sh` makes a worker VM from an official Ubuntu 26.04 or Debian 13 cloud image and runs the installer in it.

Run it as root on a node, from a clone of the release there (`git clone --branch v0.11.0 https://github.com/modem7/taskcrane`), with an address that nothing else uses. `worker.pub` below is the `taskcrane.pub` from step 1 of the quick start, copied to the node; carry on from step 3 afterwards.

```sh
./proxmox/create-worker.sh --vmid 900 --key worker.pub --admin-key admin.pub \
    --ip 192.0.2.10/24 --gateway 192.0.2.1 --storage local-lvm
```

Add `--os debian-13` for Debian. `--name` sets the VM's name, `taskcrane-worker` by default, which helps when there is [one for each person](#sessions).

The script also installs the QEMU guest agent in the VM. Without `--admin-key` the VM has no administrator login, and can never be upgraded or uninstalled; with it, you log in as `taskadmin`. `--help` lists the other options.

The script makes the VM's SSH host key on the node and passes it to the VM in a cloud-init snippet, so it never trusts an unknown key. It needs a storage with "Snippets" enabled (Datacenter > Storage); `local` is used unless you give `--snippets`. One snippet holds the VM's private host key until the VM has booted. A second, with the VM's network settings, stays: the VM needs it to start, so prefer a storage on the node to a network share. Remove it after you destroy the VM. The VM takes its address, gateway and DNS servers from that file, not from the Proxmox "Cloud-Init" tab, and finds its network card by the MAC address in it. Editing it makes the next boot a first boot, with a new host key.

For a VM on a VLAN, add `--vlan` and, if needed, `--bridge`. The host key snippet is removed once the VM has booted. If you later change the VM's cloud-init user, keys or network settings in Proxmox, cloud-init sees a new machine and makes a new host key, and your `known_hosts` line no longer matches. The script ends by printing the line for your `known_hosts`. It never removes a VM: if it fails or is interrupted after making one, it prints the command that does. Interrupted while the VM is still being made, it tells you to check that VM ID instead.

## Network access

Jobs can reach the internet, and the worker's name servers on port 53. While the filter is on, which is the default, they cannot reach:

- private, carrier-grade NAT and link-local addresses (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`, `169.254.0.0/16`) and the `198.18.0.0/15` test range
- any subnet the worker is directly connected to, public ones included
- the worker's own addresses
- broadcast and multicast
- anything over IPv6

While the filter is on, `docker run -p` can publish only on loopback (`-p 127.0.0.1:8080:80`): the filter covers what jobs send, not connections coming in to a published port. With the filter off, a published port can be reached by jobs of other [sessions](#sessions) too.

If other parts of your network use public IPv4 addresses and sit behind a router, the filter does not know them: block those in your firewall. A router that answers on its own public address from inside your network is not covered either.

The filter is controlled on the worker, as root. A client or a job cannot change it.

If the filter should be on and its rules are not loaded, the worker refuses `put`, `exec` and `docker`. `linux-run doctor` shows the state: `egress=blocked` (on), `egress=open` (turned off) or `egress=down` (refusing).

**Allow single addresses.** Add them to `/etc/taskcrane/egress-allow`, one IP address or CIDR range per line (`#` starts a comment). A line that is not valid is ignored, with a message in the journal. Then load the list:

```sh
sudo systemctl restart taskcrane-egress
```

**Turn the filter off.** Run the installer with `--allow-lan`. A later run with `--key` but without `--allow-lan` turns the filter back on; `--upgrade` keeps the setting. With the filter off, a [session's network](#sessions) can hide a host of yours that has an address in `10.201.0.0/16`; the same goes for such an address in `egress-allow`.

```sh
sudo ./install.sh --key <public-key-file> --allow-lan
```

**Log blocked connections.** Off by default, and not in v0.8.0 or earlier. To turn it on, make a file on the worker, as root, and load the rules again:

```sh
sudo touch /etc/taskcrane/egress-log
sudo systemctl restart taskcrane-egress
```

Then read the kernel log:

```sh
sudo journalctl -k -g taskcrane-blocked
```

`DST=` and `DPT=` are the address and port that a job tried. `SRC=` is the worker's own address: a line does not say which job or session it was. At most 30 packets a minute are logged after the first 30, for all jobs together, and one connection makes several, so busy jobs can hide others.

With the log on, the addresses that jobs try are in the worker's kernel log, for whoever can read that log and for as long as the system keeps it. To turn it off, remove the file and restart the service again; what is in the log stays. The file counts, not what is in it. One that root does not own, a link or a folder leaves the log off, with a message in the journal. `--upgrade` keeps the file and `--uninstall` removes it. If the kernel cannot log, the filter is loaded without the log, with a message in the journal of `taskcrane-egress`.

`sudo taskcrane-egress show` prints the rules.

## Behind a proxy

The installer passes `http_proxy`, `https_proxy` and `no_proxy` on to what it runs as the worker user. `sudo` normally drops them, so keep them:

```sh
sudo --preserve-env=http_proxy,https_proxy,no_proxy ./install.sh --key <public-key-file>
```

A password in a proxy URL is visible in `ps`, to other users of the machine, while the installer runs. Use a proxy URL without one if that matters.

**A proxy on your local network** is blocked by the filter, which is loaded before the installer downloads Docker. Before the first run, put the proxy's IP address in the allow list; the installer keeps a file that is already there. Jobs can then reach that address too.

```sh
sudo mkdir -p /etc/taskcrane
echo '<proxy-ip-address>' | sudo tee /etc/taskcrane/egress-allow
```

Or run the installer with `--allow-lan`, which turns the filter off.

Docker itself gets no proxy setting, so image pulls may fail on a machine that can only get out through the proxy.

## Resource limits

The limits file, the limits on `put` containers and the out-of-memory messages are not in v0.7.0 or earlier.

By default each `exec`, `docker run` and `put` container gets at most 4 GB of memory (plus as much swap, if the worker has swap), 4 CPUs (fewer if the worker has fewer) and 512 processes. A job may run for 600 seconds, or for as long as the client asks, up to 7200. `docker build` has no memory or CPU limit.

The worker's owner can change this in `/etc/taskcrane/limits`, on the worker:

```sh
sudo nano /etc/taskcrane/limits
```

| Key | What it limits | Default | Value |
|---|---|---|---|
| `memory` | Memory of one job | `4g` | A size such as `512m` or `8g`, from `6m` to `4095p` |
| `cpus` | CPUs of one job | `4` | At least `0.01`; decimals after the ninth are cut off. More than the worker has counts as all of them |
| `pids` | Processes and threads of one job | `512` | A whole number, at most `4194304` |
| `max_seconds` | Longest time of one job | `7200` | A whole number of seconds. It only lowers: more than `7200` has no effect |
| `build_memory` | Memory of all builds together | none | A size, from `512m` to `8191p` |
| `build_cpus` | CPUs of all builds together | none | At least `0.01`; decimals after the ninth are cut off |

Write one `key=value` on each line, without spaces around `=` and without a comment after it, and each key once. Blank lines and lines that start with `#` are skipped. The installer writes the file with every line commented out, `--upgrade` keeps your changes and `--uninstall` removes it. A change counts from the next job. A line that is not valid, or a file that cannot be read, stops `put`, `exec`, `docker build` and `docker run`, with a message that names it, until it is corrected.

`docker run --memory` and `--cpus` may ask for less than the limit, not more. A `--cpus` below `0.01` is raised to `0.01`.

**What happens at a limit:**

- **Memory:** the kernel kills processes of the job. A failed `exec` or `docker run` then says `taskcrane-shell: the job ran out of memory (limit 4g)`, and keeps its exit code. The message is best effort: it is missed now and then, a job that succeeds all the same says nothing, and neither does `put`.
- **CPUs** only slow a job, and at the **process** limit starting another process fails. Neither stops the job.
- **Time:** the job is killed, with exit status 124. For `put`, the time includes the wait for another call of the session and the pull of a newer image, but not with a client of v0.11.0 or earlier.

**Builds** have no limit of their own, only one cap that all builds share, and only once you set `build_memory` or `build_cpus`. It does not cover `exec` or `docker run` containers, and it has no process limit.

- It also covers the Docker daemons, with what they do for other jobs. Leave memory for them: when it runs out, any build can fail, and running jobs can be affected.
- It is set on `app.slice` of the `worker` user's systemd manager when a build starts, so a change counts from the next build. A build is refused if the kernel does not have the cap you set.
- The cap holds between builds too, and also slows `dockerd`, so a low `build_cpus` slows every job. A reboot clears it, until the next build sets it again. So does a `daemon-reload` of that systemd manager, if a limit of your own on `app.slice` is in a file whose name sorts after `50-`: yours then applies until the next build.
- After you remove a build key, the next build takes that cap away, and a limit of your own on `app.slice` counts again. Set yours in a file such as `/etc/systemd/user/app.slice.d/10-own.conf`: `systemctl --user set-property --runtime` writes the same file as Taskcrane does, so a build replaces and removes what you set that way. On a worker that had the cap in v0.11.0 or earlier, an old "no limit" can stay until the user manager restarts, for example at a reboot.
- A failed build says `a build ran out of memory (the limit of 8g is shared by all builds, so it may not be this one)` when a process under the cap was killed for want of memory while it ran. This message is best effort too.
- When a build runs out of memory, the kernel can also kill the Docker daemon. systemd then starts it again, which takes a few seconds, however often that happens: the installer turns off the start limit of Docker's unit. Running jobs of other sessions are expected to stop (expected, not measured), and their Docker calls fail meanwhile. The call of the build that says it ran out of memory returns only when Docker answers steadily again, usually about 2 seconds later. It waits at most 30 seconds and not past its own time limit, says so on stderr if Docker is not back by then, and keeps the build's exit code.

`linux-run doctor` warns if the worker's Docker cannot limit memory, CPU or processes: jobs may then run without these limits or be refused.

## Sessions

A session's own network, image names and cache mounts are not in v0.8.0 or earlier.

Work happens in a session: `begin` makes one with its own work folder, `end` removes the folder, the session's containers, its network and the images it built or pulled. An hourly clean-up removes containers older than 12 hours, sessions not used for that long, and the networks and built images of sessions that are gone.

**Disk space.** The same clean-up removes unused images built more than 7 days ago (not those open sessions built) and caps the Docker build cache at 10 GB. With less than 10 GB or 5% of the inodes free it removes every unused image, all build cache and the [dependency caches](#dependency-cache) that no job uses, then pulls the job images again; images that open sessions built are kept. To change the limits, set `CACHE_MAX` (such as `20GB`) or `MIN_FREE_MB` (in MB) with `sudo systemctl --global edit taskcrane-reap.service`, then run `sudo systemctl --user -M worker@ daemon-reload` (`CACHE_MAX` is for the build cache only: the dependency cache's limit is `--cache-max-gb`):

```ini
[Service]
Environment=CACHE_MAX=20GB MIN_FREE_MB=20480
```

**One Docker build or run at a time.** While `docker build` or `docker run` works, other calls of the same session wait, and the wait counts against their time limit (exit status 124 when it runs out; `put` waits at most 2 minutes of it). Two calls are exceptions: `get` takes no lock, so it can copy half-written output, and `end` does not wait, so it stops the work. Several `exec` and `put` calls can run side by side. `docker ps`, `docker images` and `docker logs` never wait, so you can read the logs of a run that is still going; they may show a run or build half done. Other sessions are not held up.

**Limits.** `exec` and `docker run` cannot gain new privileges, and get the memory, CPU and process [limits](#resource-limits) of the worker. `docker run` keeps Docker's default capabilities; `exec` has none.

**Containers.** A job's container is removed when its call ends. If a call ends abnormally, a stopped container can stay until the session's next `docker run` or `docker build`, `end` or the hourly clean-up. A session that only uses `exec` keeps it until `end` or the clean-up.

**What a session sees.** `docker ps` and `docker images` list only the session's own containers and the images it built, and `docker logs` reads only its own containers. A session cannot run an image that another live session built.

**A network for each session.** `exec` and `docker run` jobs are on a network of their session's own (or on none, with `--network none`): they reach each other, not another session's. `docker build` is not. The installer gives Docker the range `10.201.0.0/16` for these networks, in `~worker/.config/docker/daemon.json`; a file that is there already is kept, as is a pool set with `--default-address-pool` in `docker.service`. The installer's range is enough for about 255 open sessions, Docker's own for about 30. After that, jobs of new sessions are refused until a session ends. The first run of the installer over an older worker, with `--key` too, restarts Docker once to apply its new settings, so running jobs stop.

**Image names.** A name that a build gives with `-t` is the session's own, so two sessions can use the same one. `run`, `exec`, `put` and a build's `FROM` and `COPY --from` find the session's image by that name, before any other. `docker images` shows it as `tc.invalid/...`: go on using the name you gave (`run`, `exec`, `put` and `-t` refuse a `tc.invalid/` name). A build cannot take the name of a job image, or of an image on the worker that no session built (unless the session gave that name before), and a `-t` value that is not a valid name is refused before the build. The name of another session's image gets you the registry's image of that name, or an error if there is none.

- `docker run --pull always` runs the registry's image that time; a later `run` uses yours again.
- `docker build --pull` asks the registry for every image, your own names included.
- A build stage with the name of your `latest` image stays the stage. In that Dockerfile, `name:latest` is not your image either.
- A name with capitals in its registry host works in `run` only. One with `_` in a host with a dot works in `run`, `exec` and `put` but not in `FROM`. Neither does a `docker.io/` name whose next part looks like a host, such as `docker.io/my.org/app`.

**This is not a security boundary.** Sessions still share the build's layer cache and the default network that build steps run on (whether one build can reach another has not been tried), and with the filter off, published ports. A Dockerfile that knows another session's id can name its `tc.invalid/` images.

**Use one worker per person.** Share a worker only between people who trust each other.

The [threat model](docs/threat-model.md) lists what is and is not protected.

**Build frontends.** Every build uses one version of Docker's Dockerfile frontend, `docker/dockerfile`, pinned by digest in `worker/taskcrane-shell`. A `# syntax=` line is ignored and the `BUILDKIT_SYNTAX` build argument is refused, so a Dockerfile that needs a newer version or a labs one (`docker/dockerfile:1-labs`) may fail. Another frontend could leave out the label that says which session an image belongs to; a build also gets its tags only after that label has been checked. The worker pulls the frontend from Docker Hub for the first build, and again if the clean-up has removed it.

**Build policies.** `docker build` refuses a project that has a buildx policy beside its Dockerfile (`Dockerfile.rego`, or the Dockerfile's own name with `.rego`): buildx reads that file outside any container. A `.dockerignore` may not be a link that leads out of the project.

**Build cache.** All sessions share one layer cache, and `end` does not empty it: another session's build can reuse your layers, so keep secrets out of them. A `RUN --mount=type=cache` folder is the session's own. No other session gets it, but its data stays on the worker until the build cache is pruned. It starts empty in a new session, and a step with a mount that has no `id` is built again there. A step whose mount has an `id` can still come from the layer cache, with what it made from another session's folder. `build --no-cache` empties the session's mounts that it uses.

**Image pulls.** `put` and `exec` pull an image with no tag or `:latest` each time, so you get the current release. If the pull fails or takes too long (2 minutes, or half of the job's remaining time if that is less), they use the copy on the worker. Any other tag or digest is pulled only when it is missing.

## Alternatives

[Kilntainers](https://github.com/Kiln-AI/Kilntainers) is the nearest simple tool: an MCP server that gives an agent a sandbox, including Docker over `ssh://`. With Docker over SSH, the key controls the whole daemon. Taskcrane's key is limited to a few verbs, and it sends your project for you.

## Security

Please report vulnerabilities privately, through [a security advisory](https://github.com/modem7/taskcrane/security/advisories/new), not in a public issue.

## Licence

[AGPL-3.0-or-later](LICENSE), with attribution terms in [NOTICE](NOTICE). Versions released before the change remain available under MIT.
