#!/bin/bash
# update-fleet.sh — the day-to-day command. Pull, rebuild the payload, report
# who is behind, and converge only if you say so.
#
# Run ON a Proxmox node. This is the only command you need to remember.
#
#   ./update-fleet.sh                  # pull + sync + check. Changes nothing.
#   ./update-fleet.sh --apply          # then converge the hosts that are behind
#   ./update-fleet.sh --apply --all    # converge every running container
#   ./update-fleet.sh --canary 224     # one container only
#   ./update-fleet.sh --apply --canary 224
#
# Passed through to fleet-apply.sh: --with-hermes-gate, --exempt, --quiet.
# Exit: 0 converged or nothing to do; 1 drift or failure; 2 usage/environment.

set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPORT_DIR="${REPORT_DIR:-/root}"
APPLY=false
ALL=false
SELECTOR=false
PASSTHRU=()

say() { printf '\n== %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 2; }

usage() { sed -n '3,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

while [ $# -gt 0 ]; do
    case "$1" in
        --apply)                    APPLY=true ;;
        --all)                      ALL=true ;;
        --canary|--only)            SELECTOR=true; PASSTHRU+=("$1" "${2:-}"); shift ;;
        --exempt)                   PASSTHRU+=("$1" "${2:-}"); shift ;;
        --with-hermes-gate|--quiet) PASSTHRU+=("$1") ;;
        -h|--help)                  usage ;;
        *)                          die "unknown option: $1" ;;
    esac
    shift
done

[ -d "$DIR/.git" ]              || die "$DIR is not a git checkout — run this from the server_base_files clone on the node"
[ -x "$DIR/sync-provision.sh" ] || die "sync-provision.sh missing or not executable in $DIR"
[ -x "$DIR/fleet-apply.sh" ]    || die "fleet-apply.sh missing or not executable in $DIR"
command -v pct >/dev/null 2>&1  || die "pct not found — this must run on a Proxmox node"

say "1/3  pull $DIR"
if ! git -C "$DIR" pull --ff-only; then
    die "git pull failed — resolve it on the node first (dirty tree or divergent branch)"
fi

say "2/3  build payload"
"$DIR/sync-provision.sh" || die "sync-provision.sh failed"

say "3/3  check"
CHK_DIR=$(mktemp -d) || die "cannot create a temp dir"
trap 'rm -rf "$CHK_DIR"' EXIT

REPORT_DIR="$CHK_DIR" "$DIR/fleet-apply.sh" --check --quiet "${PASSTHRU[@]}"

report=$(ls -t "$CHK_DIR"/provision-report-*.txt 2>/dev/null | head -1)
[ -n "$report" ] || die "fleet-apply produced no report — cannot determine state"

behind=(); broken=(); skipped=()
while IFS=$'\t' read -r vmid name state rcode; do
    case "$state" in
        DRIFT)                          behind+=("$vmid") ;;
        ERROR|PUSH_FAILED|REFUSED)      broken+=("$vmid") ;;
        SKIPPED)                        skipped+=("$vmid") ;;
    esac
done < "$report"

say "summary"
printf '   behind (drift)  : %s\n' "${behind[*]:-none}"
printf '   failed/refused  : %s\n' "${broken[*]:-none}"
printf '   skipped (stopped): %s\n' "${skipped[*]:-none}"

if [ "$SELECTOR" = false ] && [ "$ALL" = false ] \
   && [ "${#behind[@]}" -eq 0 ] && [ "${#broken[@]}" -eq 0 ]; then
    printf '\n== converged — nothing to do\n'
    exit 0
fi

if [ "$APPLY" != true ]; then
    printf '\n== no changes made. To converge:\n'
    if [ "${#behind[@]}" -gt 0 ] && [ "$SELECTOR" = false ] && [ "$ALL" = false ]; then
        printf '   %s --apply            # only the %s host(s) above\n' "$0" "${#behind[@]}"
    else
        printf '   %s --apply\n' "$0"
    fi
    printf '   %s --apply --all      # every running container\n' "$0"
    exit 1
fi

[ "${#broken[@]}" -gt 0 ] && printf '\nwarning: %s host(s) failed the check; included in the apply\n' "${#broken[@]}"

say "apply"
if [ "$SELECTOR" = true ] || [ "$ALL" = true ] || [ "${#behind[@]}" -eq 0 ]; then
    "$DIR/fleet-apply.sh" --apply "${PASSTHRU[@]}"; apply_rc=$?
else
    apply_list=$(IFS=,; printf '%s' "${behind[*]}")
    printf '   targets: %s\n' "$apply_list"
    "$DIR/fleet-apply.sh" --apply --only "$apply_list" "${PASSTHRU[@]}"; apply_rc=$?
fi

if [ "$apply_rc" -ne 0 ]; then
    printf '\n== apply reported failures. Inspect the report, then re-run %s\n' "$0"
    exit 1
fi

printf '\n== applied. Re-run %s to confirm convergence.\n' "$0"
exit 0
