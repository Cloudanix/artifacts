#!/usr/bin/env bash
# =============================================================================
# AWS JIT EKS — Cleanup Script (discovery-based, state file optional)
# =============================================================================
# Finds JIT EKS resources by fixed names and Cloudanix tags, prints a plan,
# asks for confirmation, deletes, then re-checks what is left. Works with or
# without .state.json; state only supplies hints.
#
# Fixed names (current setup):
#   ECS service / task family : cdx-jit-k8s-bastion
#   IAM role                  : cdx-jit-k8s-bastion-ECSRole
#   Security group            : cdx-jit-k8s-hub-bastion-sg
#   Log group                 : /ecs/cdx-jit-k8s/bastion
#   Hub VPC (new-vpc)         : tag Name=cdx-jit-k8s-hub-vpc
#   Peering                   : tag Purpose=eks-jit
# Old main-branch setup (bastion on EC2):
#   EC2 instance              : tag Name=cdx-jit-k8s-hub-bastion
#   IAM role / profile        : cdx-jit-k8s-hub-bastion-role / -profile
#
# Never deleted:
#   - A VPC, unless its Name tag is cdx-jit-k8s-hub-vpc AND it has no network
#     interfaces or peerings JIT EKS did not create. In existing-VPC scope only
#     the bastion SG is removed from your VPC.
#   - Elastic IPs other than the one our NAT gateway used.
#   - A JIT DB/VM ECS cluster the bastion was reusing, unless it is now empty.
#
# Overrides (environment): AWS_REGION
# Preview only:            ./setup.sh --cleanup --dry-run
# Called by:               setup.sh --cleanup
# =============================================================================

set +e +u   # best-effort teardown: every call checks and reports its own result

_ENV_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
DRY_RUN="${CDX_CL_DRY_RUN:-false}"

_STATE="${STATE_FILE:-}"
get_cfg() { [[ -f "$_STATE" ]] && jq -r --arg k "$1" '.config[$k] // ""' "$_STATE" 2>/dev/null || echo ""; }
get_out() { [[ -f "$_STATE" ]] && jq -r --arg k "$1" '[.steps[]?|select(.status=="complete")|.outputs//{}|to_entries[]]|.[]|select(.key==$k)|.value' "$_STATE" 2>/dev/null | tail -1 || echo ""; }
SCOPE_MODE=""; [[ -f "$_STATE" ]] && SCOPE_MODE="$(jq -r '.scope_mode // ""' "$_STATE" 2>/dev/null)"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null)
if [[ -z "$ACCOUNT_ID" || "$ACCOUNT_ID" == "None" ]]; then
    error "Cannot call AWS (sts get-caller-identity failed). Check your credentials and try again."
    exit 1
fi
_STATE_REGION="$(get_cfg AWS_REGION)"
AWS_REGION="$(cdx_cl_resolve_region "$_STATE_REGION")"
if [[ -z "$AWS_REGION" ]]; then
    AWS_REGION=$(prompt_with_default "AWS region where JIT EKS was set up" "")
    [[ -z "$AWS_REGION" ]] && { error "A region is required."; exit 1; }
fi
export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"

SG_NAME="cdx-jit-k8s-hub-bastion-sg"
SG_PREFIX="cdx-jit-k8s-"
ROLES=("cdx-jit-k8s-bastion-ECSRole" "cdx-jit-k8s-hub-bastion-role")
LEGACY_PROFILE="cdx-jit-k8s-hub-bastion-profile"
LEGACY_INSTANCE_NAME="cdx-jit-k8s-hub-bastion"
LOG_GROUP="/ecs/cdx-jit-k8s/bastion"
SERVICE_NAME="cdx-jit-k8s-bastion"
TASK_FAMILY="cdx-jit-k8s-bastion"
VPC_NAME="cdx-jit-k8s-hub-vpc"
PERMISSION_SETS=(AmazonEKSAdminPolicy AmazonEKSClusterAdminPolicy AmazonEKSAdminViewPolicy AmazonEKSEditPolicy AmazonEKSViewPolicy)
PS_DELETED=false

print_manual_leftovers() {
    echo ""
    warn "Not removed automatically — do these by hand if you no longer need them:"
    [[ "$PS_DELETED" == "true" ]] || {
    warn "  • SSO permission sets in the Management account (IAM Identity Center):"
    warn "    ${PERMISSION_SETS[*]}."
    warn "    Remove their account assignments first, then delete any that are unused."; }
    warn "  • Policy CdxCreateJitEKSPermission attached to the Cloudanix cross-account role."
    warn "  • In the EKS account(s): the ingress rule on the cluster security group that allows the"
    warn "    hub CIDR on 443, and routes to the deleted peering (cross-account only)."
}

# =============================================================================
# ONBOARD-CLUSTER scope: offer to undo only the onboarding
# =============================================================================

if [[ "$DRY_RUN" != "true" && "$SCOPE_MODE" == "onboard-cluster" ]]; then
    ONBOARD_PCX="$(get_out PEERING_CONNECTION_ID)"
    if [[ -n "$ONBOARD_PCX" && "$ONBOARD_PCX" != "null" ]]; then
        info "Your last run onboarded an EKS cluster through VPC peering $ONBOARD_PCX."
        if prompt_yes_no "Remove ONLY that onboarding (the peering and its routes in this account)? Answer n to tear down the whole JIT EKS hub" "y"; then
            step "Onboarded peering"
            cdx_cl_delete_peering "$ONBOARD_PCX"
            cdx_cl_print_summary "$_STATE" "Onboard" 0
            exit 0
        fi
    else
        warn "State says 'onboard-cluster' but has no peering ID. Continuing with a full teardown plan."
    fi
fi

# =============================================================================
# DISCOVERY
# =============================================================================

declare -A D_VPC_DECISION=() D_VPC_REASON=() D_VPC_DETAIL=() D_VPC_CIDR=()

eks_discover() {
    D_ALL=(); D_SVC_CLUSTERS=(); D_EMPTY_CLUSTERS=(); D_INSTANCES=(); D_FOREIGN_INSTANCES=()
    D_PCX=(); D_PCX_LABEL=(); D_ROLES=(); D_SGS=(); D_VPCS=(); D_LOG=""; D_PROFILE=""
    D_VPC_DECISION=(); D_VPC_REASON=(); D_VPC_DETAIL=(); D_VPC_CIDR=()
    local c id x line cls tags n

    # Clusters running the bastion service (it may reuse a JIT DB/VM cluster),
    # plus our own clusters that are already empty.
    for c in $(aws ecs list-clusters --query 'clusterArns' --output text 2>/dev/null | tr '\t' '\n' | awk -F/ 'NF{print $NF}'); do
        x=$(aws ecs describe-services --cluster "$c" --services "$SERVICE_NAME" \
            --query 'services[?status==`ACTIVE`].serviceName | [0]' --output text 2>/dev/null)
        if [[ "$x" == "$SERVICE_NAME" ]]; then
            D_SVC_CLUSTERS+=("$c"); D_ALL+=("$c/$SERVICE_NAME|ECS service $c/$SERVICE_NAME")
        elif [[ "$c" == cdx-jit-k8s-* ]]; then
            n=$(cdx_cl_cluster_services "$c" | grep -c .)
            [[ "$n" == "0" ]] && { D_EMPTY_CLUSTERS+=("$c"); D_ALL+=("$c|ECS cluster $c"); }
        fi
    done

    # Old main-branch bastion: an EC2 instance
    while read -r id x tags; do
        [[ -z "$id" ]] && continue
        if cdx_cl_tags_owned "$tags"; then
            D_INSTANCES+=("$id"); D_ALL+=("$id|EC2 bastion instance $id ($x)")
        else
            D_FOREIGN_INSTANCES+=("$id")
        fi
    done < <(aws ec2 describe-instances --filters "Name=tag:Name,Values=$LEGACY_INSTANCE_NAME" \
                 "Name=instance-state-name,Values=pending,running,stopping,stopped" --output json 2>/dev/null \
             | jq -r '.Reservations[]?.Instances[]? | "\(.InstanceId) \(.State.Name) \(.Tags // [] | tojson)"')

    while read -r id x; do
        [[ -z "$id" ]] && continue
        D_PCX+=("$id"); D_PCX_LABEL+=("$id ($x)"); D_ALL+=("$id|VPC peering $id")
    done < <(aws ec2 describe-vpc-peering-connections \
        --filters "Name=tag:Purpose,Values=eks-jit" "Name=status-code,Values=active,pending-acceptance,provisioning" --output json 2>/dev/null \
        | jq -r '.VpcPeeringConnections[]? | "\(.VpcPeeringConnectionId) \(.RequesterVpcInfo.VpcId) ↔ \(.AccepterVpcInfo.VpcId) acct \(.AccepterVpcInfo.OwnerId)"')

    for x in "${ROLES[@]}"; do
        aws iam get-role --role-name "$x" > /dev/null 2>&1 || continue
        D_ROLES+=("$x"); D_ALL+=("$x|IAM role $x")
    done
    if aws iam get-instance-profile --instance-profile-name "$LEGACY_PROFILE" > /dev/null 2>&1; then
        D_PROFILE="$LEGACY_PROFILE"; D_ALL+=("$LEGACY_PROFILE|Instance profile $LEGACY_PROFILE")
    fi

    if [[ "$(aws logs describe-log-groups --log-group-name-prefix "$LOG_GROUP" \
        --query 'logGroups[0].logGroupName' --output text 2>/dev/null)" == "$LOG_GROUP" ]]; then
        D_LOG="$LOG_GROUP"; D_ALL+=("$LOG_GROUP|Log group $LOG_GROUP")
    fi

    while read -r id x line; do
        [[ -z "$id" ]] && continue
        D_VPCS+=("$id"); D_VPC_CIDR[$id]="$x"; D_ALL+=("$id|VPC $id")
        cls=$(cdx_cl_classify_vpc "$id" "$SG_PREFIX" "$line" "JIT EKS" "${D_PCX[@]}")
        D_VPC_DECISION[$id]="$(sed -n 1p <<< "$cls")"
        D_VPC_REASON[$id]="$(sed -n 2p <<< "$cls")"
        D_VPC_DETAIL[$id]="$(sed -n '3,$p' <<< "$cls")"
    done < <(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=$VPC_NAME" --output json 2>/dev/null \
        | jq -r '.Vpcs[]? | "\(.VpcId) \(.CidrBlock) \(.Tags // [] | tojson)"')

    while read -r id x; do
        [[ -z "$id" ]] && continue
        D_SGS+=("$id|$x"); D_ALL+=("$id|Security group $SG_NAME ($id) in $x")
    done < <(aws ec2 describe-security-groups --filters "Name=group-name,Values=$SG_NAME" \
        --query 'SecurityGroups[].[GroupId,VpcId]' --output text 2>/dev/null)
}

# A cluster we may delete after removing the bastion: our own, or a JIT DB/VM
# cluster that the bastion reused and that has nothing else left in it.
cluster_deletable() {
    [[ "$1" == cdx-jit-k8s-* || "$1" =~ ^cdx-jit-(db|vm)-cluster(-[0-9]+)?$ ]] || return 1
    [[ "$(cdx_cl_cluster_services "$1" | grep -c .)" == "0" ]]
}

# =============================================================================
# PLAN
# =============================================================================

step "Discovering JIT EKS resources"
info "Account: $ACCOUNT_ID | Region: $AWS_REGION | Recorded scope: ${SCOPE_MODE:-<no state file>}"
if [[ -n "$_STATE_REGION" && -n "$_ENV_REGION" && "$_STATE_REGION" != "$_ENV_REGION" ]]; then
    warn "Setup was recorded in $_STATE_REGION but this shell is set to $_ENV_REGION. Cleaning $_STATE_REGION."
fi
eks_discover
for v in "${D_VPCS[@]}"; do
    [[ "${D_VPC_DECISION[$v]}" == "keep" ]] && cdx_cl_keep "$v" "${D_VPC_REASON[$v]}"
done

echo ""
echo -e "${_CLR_BOLD}Cleanup plan — $AWS_REGION${_CLR_RESET}"
if (( ${#D_ALL[@]} == 0 )); then
    info "No JIT EKS resources found in account $ACCOUNT_ID, region $AWS_REGION."
    info "If you set up in another region, re-run with AWS_REGION=<region>."
    print_manual_leftovers
    exit 0
fi
echo "Will delete:"
for c in "${D_SVC_CLUSTERS[@]}"; do
    if [[ "$c" == cdx-jit-k8s-* ]]; then
        echo "  • Bastion service $SERVICE_NAME and cluster $c (cluster only if nothing else runs in it)"
    else
        echo "  • Bastion service $SERVICE_NAME in reused cluster $c (cluster deleted only if it is then empty)"
    fi
done
for c in "${D_EMPTY_CLUSTERS[@]}";  do echo "  • Empty ECS cluster $c"; done
for x in "${D_INSTANCES[@]}";       do echo "  • EC2 bastion instance $x (old main-branch setup) — terminated"; done
echo "  • Task definitions in family $TASK_FAMILY"
for x in "${D_PCX_LABEL[@]}";       do echo "  • VPC peering $x, plus routes to it in this account"; done
for x in "${D_ROLES[@]}";           do echo "  • IAM role $x"; done
[[ -n "$D_PROFILE" ]] &&               echo "  • Instance profile $D_PROFILE"
for x in "${D_SGS[@]}";             do IFS='|' read -r a b <<< "$x"; echo "  • Security group $SG_NAME ($a) in $b"; done
for v in "${D_VPCS[@]}"; do
    [[ "${D_VPC_DECISION[$v]}" == "delete" ]] && echo "  • VPC $v (${D_VPC_CIDR[$v]}) created by JIT EKS, with its subnets, NAT gateway + its Elastic IP, IGW, route tables"
done
[[ -n "$D_LOG" ]] &&                   echo "  • Log group $D_LOG"
_ask_vpcs=(); for v in "${D_VPCS[@]}"; do [[ "${D_VPC_DECISION[$v]}" == "ask" ]] && _ask_vpcs+=("$v"); done
if (( ${#_ask_vpcs[@]} )); then
    echo "Will ask separately:"
    for v in "${_ask_vpcs[@]}"; do echo "  • VPC $v (${D_VPC_CIDR[$v]}) — ${D_VPC_REASON[$v]} (you will be asked to type the VPC ID)"; done
fi
for v in "${D_VPCS[@]}"; do
    [[ "${D_VPC_DECISION[$v]}" == "keep" ]] \
        && { echo "Will KEEP VPC $v (${D_VPC_CIDR[$v]}) — it ${D_VPC_REASON[$v]}:"; sed 's/^/      /' <<< "${D_VPC_DETAIL[$v]}"; }
done
for x in "${D_FOREIGN_INSTANCES[@]}"; do
    echo "Will KEEP EC2 instance $x — it is named $LEGACY_INSTANCE_NAME but has no Cloudanix tag"
    cdx_cl_keep "$x" "named $LEGACY_INSTANCE_NAME but has no Cloudanix tag"
done
echo "Never touched: VPCs you created, their subnets/route tables/NAT/IGW, and any other Elastic IP."
echo ""

if [[ "$DRY_RUN" == "true" ]]; then
    info "Dry run — nothing was deleted. Run ./setup.sh --cleanup to apply this plan."
    [[ "$SCOPE_MODE" == "onboard-cluster" ]] && info "Your last run was 'onboard-cluster'; a real run first offers to undo only that onboarding."
    exit 0
fi
if ! prompt_yes_no "Delete the resources listed above from account $ACCOUNT_ID ($AWS_REGION)?" "n"; then
    info "Cleanup cancelled. Nothing was deleted."
    exit 0
fi
for v in "${_ask_vpcs[@]}"; do
    x=$(prompt_with_default "Type $v to delete that VPC, or press Enter to keep it" "")
    if [[ "$x" == "$v" ]]; then D_VPC_DECISION[$v]="delete"; else cdx_cl_keep "$v" "no Cloudanix ownership tag; you chose to keep it"; fi
done

# =============================================================================
# DELETE
# =============================================================================

step "VPC Peering"
for x in "${D_PCX[@]}"; do cdx_cl_delete_peering "$x"; done

step "Bastion"
for c in "${D_SVC_CLUSTERS[@]}"; do cdx_cl_delete_services "$c" "$SERVICE_NAME"; done
if (( ${#D_INSTANCES[@]} )); then
    cdx_cl_run "EC2 bastion termination started: ${D_INSTANCES[*]}" aws ec2 terminate-instances --instance-ids "${D_INSTANCES[@]}"
    info "Waiting for the EC2 bastion to terminate..."
    aws ec2 wait instance-terminated --instance-ids "${D_INSTANCES[@]}" 2>/dev/null \
        || warn "EC2 bastion not terminated yet; later steps retry while its network interface is in use."
fi
cdx_cl_deregister_task_families "$TASK_FAMILY"

step "ECS Cluster"
for c in "${D_SVC_CLUSTERS[@]}" "${D_EMPTY_CLUSTERS[@]}"; do
    if cluster_deletable "$c"; then
        cdx_cl_run_retry 8 15 "ECS cluster deleted: $c" aws ecs delete-cluster --cluster "$c"
    else
        info "Kept cluster $c — it is shared with JIT DB/VM or still runs other services"
        cdx_cl_keep "$c" "shared cluster still in use"
    fi
done

step "CloudWatch Log Group"
[[ -n "$D_LOG" ]] && cdx_cl_run "Log group deleted: $D_LOG" aws logs delete-log-group --log-group-name "$D_LOG"

step "IAM"
for x in "${D_ROLES[@]}"; do cdx_cl_delete_role "$x"; done
[[ -n "$D_PROFILE" ]] && cdx_cl_delete_instance_profile "$D_PROFILE"

step "Bastion Security Group (outside the Cloudanix hub VPC)"
for x in "${D_SGS[@]}"; do
    IFS='|' read -r a cvpc <<< "$x"
    [[ -n "$cvpc" && "${D_VPC_DECISION[$cvpc]:-}" == "delete" ]] && continue   # removed with the VPC below
    cdx_cl_delete_sg "$a" "$SG_NAME"
done

for v in "${D_VPCS[@]}"; do
    [[ "${D_VPC_DECISION[$v]}" == "delete" ]] && cdx_cl_teardown_vpc "$v" "$SG_PREFIX"
done

# =============================================================================
# SSO PERMISSION SETS (only from the Management / delegated admin account)
# =============================================================================

SSO_INSTANCE_ARN=$(aws sso-admin list-instances --query "Instances[0].InstanceArn" --output text 2>/dev/null)
if [[ -n "$SSO_INSTANCE_ARN" && "$SSO_INSTANCE_ARN" != "None" ]]; then
    step "SSO Permission Sets"
    if prompt_yes_no "Delete the 5 EKS SSO permission sets? (other setups may use them)" "n"; then
        PS_DELETED=true
        declare -A _PS_ARN=()
        for arn in $(aws sso-admin list-permission-sets --instance-arn "$SSO_INSTANCE_ARN" \
            --query 'PermissionSets' --output text 2>/dev/null); do
            nm=$(aws sso-admin describe-permission-set --instance-arn "$SSO_INSTANCE_ARN" \
                --permission-set-arn "$arn" --query 'PermissionSet.Name' --output text 2>/dev/null)
            _PS_ARN[$nm]="$arn"
        done
        for PS_NAME in "${PERMISSION_SETS[@]}"; do
            [[ -z "${_PS_ARN[$PS_NAME]:-}" ]] && continue
            if ! cdx_cl_run "Permission set deleted: $PS_NAME" aws sso-admin delete-permission-set \
                --instance-arn "$SSO_INSTANCE_ARN" --permission-set-arn "${_PS_ARN[$PS_NAME]}"; then
                PS_DELETED=false
                CDX_CL_NOTES+=("Permission set $PS_NAME is probably still assigned to accounts. Remove its account assignments in IAM Identity Center, then delete it.")
            fi
        done
    else
        info "Left permission sets in place"
    fi
fi

# =============================================================================
# VERIFY
# =============================================================================

step "Verifying"
eks_discover
REMAINING=0
for x in "${D_ALL[@]}"; do
    id="${x%%|*}"
    [[ -n "${CDX_CL_KEPT[$id]:-}" ]] && continue
    warn "Still present: ${x#*|}"
    REMAINING=$((REMAINING + 1))
done
(( REMAINING == 0 )) && ok "Nothing unexpected left in $AWS_REGION."

cdx_cl_print_summary "$_STATE" "JIT EKS" "$REMAINING"
print_manual_leftovers
