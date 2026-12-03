# Documentation: `install_base_apps.sh` and fleet provisioning

## Overview
This bash script is designed to automate the installation of a set of base applications on Linux systems. It supports systems using `apt` (Debian/Ubuntu), `apk` (Alpine), `dnf` (Fedora/RHEL), `pacman` (Arch Linux), and `zypper` (openSUSE). The script ensures necessary tools are available, handles installation errors gracefully, and provides a summary of actions taken.

## Where to run this

Three places, and they are not interchangeable.

| where you are | command | what it does |
|---|---|---|
| **Proxmox node** | `./update-fleet.sh` | pull, rebuild the payload, report who is behind. **Start here.** |
| **Proxmox node** | `./update-fleet.sh --apply` | converge the hosts that are behind |
| **Proxmox node** | `./fleet-apply.sh --check` | raw drift report across running containers |
| **Proxmox node** | `./sync-provision.sh` | rebuild the payload, nothing else |
| **inside a container** | `/opt/provision/install_base_apps.sh --check` | verify or repair that one host |
| **any Debian host, no node** | `bash install_base_apps.sh --yes` | standalone install |

**The rule: provisioning runs on the node; the installer runs on the server.** `fleet-apply.sh` copies the payload into the container and executes it there, so the installer always runs locally on its own host — the node only moves it and watches the output.

Three consequences worth knowing before you start:

- **Guests hold no git, no `gh`, and no token.** Only the node clones the private repo. A container cannot update itself.
- **`/opt/provision` in a container is a snapshot.** It can repair and verify itself, but it cannot fetch a newer version. Updates always come from the node.
- **A container's `--check` compares against the payload it was given**, so it reports `ok` even when the repository has moved on. Fleet freshness is a node-side question; only a node-driven push changes the answer.

## Prerequisites
- **Root Privileges**: Required for real installs (run with `sudo`). The script checks this at startup and exits if not root. `--dry-run` is exempt and can be run as a normal user, though some package-manager queries are more reliable as root.
- **Supported Package Manager**: The system must have one of the following installed: `apt-get`, `dnf`, `pacman`, `zypper`, or `apk`.

## Usage

The script is not marked executable in the repository, so invoke it with `bash` (or run `chmod +x install_base_apps.sh` once):

### Normal (interactive) run
```bash
cd /path/to/server_base_files
sudo bash install_base_apps.sh
```
This installs everything, prints the summary, then asks whether to back up and install the bundled `.bashrc`.

### Non-interactive run
When stdin is not a terminal, the `.bashrc` prompt is skipped automatically and the script exits normally without touching `~/.bashrc`:
```bash
sudo bash install_base_apps.sh </dev/null
```
To apply the bundled `.bashrc` without prompting:
```bash
sudo bash install_base_apps.sh --yes
```

### Detached run
To survive an SSH disconnect or terminal job-control signal, run it in the background:
```bash
sudo nohup bash install_base_apps.sh --yes > /tmp/install_base_apps.out 2>&1 &
wait $!
cat /tmp/install_base_apps.out
```
`wait` returns when the script finishes. With GNU `tail`, `tail --pid=$! -f /tmp/install_base_apps.out` also exits with the job. Do not use a bare `tail -f` and expect it to stop — it follows the file forever.

### Dry run
```bash
sudo bash install_base_apps.sh --dry-run
```
Makes no changes: no installs, no `.bashrc` backup, no log file writes.

### Converged-state check
```bash
sudo bash install_base_apps.sh --check
```
Reports drift for each managed item — payload stamp, base packages, `.bashrc`, `hermes-gate`, and whether the agent gate is closed — changes nothing, and exits `1` if the host is not converged. Unlike `--dry-run`, which narrates what it *would* do, `--check` answers "is this host in the desired state". It does not require root and does not touch the network, so it can be run across a fleet before any apply.

### With the dormant agent gate
```bash
sudo bash install_base_apps.sh --yes --with-hermes-gate --exempt-source 192.168.0.60
```
Installs or refreshes `hermes-gate` from `./tools/hermes-gate` in this payload, then configures a **dormant** SSH gate. The gate stays closed until opened deliberately with `hermes-gate open`. This is opt-in: a plain run installs nothing gate-related and creates no `hermes-ro` account. `--exempt-source` is passed through to the gate's per-source penalty exemption.

### Applied-version stamp
```bash
bash install_base_apps.sh --version
```
Prints `/etc/provision-version`, which every apply run writes at the end:

```
payload=<server_base_files sha>
hermes_gate=<sha256 of the installed binary>
applied=<ISO-8601 UTC>
host=<hostname>
```

## Workflow

1.  **Initialization**:
    - Initializes arrays to track installation results: `already_installed`, `newly_installed`, `failed_apps`, and `failed_reasons`.
    - Checks root privileges (skipped for `--dry-run`), acquires the concurrency lock, and probes network connectivity.
    - Detects the package manager (`apt`, `dnf`, `pacman`, `zypper`, or `apk`) and sets the `PKG_MANAGER` variable, then checks for an in-use `dpkg` lock on `apt` systems.

2.  **Helper Functions**:
    - `is_installed`: Checks if an application is already present on the system using `command -v` or manager-specific commands (`dpkg-query`, `dnf list`, `pacman -Qi`, `zypper search`, `apk info`). `dpkg-query` is used instead of piping `dpkg -l` so `pipefail` cannot turn a successful match into a failure.
    - `handle_installation`: Executes the installation command under a timeout, captures stderr to a temporary log, verifies the package is actually installed afterward, and updates the status arrays based on success or failure.
    - `install_app`: High-level function that checks if an app is installed and, if not, calls `handle_installation` with the appropriate command for the detected package manager.
    - `record_failure`, `failure_hint`: Record failures with the exit code and attach package-specific remediation hints.

3.  **Package List Update**:
    - Runs the appropriate update command: `apt-get update`, `dnf check-update`, `pacman -Sy --noconfirm`, `zypper refresh`, or `apk update`.
    - The result is checked. `dnf` exit code 100 ("updates available") is treated as success. If the update fails while the network check also failed, the script aborts; otherwise it warns and continues with cached metadata.

4.  **Standard Application Installation**:
    - Iterates through a predefined list of applications and installs them using `install_app`.
    - **Common Apps**: `nano`, `git`, `curl`, `wget`, `htop`, `tmux`, `zoxide`, `duf`, `tree`, `neomutt`, `bat`, `eza`.
    - **Differences**: `fd-find` is used for `apt` and `dnf`, while `fd` is used for `pacman`, `zypper`, and `apk`.

5.  **Manual Installations**:
    - **mcfly**: Downloads the pinned installer script from GitHub (`MCFLY_VERSION`) to a temporary file before running it, so a failed download cannot be mistaken for a successful install. The installer is checksum-verified when `MCFLY_INSTALL_SHA256` is set.
    - **nala**: (Only for `apt` systems) Attempts a direct install from the standard repositories first, capturing stderr. A lock or network failure stops there rather than triggering a third-party repository; only a genuine "not found" falls back to the Volian `scar` repository. Repo files created by a failed fallback are removed.
    - **gping**: Installs from the Azlux repository for `apt` systems (using the detected Debian/Ubuntu codename), or via the package manager for others (`apk`, `dnf`, `pacman`, `zypper`). If the codename cannot be detected, the script reports a failure instead of guessing a repository suite.

6.  **Summary**:
    - Prints a detailed summary of:
        - Already installed applications.
        - Newly installed applications.
        - Failed installations (including error messages, exit codes and hints).

7.  **Shell Configuration**:
    - Optionally installs the bundled `bashrc` as `~/.bashrc` (see below).

8.  **Command Cheatsheet**:
    - Writes `~/command_cheatsheet.txt` for the invoking user, replacing any existing copy. See "Command Cheatsheet" below.

## Installed Applications

| Application | Description | Installation Method |
| :--- | :--- | :--- |
| **nano** | Text editor | Package Manager |
| **git** | Version control system | Package Manager |
| **curl** | URL transfer tool | Package Manager |
| **wget** | Network downloader | Package Manager |
| **htop** | Interactive process viewer | Package Manager |
| **tmux** | Terminal multiplexer | Package Manager |
| **fd** / **fd-find** | Simple, fast alternative to `find` | Package Manager |
| **zoxide** | Smarter `cd` command | Package Manager |
| **duf** | Disk usage utility | Package Manager |
| **tree** | Directory structure viewer | Package Manager |
| **neomutt** | Command line mail reader | Package Manager |
| **bat** | `cat` clone with syntax highlighting | Package Manager |
| **eza** | Modern replacement for `ls` | Package Manager |
| **mcfly** | Shell history search replacement | Manual (Shell Script, pinned tag) |
| **nala** | Frontend for `apt` | Manual (Direct install, Volian fallback) |
| **gping** | Ping with a graph | Manual (Repo Add + Apt) / Package Manager |

## Features

### Command-Line Options
```bash
sudo bash install_base_apps.sh [OPTIONS]

  -n, --dry-run          Show what would be done without changing the system
  -y, --yes              Apply the bundled .bashrc without prompting
      --ignore-failures  Exit 0 even if some installations fail
      --check            Report drift per managed item, change nothing,
                         exit 1 if not converged
      --with-hermes-gate Install/refresh the dormant agent gate from
                         ./tools/hermes-gate in this payload
      --exempt-source IP sshd per-source penalty exemption
                         (default 192.168.0.60)
      --version          Print the applied provision stamp and exit
  -h, --help             Show help and exit
```
Unknown options or stray arguments exit with status 2 instead of being ignored.

### Dry Run Mode
Run the script with `--dry-run` to simulate the installation process without making any changes to the system. This is useful for verifying what will be installed.
```bash
sudo bash install_base_apps.sh --dry-run
```

### Logging
The script logs all actions to `/var/log/install_base_apps_YYYY-MM-DD.log`. This provides a persistent record of installations and failures for auditing and debugging. Failed installs also append up to 40 lines of captured stderr. If the log file cannot be written, a single warning is printed to stderr and the script continues.

### Exit Status
- `0` — every step succeeded.
- `1` — any installation or package-list update failed, or the `.bashrc` or cheatsheet step failed.
- `2` — invalid arguments, or a refusal: the host is a Proxmox node, PBS, or Unraid, so fleet
      provisioning declined to touch it. `--exempt-source` with no value also returns `2`.
- `130` — interrupted (`INT`/`TERM`).

`--ignore-failures` forces `0` when installations or the package-list update fail, but a `.bashrc` failure still returns `1`. A non-interactive run that skips `.bashrc` is a success and returns `0`.

### Concurrent Runs
A non-blocking `flock` lock (`/var/lock/install_base_apps.lock`) prevents two copies of the script from running at once. On `apt` systems an in-use `dpkg` lock is also detected and reported before any changes are made.

### Timed Commands and Terminal Handling
Installation commands run under `timeout --kill-after=30 900 ...` with stdin redirected from `/dev/null`. GNU `timeout` (without `--foreground`) moves itself and its child into a new process group that is *not* the terminal's foreground group. When `apt-get` finishes running `dpkg`, its pty cleanup calls `tcsetattr()` on stdin, which raises `SIGTTOU` for a background process group and stops it. A stopped process ignores the `TERM` that `timeout` sends, so the run appears to hang — while the package is actually installed — until the 30-second post-timeout `KILL` (or a manual `kill -9`). Redirecting stdin from `/dev/null` makes `tcgetattr()` fail, so `apt` skips that terminal handling and prompts cannot block. If a run ever does appear to hang, check with `ps -o pid,stat,wchan,cmd -p <pid>`: a `T` state means the process was stopped by job control, not by `dpkg`.

### Shell Configuration
After printing the installation summary, the script offers to install the bundled `bashrc` as `~/.bashrc`. If an existing `~/.bashrc` is present, it is first backed up to `~/.bashrc_YYYYMMDD-HH:MM` (for example, `~/.bashrc_20261031-09:19`); if a backup with that name already exists, the seconds are appended. The newest five backups are kept and older ones are pruned.

The prompt defaults to **No**. It is skipped automatically when the script is run non-interactively without a terminal, unless `--yes` is supplied. With `--dry-run`, the script only reports what it would do. When the script is run via `sudo`, the invoking user's home directory and file ownership are used rather than root's (with fallbacks for systems without `getent`).

The new file is written to a temporary file and renamed into place, so an interrupt cannot leave a truncated `.bashrc`. If `~/.bashrc` is a symlink (for example, a dotfiles repository), the link is preserved and its target is updated instead of replacing the link. After installation the file is sourced so its aliases and tool initializers apply to the current session; new shells pick it up automatically.

### Command Cheatsheet
At the very end of every run, the script writes `~/command_cheatsheet.txt` for the invoking user (`SUDO_USER` when run via `sudo`). The file is overwritten on each run, written atomically, and owned by that user with mode `644`. It is generated even when the `.bashrc` install is declined or skipped.

The file has two sections:

1. **Commands installed by this script** — all 16 packages with a one-sentence summary and one or two basic usage examples. Commands that are not present on the system are tagged `(not installed)`, and distro-specific binary names such as `batcat` / `fdfind` are noted.
2. **Shell aliases** — the effective aliases from the bundled `bashrc`, evaluated in a subshell so conditional aliases (`bat`, `fd`, `ls`) appear only when their tools are installed. If evaluation fails, the script falls back to listing the `alias` lines statically and says so.

The file contains ANSI color codes and is intended for the terminal:

```bash
cat ~/command_cheatsheet.txt
less -R ~/command_cheatsheet.txt
```

Set `NO_COLOR=1` when running the script to generate a plain-text version without escape codes. Usage examples are curated in the script rather than parsed from man pages, so the output is deterministic and works offline.

A failure to write the cheatsheet is reported on stderr and returns exit status `1`; `--ignore-failures` does not mask it.

## Fleet Provisioning

Two node-side scripts converge the Debian LXC fleet from a Proxmox node. Guests receive the payload over the existing hypervisor trust (`pct push` / `pct exec`), so they hold no git, no `gh`, no token, and no SSH key. The node is the credential.

### `update-fleet.sh` (run on the node)

The one command to remember. It pulls, rebuilds the payload, reports who is behind, and stops unless you tell it to change something.

```bash
./update-fleet.sh                 # pull + sync + check — changes nothing
./update-fleet.sh --apply         # converge only the hosts that are behind
./update-fleet.sh --apply --all   # every running container
./update-fleet.sh --canary 224    # a single container, check only
./update-fleet.sh --apply --canary 224
```

It ends with the fleet state in three buckets — `behind (drift)`, `failed/refused`, `skipped (stopped)` — and prints the exact command to converge. Exit `0` converged or nothing to do, `1` drift or failure, `2` usage or environment. `--with-hermes-gate`, `--exempt` and `--quiet` pass through to `fleet-apply.sh`.

A `REFUSED` host is treated as a failure, not as "nothing to do": the installer also exits `2` for a payload older than itself, which is what a stale tarball looks like.

### `sync-provision.sh` (run on the node)

Assembles a flat payload from pinned refs of `server_base_files` and `hermes-gate`, then writes `/root/provision-payload.tar.gz`. This is the only component in the fleet that talks to GitHub.

```bash
SBF_REF=v1.4.0 HG_REF=5b26428 ./sync-provision.sh
```

The payload is flat and *is* the directory the installer runs from, because the installer resolves `bashrc` and `tools/` relative to its own location. A separate payload path is deliberately not supported — it could disagree with that resolution.

### `fleet-apply.sh` (run on the node)

```bash
./fleet-apply.sh --check                 # report drift, change nothing
./fleet-apply.sh --apply                 # converge every running container
./fleet-apply.sh --apply --canary 224    # one container first
./fleet-apply.sh --apply --only 224,130
./fleet-apply.sh --apply --with-hermes-gate --exempt 192.168.0.60
./fleet-apply.sh --apply --quiet          # one line per host, no streaming
```

By default each container's output streams to the terminal as it runs, prefixed with `|`, and the same text is captured into the report when a host fails. `--quiet` suppresses the stream and prints one line per host. Set `REPORT_DIR` when `/root` is not writable.

`--apply` passes `--yes` to the installer. Without it the installer sees no tty and silently skips `.bashrc`, producing a run that looks successful and changes nothing. A per-host report is written to `/root/provision-report-<timestamp>.txt`; stopped containers are reported as `SKIPPED`.

### Refusals

`guard_excluded()` refuses to run on a Proxmox node (`/etc/pve` or `pveversion`), Proxmox Backup Server (`proxmox-backup-server`), or Unraid (`/boot/config/plugins`), exiting `2` so a fleet loop can tell "skipped" from "failed". Appliance targets that cannot be detected this way — a router, a host on another VLAN — must be kept out of `--only` / `--canary` lists by hand.

### Order of operations

Run `--check` first to establish the baseline drift report, then `--apply --canary` on one host, then batches with a `--check` after each. See `planning/fleet_provisioning_plan.md` for the full rollout.

## Error Handling
- **Network Check**: Probes HTTPS via `curl`, then `wget`, then `ping`, and finally Bash's `/dev/tcp`. The check is advisory: execution continues with a warning, and only aborts if the package-list update also fails.
- **Timeouts**: Downloads use a 60-second timeout and installation commands a 900-second timeout. When GNU `timeout` supports it, `--kill-after=30` force-kills a child that ignores `TERM` or is suspended, so a stalled or stopped process cannot hang the run indefinitely.
- **Verification**: A zero exit code is not treated as success. Each install is confirmed with `is_installed`, which catches installers that exit cleanly without doing anything.
- **Diagnostics**: Failure reasons include the first stderr line and exit code, plus a package-specific hint (for example, EPEL for `eza`/`neomutt`, or `fdfind` vs `fd`). The full captured stderr is appended to the log.
- **Cleanup**: Temporary files and the temporary alias-evaluation home directory are removed on exit or interruption (`INT`/`TERM`), and the interruption is recorded in the log. Third-party repository files created by a failed `nala` or `gping` setup are rolled back, and files that already existed are left untouched.
- **Robustness**: Strict mode (`set -u`, `set -o pipefail`) is enabled, and the script does not stop on individual package failures; it continues and summarizes them.
