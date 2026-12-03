# Fleet Provisioning Plan

Status: **draft — awaiting decisions (see §10)**
Target: `install_base_apps.sh` + a node-side driver, covering the Debian LXC fleet.

---

## 1. Goal

Bring every Debian guest to the same known state — base files, base packages, and a dormant
`hermes-gate` — from a single command run **on a Proxmox node**, with no credentials stored on any
guest and no per-host login.

Non-goals for v1:

- Unraid (`/boot/config`, not apt) — separate mechanism.
- Proxmox nodes themselves and PBS — higher stakes, different risk profile.
- Network appliances, off-VLAN hosts.
- VMs (`qm guest exec` needs the guest agent; a later phase).

---

## 2. Current state (measured)

| item | fact |
|---|---|
| `server_base_files` | public repo, HEAD `d36132c`; `bashrc`, `install_base_apps.sh`, `script_documentation.md`, `planning/` |
| installer | 1078 lines; `-n/--dry-run`, `-y/--yes`, `--ignore-failures`, `-h`; logging, lock file, rollback of created files, per-step failure tracking, `prune_bashrc_backups` |
| bashrc | backs up to `<rc>_YYYYMMDD-HH:MM` then replaces; prompts unless `--yes` |
| estate | 37 proxied services across 24 hosts; ~15 single-purpose Debian LXC/VM; 3 PVE nodes; 1 Unraid; 2 PBS |
| hermes-gate | private repo, v1.0.2, `sha256 ce067792…`; installs dormant gate + `hermes-ro` account |
| credentials today | guests: none. Node: none. Hermes: one PAT. SearXNG: one OAuth token |

---

## 3. Architecture

```
GitHub (private)
   │  one credential, held only where sync runs
   ▼
node:/root/provision-payload/          ← assembled once, versioned by sha
   ├── VERSION
   ├── install_base_apps.sh             ← from server_base_files
   ├── bashrc                           ← from server_base_files
   └── tools/hermes-gate                ← from hermes-gate
   │
   │  pct push + pct exec  (existing hypervisor trust)
   ▼
LXC 1..N                               ← zero credentials, zero git, zero gh
```

Guest-side credentials: **none**. Git and GitHub never appear on a guest.

---

## 4. Changes to `install_base_apps.sh`

Additive only — no existing behaviour changes unless a new flag is passed.

### 4.1 New flags

| flag | behaviour |
|---|---|
| `--check` | report drift for every managed item, change nothing, exit 1 if not converged |
| `--with-hermes-gate` | install/refresh the dormant agent gate from `$PAYLOAD/tools/hermes-gate` |
| `--exempt-source <ip/cidr>` | passed through to `hermes-gate install` (default `192.168.0.60`) |
| `--version` | print the applied provision stamp and exit |

### 4.2 New functions

| function | purpose |
|---|---|
| `guard_excluded()` | refuse to run on PBS / PVE node / Unraid; runs first, exits 2 |
| `resolve_payload()` | set `PAYLOAD` from `--payload-dir`, else script dir; validate expected files |
| `install_hermes_gate()` | install only if absent or sha differs; verify `hermes-gate version` |
| `write_provision_stamp()` | write `/etc/provision-version` |
| `check_drift()` | implement `--check`; one line per item, exit code reflects state |

### 4.3 Exclusions (deterministic detectors)

| detect | means | action |
|---|---|---|
| `command -v pveversion` or `-d /etc/pve` | Proxmox node | refuse, exit 2 |
| `dpkg -l proxmox-backup-server` | PBS | refuse, exit 2 |
| `-d /boot/config/plugins` | Unraid | refuse, exit 2 |

Refusal is loud and exits `2`, so a fleet loop can distinguish "skipped" from "failed".

### 4.4 Stamp

`/etc/provision-version`:

```
payload=<sha of server_base_files>
hermes_gate=<sha256 of tools/hermes-gate>
applied=<ISO-8601 UTC>
host=<hostname>
```

---

## 5. New files

| path | repo | purpose |
|---|---|---|
| `planning/fleet_provisioning_plan.md` | server_base_files | this document |
| `fleet-apply.sh` | server_base_files | node-side driver |
| `update-fleet.sh` | server_base_files | pull + sync + check + optional apply; the day-to-day entry point |
| `sync-provision.sh` | server_base_files | assemble payload on the node from pinned shas |
| `tools/hermes-gate` | *(payload only)* | copied in at sync time; not vendored |

`tools/hermes-gate` is deliberately **not** committed to `server_base_files` — two repos, one source
of truth each. The sync step composes them.

---

## 6. Node driver — `fleet-apply.sh`

```
fleet-apply.sh --check              # all containers, report only
fleet-apply.sh --apply              # all containers
fleet-apply.sh --apply --canary 224  # one container first
fleet-apply.sh --apply --only 224,130,60
```

Behaviour: `pct push` the payload tarball, `pct exec` the installer, capture exit codes, write
`/root/provision-report-<date>.txt` with one line per container.

`--apply` passes **`--yes`**. Without it the installer sees no tty and silently skips the bashrc,
which would look like a successful run that did nothing.

Skips stopped containers (reports them as `SKIPPED stopped`).

---

## 7. Rollout order

1. **Canary** — one container (`debian`, 224), full pass, inspect `/etc/provision-version`.
2. **`--check` across all** — establishes the baseline drift report before anything changes.
3. **Apply in small batches** — 3–5 at a time, re-run `--check` after each batch.
4. **Proxmox nodes** — separate change, after the LXC fleet is clean.
5. **Unraid, PBS** — out of scope; never.

---

## 8. Verification / acceptance

Per host, after apply:

- [ ] `/etc/provision-version` present and matches the payload sha
- [ ] `bashrc` matches the payload, backup of any prior version exists
- [ ] `install_base_apps.sh --check` exits `0`
- [ ] if `--with-hermes-gate`: `hermes-gate version` matches, and `hermes-gate status` shows both tiers `closed`
- [ ] `hermes-ro` exists and `sudo -l -U hermes-ro` says not allowed
- [ ] no `~/.gitconfig`, no `gh`, no token on the guest

Fleet, after the loop:

- [ ] every container reports `OK` or an expected `SKIPPED`
- [ ] report file has one line per container, no silent gaps
- [ ] re-running `--check` immediately after `--apply` is clean (idempotency proof)

---

## 9. Risks

| risk | mitigation |
|---|---|
| bashrc overwrite destroys local edits | backup already exists; `--check` reports mismatch before `--apply` |
| re-running wipes an open gate window | `hermes-gate install` leaves existing gate files alone; verified |
| a community-script update undoes the stamp | stamp lives in `/etc`, not touched by app installers |
| one bad host aborts the loop | per-host exit codes; loop continues and reports |
| node payload goes stale | `sync-provision.sh` writes the sha into `VERSION`; `--check` compares |

---

## 10. Decisions required before implementing

1. **How does the node obtain the private `hermes-gate` repo?**
   (a) read-only deploy key on the node, (b) one read-only PAT on the node,
   (c) I push the payload from Hermes during a window, (d) internal mirror later.

2. **Is `hermes-gate` on by default or opt-in per host?**
   Installing means *every* Debian guest gets a dormant agent SSH entry and a `hermes-ro` account.
   Default-off with `--with-hermes-gate` is safer; default-on is fewer mistakes to remember.

3. **Which source addresses to exempt** from per-source penalties.
   `192.168.0.60` only, or add other subnets where Hermes may run later?

4. **bashrc on existing hosts: replace or compare?**
   Replace (current behaviour, with backup), or write `.new` on mismatch and report only?

5. **First run scope** — canary `224` then all, or exclude a specific set up front?

6. **Commit style** — direct to `main`, or branch + review before merge?

7. **Confirm exclusions** — PBS (`69`, `77`), Proxmox nodes (`70`, `72`, `73`), router (`1`),
   Unraid (`11`), off-VLAN `192.168.6.10`. Confirm none of these should ever be touched.

---

## 11. Implementation status

Design note taken during build: `--payload-dir` was dropped. `install_bashrc` already resolves the
bundled `bashrc` from the script's own directory, so a separate payload path would let the two
disagree. **The payload is flat and is the directory the script sits in.**

- [x] `install_base_apps.sh` — additive flags only, no existing behaviour changed
      *acceptance: `--help` lists them; `--check` exits 1 on drift; guard exits 2 on a simulated
      `/etc/pve`; `--version` exits 1 with no stamp; `--exempt-source` with no value exits 2*
- [x] `base_apps()` extracted so the package list has one source of truth
      *acceptance: the install loop and `--check` both read from it*
- [x] `guard_excluded()` — refuses PVE node, PBS, Unraid, exit 2
      *acceptance: verified by creating `/etc/pve` as a fixture, then removing it*
- [x] `check_drift()` — payload, packages, bashrc, hermes-gate, gate state
      *acceptance: on a host that is behind it reported all five and exited 1*
- [x] `sync-provision.sh` — assembles a flat payload from two pinned refs
      *acceptance: produced `payload=d36132c hermes_gate=5b26428`, 19 KB archive*
- [x] `fleet-apply.sh` — `--check` / `--apply` / `--canary` / `--only`, per-host report
      *acceptance: syntax OK, refuses to run without `pct`, usage verified. Full run needs a node.*
- [ ] **Commit and push** — blocked on decision 6. `sync-provision.sh` pins to a git ref, so
      uncommitted work cannot reach a guest (verified: the assembled payload contained the old
      upstream script).
- [ ] First `--check` across the fleet to establish the baseline drift report
- [ ] Canary apply on 224, then batches

### Open decisions still affecting defaults

- Decision 2 (gate on by default?) — currently **opt-in** via `--with-hermes-gate`.
- Decision 4 (bashrc replace vs compare) — currently **replace with backup**, as the script already
  does; `--check` reports the mismatch first.
- Decision 7 (exclusions) — implemented as PVE/PBS/Unraid detection. The router (`192.168.0.1`) and
  the off-VLAN `192.168.6.10` are not detectable this way; keep them out of the target list.
