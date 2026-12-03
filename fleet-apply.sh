#!/bin/bash
# fleet-apply.sh — run the provisioning payload across containers on this node.
#
# Runs ON a Proxmox node. Uses pct push/exec, so guests need no SSH, no git,
# no credential, and no network access to GitHub.
#
#   ./fleet-apply.sh --check                 # report drift, change nothing
#   ./fleet-apply.sh --apply                 # converge every running container
#   ./fleet-apply.sh --apply --canary 224    # one container first
#   ./fleet-apply.sh --apply --only 224,130
#   ./fleet-apply.sh --apply --with-hermes-gate --exempt 192.168.0.60
#   ./fleet-apply.sh --apply --quiet         # one line per host, no streaming
#
# Exit: 0 all OK, 1 at least one drifted or failed, 2 usage/environment error.

set -uo pipefail

PAYLOAD_DIR="${PAYLOAD_DIR:-/root/provision-payload}"
ARCHIVE="${ARCHIVE:-$PAYLOAD_DIR.tar.gz}"
REMOTE_DIR=/opt/provision
MODE=""
CANARY=""
ONLY=""
WITH_GATE=false
QUIET=false
EXEMPT="${EXEMPT:-192.168.0.60}"
REPORT_DIR="${REPORT_DIR:-/root}"
REPORT=""

say() { printf '\n== %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 2; }

usage() {
    sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}

while [ $# -gt 0 ]; do
    case "$1" in
        --check)             MODE=check ;;
        --apply)             MODE=apply ;;
        --canary)            CANARY="${2:-}"; shift ;;
        --only)              ONLY="${2:-}";   shift ;;
        --with-hermes-gate)  WITH_GATE=true ;;
        --quiet|-q)          QUIET=true ;;
        --exempt)            EXEMPT="${2:-}"; shift ;;
        -h|--help)           usage ;;
        *)                   die "unknown option: $1" ;;
    esac
    shift
done

[ -n "$MODE" ] || usage
command -v pct >/dev/null 2>&1 || die "pct not found — run this on a Proxmox node"
[ -f "$ARCHIVE" ] || die "payload archive missing: $ARCHIVE (run sync-provision.sh)"

# Target list
targets=()
if [ -n "$CANARY" ]; then
    targets=("$CANARY")
elif [ -n "$ONLY" ]; then
    IFS=',' read -r -a targets <<< "$ONLY"
else
    while read -r vmid status _; do
        case "$vmid" in ''|VMID) continue ;; esac
        [ "$status" = running ] && targets+=("$vmid")
    done < <(pct list)
fi
[ "${#targets[@]}" -gt 0 ] || die "no targets selected"

REPORT="$REPORT_DIR/provision-report-$(date +%Y%m%d-%H%M%S).txt"
if ! : > "$REPORT" 2>/dev/null; then
    die "cannot write report to $REPORT_DIR — set REPORT_DIR to a writable directory"
fi

say "fleet-apply: mode=$MODE targets=${targets[*]}"
[ "$MODE" = apply ] && [ "$WITH_GATE" = true ] && printf '   hermes-gate: on (exempt %s)\n' "$EXEMPT"

failure_hint() {
    local rc=$1 vmid=$2
    case "$rc" in
        2) printf 'guard refusal or invalid arguments — check the payload matches this installer version' ;;
        127) printf 'installer missing in the container; push/extract failed — pct exec %s -- ls /opt/provision' "$vmid" ;;
        126) printf 'installer not executable — pct exec %s -- ls -l /opt/provision' "$vmid" ;;
        *)  printf 'details: pct exec %s -- tail -50 /var/log/install_base_apps_%s.log' "$vmid" "$(date +%F)" ;;
    esac
}

rc_total=0
for vmid in "${targets[@]}"; do
    status=$(pct status "$vmid" 2>/dev/null | awk '{print $2}')
    name=$(pct config "$vmid" 2>/dev/null | sed -n 's/^hostname: //p')
    name=${name:-$vmid}

    if [ "$status" != running ]; then
        printf '   %-6s %-18s SKIPPED (not running)\n' "$vmid" "$name"
        printf '%s\t%s\tSKIPPED\t-\n' "$vmid" "$name" >> "$REPORT"
        continue
    fi

    pct push "$vmid" "$ARCHIVE" /tmp/provision.tar.gz >/dev/null 2>&1 \
        || { printf '   %-6s %-18s PUSH FAILED\n' "$vmid" "$name"
             printf '%s\t%s\tPUSH_FAILED\t-\n' "$vmid" "$name" >> "$REPORT"
             rc_total=1; continue; }

    pct exec "$vmid" -- bash -c "rm -rf $REMOTE_DIR && mkdir -p $REMOTE_DIR && tar xzf /tmp/provision.tar.gz -C $REMOTE_DIR && rm -f /tmp/provision.tar.gz" >/dev/null 2>&1

    # --yes is required on apply: without a tty the installer skips .bashrc.
    if [ "$MODE" = check ]; then
        args=(--check)
    elif [ "$WITH_GATE" = true ]; then
        args=(--yes --with-hermes-gate --exempt-source "$EXEMPT")
    else
        args=(--yes)
    fi

    [ "$QUIET" = true ] || printf '   %-6s %-18s running (%s)\n' "$vmid" "$name" "$MODE"

    if [ "$QUIET" = true ]; then
        out=$(pct exec "$vmid" -- "$REMOTE_DIR/install_base_apps.sh" "${args[@]}" 2>&1); rc=$?
    else
        # Stream to the operator AND capture for the report: stdout is captured,
        # the prefixed copy goes to stderr, which is the terminal.
        out=$(pct exec "$vmid" -- "$REMOTE_DIR/install_base_apps.sh" "${args[@]}" 2>&1 \
              | sed 's/^/      | /' | tee /dev/stderr); rc=$?
    fi

    case "$rc" in
        0) state=OK ;;
        1) state=DRIFT ;;
        2) state=REFUSED ;;
        *) state=ERROR ;;
    esac

    printf '   %-6s %-18s %s\n' "$vmid" "$name" "$state"
    printf '%s\t%s\t%s\t%s\n' "$vmid" "$name" "$state" "$rc" >> "$REPORT"
    if [ "$rc" -ne 0 ]; then
        rc_total=1
        printf '%s\n' "$out" | sed 's/^/        /' >> "$REPORT"
        printf '      -> %s\n' "$(failure_hint "$rc" "$vmid")"
    fi
done

say "report: $REPORT"
column -t -s $'\t' "$REPORT" 2>/dev/null || cat "$REPORT"
exit "$rc_total"
