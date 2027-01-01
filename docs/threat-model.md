# Threat model

What Taskcrane protects, what it does not, and which gaps are planned to be closed. It describes release 0.11.0.

In short: Taskcrane keeps a job off your local network and keeps your coding agent's SSH key from being a login on the worker. It is **not** a security sandbox for code you do not trust, and what separates the sessions of one worker is not a boundary.

Each protection below names the code that enforces it and, where there is one, the test. A protection holds against the actor its table is about, and not necessarily against others.

## What is at stake

| Asset | Where |
|---|---|
| Your PC: files, keys, the agent and its settings | PC |
| Your source code and anything else `put` sends | PC, then the worker for a session. Copies can stay longer, see below |
| Your local network and the services on it | Around the worker |
| The worker itself and what it runs next | Worker |
| Other sessions' files, images and results | Worker |

## Who might attack

| Actor | What they control |
|---|---|
| Job code | What runs in a container: your build, its dependencies, the images it starts from |
| Key holder | Every call the client can make: your agent, or whatever has misled it |
| Another session | A second project, agent or person using the same worker |
| Hostile worker | Everything the worker sends back to the PC |
| Suppliers | The repository, images and installers that a worker or a PC is made from |

## Trust boundaries

1. **PC to worker**, over SSH. The PC trusts the worker to run jobs, not to choose what happens on the PC.
2. **Key holder to worker account.** The key reaches one program, `taskcrane-shell`, as the unprivileged user `worker`.
3. **Container to worker.** Rootless Docker is the only thing between job code and the worker's files.
4. **Worker to network**, filtered by rules that root owns.
5. **Session to session.** A session's job code is kept from another's network, image names and cache mounts. This is **not a boundary**, and nothing separates sessions from a key holder.

The worker's administrator, its root user and its hypervisor are trusted. So is your PC and its SSH configuration.

## Protected

### The worker, from the key holder

| Protection | Enforced by | Tested by |
|---|---|---|
| The key runs only `taskcrane-shell`, with no terminal and no forwarding. It lives in a root-owned file | `worker/99-taskcrane.conf`, `install_key` and `KEY_OPTIONS` in `install.sh` | `tests/e2e.sh`, "What the key can do"; the key file, `tests/test-install-steps.sh` |
| Only the listed verbs run. Session ids are 16 random hex digits, and ids, image names and time limits are checked | `check_id`, `check_image`, `job_seconds` in `worker/taskcrane-shell` | `tests/test-docker-filter.sh`, "Verbs, session ids and image names"; the client's own checks, `tests/py/test_linux_run.py` |
| `docker run` and `docker build` take only listed options: no mounts, devices, added capabilities, privileged mode or host network | `check_run_args`, `check_build_args` | `tests/test-docker-filter.sh` |
| A build stays inside the sent project, links followed. Build policies are refused, and buildx runs no git there | `inside_workdir`, `check_beside`, `BUILDX_GIT_INFO` | `tests/test-docker-filter.sh` |
| Every build uses one Dockerfile frontend, pinned by digest | `FRONTEND` | `tests/e2e.sh`, "Build frontends" |
| `put` unpacks inside a container with no network, so a link in the archive cannot lead to the worker's files | the `put` verb | `tests/e2e.sh`, "A container's files and its root" |
| No call changes the owner's limits for jobs, in `/etc/taskcrane/limits`, and `docker run` may ask only for less memory or CPU than they give. While the file cannot be read, or a line in it is not valid, `put`, `exec`, `docker run` and `docker build` are refused | `read_limits`, `check_memory`, `check_cpus`; `install.sh` makes the file as root | `tests/test-docker-filter.sh`, `tests/e2e.sh`, "The owner's limits"; the file's mode, `tests/test-install-steps.sh` |

### The worker and your network, from job code

| Protection | Enforced by | Tested by |
|---|---|---|
| `exec` runs with no capabilities and no new privileges. Each `exec`, `docker run` and `put` container gets limits on memory, CPUs and processes: by default 4 GB (plus swap, if the worker has any), 4 CPUs and 512, or what the owner's file says. `docker run` has no new privileges too, but keeps Docker's default capabilities | `read_limits`, `set_limits`, the `put` and `exec` verbs | `tests/test-docker-filter.sh`; `tests/e2e.sh`. `no-new-privileges` and capabilities of `exec` are not tested on real Docker |
| Containers run on rootless Docker, so root in a container is the user `worker` outside it, not root | `install_docker` in `install.sh` | `tests/e2e.sh`, "A container's files and its root" |
| While the filter is on, traffic that leaves the worker's Docker cannot reach private and link-local ranges (cloud metadata included), the worker's own addresses and subnets, or anything over IPv6. Exceptions: the name servers on port 53, and `egress-allow` | `worker/taskcrane-egress` | `tests/test-egress-rules.sh`, `tests/e2e.sh`, "The network filter" |
| With the filter wanted but not loaded, the worker refuses `put`, `exec` and `docker` | `egress_state`, `require_egress` | `tests/test-docker-filter.sh` |
| Builds cannot reach the worker's loopback. While the filter is on, `docker run -p` publishes only on loopback | `install_docker`, `check_run_args` | `tests/e2e.sh` |
| Taskcrane puts no secrets on the worker beyond what you send | design: `put` sends only your project | |

These rest on the kernel, Docker, BuildKit and `slirp4netns`. A flaw in any of them can remove them, and Taskcrane adds no second layer.

### A session, from the job code of another

| Protection | Enforced by (`worker/taskcrane-shell`) | Tested by |
|---|---|---|
| `exec` and `docker run` containers are on their session's own network, or on none. `end` and the clean-up remove it | `session_network`, `check_run_args`; `worker/taskcrane-reap` | `tests/e2e.sh`, "A network for each session"; `tests/test-docker-filter.sh`, `tests/test-reap-disk.sh` |
| A name given with `-t` is the session's own: another's `put`, `exec`, `docker run` and `FROM` do not find it by that name. `put`, `exec` and `docker run` run no image that another live session built | `name_image`, `find_image`, `set_contexts`, `resolve_image` | `tests/e2e.sh`, "Docker sessions"; `tests/test-docker-filter.sh` |
| What a build leaves in a cache mount only its session gets | `BUILDKIT_CACHE_MOUNT_NS`, set after the client's options | `tests/e2e.sh`, "Cache mounts"; `tests/test-docker-filter.sh` |

### Your PC, from a hostile worker or job

| Protection | Enforced by (`client/linux_run.py`) | Tested by (`tests/py/test_linux_run.py`) |
|---|---|---|
| The host key must already be known, agent, port and X11 forwarding and Kerberos delegation are off, the worker cannot change the pinned host keys, and a host cannot be read as an SSH option | `SSH_OPTS`, `check_host`, `_argv` | `test_ssh_is_pinned_and_host_cannot_be_an_option`, `test_ssh_options_block_tty_and_forwarding` |
| `get` writes nothing outside `--dest`, creates no link and writes no special or sparse file | `unpack` | `test_unpack_refuses_escapes`, `test_no_link_is_created` |
| `get` writes nothing into `.git` and no `HEAD`, so a result does not become a repository whose hooks git runs | `unpack` | `test_unpack_skips_a_planted_git`, `test_unpack_never_writes_a_head` |
| Worker error text from `status`, `begin`, `put`, `get`, `end`, `cache clear` and `doctor`, and the names of skipped files, are cut to printable ASCII | `clean` | `test_worker_stderr_is_cleaned`, `test_skipped_links_are_named_in_one_cleaned_message` |
| On Windows, `ssh` and `git` are not taken from the current folder | `safe_program_search` | `test_a_planted_program_is_not_run` |
| A repository's own config file cannot choose the worker, and can choose an image only from your allow list | `resolve_settings` | `test_project_file_cannot_set_host_or_project_images`, `test_project_image_refused_by_default` |
| `.env*` files and `.ssh` folders are not sent unless you ask, nor is a file reached by a chain of links that passes through a `.ssh` folder | `is_secret`, `passes_secret`, `project_files` | `test_env_and_ssh_files_are_not_sent_and_are_named`, `test_a_link_chain_through_ssh_is_held_back` |
| A file that really lives outside the project folder is not sent. This and the rule above are checked again on the opened file, so one swapped for a link after it was chosen is left out | `project_files`, `is_still_sendable` | `test_files_outside_the_project_are_not_sent`, `test_a_file_swapped_for_a_link_after_selection_is_not_sent` |

## Not protected

**What a job can do with what you send**

- Jobs have internet access. Job code, a bad dependency included, can send your whole project anywhere.
- Only `.env*` and `.ssh` are recognised as secrets. A token in any other file is sent. Outside a git repository everything else in the project folder but `.git` is sent.
- The rule for chains of links is best effort. The file that is sent is always checked by its real path (in a `.ssh` folder, or named `.env*`), but a link with an unusual spelling may pass through `.ssh` unnoticed.
- The second check narrows the race with a program on your PC that changes the project while it is sent, and does not close it: links swapped at the right moments can still get a file sent, and a file replaced by another one of the project is sent.
- Removed files are deleted, not wiped.
- With the [dependency cache](#the-dependency-cache) on, whatever a job writes to `/cache`, your source included, stays after `end`.
- A stopped container that an abnormal end of a call left keeps what the job wrote in it until the session's next `docker run` or `build`, `end` or the clean-up.
- Anonymous volumes, such as for an image's `VOLUME`, go with their container (`worker/taskcrane-shell`, `worker/taskcrane-reap`; `tests/test-docker-filter.sh`, `tests/test-reap-disk.sh` and, on real Docker, `tests/e2e.sh`). Those that v0.7.0 or earlier left stay, because nothing here prunes old volumes.

**The network**

- Jobs can use the worker's name servers on port 53, local ones included, so they can look up internal names and tunnel data over DNS.
- Public addresses of your own that are not on the worker's subnets are not blocked, nor is a router answering on its public address.
- Only the main routing table is read for local subnets.
- Blocked connections are logged only if the owner turns that on (`/etc/taskcrane/egress-log`; `tests/test-egress-rules.sh`, `tests/e2e.sh`). The log is for finding out, not proof: it has a rate limit that all jobs share, so a job can hide its attempts behind others, and it does not name the job. It does not have what the filter lets through or does not see. The addresses that jobs try are then in the worker's kernel log, and `end` does not remove them.
- The filter is checked when a call starts. A running job stays up if something else removes the rules, and the rules are reloaded by the next address or route change, not by that removal.
- `--allow-lan` turns the filter off for every job, and lets jobs publish ports to your network. `egress-allow` opens the addresses it lists, to every job. A session's network can hide a host of yours in `10.201.0.0/16` that either would open.

**Sessions and people**

Anyone with the key has the whole worker. Use one worker for each person.

- All sessions run as one user on one Docker.
- With the filter off, a port that a job publishes can be reached by jobs of other sessions. With it on, ports are published on loopback only.
- The steps of all sessions' builds run on Docker's default network. Whether one build can reach another has not been tried.
- The layer cache is shared and outlives sessions. Another build can reuse your layers or be fed from them, a step that used a cache mount with an `id` included. What a build left in a cache mount also stays on the worker until the build cache is pruned, though no new session gets it.
- A Dockerfile can use another session's image by its `tc.invalid/` name, if it knows that session's id, 64 random bits.

**If a job escapes its container**

It is then the user `worker`. It can read and change every session and every dependency cache, and stay: `worker` owns its home, with Docker and the shell's start-up files. `end` removes nothing of that. It can also send traffic through sockets the kernel makes for itself (AF_SMC, extra MPTCP subflows), which the filter does not see. The filter otherwise still applies, and the SSH key file stays root's. Make a new worker.

Do not upgrade a compromised worker; make a new one.

**Availability**

- No limit on disk or on calls at once. The clean-up runs hourly.
- Each session with a job takes a network. The installer's address range is enough for about 255, Docker's own, which a kept `daemon.json` may leave, for about 30. After that, jobs of new sessions are refused.
- The memory, CPU and process limits are for each container, so jobs together can take the whole machine. With less than 10 GB or 5% of the inodes free, the hourly clean-up removes what no job uses, which does not stop a job that fills the disk. A CPU limit only slows a job, and a process limit makes forks fail; neither stops it.
- `docker build` has no memory or CPU limit unless the owner sets `build_memory` or `build_cpus`, and its steps have no process limit. That cap (`cap_builds`; `tests/test-docker-filter.sh`, `tests/e2e.sh`) is read back from the kernel before a build starts. It is shared by all builds and the Docker daemons: one session's build can make another's fail, and running out under it can restart the Docker daemon. Other sessions' running jobs are then expected to stop (expected, not measured). The call of the build that ran out waits for Docker to be back; other sessions' calls can fail until then. `worker` sets it on its own systemd manager, so it holds nothing against a job that escapes its container.
- The dependency cache's size limit is applied after a job and hourly, so a job can go far over it while it runs.
- `put` and `get` have no size limit. A job or worker can fill the disk that `--dest` or your temporary folder is on.

**What comes back to the PC**

- On the command line a job's output is passed through unchanged. It can hold terminal escape codes, and text written to mislead your agent. [The MCP server](#the-mcp-server) removes control characters, not the text.
- `get` checks names and file types, not contents. A result can hold scripts, and files that editors, build tools or coding agents act on by themselves. Keep `--dest` outside your project and read results before using them.
- A hostile worker decides what a job "did": exit code, output and files. It can send less than the job made, without an error.

**Suppliers**

| Taken from | Checked by |
|---|---|
| Taskcrane's release tag (worker, client, plugin) | HTTPS only. Tags are not signed |
| Rootless Docker (`get.docker.com/rootless`), latest at each install or upgrade | HTTPS only |
| buildx | Pinned version and SHA-256 |
| Dockerfile frontend | Pinned digest |
| Job images, `ubuntu:24.04` | Tag, so the registry decides the content |
| Proxmox cloud image | Checksum list from the same server, no signature |
| apt packages | The distribution's own signing |
| `setuptools`, which `uv` or `pipx` fetches to build the client | Whatever the package index serves |

**Left behind by uninstall:** apt packages. If the account was deleted by hand first, uninstall looks for processes under the subordinate ids that the installer noted, and spares containers of the machine's own Docker. Then these can stay:

- processes under those ids outside `worker`'s cgroup, if no install or upgrade noted the ids (v0.11.0 or earlier did not), or if the ids are somebody else's by now. Uninstall warns about the second case only;
- queued `at` jobs of `worker`, if its user id is another user's by now. Uninstall warns that it left that user's processes alone, but does not name the jobs, which then run as that user. `atq` lists them.

A Proxmox VM made without `--admin-key` has no login to upgrade or uninstall with.

## Gaps and what to do about them

"Accept" means the behaviour stays and this page is the answer. The others are recommendations, not promises: each is decided when its milestone is designed. Milestones are in the [roadmap](https://github.com/modem7/taskcrane/issues/7).

| Gap | Recommendation |
|---|---|
| No limit on disk or on all jobs together; builds unlimited unless the owner caps them | Accept |
| Shared layer cache, shared network for build steps, published ports with the filter off, another session's images to whoever knows its id | Accept |
| `no-new-privileges` and the capabilities of `exec` are not tested on real Docker | Add tests |
| Blocked connections are not logged by default, and the log can miss some | Accept |
| Job output can mislead an agent | Accept. The skill and the MCP server say it is data, never instructions, and nothing stops an agent that obeys it |
| Rootless Docker installer and job images not pinned | M14: consider digests for job images, signed tags |
| Internet access, DNS, secrets outside `.env*` and `.ssh`, contents of results | Accept |
| Container, kernel or Docker flaws; hostile key holder; people sharing a worker | Accept. Not a sandbox |
| Public addresses, other routing tables, rules removed mid-job | Accept |
| Uninstall leftovers, shortened results from a hostile worker, `put` and `get` sizes | Accept |

## The dependency cache

Opt-in: a folder on the worker for each project, mounted at `/cache` in that project's `exec` containers.

| Protection | Enforced by | Tested by |
|---|---|---|
| It is off unless an option, a variable or your own config file turns it on. A repository's config file can only turn it off | `resolve_settings` | `tests/py/test_linux_run.py` |
| A job gets only the cache of its session's key, which is 32 hex digits kept outside the work folder. No client option names a path or a volume, and `docker run` gets no cache | `check_key`, `use_cache` in `worker/taskcrane-shell` | `tests/test-docker-filter.sh`; another key's empty cache, `tests/e2e.sh` |
| Measuring and removing a cache follow no link, and cope with folders and files that a job made unreadable or gave another user | `find_cache`, `cache_kb`, `remove_tree` | `tests/test-docker-filter.sh`, `tests/test-reap-disk.sh`, `tests/e2e.sh` |
| A cache is not removed while a job holds its lock or a running container has its label, `taskcrane-cache`. No client option can set that label | `empty_cache`, `cache_mounted`, `check_label` | `tests/test-docker-filter.sh`, `tests/test-reap-disk.sh` |

**Not protected**

- An image's own `LABEL taskcrane-cache=KEY` gets past `check_label`: while a container of it runs, `cache clear` refuses that cache and the clean-up skips it. This can only keep a cache, not remove one.
- A cache is closed to the job code of other projects only. Whoever holds the key can use or clear any project's cache, and a job that escapes its container has them all.
- What is in a cache is untrusted input to the next job of that project, and jobs of every branch and pull request checked out with the same `origin` are that project. A job of an untrusted branch can leave a changed package for a later job to install.
- The key is the folder's own word. An unpacked archive that carries a `.git/config` with your `origin` gets your cache if you have the cache on, and two projects with the same relative `origin` share one. So do two projects without an `origin` at the same path, such as `/workspace` in two dev containers.
- The size limit is not a disk limit: a job can exceed it while it runs. A cache that cannot be measured is kept, with a message, until `cache clear` or a low disk.
- If Docker cannot remove a job's container, the cache's lock still ends with the call. A later clear then goes by the container's label. It can still empty the cache under that container when Docker does not answer, or when the container was made before the worker's upgrade and has no label.

### Rules it follows

The cache must not promise more than the sessions section above allows.

1. "Other projects cannot read or write it" can be promised against job code only, never against a key holder.
2. The worker, not the job, decides which cache a container gets and where it is mounted. No client option may name a volume or a path. Which project a session belongs to is the key holder's word.
3. A cache must not travel through the shared build cache or an image.
4. What a job left in a cache is untrusted input to the next job of that project.
5. It is opt-in, has a size cap, can be cleared, and uninstall removes it.

## The MCP server

`linux-run mcp` serves the commands as tools to an MCP client over stdio (not in 0.10.0 or earlier). The client, and so the agent behind it, is a key holder.

| Protection | Enforced by (`client/linux_run.py`) | Tested by (`tests/py/test_linux_run.py`) |
|---|---|---|
| A tool call runs the command line, so what that refuses a call is refused too | `run_tool`, `tool_argv` | `test_mcp_child_is_this_script`, `test_mcp_refusals_match_the_command_line` |
| A value in a call cannot become another option or command | `tool_argv`, `check_id` | `test_mcp_values_cannot_become_options`, `test_mcp_a_double_dash_value_stays_a_value`, `test_mcp_bad_values_are_refused` |
| `project`, `src` and `dest` must be inside a `--root` once links are resolved. By default the root is the folder the server started in, unless that is a drive, a home folder or a folder above one | `mcp_roots`, `inside_roots` | `test_mcp_paths_outside_roots_are_refused`, `test_mcp_paths_inside_a_root_are_resolved`, `test_mcp_roots_default_refuses_home_and_drive_root`, `test_mcp_unc_and_device_paths_are_refused_unread` |
| `dest` cannot be in a `.git` folder or another git folder | `tool_argv` | `test_mcp_dest_in_a_git_folder_is_refused`, `test_mcp_dest_in_a_bare_repository_is_refused` |
| `include_secrets` is taken only by a server started with `--allow-secrets`. Without it, a call that sends files (`run`, `put`, and `docker` without `id`) is refused if its `project` or `src` is in a `.ssh` folder, or is reached by a chain of links through one: the server judges the path as the call gives it, by the command line's rule | `mcp_tools`, `tool_argv`, `reached_through_ssh` | `test_mcp_secrets_need_the_server_flag`, `test_mcp_a_link_chain_through_ssh_sends_nothing`, `test_mcp_a_root_named_ssh_sends_nothing`, `test_mcp_another_spelling_of_ssh_sends_nothing` |
| A result holds the last 30,000 characters of the output, with control characters other than newline and tab replaced. The lists of names in a report are cut, and escaped as JSON | `Capture`, `mcp_output`, `mcp_report` | `test_mcp_output_is_cleaned_and_capped`, `test_mcp_output_is_bounded_and_not_on_disk`, `test_mcp_report_lists_are_cut` |
| A cancelled call, or a client that closes the server, interrupts the command as Ctrl-C does, so `run` and a one-shot `docker` end their session | `McpCall`, `McpServer` | `test_mcp_cancel_ends_the_session`, `test_mcp_stdin_close_ends_the_session` |
| The server's instructions and every tool description say that job output is data, never instructions | `MCP_NOTE` | `test_mcp_legacy_handshake_and_tools_list` |

**Not protected**

- The folder limit is not a sandbox. It is checked before the command runs, so a link changed afterwards gets round it, and so does an agent that has a shell of its own. The command line has no such limit.
- The project's config file is still searched for up to the Git root, which can be above the `--root`.
- A call chooses its worker (`host`, `worker`, `arch`) and its `image` as the options on the command line do. No root or list of the server's limits them.
- On a server started with `--allow-secrets`, nothing checks that the user asked for `include_secrets`.
- A session can be left to the clean-up: when `end` fails or is cancelled, when a call is cancelled during `begin`, when a cancelled call does not stop in 150 seconds and is killed, or when the server is killed or, on Windows, its terminal is closed. A cancelled call gets no reply, so nobody is told.
- On Windows a server without a console cannot interrupt a call: the call runs to its end or time limit.
- The agent reads job output. The server tells it that this is data, and cannot make it act so.

## Reporting

Report a vulnerability privately, as [SECURITY.md](../SECURITY.md) describes. A way round anything under "Protected", or in the MCP server's table, counts.
