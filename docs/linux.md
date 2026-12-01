# Heisenberg on Linux

Heisenberg runs on any Linux distribution with systemd: Ubuntu 22.04 or
later, Debian 12 or later, Fedora, Arch and their relatives. Everything that
makes a release safe (the manifest, blue/green deploys, the gates, rollbacks,
the tunnel, the dashboard, the MCP server) is the same code on both platforms.
What differs is the host layer: how hb keeps its helpers running, where it
writes logs, and how it latches the firewall. This page covers installing on
Linux and those differences.

## Install the tools

hb needs Docker with the compose plugin, Node 22.18 or later, `cloudflared`,
and optionally `gh`. On Linux, Node is required: hb reads `heisenberg.json`
with it.

### Docker

[Docker Engine](https://docs.docker.com/engine/install/) is the usual choice
on a server. Install it from Docker's own repository (the distribution's
`docker.io` package often lacks the compose plugin), then check both:

```bash
docker version
docker compose version
```

hb runs as your own account, not as root, so that account needs the Docker
socket. Add it to the `docker` group and log in again:

```bash
sudo usermod -aG docker "$USER"
```

Membership of `docker` is equivalent to root on this machine; give it only to
the account that runs hb.

[Docker Desktop for Linux](https://docs.docker.com/desktop/setup/install/linux/)
works too. It runs its engine in a VM that starts with your desktop session,
so it suits a workstation better than a headless server. hb talks to whichever
engine the current `docker context` points at.

### Node, cloudflared and gh

- **Node 22.18 or later**: from [NodeSource](https://github.com/nodesource/distributions),
  [nvm](https://github.com/nvm-sh/nvm), or the distribution when it is recent
  enough (`node --version`).
- **cloudflared**: from Cloudflare's package repository,
  [pkg.cloudflare.com](https://pkg.cloudflare.com/) (apt and rpm), or the
  binary from its GitHub releases. Arch has it in `extra`.
- **gh** (CI gate, incident issues, runners): from
  [cli.github.com](https://github.com/cli/cli/blob/trunk/docs/install_linux.md).
- **nftables**, only for `hb firewall`: `sudo apt install nftables` (it is
  already there on Fedora and most current releases).

Then install hb itself exactly as in the [README](../README.md#install).

### Keep the agents running without a login

hb's helpers (the tunnel, the auto-deploy watcher, the governor, the
dashboard) are **systemd user units**: they run as you, with no root. By
default systemd starts a user's units when that user logs in and stops them
when the last session ends. A server needs them at boot and after you log
out, which is what *lingering* does:

```bash
sudo loginctl enable-linger "$USER"
```

`hb agents install` checks it and says so when it is off; `sudo hb harden
--apply` turns it on too. hb never runs sudo itself.

Run `hb agents ...` from the account's own login (ssh or a console). Through
`su` or `sudo` there is no user session bus, and hb says it cannot reach your
systemd user manager.

## What is different on Linux

| | macOS | Linux |
|---|---|---|
| Agents | launchd user agents in `~/Library/LaunchAgents` | systemd user units in `~/.config/systemd/user` |
| Agent logs | `~/Library/Logs/heisenberg/<app>/` | `~/.local/state/heisenberg/<app>/` |
| Watcher | `StartInterval` on the agent | a `.timer` that starts a oneshot `.service` |
| Firewall (`hb firewall`) | pf anchor, loaded at boot by a LaunchDaemon | nftables table, loaded at boot by a system unit |
| `hb harden` | power, application firewall, updates | time sync, Docker at boot, lingering, sleep targets |
| `hb dash login` | opens the browser | opens it on a desktop; prints the link on a server |

Directories follow `XDG_CONFIG_HOME` and `XDG_STATE_HOME` when they are set.

### Agents

`hb agents install | uninstall | status` work as on macOS. Each agent is a
unit named after the agent prefix (`io.heisenberg.<app>` unless the manifest
sets another):

| Agent | Units | Runs |
|---|---|---|
| tunnel | `io.heisenberg.<app>.tunnel.service` | `cloudflared tunnel run`, restarted on any exit (10 s apart) |
| watch | `io.heisenberg.<app>.watch.timer` and `.watch.service` | `hb --no-color --config <manifest> watch`, every `autoDeploy.intervalSeconds` |
| governor | `io.heisenberg.<app>.governor.service` | the resource governor, restarted on any exit |
| dash | `io.heisenberg.<app>.dash.service` | the dashboard (opt-in), restarted on any exit |

Install reloads systemd and runs `systemctl --user enable --now` on each unit
(the timer, for the watcher), so they start now and at every boot. The units
carry the PATH the agents need: the directories of docker, git, gh, node and
cloudflared as found when you installed them, then the system's. Install the
agents again after moving any of those tools.

systemd's own tools work on them as usual:

```bash
systemctl --user status 'io.heisenberg.*'
systemctl --user list-timers
journalctl --user -u io.heisenberg.shop.tunnel    # starts, stops and exits
```

Between polls the watcher's service is inactive; that is normal, as is
`hb agents status` showing it as loaded with no pid. Uninstalling the
watcher disables its timer; a poll already running (possibly in the middle of
a deploy) finishes.

`hb pause` disables the tunnel unit, so the tunnel stays down across a
reboot until `hb resume`.

### Logs

Each agent appends its output to a file in `~/.local/state/heisenberg/<app>/`:
`tunnel.log`, `watch.log`, `governor.log` and `dash.log`, the same names as on
macOS. The dashboard reads `watch.log` from there. The journal records only
the units starting and stopping.

### Firewall

Every port Heisenberg publishes is bound to 127.0.0.1, so nothing is
reachable from the network to begin with. `sudo hb firewall apply` latches
that, in case a future edit loses a `127.0.0.1:` prefix:

- It writes the nftables table `inet io_heisenberg_<app>` (the agent prefix,
  dots and dashes as `_`) to `/etc/heisenberg/<prefix>.nft`, checks it with
  `nft -c`, and loads it.
- The table's chain hooks *prerouting*, ahead of Docker's port forwarding.
  That matters: Docker forwards a published port with DNAT, so its traffic
  never passes the input chain where ufw and firewalld filter, and would
  reach the container whatever they say. Here, inbound TCP and UDP to the
  gateway, admin, tunnel-metrics and observability ports is dropped on every
  interface but loopback and Docker's own bridges.
- A oneshot system unit, `/etc/systemd/system/<prefix>.firewall.service`,
  loads the table again at boot, before the network comes up.

`hb firewall status` shows the table, the rules file and the boot unit
(listing the live table needs root). `sudo hb firewall revert` disables and
removes the unit, deletes the table and the rules file. No other table or
rule in the ruleset is touched, so it coexists with ufw, firewalld or your own
nftables configuration.

sudo resets PATH and the working directory, so give hb's full path and the
manifest, as the error message shows:

```bash
sudo "$(command -v hb)" --config "$PWD/heisenberg.json" firewall apply
```

### hb harden

`hb harden` shows each setting, its current value and the command that would
change it; `sudo hb harden --apply` runs those commands. Nothing outside this
list is changed:

| Setting | Command |
|---|---|
| Time sync on | `timedatectl set-ntp true` |
| Docker starts at boot (when `docker.service` exists) | `systemctl enable docker.service` |
| Lingering for the account that ran sudo | `loginctl enable-linger <user>` |
| With `--no-sleep`: never sleep | `systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target` |

As on macOS, sleep is left alone unless you pass `--no-sleep`; Heisenberg does
not assume the machine is always on. Starting again after a power cut is a
firmware (BIOS/UEFI) setting on most PCs; set it there.

With Docker Desktop for Linux there is no `docker.service`; Docker starts
with your desktop session (its own setting), and hb shows the row as n/a.

### The dashboard on a server

`hb dash login` opens the dashboard in your browser on a desktop. On a server
with no display it prints the one-time sign-in link instead, which works from
your own machine through an SSH tunnel:

```bash
ssh -L 8092:127.0.0.1:8092 you@server      # leave it open
# then open the printed http://hb.localhost:8092/... link locally
```

`hb.localhost` always means the machine the browser runs on, so the link
reaches the forwarded port.

### hb mcp

`hb mcp config` prints an `env.PATH` for clients that read an `mcpServers`
object: the system directories plus node's own (useful when node comes from
nvm, which desktop launchers do not see).

## Doctor, CI runners and monitoring

### hb doctor

`hb doctor` checks the platform it runs on. On Linux, besides what it checks
everywhere (the configuration, git, curl, openssl, docker, cloudflared, node and
gh, free disk, the secrets file, the gateway and admin ports, the tunnel):

| Check | Fails or warns when | Fix it prints |
|---|---|---|
| Distribution and kernel, from `/etc/os-release` and `uname -r` | warns on one older than Ubuntu 22.04 or Debian 12, or one not tested (anything but Ubuntu, Debian, Fedora, Arch) | |
| systemd | fails without `systemctl`, or when `systemctl --user` does not answer (no user session: `su`, `sudo -u`, cron) | log in as the user, or `loginctl enable-linger <user>` |
| Lingering (`loginctl show-user`) | warns when off: the units stop at logout and wait for a login after a reboot | `loginctl enable-linger <user>` |
| Docker | fails when the daemon is not running, and separately when the user cannot reach it without sudo (hb never uses sudo for docker) | `sudo systemctl enable --now docker`; `sudo usermod -aG docker <user>`, then log in again |
| `docker compose` | fails without Compose v2 | install `docker-compose-plugin` |
| Memory | fails below two app copies plus nginx, Redis and headroom (the macOS rule). Docker Engine: the host's `MemTotal` from `/proc/meminfo`. Docker Desktop for Linux: its VM's, from `docker info` | lower `resources.memory`, or raise Docker Desktop's memory |
| CPUs | warns below `resources.cpus` | |
| Ports | the owner comes from `ss` when `lsof` is missing; `docker-proxy`, or a listener `ss` cannot name, counts as this app's gateway when its nginx container is running | |
| Time sync (`timedatectl`) | warns when `NTPSynchronized` is no: TLS, GitHub's API and logs go wrong as the clock drifts | `sudo timedatectl set-ntp true` |
| Sleep | warns on a machine with a battery under `/sys/class/power_supply`, unless the sleep targets are masked | `sudo hb harden --apply --no-sleep` |

The macOS checks (Apple Silicon, the Docker Desktop VM, `pmset`, FileVault) run
only on macOS, and the Linux ones only on Linux.

### CI runners

The Linux runners (`hb runners`) work on a Linux host as on a Mac:

- **Architecture.** The runner image is built for the Docker daemon's own
  architecture: arm64 checks GitHub's tarball against `runners.sha256Linux`,
  x64 against `runners.sha256LinuxX64`. The default labels name the machine's
  architecture: `self-hosted, linux, x64, hb-<app>` on an x86_64 server.
- **The Docker socket** mounted into each runner is `/var/run/docker.sock`, the
  daemon's own path on Docker Engine and Docker Desktop alike.
- **The disk guard.** A runner container refuses jobs unless the state
  directory is really the host's, bind-mounted: it reads `/proc/self/mountinfo`
  (or `mountpoint`), and `hb runners up` sets `HB_GUARD_REQUIRE_MOUNT=1` so a
  container started any other way refuses rather than measuring its own disk.
- **The native macOS runner** is macOS only. On Linux `hb config --check`
  refuses `runners.macos.enabled`, and `hb runners macos ...` says why.

### Monitoring

`hb obs` renders the same stack on Linux, with two differences:

- **node-exporter reports the host.** On Linux it also mounts the host's
  `/proc` and `/sys` read-only and serves CPU, memory, load, pressure stall and
  OOM-kill metrics (`node_cpu_seconds_total`, `node_memory_*`, `node_load1`,
  `node_pressure_*`, `node_vmstat_oom_kill`) beside state-probe's. It is
  otherwise hardened as on macOS: non-root, read-only, no capabilities, no
  host pid or network namespace. On macOS it serves state-probe's file alone,
  because there `/proc` would describe Docker Desktop's VM, not the Mac. Disks
  come from state-probe's `df` on both (labelled `disk="host"` and
  `disk="docker"`), so no filesystem collector runs.
- **No rsync.** A re-render updates the rendered tree in place, as before:
  directories are kept (the containers bind-mount them), only changed files are
  rewritten, and files no longer rendered are removed.

### The resource governor

The governor reads memory the way each platform reports it. On Linux the
"free" level is `MemAvailable / MemTotal` from `/proc/meminfo`, and, where the
kernel has pressure stall information (`/proc/pressure/memory`), tasks stalled
on memory for 10% or more of the last 10 seconds count as memory pressure as
well, however much memory looks available. It needs no npm packages. Its
socket is `DOCKER_SOCKET` when set (the unit passes it), else a `unix://`
`DOCKER_HOST`, else `/var/run/docker.sock`, `$XDG_RUNTIME_DIR/docker.sock`
(rootless) or `~/.docker/desktop/docker.sock` (Docker Desktop for Linux),
whichever exists.

### Containers reaching the host on Docker Engine

The observability stack (Prometheus, the nginx exporter, blackbox) and the
runners' production-health guard reach the gateway's admin port and
cloudflared's metrics as `host.docker.internal`, defined everywhere with
`host-gateway`. Docker Desktop, on macOS and on Linux, forwards that name to
the host's loopback. Docker Engine does not: it maps `host-gateway` to the
default bridge's address (`172.17.0.1` unless your daemon says otherwise), and
a port published only on `127.0.0.1` refuses connections there. (Measured on
Docker Engine 27.)

So on Docker Engine hb also binds those two, and only those two, to that
bridge address:

- the gateway's **admin** port is published on `127.0.0.1` and on the bridge
  address (the public gateway port stays on `127.0.0.1` only); nginx sees such
  requests coming from the stack's own network, which its admin rules allow;
- **cloudflared's metrics** listen on the bridge address (`hb tunnel setup`
  writes it into the tunnel config, and hb reads it back from there).

hb finds the address with `docker network inspect bridge` when it renders the
stack and the tunnel config; on Docker Desktop it changes nothing. The bridge
address belongs to this machine and is not routed from your network, and
`hb firewall` drops anything to those ports that does not come from the
loopback or a Docker bridge. `hb verify` reports the extra binding as expected.

If you change Docker's bridge address later (`bip` in daemon.json), run
`hb deploy` and `hb tunnel setup` again so both follow it.
