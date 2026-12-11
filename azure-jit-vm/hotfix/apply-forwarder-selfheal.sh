#!/usr/bin/env bash
# =============================================================================
# Hotfix: self-healing jump VM forwarders for existing Azure JIT VM hubs
# =============================================================================
# Fixes "cdx vm connect ... i/o timeout" caused by jump VM socat forwarders
# pointing at old ACI private IPs after a container group is recreated.
#
# What it changes (hub resource group and jump VM only):
#   1. Grants the jump VM's system-assigned managed identity Reader on the RG.
#   2. Installs /usr/local/bin/cdx-sync-forwarders.sh and a 30-second systemd
#      timer on the jump VM. The timer re-points socat when an ACI IP changes.
#   3. Verifies the timer is active and the forwarders point at live IPs.
#
# What it does NOT change: containers, Key Vaults, storage, NSG, or keys.
# Safe to re-run. Requires: az CLI logged in as an operator with Reader and
# Virtual Machine Contributor (run-command) on the hub.
#
# Usage:
#   ./apply-forwarder-selfheal.sh --subscription <id> --resource-group <rg> \
#       --name-prefix <prefix> [--dry-run]
#
#   Jump VM and containers are named "<prefix>-jit-jump", "<prefix>-jit-sshpiper",
#   and "<prefix>-jit-vmproxy". Add a line to FORWARDERS below to cover more ports.
# =============================================================================
set -euo pipefail

# Forwarder map: unit name | local port | container group suffix | container port.
# The container group is "<prefix>-jit-<suffix>". Extend this list for new ports.
FORWARDERS=(
  "cdx-sshpiper|2222|sshpiper|2222"
  "cdx-vmproxy|8079|vmproxy|8079"
)

SUBSCRIPTION_ID=""
RG=""
PREFIX=""
DRY_RUN=false

usage() {
  sed -n '3,21p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription)   SUBSCRIPTION_ID="$2"; shift 2 ;;
    --resource-group) RG="$2"; shift 2 ;;
    --name-prefix)    PREFIX="$2"; shift 2 ;;
    --dry-run)        DRY_RUN=true; shift ;;
    -h|--help)        usage; exit 0 ;;
    *) echo "[ERROR] Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [[ -z "$SUBSCRIPTION_ID" || -z "$RG" || -z "$PREFIX" ]]; then
  echo "[ERROR] --subscription, --resource-group and --name-prefix are required." >&2
  usage >&2
  exit 1
fi
if [[ ! "$PREFIX" =~ ^[a-z][a-z0-9-]{2,11}$ ]]; then
  echo "[ERROR] --name-prefix must be 3-12 lowercase letters, digits, or dashes." >&2
  exit 1
fi

JUMP_VM="${PREFIX}-jit-jump"
log()  { echo "[$(date -u +%H:%M:%S)] $*"; }
fail() { echo "[ERROR] $*" >&2; exit 1; }

az account show >/dev/null 2>&1 || fail "Not logged in. Run: az login"
az account set --subscription "$SUBSCRIPTION_ID"

az vm show --resource-group "$RG" --name "$JUMP_VM" >/dev/null 2>&1 \
  || fail "Jump VM not found: $JUMP_VM in $RG"

PRINCIPAL_ID="$(az vm show --resource-group "$RG" --name "$JUMP_VM" \
  --query identity.principalId -o tsv)"
[[ -n "$PRINCIPAL_ID" ]] || fail "$JUMP_VM has no managed identity. Cannot run the hotfix."

RG_ID="/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RG}"

# Build the forwarder map for this hub from FORWARDERS.
CONF_LINES=""
for entry in "${FORWARDERS[@]}"; do
  IFS='|' read -r unit lport suffix cport <<< "$entry"
  CONF_LINES+="${unit} ${lport} ${PREFIX}-jit-${suffix} ${cport}"$'\n'
done

# Remote script: header writes the map, body is static.
REMOTE_SCRIPT="$(mktemp)"
trap 'rm -f "$REMOTE_SCRIPT"' EXIT
{
  echo 'set -eu'
  echo 'export DEBIAN_FRONTEND=noninteractive'
  echo 'command -v jq >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq jq; }'
  echo 'command -v socat >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq socat; }'
  echo 'mkdir -p /etc/cdx'
  echo "cat > /etc/cdx/forwarders.conf << 'CONF_EOF'"
  printf '%s' "$CONF_LINES"
  echo 'CONF_EOF'
  cat << 'BODY_EOF'
cat > /usr/local/bin/cdx-sync-forwarders.sh << 'SYNC_EOF'
#!/usr/bin/env bash
# Re-points each socat forwarder at the current private IP of its ACI group.
set -euo pipefail
META='http://169.254.169.254/metadata/instance/compute'
SUB="$(curl -fsS -H 'Metadata: true' "$META/subscriptionId?api-version=2021-02-01&format=text")"
RG="$(curl -fsS -H 'Metadata: true' "$META/resourceGroupName?api-version=2021-02-01&format=text")"

TOKEN="$(curl -fsS -H 'Metadata: true' \
  'http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fmanagement.azure.com%2F' \
  | jq -r .access_token)"

restart=()
while read -r unit lport group gport; do
  [[ -z "${unit:-}" || "$unit" == \#* ]] && continue
  ip="$(curl -fsS -H "Authorization: Bearer $TOKEN" \
    "https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.ContainerInstance/containerGroups/$group?api-version=2023-05-01" \
    | jq -r '.properties.ipAddress.ip // empty')"
  if [[ -z "$ip" ]]; then
    echo "no IP for $group, keeping current forwarder"
    continue
  fi
  exec_line="ExecStart=/usr/bin/socat TCP-LISTEN:$lport,bind=127.0.0.1,fork,reuseaddr TCP:$ip:$gport"
  unit_file="/etc/systemd/system/$unit.service"
  if ! grep -qxF "$exec_line" "$unit_file" 2>/dev/null; then
    printf '[Unit]\nDescription=Loopback forward to %s\nAfter=network-online.target\n\n[Service]\n%s\nRestart=always\n\n[Install]\nWantedBy=multi-user.target\n' \
      "$group" "$exec_line" > "$unit_file"
    restart+=("$unit")
    echo "$unit: re-pointed to $ip:$gport"
  fi
done < /etc/cdx/forwarders.conf

if (( ${#restart[@]} )); then
  systemctl daemon-reload
  systemctl restart "${restart[@]}"
fi
echo "sync-ok"
SYNC_EOF
chmod 755 /usr/local/bin/cdx-sync-forwarders.sh

cat > /etc/systemd/system/cdx-sync-forwarders.service << 'UNIT_EOF'
[Unit]
Description=Sync jump VM forwarders with ACI private IPs
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/cdx-sync-forwarders.sh
UNIT_EOF

cat > /etc/systemd/system/cdx-sync-forwarders.timer << 'TIMER_EOF'
[Unit]
Description=Run cdx-sync-forwarders every 30 seconds

[Timer]
OnBootSec=30s
OnUnitActiveSec=30s
AccuracySec=1s

[Install]
WantedBy=timers.target
TIMER_EOF

systemctl daemon-reload
systemctl enable cdx-sync-forwarders.timer
systemctl start cdx-sync-forwarders.timer
systemctl start cdx-sync-forwarders.service
echo "timer: $(systemctl is-active cdx-sync-forwarders.timer)"
echo "hotfix-ok"
BODY_EOF
} > "$REMOTE_SCRIPT"

if [[ "$DRY_RUN" == true ]]; then
  log "DRY RUN. No changes made."
  log "Would grant Reader on $RG to managed identity $PRINCIPAL_ID"
  log "Would install forwarder self-heal on $JUMP_VM with map:"
  echo "$CONF_LINES"
  exit 0
fi

log "Granting Reader on $RG to $JUMP_VM managed identity"
EXISTING="$(az role assignment list --assignee "$PRINCIPAL_ID" --scope "$RG_ID" \
  --query "[?roleDefinitionName=='Reader'].id" -o tsv)"
if [[ -z "$EXISTING" ]]; then
  az role assignment create \
    --assignee-object-id "$PRINCIPAL_ID" \
    --assignee-principal-type ServicePrincipal \
    --role Reader \
    --scope "$RG_ID" \
    --only-show-errors -o none
  log "Reader granted. Azure can take a minute or two to apply it; the timer retries."
else
  log "Reader already assigned"
fi

log "Installing self-heal sync on $JUMP_VM (run-command, no container changes)"
RESULT="$(az vm run-command invoke --resource-group "$RG" --name "$JUMP_VM" \
  --command-id RunShellScript --scripts @"$REMOTE_SCRIPT" \
  --query 'value[0].message' -o tsv)"
if [[ "$RESULT" != *hotfix-ok* ]]; then
  echo "$RESULT"
  fail "Hotfix did not complete. Output above."
fi
echo "$RESULT"

log "Verifying forwarders and timer"
VERIFY="$(az vm run-command invoke --resource-group "$RG" --name "$JUMP_VM" \
  --command-id RunShellScript \
  --scripts "systemctl is-active cdx-sync-forwarders.timer; grep -h ExecStart /etc/systemd/system/cdx-sshpiper.service /etc/systemd/system/cdx-vmproxy.service 2>/dev/null; journalctl -u cdx-sync-forwarders -n 3 --no-pager" \
  --query 'value[0].message' -o tsv)"
echo "$VERIFY"

log "Done. Next: run 'cdx vm connect' against a target to confirm end to end."
