#!/bin/bash
# sync-provision.sh — assemble the provisioning payload on a node.
#
# This is the ONLY component in the fleet that talks to GitHub. It runs on a
# Proxmox node, not on guests. Guests receive the payload over the existing
# hypervisor trust (pct push), so they hold no git, no gh, and no credential.
#
#   ./sync-provision.sh                 # build from the default refs
#   SBF_REF=v1.4.0 HG_REF=5b26428 ./sync-provision.sh
#
# Produces:
#   /root/provision-payload/            flat payload (script + bashrc + tools/)
#   /root/provision-payload.tar.gz      what fleet-apply.sh pushes

set -euo pipefail

PAYLOAD="${PAYLOAD:-/root/provision-payload}"
WORK="${WORK:-/root/.provision-src}"

SBF_REPO="${SBF_REPO:-https://github.com/Lsnyder68/server_base_files.git}"
HG_REPO="${HG_REPO:-https://github.com/Lsnyder68/hermes-gate.git}"
SBF_REF="${SBF_REF:-main}"
HG_REF="${HG_REF:-main}"

say() { printf '\n== %s\n' "$*"; }

fetch_repo() {   # fetch_repo <dir> <url> <ref>
    local dir=$1 url=$2 ref=$3
    if [ ! -d "$dir/.git" ]; then
        git clone --quiet "$url" "$dir"
    fi
    git -C "$dir" fetch --quiet --tags --force origin
    git -C "$dir" checkout --quiet "$ref"
    git -C "$dir" reset --quiet --hard "origin/$ref" 2>/dev/null || git -C "$dir" reset --quiet --hard "$ref"
}

say "sources"
mkdir -p "$WORK"
fetch_repo "$WORK/server_base_files" "$SBF_REPO" "$SBF_REF"
fetch_repo "$WORK/hermes-gate"       "$HG_REPO"  "$HG_REF"

SBF_SHA=$(git -C "$WORK/server_base_files" rev-parse --short HEAD)
HG_SHA=$(git -C "$WORK/hermes-gate"        rev-parse --short HEAD)
printf '   server_base_files %s\n' "$SBF_SHA"
printf '   hermes-gate       %s\n' "$HG_SHA"

say "assembling $PAYLOAD"
rm -rf "$PAYLOAD"
mkdir -p "$PAYLOAD/tools"

# Payload is FLAT: the installer resolves its own directory for bashrc and
# tools/, so everything must sit side by side.
install -m 755 "$WORK/server_base_files/install_base_apps.sh" "$PAYLOAD/install_base_apps.sh"
install -m 644 "$WORK/server_base_files/bashrc"               "$PAYLOAD/bashrc"
install -m 751 "$WORK/hermes-gate/hermes-gate"                "$PAYLOAD/tools/hermes-gate"

{
    printf 'payload=%s\n'      "$SBF_SHA"
    printf 'hermes_gate=%s\n'  "$HG_SHA"
    printf 'built=%s\n'        "$(date -u +%FT%TZ)"
} > "$PAYLOAD/VERSION"

tar -czf "$PAYLOAD.tar.gz" -C "$PAYLOAD" .

say "done"
cat "$PAYLOAD/VERSION"
printf '\narchive: %s (%s bytes)\n' "$PAYLOAD.tar.gz" "$(stat -c %s "$PAYLOAD.tar.gz")"
