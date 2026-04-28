#!/usr/bin/env bash
# provision-vm.sh — define a vanilla DD agent VM on a tdx2-style host.
#
# Brings up a single libvirt domain `dd-local-<NAME>` whose boot chain is
# the standard DD agent stack (mount-data, podman-static, podman-bootstrap,
# cloudflared, ttyd, dd-agent) and nothing else. Everything else gets
# delivered at runtime via `dd-deploy` (see .github/actions/deploy-workload
# in this repo for a thin wrapper a downstream workload repo can call).
#
# Reads the boot-chain workloads from a checked-out copy of `dd` at
# $DD_REPO_PATH. Read-only — never writes there.
#
# Usage:
#   export DD_ITA_API_KEY="$(cat ~/.secrets/ita_api_key)"
#   ./scripts/provision-vm.sh --cp-url https://app.devopsdefender.com --name agent
#   virsh start dd-local-agent
#   virsh console dd-local-agent
#
# Env (with defaults):
#   DD_REPO_PATH      ~/src/dd
#   DD_RELEASE_TAG    latest    # tag of the dd-agent binary release
#   DD_ITA_API_KEY    required  # passed into the agent

set -euo pipefail

CP_URL=""
NAME="agent"
OWNER=""
DRY_RUN="${DRY_RUN:-no}"
while [ $# -gt 0 ]; do
  case "$1" in
    --cp-url)   CP_URL="$2"; shift 2 ;;
    --name)     NAME="$2"; shift 2 ;;
    --owner)    OWNER="$2"; shift 2 ;;
    --dry-run)  DRY_RUN=yes; shift ;;
    -h|--help)
      sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)  echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

[ -n "$CP_URL" ] || { echo "missing --cp-url" >&2; exit 2; }
# `:?` rejects unset OR empty — empty would silently produce a broken
# config.iso whose agent fails to register at runtime, with no signal
# from this script.
: "${DD_ITA_API_KEY:?set DD_ITA_API_KEY (non-empty)}"
DD_REPO_PATH="${DD_REPO_PATH:-$HOME/src/dd}"
DD_RELEASE_TAG="${DD_RELEASE_TAG:-latest}"

# ── resolve --owner to (name, numeric-id, kind) ────────────────────────
#
# The agent's OIDC verifier matches an incoming GitHub Actions token's
# claims against (EE_OWNER, EE_OWNER_ID, EE_OWNER_KIND) baked into
# agent.env. See devopsdefender/dd's `gh_oidc::Principal::matches`:
#
#   kind=user|org → claim.repository_owner == EE_OWNER and
#                   claim.repository_owner_id == EE_OWNER_ID
#   kind=repo     → claim.repository == EE_OWNER (an "owner/repo" path)
#                   and claim.repository_id == EE_OWNER_ID
#
# kind=user vs kind=org is textually identical at the verifier; the
# kind is needed because dd's CloudFlare Access policy (cf.rs) installs
# a `github-organization` rule only for kind=org. user/repo dashboards
# fall back to admin-email-only access.
#
# Pinning the numeric ID defeats name-squat: a deleted login that's
# later re-registered will issue tokens with a different numeric ID
# and be rejected.
#
# Default when --owner is omitted: the gh-authed user. Most operators
# forking this fork-and-go example want their agent owned by themselves.

if [ -z "$OWNER" ]; then
  OWNER=$(gh api user -q .login 2>/dev/null) || {
    echo "no --owner given and 'gh api user' failed (run 'gh auth login' or pass --owner)" >&2
    exit 2
  }
  echo "  no --owner given; defaulted to gh-authed user: $OWNER"
fi

if [[ "$OWNER" == */* ]]; then
  OWNER_ID=$(gh api "repos/$OWNER" -q .id 2>/dev/null) || {
    echo "--owner '$OWNER' (looks like a repo, contains '/') did not resolve via 'gh api repos/$OWNER'" >&2
    exit 2
  }
  OWNER_KIND=repo
else
  read -r OWNER_ID GH_TYPE < <(
    gh api "users/$OWNER" -q '"\(.id) \(.type)"' 2>/dev/null
  ) || {
    echo "--owner '$OWNER' did not resolve via 'gh api users/$OWNER'" >&2
    exit 2
  }
  case "$GH_TYPE" in
    User)         OWNER_KIND=user ;;
    Organization) OWNER_KIND=org ;;
    *) echo "unexpected gh api type: $GH_TYPE" >&2; exit 2 ;;
  esac
  unset GH_TYPE
fi
echo "  owner: $OWNER (kind=$OWNER_KIND, id=$OWNER_ID)"

[ -d "$DD_REPO_PATH/apps/_infra" ] || {
  echo "DD_REPO_PATH=$DD_REPO_PATH does not look like a dd checkout (no apps/_infra)" >&2
  exit 1
}

IMG_DIR=/var/lib/libvirt/images
BASE="$IMG_DIR/easyenclave-local.qcow2"
BASE_DOMAIN="easyenclave-local"
ENV_LABEL=production
RAM_KIB=16777216   # 16 GiB
VCPUS=4
WORKLOAD_DISK_SIZE=160G

[ -r "$BASE" ] || { echo "missing $BASE — rebuild the EE image first" >&2; exit 1; }
virsh dominfo "$BASE_DOMAIN" >/dev/null 2>&1 || {
  echo "base libvirt domain '$BASE_DOMAIN' not defined — bring up dd-local-preview/prod first" >&2
  exit 1
}

# ── helpers (mirrors dd/apps/_infra/local-agents.sh) ──────────────────────

bake() {
  case "$1" in
    *.json.tmpl)
      local vars
      vars=$(grep -oE '\$\{[A-Z_][A-Z0-9_]*\}' "$1" | sort -u | tr -d '\n')
      envsubst "$vars" < "$1" \
        | jq -c 'if .env then .env |= map(select(test("^[^=]+=.+"))) else . end'
      ;;
    *.json)
      jq -c . "$1"
      ;;
    *)
      echo "bake: unknown workload file type: $1" >&2; return 1 ;;
  esac
}

extract_extra_ingress() {
  jq -rs 'map(select(.expose) | "\(.expose.hostname_label):\(.expose.port)") | join(",")'
}

build_config_iso() {
  local out="$IMG_DIR/dd-local-$NAME-config.iso"
  local tmp
  tmp=$(mktemp -d)
  trap "rm -rf $tmp" RETURN

  # Vanilla boot chain. No GPU, no extra workloads — anything you want
  # on this agent ships at runtime via dd-deploy.
  local bare_workloads
  bare_workloads=$({
    bake "$DD_REPO_PATH/apps/mount-data/workload.json"
    bake "$DD_REPO_PATH/apps/podman-static/workload.json"
    bake "$DD_REPO_PATH/apps/podman-bootstrap/workload.json"
    bake "$DD_REPO_PATH/apps/cloudflared/workload.json"
    bake "$DD_REPO_PATH/apps/ttyd/workload.json"
  })

  local extra_ingress
  extra_ingress=$(echo "$bare_workloads" | extract_extra_ingress)

  local workloads
  workloads=$({
    echo "$bare_workloads"
    DD_CP_URL="$CP_URL" \
      DD_ITA_API_KEY="$DD_ITA_API_KEY" \
      DD_ENV="$ENV_LABEL" \
      DD_VM_NAME="dd-local-$NAME" \
      DD_EXTRA_INGRESS="$extra_ingress" \
      DD_RELEASE_TAG="$DD_RELEASE_TAG" \
      DD_OWNER="$OWNER" \
      DD_OWNER_ID="$OWNER_ID" \
      DD_OWNER_KIND="$OWNER_KIND" \
      bake "$DD_REPO_PATH/apps/dd-agent/workload.json.tmpl"
  } | jq -cs '.')

  {
    echo "EE_OWNER=$OWNER"
    echo "EE_OWNER_ID=$OWNER_ID"
    echo "EE_OWNER_KIND=$OWNER_KIND"
    echo "EE_BOOT_WORKLOADS=$workloads"
    echo "EE_CAPTURE_SOCKET=/run/ee/capture.sock"
  } > "$tmp/agent.env"

  truncate -s 4M "$out"
  mkfs.ext4 -q -O ^has_journal -d "$tmp" "$out"
  echo "  wrote $out (env=$ENV_LABEL, extra_ingress=$extra_ingress)"
}

build_overlay() {
  local overlay="$IMG_DIR/dd-local-$NAME.qcow2"
  if [ -f "$overlay" ]; then
    echo "  overlay $overlay already exists (reusing)"
    return
  fi
  qemu-img create -q -F qcow2 -b "$BASE" -f qcow2 "$overlay" 20G
  echo "  wrote $overlay (20G sparse, backing $BASE)"
}

build_workload_disk() {
  local disk="$IMG_DIR/dd-local-$NAME-workload.qcow2"
  if [ -f "$disk" ]; then
    echo "  workload disk $disk already exists (reusing)"
    return
  fi
  qemu-img create -q -f qcow2 "$disk" "$WORKLOAD_DISK_SIZE"
  sudo modprobe nbd max_part=8 2>/dev/null || true
  local nbd
  for n in /dev/nbd*; do
    [ -b "$n" ] || continue
    [ -s "/sys/block/$(basename "$n")/pid" ] && continue
    nbd="$n"; break
  done
  [ -n "$nbd" ] || { echo "no free /dev/nbd*" >&2; exit 1; }
  sudo qemu-nbd --connect="$nbd" "$disk"
  for _ in 1 2 3 4 5; do
    if sudo mkfs.ext4 -q -L workload "$nbd" 2>/dev/null; then break; fi
    sleep 1
  done
  sudo qemu-nbd --disconnect "$nbd" >/dev/null
  echo "  wrote $disk ($WORKLOAD_DISK_SIZE ext4, label=workload)"
}

render_domain_xml() {
  local out="/tmp/dd-local-$NAME.xml"
  virsh dumpxml "$BASE_DOMAIN" > "$out"
  sed -i "s|<name>$BASE_DOMAIN</name>|<name>dd-local-$NAME</name>|" "$out"
  sed -i '/<uuid>/d' "$out"
  sed -i '/<mac address=/d' "$out"
  sed -i "s|$IMG_DIR/$BASE_DOMAIN.qcow2|$IMG_DIR/dd-local-$NAME.qcow2|g" "$out"
  sed -i "s|$IMG_DIR/$BASE_DOMAIN-config.iso|$IMG_DIR/dd-local-$NAME-config.iso|g" "$out"

  # Inject /dev/vdc workload disk after the last <disk>.
  python3 - "$out" "$IMG_DIR/dd-local-$NAME-workload.qcow2" <<'PY'
import re, sys
xml_path, disk_path = sys.argv[1], sys.argv[2]
with open(xml_path) as f: x = f.read()
new_disk = (
    f"    <disk type='file' device='disk'>\n"
    f"      <driver name='qemu' type='qcow2'/>\n"
    f"      <source file='{disk_path}'/>\n"
    f"      <target dev='vdc' bus='virtio'/>\n"
    f"    </disk>\n"
)
x = re.sub(r"(</disk>\n)(?=(?:(?!</disk>).)*?</devices>)", r"\1" + new_disk, x, count=1, flags=re.DOTALL)
with open(xml_path, "w") as f: f.write(x)
PY
  sed -i "s|/var/log/ee-local\\.log|/var/log/ee-local-$NAME.log|g" "$out"

  # Sizing.
  sed -i -E "s|<memory unit='KiB'>[0-9]+</memory>|<memory unit='KiB'>$RAM_KIB</memory>|" "$out"
  sed -i -E "s|<currentMemory unit='KiB'>[0-9]+</currentMemory>|<currentMemory unit='KiB'>$RAM_KIB</currentMemory>|" "$out"
  sed -i -E "s|<vcpu placement='static'>[0-9]+</vcpu>|<vcpu placement='static'>$VCPUS</vcpu>|" "$out"

  # Wire QGS for TDX quote generation.
  if grep -q "<launchSecurity type='tdx'/>" "$out"; then
    sed -i "s|<launchSecurity type='tdx'/>|<launchSecurity type='tdx'><quoteGenerationService path='/var/run/tdx-qgs/qgs.socket'/></launchSecurity>|" "$out"
  fi

  # No GPU — strip the hostdev block from the base XML.
  awk 'BEGIN{skip=0}
       /<hostdev /{skip=1}
       !skip{print}
       /<\/hostdev>/{skip=0}' "$out" > "$out.tmp" && mv "$out.tmp" "$out"

  echo "$out"
}

# ── orchestrate ─────────────────────────────────────────────────────────

echo "== dd-local-$NAME → $CP_URL (env=$ENV_LABEL, gpu=no) =="

if [ "$DRY_RUN" = "yes" ]; then
  echo "  dry-run: would build_overlay, build_workload_disk, build_config_iso,"
  echo "           render_domain_xml, virsh define dd-local-$NAME"
  echo "  (no filesystem writes performed)"
  exit 0
fi

build_overlay
build_workload_disk
build_config_iso
xml=$(render_domain_xml)

virsh destroy "dd-local-$NAME" 2>/dev/null || true
virsh undefine "dd-local-$NAME" --managed-save --snapshots-metadata 2>/dev/null || true
virsh define "$xml" >/dev/null
echo "  defined dd-local-$NAME (xml at $xml)"

echo
echo "done. start with:"
echo "  virsh start dd-local-$NAME"
echo
echo "watch registration (Ctrl-] to exit):"
echo "  virsh console dd-local-$NAME"
