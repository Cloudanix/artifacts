#!/usr/bin/env bash
# =============================================================================
# Step 06 — Jump VM Loopback Forwarders
# =============================================================================
# On the jump VM, two systemd services forward loopback ports to the private
# ACI groups:
#   127.0.0.1:2222 -> sshpiper ACI:2222
#   127.0.0.1:8079 -> VM proxy ACI:8079
# Both bind to 127.0.0.1 only, so the public IP never exposes them. The CLI
# reaches them through the az ssh tunnel.
#
# ACI private IPs are fixed when a group is created and change if it is
# recreated. Re-run this step (or refresh-forwarders.sh) after any recreation.
# =============================================================================
source "$(dirname "${BASH_SOURCE[0]}")/_helpers.sh"

validate_inputs || exit 1
az account set --subscription "$SUBSCRIPTION_ID"

SSHPIPER_IP="$(az container show --resource-group "$RG" --name "$ACI_SSHPIPER" --query ipAddress.ip -o tsv)"
VMPROXY_IP="$(az container show --resource-group "$RG" --name "$ACI_VMPROXY" --query ipAddress.ip -o tsv)"
if [[ -z "$SSHPIPER_IP" || -z "$VMPROXY_IP" ]]; then
    error "Container private IPs not found. Run step 05 first."
    exit 1
fi

# Ensure the jump VM Managed Identity can read ACI IPs in this RG (idempotent;
# also set in step 01, repeated here so refresh-forwarders.sh upgrades older hubs).
JUMP_MI_PRINCIPAL_ID="$(az vm show --resource-group "$RG" --name "$JUMP_VM" --query identity.principalId -o tsv)"
if [[ -n "$JUMP_MI_PRINCIPAL_ID" ]]; then
    ensure_role "$JUMP_MI_PRINCIPAL_ID" ServicePrincipal "Reader" "/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$RG"
fi

# The remote script is built locally so the current IPs, subscription, RG, and
# container group names are baked in. Azure runs it with /bin/sh (dash on Ubuntu).
REMOTE_SCRIPT="set -eu
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq socat netcat-openbsd jq curl

mkdir -p /etc/cdx
cat > /etc/cdx/forwarders.env <<'ENV_EOF'
SUB=${SUBSCRIPTION_ID}
RG=${RG}
ENV_EOF

cat > /etc/cdx/forwarders.conf <<'CONF_EOF'
# unit          local_port  aci_group            aci_port
cdx-sshpiper    2222        ${ACI_SSHPIPER}      2222
cdx-vmproxy     8079        ${ACI_VMPROXY}       8079
CONF_EOF

cat > /usr/local/bin/cdx-sync-forwarders.sh <<'SYNC_EOF'
#!/usr/bin/env bash
# Re-points each socat forwarder at the current private IP of its ACI group.
set -euo pipefail
source /etc/cdx/forwarders.env

TOKEN=\"\$(curl -fsS -H 'Metadata: true' \\
  'http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fmanagement.azure.com%2F' \\
  | jq -r .access_token)\"

restart=()
while read -r unit lport group gport; do
  [[ -z \"\${unit:-}\" || \"\$unit\" == \\#* ]] && continue
  ip=\"\$(curl -fsS -H \"Authorization: Bearer \$TOKEN\" \\
    \"https://management.azure.com/subscriptions/\$SUB/resourceGroups/\$RG/providers/Microsoft.ContainerInstance/containerGroups/\$group?api-version=2023-05-01\" \\
    | jq -r '.properties.ipAddress.ip // empty')\"
  if [[ -z \"\$ip\" ]]; then
    echo \"no IP for \$group, keeping current forwarder\"
    continue
  fi
  exec_line=\"ExecStart=/usr/bin/socat TCP-LISTEN:\$lport,bind=127.0.0.1,fork,reuseaddr TCP:\$ip:\$gport\"
  unit_file=\"/etc/systemd/system/\$unit.service\"
  if ! grep -qxF \"\$exec_line\" \"\$unit_file\" 2>/dev/null; then
    printf '[Unit]\\nDescription=Loopback forward to %s\\nAfter=network-online.target\\n\\n[Service]\\n%s\\nRestart=always\\n\\n[Install]\\nWantedBy=multi-user.target\\n' \\
      \"\$group\" \"\$exec_line\" > \"\$unit_file\"
    restart+=(\"\$unit\")
    echo \"\$unit: re-pointed to \$ip:\$gport\"
  fi
done < /etc/cdx/forwarders.conf

if (( \${#restart[@]} )); then
  systemctl daemon-reload
  systemctl enable \"\${restart[@]}\" >/dev/null 2>&1 || true
  systemctl restart \"\${restart[@]}\"
fi
echo \"sync-ok\"
SYNC_EOF
chmod 755 /usr/local/bin/cdx-sync-forwarders.sh

cat > /etc/systemd/system/cdx-sync-forwarders.service <<'UNIT_EOF'
[Unit]
Description=Sync jump VM forwarders with ACI private IPs
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/cdx-sync-forwarders.sh
UNIT_EOF

cat > /etc/systemd/system/cdx-sync-forwarders.timer <<'TIMER_EOF'
[Unit]
Description=Run cdx-sync-forwarders every 30 seconds

[Timer]
OnBootSec=30s
OnUnitActiveSec=30s
AccuracySec=1s

[Install]
WantedBy=timers.target
TIMER_EOF

cat > /etc/systemd/system/cdx-sshpiper.service <<UNIT
[Unit]
Description=Loopback forward to sshpiper container
After=network-online.target

[Service]
ExecStart=/usr/bin/socat TCP-LISTEN:2222,bind=127.0.0.1,fork,reuseaddr TCP:${SSHPIPER_IP}:2222
Restart=always

[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/cdx-vmproxy.service <<UNIT
[Unit]
Description=Loopback forward to VM proxy container
After=network-online.target

[Service]
ExecStart=/usr/bin/socat TCP-LISTEN:8079,bind=127.0.0.1,fork,reuseaddr TCP:${VMPROXY_IP}:8079
Restart=always

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable cdx-sshpiper cdx-vmproxy cdx-sync-forwarders.timer
systemctl restart cdx-sshpiper cdx-vmproxy cdx-sync-forwarders.timer
sleep 2
nc -z 127.0.0.1 2222
nc -z 127.0.0.1 8079
systemctl is-active --quiet cdx-sync-forwarders.timer
echo forwarders-ok"

info "Configuring forwarders on $JUMP_VM"
RESULT="$(az vm run-command invoke --resource-group "$RG" --name "$JUMP_VM" \
    --command-id RunShellScript --scripts "$REMOTE_SCRIPT" \
    --query 'value[0].message' -o tsv)"

# run-command can report success even when the script fails, so the output
# must contain the success marker.
if [[ "$RESULT" != *forwarders-ok* ]]; then
    error "Forwarder check did not pass. run-command output:"
    echo "$RESULT"
    exit 1
fi
ok "Forwarders active: 127.0.0.1:2222 -> $SSHPIPER_IP:2222, 127.0.0.1:8079 -> $VMPROXY_IP:8079"

JUMP_PUBLIC_IP="$(az network public-ip show --resource-group "$RG" --name "$JUMP_PIP" --query ipAddress -o tsv)"

echo ""
echo "Azure JIT VM proxy is deployed."
echo "  Resource group : $RG"
echo "  Jump VM        : $JUMP_VM ($JUMP_PUBLIC_IP)"
echo "  Environment KV : $KV_ENV"
echo "  Target keys KV : $KV_KEYS"
echo "  Recordings     : https://${STORAGE}.blob.core.windows.net/${LOG_CONTAINER}"
echo ""
echo "Next: add the target VM in the Cloudanix console, store its SSH private key in $KV_KEYS,"
echo "then connect with: cdx vm connect"

echo "OUTPUT:JUMP_PUBLIC_IP=$JUMP_PUBLIC_IP"
echo "OUTPUT:RESOURCE_GROUP=$RG"
