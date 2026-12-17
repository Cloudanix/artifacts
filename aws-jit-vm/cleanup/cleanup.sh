#!/usr/bin/env bash
# =============================================================================
# AWS JIT VM (SSH Proxy) — Cleanup Script (discovery-based, state optional)
# =============================================================================
# Finds JIT VM resources by fixed names and Cloudanix tags, prints a plan,
# asks for confirmation, deletes, then re-checks what is left. Works with or
# without .state.json; state only supplies hints. Installs done with the old
# main-branch scripts use the same names and are covered (legacy peering tag
# Purpose=vm-jit included).
#
# Never deleted:
#   - A VPC, unless its Name tag is <project>-vpc AND it has no network
#     interfaces or peerings that JIT VM did not create. In existing-VPC scope
#     only our SGs and our SSM endpoints (Name tag <project>-ssm...) are removed.
#   - Elastic IPs other than the ones our NAT gateway used.
#   - ECS services we did not create (a cluster still running them is kept).
#   - The recordings bucket, without a separate "yes" at its own prompt.
#
# Overrides (environment): PROJECT_NAME, S3_BUCKET_NAME, AWS_REGION
# Preview only:            ./setup.sh --cleanup --dry-run
# Called by:               setup.sh --cleanup
# =============================================================================

set +e +u   # best-effort teardown: every call checks and reports its own result

_ENV_PROJECT_NAME="${PROJECT_NAME:-}"
_ENV_BUCKET_NAME="${S3_BUCKET_NAME:-}"
_ENV_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
DRY_RUN="${CDX_CL_DRY_RUN:-false}"

_STATE="${STATE_FILE:-}"
get_cfg() { [[ -f "$_STATE" ]] && jq -r --arg k "$1" '.config[$k] // ""' "$_STATE" 2>/dev/null || echo ""; }
get_out() { [[ -f "$_STATE" ]] && jq -r --arg k "$1" '[.steps[]?|select(.status=="complete")|.outputs//{}|to_entries[]]|.[]|select(.key==$k)|.value' "$_STATE" 2>/dev/null | tail -1 || echo ""; }
SCOPE_MODE=""; [[ -f "$_STATE" ]] && SCOPE_MODE="$(jq -r '.scope_mode // ""' "$_STATE" 2>/dev/null)"

# =============================================================================
# CONTEXT: account, region, names
# =============================================================================

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null)
if [[ -z "$ACCOUNT_ID" || "$ACCOUNT_ID" == "None" ]]; then
    error "Cannot call AWS (sts get-caller-identity failed). Check your credentials and try again."
    exit 1
fi

_STATE_REGION="$(get_cfg AWS_REGION)"
AWS_REGION="$(cdx_cl_resolve_region "$_STATE_REGION")"
if [[ -z "$AWS_REGION" ]]; then
    AWS_REGION=$(prompt_with_default "AWS region where JIT VM was set up" "")
    [[ -z "$AWS_REGION" ]] && { error "A region is required."; exit 1; }
fi
export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"

PROJECT_NAME="${_ENV_PROJECT_NAME:-$(get_cfg PROJECT_NAME)}"; PROJECT_NAME="${PROJECT_NAME:-cdx-jit-vm}"
CLUSTER_BASE="${PROJECT_NAME}-cluster"
NAMESPACE_BASE="${PROJECT_NAME}-local"
PERMISSION_SET_NAME="$(get_cfg PERMISSION_SET_NAME)"; PERMISSION_SET_NAME="${PERMISSION_SET_NAME:-cdx-EcsVmSsmAccess}"

OUR_SERVICES=" jit-vm-proxy-sshpiper jit-vm-proxy-vmproxyserver jit-vm-proxy-vmcommandlogging "
TASK_FAMILIES=("${PROJECT_NAME}-sshpiper" "${PROJECT_NAME}-vmproxyserver" "${PROJECT_NAME}-vmcommandlogging")
ROLES=("${PROJECT_NAME}-ECSRole")
POLICIES=("CdxEcrPullThroughCache")
SECRETS=("${PROJECT_NAME}-secret" "${PROJECT_NAME}-ssh-keys")
SG_NAMES="${PROJECT_NAME}-ecs-sg,${PROJECT_NAME}-vpce-sg"
ENDPOINT_NAMES="${PROJECT_NAME}-ssm,${PROJECT_NAME}-ssmmessages,${PROJECT_NAME}-ec2messages"

print_manual_leftovers() {
    echo ""
    warn "Not removed automatically — do these by hand if you no longer need them:"
    warn "  • SSO permission set '${PERMISSION_SET_NAME}' (Management account, IAM Identity Center)."
    warn "    Remove its account assignments first, then delete it."
    warn "  • In the VM account(s): ingress rules on your VM security groups that allow the hub"
    warn "    VPC CIDR on port 22, and routes to the deleted peering (cross-account only)."
    warn "  • ECR pull-through cache rule '${CDX_PTC_PREFIX:-cdx-ecr}' and its cached repositories,"
    warn "    if no other Cloudanix JIT product in this account uses them."
}

# =============================================================================
# ONBOARD SCOPES: offer to undo only the onboarding
# =============================================================================

if [[ "$DRY_RUN" != "true" ]]; then
    case "$SCOPE_MODE" in
        onboard-new-account)
            ONBOARD_PCX="$(get_out PEERING_CONNECTION_ID)"
            if [[ -n "$ONBOARD_PCX" && "$ONBOARD_PCX" != "null" ]]; then
                info "Your last run onboarded a VM through VPC peering $ONBOARD_PCX."
                if prompt_yes_no "Remove ONLY that onboarding (the peering and its routes in this account)? Answer n to tear down the whole JIT VM hub" "y"; then
                    step "Onboarded peering"
                    cdx_cl_delete_peering "$ONBOARD_PCX"
                    cdx_cl_print_summary "$_STATE" "Onboard" 0
                    print_manual_leftovers
                    exit 0
                fi
            fi
            ;;
        onboard-peered)
            info "Your last run was 'Onboard (already-peered VPC)'. It created nothing in this account:"
            info "it added an ingress rule on your VM security group and stored the SSH key in"
            info "${PROJECT_NAME}-ssh-keys. Remove the rule in the VM account."
            if ! prompt_yes_no "Tear down the whole JIT VM hub in $AWS_REGION instead?" "n"; then
                info "Nothing removed."
                exit 0
            fi
            ;;
    esac
fi

# =============================================================================
# DISCOVERY
# =============================================================================

declare -A D_CLUSTER_OURS=() D_CLUSTER_FOREIGN=() D_VPC_DECISION=() D_VPC_REASON=() D_VPC_DETAIL=() D_VPC_CIDR=()

vm_discover() {
    D_ALL=(); D_CLUSTERS=(); D_NAMESPACES=(); D_EFS=(); D_SECRETS=(); D_BUCKETS=(); D_ENDPOINTS=()
    D_PCX=(); D_PCX_LABEL=(); D_ROLES=(); D_POLICIES=(); D_SGS=(); D_VPCS=(); D_LOGS=()
    D_CLUSTER_OURS=(); D_CLUSTER_FOREIGN=(); D_VPC_DECISION=(); D_VPC_REASON=(); D_VPC_DETAIL=(); D_VPC_CIDR=()
    local c s ours foreign id name x line cls

    for c in $(aws ecs list-clusters --query 'clusterArns' --output text 2>/dev/null \
        | tr '\t' '\n' | awk -F/ 'NF{print $NF}' | grep -E "^${CLUSTER_BASE}(-[0-9]+)?$"); do
        [[ "$(aws ecs describe-clusters --clusters "$c" --query 'clusters[0].status' --output text 2>/dev/null)" == "ACTIVE" ]] || continue
        ours=""; foreign=""
        for s in $(cdx_cl_cluster_services "$c"); do
            if [[ "$OUR_SERVICES" == *" $s "* ]]; then ours+="$s "; else foreign+="$s "; fi
        done
        D_CLUSTERS+=("$c"); D_CLUSTER_OURS[$c]="${ours% }"; D_CLUSTER_FOREIGN[$c]="${foreign% }"
        D_ALL+=("$c|ECS cluster $c")
        for s in $ours; do D_ALL+=("$c/$s|ECS service $c/$s"); done
    done

    while read -r id name; do
        [[ -z "$id" ]] && continue
        D_NAMESPACES+=("$id"); D_ALL+=("$id|Service Connect namespace $name ($id)")
    done < <(aws servicediscovery list-namespaces --output json 2>/dev/null \
        | jq -r --arg b "$NAMESPACE_BASE" '.Namespaces[]? | select(.Name | test("^" + $b + "(-[0-9]+)?$")) | "\(.Id) \(.Name)"')

    for id in $(aws efs describe-file-systems --output json 2>/dev/null \
        | jq -r --arg p "${PROJECT_NAME}-efs" '.FileSystems[]?
            | select(.LifeCycleState != "deleting" and .LifeCycleState != "deleted")
            | select(any(.Tags[]?; .Key == "Name" and (.Value | startswith($p)))) | .FileSystemId'); do
        D_EFS+=("$id"); D_ALL+=("$id|EFS $id")
    done

    for name in "${SECRETS[@]}"; do
        cdx_cl_secret_exists "$name" || continue
        D_SECRETS+=("$name"); D_ALL+=("$name|Secret $name")
    done

    for name in $( { printf '%s\n' "$_ENV_BUCKET_NAME" "$(get_cfg S3_BUCKET_NAME)" "${PROJECT_NAME}-recordings-${ACCOUNT_ID}"
                     cdx_cl_find_buckets "${PROJECT_NAME}-recordings" "$AWS_REGION"; } | awk 'NF && !seen[$0]++'); do
        cdx_cl_bucket_region "$name" > /dev/null 2>&1 || continue
        D_BUCKETS+=("$name"); D_ALL+=("$name|S3 bucket $name")
    done

    # Peerings: current tag purpose=jit_vm and legacy Purpose=vm-jit
    while read -r id x; do
        [[ -z "$id" ]] && continue
        D_PCX+=("$id"); D_PCX_LABEL+=("$id ($x)"); D_ALL+=("$id|VPC peering $id")
    done < <( { aws ec2 describe-vpc-peering-connections \
                  --filters "Name=tag:purpose,Values=jit_vm" "Name=status-code,Values=active,pending-acceptance,provisioning" --output json 2>/dev/null
                aws ec2 describe-vpc-peering-connections \
                  --filters "Name=tag:Purpose,Values=vm-jit" "Name=status-code,Values=active,pending-acceptance,provisioning" --output json 2>/dev/null; } \
        | jq -r '.VpcPeeringConnections[]? | "\(.VpcPeeringConnectionId) \(.RequesterVpcInfo.VpcId) ↔ \(.AccepterVpcInfo.VpcId) acct \(.AccepterVpcInfo.OwnerId)"' \
        | awk '!seen[$1]++')

    for name in "${ROLES[@]}"; do
        aws iam get-role --role-name "$name" > /dev/null 2>&1 || continue
        D_ROLES+=("$name"); D_ALL+=("$name|IAM role $name")
    done
    for name in "${POLICIES[@]}"; do
        aws iam get-policy --policy-arn "arn:aws:iam::${ACCOUNT_ID}:policy/${name}" > /dev/null 2>&1 || continue
        D_POLICIES+=("$name"); D_ALL+=("$name|IAM policy $name")
    done

    while read -r id x line; do
        [[ -z "$id" ]] && continue
        D_VPCS+=("$id"); D_VPC_CIDR[$id]="$x"; D_ALL+=("$id|VPC $id")
        cls=$(cdx_cl_classify_vpc "$id" "${PROJECT_NAME}-" "$line" "JIT VM" "${D_PCX[@]}")
        D_VPC_DECISION[$id]="$(sed -n 1p <<< "$cls")"
        D_VPC_REASON[$id]="$(sed -n 2p <<< "$cls")"
        D_VPC_DETAIL[$id]="$(sed -n '3,$p' <<< "$cls")"
    done < <(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=${PROJECT_NAME}-vpc" --output json 2>/dev/null \
        | jq -r '.Vpcs[]? | "\(.VpcId) \(.CidrBlock) \(.Tags // [] | tojson)"')

    # Our SSM interface endpoints (any VPC), by our Name tag
    while read -r id x; do
        [[ -z "$id" ]] && continue
        D_ENDPOINTS+=("$id|$x"); D_ALL+=("$id|VPC endpoint $id in $x")
    done < <(aws ec2 describe-vpc-endpoints --filters "Name=tag:Name,Values=${ENDPOINT_NAMES}" \
        --query 'VpcEndpoints[?State!=`deleted` && State!=`deleting`].[VpcEndpointId,VpcId]' --output text 2>/dev/null)

    while read -r id name x; do
        [[ -z "$id" ]] && continue
        D_SGS+=("$id|$name|$x"); D_ALL+=("$id|Security group $name ($id) in $x")
    done < <(aws ec2 describe-security-groups --filters "Name=group-name,Values=${SG_NAMES}" \
        --query 'SecurityGroups[].[GroupId,GroupName,VpcId]' --output text 2>/dev/null)

    for name in $(aws logs describe-log-groups --log-group-name-prefix "/ecs/${PROJECT_NAME}" \
        --query 'logGroups[].logGroupName' --output text 2>/dev/null); do
        [[ "$name" == "/ecs/${PROJECT_NAME}" || "$name" == "/ecs/${PROJECT_NAME}/"* ]] || continue
        D_LOGS+=("$name"); D_ALL+=("$name|Log group $name")
    done
}

# =============================================================================
# PLAN
# =============================================================================

step "Discovering JIT VM resources"
info "Account: $ACCOUNT_ID | Region: $AWS_REGION | Project: $PROJECT_NAME | Recorded scope: ${SCOPE_MODE:-<no state file>}"
if [[ -n "$_STATE_REGION" && -n "$_ENV_REGION" && "$_STATE_REGION" != "$_ENV_REGION" ]]; then
    warn "Setup was recorded in $_STATE_REGION but this shell is set to $_ENV_REGION. Cleaning $_STATE_REGION."
fi
vm_discover

for c in "${D_CLUSTERS[@]}"; do
    [[ -n "${D_CLUSTER_FOREIGN[$c]}" ]] && cdx_cl_keep "$c" "also runs services JIT VM did not create: ${D_CLUSTER_FOREIGN[$c]}"
done
for v in "${D_VPCS[@]}"; do
    [[ "${D_VPC_DECISION[$v]}" == "keep" ]] && cdx_cl_keep "$v" "${D_VPC_REASON[$v]}"
done

echo ""
echo -e "${_CLR_BOLD}Cleanup plan — $AWS_REGION${_CLR_RESET}"
if (( ${#D_ALL[@]} == 0 )); then
    info "No JIT VM resources found in account $ACCOUNT_ID, region $AWS_REGION."
    info "If you set up in another region, re-run with AWS_REGION=<region>. If you used a custom"
    info "project name, re-run with PROJECT_NAME=<name>."
    print_manual_leftovers
    exit 0
fi
echo "Will delete:"
for c in "${D_CLUSTERS[@]}"; do
    if [[ -n "${D_CLUSTER_FOREIGN[$c]}" ]]; then
        echo "  • ECS services in $c: ${D_CLUSTER_OURS[$c]:-<none>}  (cluster KEPT — it also runs: ${D_CLUSTER_FOREIGN[$c]})"
    else
        echo "  • ECS cluster $c with services: ${D_CLUSTER_OURS[$c]:-<none>}"
    fi
done
(( ${#D_CLUSTERS[@]} )) && echo "  • Task definitions in families: ${TASK_FAMILIES[*]}"
for x in "${D_NAMESPACES[@]}"; do echo "  • Service Connect namespace $x"; done
for x in "${D_EFS[@]}";        do echo "  • EFS $x"; done
for x in "${D_SECRETS[@]}";    do echo "  • Secret $x (permanently, no recovery window$([[ "$x" == *-ssh-keys ]] && echo ' — stored SSH private keys'))"; done
for x in "${D_PCX_LABEL[@]}";  do echo "  • VPC peering $x, plus routes to it in this account"; done
for x in "${D_ROLES[@]}";      do echo "  • IAM role $x"; done
for x in "${D_POLICIES[@]}";   do echo "  • IAM policy $x (only if nothing else is attached)"; done
for x in "${D_ENDPOINTS[@]}";  do IFS='|' read -r a b <<< "$x"; echo "  • SSM VPC endpoint $a in $b"; done
for x in "${D_SGS[@]}";        do IFS='|' read -r a b cvpc <<< "$x"; echo "  • Security group $b ($a) in $cvpc"; done
for v in "${D_VPCS[@]}"; do
    [[ "${D_VPC_DECISION[$v]}" == "delete" ]] && echo "  • VPC $v (${D_VPC_CIDR[$v]}) created by JIT VM, with its subnets, NAT gateway + its Elastic IP, IGW, route tables"
done
(( ${#D_LOGS[@]} )) && echo "  • ${#D_LOGS[@]} CloudWatch log group(s) under /ecs/${PROJECT_NAME}"
_ask_vpcs=(); for v in "${D_VPCS[@]}"; do [[ "${D_VPC_DECISION[$v]}" == "ask" ]] && _ask_vpcs+=("$v"); done
if (( ${#D_BUCKETS[@]} + ${#_ask_vpcs[@]} )); then
    echo "Will ask separately:"
    for x in "${D_BUCKETS[@]}"; do
        echo "  • S3 bucket $x (session recordings, all versions)$(cdx_cl_bucket_owned "$x" || echo '  — no Cloudanix tag, may not be ours')"
    done
    for v in "${_ask_vpcs[@]}"; do echo "  • VPC $v (${D_VPC_CIDR[$v]}) — ${D_VPC_REASON[$v]} (you will be asked to type the VPC ID)"; done
fi
for v in "${D_VPCS[@]}"; do
    [[ "${D_VPC_DECISION[$v]}" == "keep" ]] \
        && { echo "Will KEEP VPC $v (${D_VPC_CIDR[$v]}) — it ${D_VPC_REASON[$v]}:"; sed 's/^/      /' <<< "${D_VPC_DETAIL[$v]}"; }
done
echo "Never touched: VPCs you created, their subnets/route tables/NAT/IGW, and any other Elastic IP."
echo ""

if [[ "$DRY_RUN" == "true" ]]; then
    info "Dry run — nothing was deleted. Run ./setup.sh --cleanup to apply this plan."
    [[ "$SCOPE_MODE" == onboard-* ]] && info "Your last run was '$SCOPE_MODE'; a real run first offers to undo only that onboarding."
    exit 0
fi
if ! prompt_yes_no "Delete the resources listed above from account $ACCOUNT_ID ($AWS_REGION)?" "n"; then
    info "Cleanup cancelled. Nothing was deleted."
    exit 0
fi

DELETE_BUCKETS=()
for x in "${D_BUCKETS[@]}"; do
    if prompt_yes_no "Permanently delete S3 bucket $x and ALL session recordings (every version)?" "n"; then
        DELETE_BUCKETS+=("$x")
    else
        cdx_cl_keep "$x" "you chose to keep the bucket"
    fi
done
for v in "${_ask_vpcs[@]}"; do
    x=$(prompt_with_default "Type $v to delete that VPC, or press Enter to keep it" "")
    if [[ "$x" == "$v" ]]; then D_VPC_DECISION[$v]="delete"; else cdx_cl_keep "$v" "no Cloudanix ownership tag; you chose to keep it"; fi
done

# =============================================================================
# DELETE
# =============================================================================

step "VPC Peering"
for x in "${D_PCX[@]}"; do cdx_cl_delete_peering "$x"; done

step "ECS Services and Clusters"
for c in "${D_CLUSTERS[@]}"; do
    # shellcheck disable=SC2086
    [[ -n "${D_CLUSTER_OURS[$c]}" ]] && cdx_cl_delete_services "$c" ${D_CLUSTER_OURS[$c]}
    if [[ -n "${D_CLUSTER_FOREIGN[$c]}" ]]; then
        info "Kept cluster $c — it also runs: ${D_CLUSTER_FOREIGN[$c]}"
    else
        cdx_cl_run_retry 8 15 "ECS cluster deleted: $c" aws ecs delete-cluster --cluster "$c"
    fi
done

step "Task Definitions"
cdx_cl_deregister_task_families "${TASK_FAMILIES[@]}"

step "Service Connect Namespaces"
for x in "${D_NAMESPACES[@]}"; do cdx_cl_delete_namespace "$x"; done

step "EFS"
for x in "${D_EFS[@]}"; do cdx_cl_delete_efs "$x"; done

step "Secrets"
for x in "${D_SECRETS[@]}"; do
    cdx_cl_run "Secret deleted: $x" aws secretsmanager delete-secret --secret-id "$x" --force-delete-without-recovery
done

if (( ${#DELETE_BUCKETS[@]} )); then
    step "S3 Buckets"
    for x in "${DELETE_BUCKETS[@]}"; do cdx_cl_delete_bucket "$x"; done
fi

step "IAM"
for x in "${D_ROLES[@]}"; do cdx_cl_delete_role "$x"; done
for x in "${D_POLICIES[@]}"; do cdx_cl_delete_policy_if_unused "arn:aws:iam::${ACCOUNT_ID}:policy/${x}"; done

step "Our SSM Endpoints and Security Groups (outside Cloudanix VPCs)"
for x in "${D_ENDPOINTS[@]}"; do
    IFS='|' read -r a cvpc <<< "$x"
    [[ -n "$cvpc" && "${D_VPC_DECISION[$cvpc]:-}" == "delete" ]] && continue   # removed with the VPC below
    cdx_cl_run "VPC endpoint deleted: $a" aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$a"
done
for x in "${D_SGS[@]}"; do
    IFS='|' read -r a b cvpc <<< "$x"
    [[ -n "$cvpc" && "${D_VPC_DECISION[$cvpc]:-}" == "delete" ]] && continue
    cdx_cl_delete_sg "$a" "$b"
done

for v in "${D_VPCS[@]}"; do
    [[ "${D_VPC_DECISION[$v]}" == "delete" ]] && cdx_cl_teardown_vpc "$v" "${PROJECT_NAME}-"
done

step "CloudWatch Log Groups"
for x in "${D_LOGS[@]}"; do cdx_cl_run "Log group deleted: $x" aws logs delete-log-group --log-group-name "$x"; done

# =============================================================================
# VERIFY
# =============================================================================

step "Verifying"
vm_discover
REMAINING=0
for x in "${D_ALL[@]}"; do
    id="${x%%|*}"
    [[ -n "${CDX_CL_KEPT[$id]:-}" ]] && continue
    warn "Still present: ${x#*|}"
    REMAINING=$((REMAINING + 1))
done
(( REMAINING == 0 )) && ok "Nothing unexpected left in $AWS_REGION."

cdx_cl_print_summary "$_STATE" "JIT VM" "$REMAINING"
print_manual_leftovers
