#!/usr/bin/env bash
# =============================================================================
# AWS JIT Database — Cleanup Script (discovery-based, state file optional)
# =============================================================================
# Finds JIT DB resources by fixed names and Cloudanix tags, prints a plan,
# asks for confirmation, deletes, then re-checks what is left. Works with or
# without .state.json; state only supplies hints. Installs done with the old
# main-branch scripts are covered too (cdx-ECSTaskRole + cdx-*Policy IAM,
# Purpose=database-iam-jit peering tag, cdx-jit-db-logs-* buckets).
#
# Never deleted:
#   - A VPC, unless its Name tag is <project>-vpc AND it has no network
#     interfaces or peerings that JIT DB did not create. Customer VPCs are
#     never tagged that way, so existing-VPC / same-account scopes keep theirs.
#   - Elastic IPs other than the ones our NAT gateway used.
#   - ECS services we did not create (a cluster still running them is kept).
#   - IAM policies still attached to something else.
#   - S3 buckets without a separate "yes" at their own prompt.
#
# Overrides (environment): PROJECT_NAME, BUCKET_NAME, SECRET_NAME, AWS_REGION
# Preview only:            ./setup.sh --cleanup --dry-run
# Called by:               setup.sh --cleanup
# =============================================================================

set +e +u   # best-effort teardown: every call checks and reports its own result

_ENV_PROJECT_NAME="${PROJECT_NAME:-}"
_ENV_BUCKET_NAME="${BUCKET_NAME:-}"
_ENV_SECRET_NAME="${SECRET_NAME:-}"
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
    AWS_REGION=$(prompt_with_default "AWS region where JIT DB was set up" "")
    [[ -z "$AWS_REGION" ]] && { error "A region is required."; exit 1; }
fi
export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"

PROJECT_NAME="${_ENV_PROJECT_NAME:-$(get_cfg PROJECT_NAME)}"; PROJECT_NAME="${PROJECT_NAME:-cdx-jit-db}"
CLUSTER_BASE="${PROJECT_NAME}-cluster"
NAMESPACE_BASE="proxysql-proxyserver"
PERMISSION_SET_NAME="$(get_cfg PERMISSION_SET_NAME)"; PERMISSION_SET_NAME="${PERMISSION_SET_NAME:-cdx-EcsSsmAccess}"

OUR_SERVICES=" proxysql proxyserver query-logging postgresql dam-server "
TASK_FAMILIES=("${PROJECT_NAME}-proxy-sql" "${PROJECT_NAME}-proxy-server"
               proxysql proxyserver-task query-logging-task dam-server-task postgresql-task)
# Current role + the role the old main-branch scripts created
ROLES=("${PROJECT_NAME}-ECSRole" "cdx-ECSTaskRole")
POLICIES=("${PROJECT_NAME}-SecretsAccess" "${PROJECT_NAME}-EFSAccess" "${PROJECT_NAME}-S3Access"
          "${PROJECT_NAME}-CloudWatchLogs" "cdx-ECSRDSAssumeRolePolicy"
          "cdx-ECSSecretsAccessPolicy" "cdx-EFSAccessPolicy" "cdx-S3AccessPolicy" "cdx-CloudWatchLogsPolicy"
          "CdxEcrPullThroughCache")

print_manual_leftovers() {
    echo ""
    warn "Not removed automatically — do these by hand if you no longer need them:"
    warn "  • SSO permission set '${PERMISSION_SET_NAME}' (Management account, IAM Identity Center)."
    warn "    Remove its account assignments first, then delete it."
    warn "  • Database account: ingress rules on your RDS security group(s) that allow the hub"
    warn "    VPC CIDR on 5432/3306, routes to the deleted peering, and the cross-account role"
    warn "    policies cdx-RDSConnectPolicy / cdx-RDSAuthTokenGenerationPolicy."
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
                info "Your last run onboarded a database through VPC peering $ONBOARD_PCX."
                if prompt_yes_no "Remove ONLY that onboarding (the peering and its routes in this account)? Answer n to tear down the whole JIT DB hub" "y"; then
                    step "Onboarded peering"
                    cdx_cl_delete_peering "$ONBOARD_PCX"
                    cdx_cl_print_summary "$_STATE" "Onboard" 0
                    print_manual_leftovers
                    exit 0
                fi
            fi
            ;;
        onboard-peered)
            info "Your last run was 'Onboard (peered)'. It created nothing in this account: it only"
            info "added ingress rules on your RDS security group. Remove those in the database account."
            if ! prompt_yes_no "Tear down the whole JIT DB hub in $AWS_REGION instead?" "n"; then
                info "Nothing removed."
                exit 0
            fi
            ;;
    esac
fi

# =============================================================================
# DISCOVERY
# =============================================================================
# Fills the D_* variables and D_ALL ("id|label" for every resource we would
# delete). Called once for the plan and again afterwards to verify.

declare -A D_CLUSTER_OURS=() D_CLUSTER_FOREIGN=() D_VPC_DECISION=() D_VPC_REASON=() D_VPC_DETAIL=() D_VPC_CIDR=()

db_discover() {
    D_ALL=(); D_CLUSTERS=(); D_NAMESPACES=(); D_EFS=(); D_SECRETS=(); D_BUCKETS=()
    D_PCX=(); D_PCX_LABEL=(); D_ROLES=(); D_POLICIES=(); D_SGS=(); D_VPCS=(); D_LOGS=()
    D_CLUSTER_OURS=(); D_CLUSTER_FOREIGN=(); D_VPC_DECISION=(); D_VPC_REASON=(); D_VPC_DETAIL=(); D_VPC_CIDR=()
    local c s ours foreign id name x line

    # ECS clusters: <project>-cluster and numbered same-account setups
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

    # Service Connect namespaces
    while read -r id name; do
        [[ -z "$id" ]] && continue
        D_NAMESPACES+=("$id"); D_ALL+=("$id|Service Connect namespace $name ($id)")
    done < <(aws servicediscovery list-namespaces --output json 2>/dev/null \
        | jq -r --arg b "$NAMESPACE_BASE" '.Namespaces[]? | select(.Name | test("^" + $b + "(-[0-9]+)?$")) | "\(.Id) \(.Name)"')

    # EFS (Name tag <project>-efs, <project>-efs-N)
    for id in $(aws efs describe-file-systems --output json 2>/dev/null \
        | jq -r --arg p "${PROJECT_NAME}-efs" '.FileSystems[]?
            | select(.LifeCycleState != "deleting" and .LifeCycleState != "deleted")
            | select(any(.Tags[]?; .Key == "Name" and (.Value | startswith($p)))) | .FileSystemId'); do
        D_EFS+=("$id"); D_ALL+=("$id|EFS $id")
    done

    # Secrets: override/state/default names + secrets tagged purpose=jit_db
    for name in $( { printf '%s\n' "$_ENV_SECRET_NAME" "$(get_cfg SECRET_NAME)" "CDX_SECRETS"
                     aws secretsmanager list-secrets --filters Key=tag-key,Values=purpose Key=tag-value,Values=jit_db \
                         --query 'SecretList[].Name' --output text 2>/dev/null | tr '\t' '\n'; } | awk 'NF && !seen[$0]++'); do
        cdx_cl_secret_exists "$name" || continue
        D_SECRETS+=("$name"); D_ALL+=("$name|Secret $name")
    done

    # S3 log buckets: override/state/default names + cdx-jit-db-logs* in this region
    for name in $( { printf '%s\n' "$_ENV_BUCKET_NAME" "$(get_cfg BUCKET_NAME)" "cdx-jit-db-logs-${ACCOUNT_ID}"
                     cdx_cl_find_buckets "cdx-jit-db-logs" "$AWS_REGION"; } | awk 'NF && !seen[$0]++'); do
        cdx_cl_bucket_region "$name" > /dev/null 2>&1 || continue
        D_BUCKETS+=("$name"); D_ALL+=("$name|S3 bucket $name")
    done

    # VPC peerings created by the hub (current + legacy tag)
    while read -r id x; do
        [[ -z "$id" ]] && continue
        D_PCX+=("$id"); D_PCX_LABEL+=("$id ($x)"); D_ALL+=("$id|VPC peering $id")
    done < <(aws ec2 describe-vpc-peering-connections \
        --filters "Name=tag:Purpose,Values=db-jit,database-iam-jit" "Name=status-code,Values=active,pending-acceptance,provisioning" \
        --output json 2>/dev/null \
        | jq -r '.VpcPeeringConnections[]? | "\(.VpcPeeringConnectionId) \(.RequesterVpcInfo.VpcId) ↔ \(.AccepterVpcInfo.VpcId) acct \(.AccepterVpcInfo.OwnerId)"')

    # IAM
    for name in "${ROLES[@]}"; do
        aws iam get-role --role-name "$name" > /dev/null 2>&1 || continue
        D_ROLES+=("$name"); D_ALL+=("$name|IAM role $name")
    done
    for name in "${POLICIES[@]}"; do
        aws iam get-policy --policy-arn "arn:aws:iam::${ACCOUNT_ID}:policy/${name}" > /dev/null 2>&1 || continue
        D_POLICIES+=("$name"); D_ALL+=("$name|IAM policy $name")
    done

    # Hub VPC(s) created by the tool, and the decision for each
    while read -r id x line; do
        [[ -z "$id" ]] && continue
        D_VPCS+=("$id"); D_VPC_CIDR[$id]="$x"; D_ALL+=("$id|VPC $id")
        local cls
        cls=$(cdx_cl_classify_vpc "$id" "${PROJECT_NAME}-" "$line" "JIT DB" "${D_PCX[@]}")
        D_VPC_DECISION[$id]="$(sed -n 1p <<< "$cls")"
        D_VPC_REASON[$id]="$(sed -n 2p <<< "$cls")"
        D_VPC_DETAIL[$id]="$(sed -n '3,$p' <<< "$cls")"
    done < <(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=${PROJECT_NAME}-vpc" --output json 2>/dev/null \
        | jq -r '.Vpcs[]? | "\(.VpcId) \(.CidrBlock) \(.Tags // [] | tojson)"')

    # Our security groups in any VPC (hub, existing customer VPC, same-account)
    while read -r id name x; do
        [[ -z "$id" ]] && continue
        D_SGS+=("$id|$name|$x"); D_ALL+=("$id|Security group $name ($id) in $x")
    done < <(aws ec2 describe-security-groups \
        --filters "Name=group-name,Values=${PROJECT_NAME}-ecs-sg,${PROJECT_NAME}-ecs-sg-*" \
        --query 'SecurityGroups[].[GroupId,GroupName,VpcId]' --output text 2>/dev/null)

    # Log groups /ecs/<project> and /ecs/<project>/...
    for name in $(aws logs describe-log-groups --log-group-name-prefix "/ecs/${PROJECT_NAME}" \
        --query 'logGroups[].logGroupName' --output text 2>/dev/null); do
        [[ "$name" == "/ecs/${PROJECT_NAME}" || "$name" == "/ecs/${PROJECT_NAME}/"* ]] || continue
        D_LOGS+=("$name"); D_ALL+=("$name|Log group $name")
    done
}

# =============================================================================
# PLAN
# =============================================================================

step "Discovering JIT DB resources"
info "Account: $ACCOUNT_ID | Region: $AWS_REGION | Project: $PROJECT_NAME | Recorded scope: ${SCOPE_MODE:-<no state file>}"
if [[ -n "$_STATE_REGION" && -n "$_ENV_REGION" && "$_STATE_REGION" != "$_ENV_REGION" ]]; then
    warn "Setup was recorded in $_STATE_REGION but this shell is set to $_ENV_REGION. Cleaning $_STATE_REGION."
fi
db_discover

for c in "${D_CLUSTERS[@]}"; do
    [[ -n "${D_CLUSTER_FOREIGN[$c]}" ]] && cdx_cl_keep "$c" "also runs services JIT DB did not create: ${D_CLUSTER_FOREIGN[$c]}"
done
for v in "${D_VPCS[@]}"; do
    [[ "${D_VPC_DECISION[$v]}" == "keep" ]] && cdx_cl_keep "$v" "${D_VPC_REASON[$v]}"
done

echo ""
echo -e "${_CLR_BOLD}Cleanup plan — $AWS_REGION${_CLR_RESET}"
if (( ${#D_ALL[@]} == 0 )); then
    info "No JIT DB resources found in account $ACCOUNT_ID, region $AWS_REGION."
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
(( ${#D_CLUSTERS[@]} )) && echo "  • Task definitions in families: ${TASK_FAMILIES[*]} (and -N variants)"
for x in "${D_NAMESPACES[@]}"; do echo "  • Service Connect namespace $x"; done
for x in "${D_EFS[@]}";        do echo "  • EFS $x (proxy data)"; done
for x in "${D_SECRETS[@]}";    do echo "  • Secret $x (permanently, no recovery window)"; done
for x in "${D_PCX_LABEL[@]}";  do echo "  • VPC peering $x, plus routes to it in this account"; done
for x in "${D_ROLES[@]}";      do echo "  • IAM role $x"; done
for x in "${D_POLICIES[@]}";   do echo "  • IAM policy $x (only if nothing else is attached)"; done
for x in "${D_SGS[@]}";        do IFS='|' read -r a b cvpc <<< "$x"; echo "  • Security group $b ($a) in $cvpc"; done
for v in "${D_VPCS[@]}"; do
    [[ "${D_VPC_DECISION[$v]}" == "delete" ]] && echo "  • VPC $v (${D_VPC_CIDR[$v]}) created by JIT DB, with its subnets, NAT gateway + its Elastic IP, IGW, route tables"
done
(( ${#D_LOGS[@]} )) && echo "  • ${#D_LOGS[@]} CloudWatch log group(s) under /ecs/${PROJECT_NAME}"
_ask_vpcs=(); for v in "${D_VPCS[@]}"; do [[ "${D_VPC_DECISION[$v]}" == "ask" ]] && _ask_vpcs+=("$v"); done
if (( ${#D_BUCKETS[@]} + ${#_ask_vpcs[@]} )); then
    echo "Will ask separately:"
    for x in "${D_BUCKETS[@]}"; do
        echo "  • S3 bucket $x (query/audit logs)$(cdx_cl_bucket_owned "$x" || echo '  — no Cloudanix tag, may not be ours')"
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
    if prompt_yes_no "Permanently delete S3 bucket $x and ALL its contents (query/audit logs)?" "n"; then
        DELETE_BUCKETS+=("$x")
    else
        cdx_cl_keep "$x" "you chose to keep the bucket"
    fi
done
for v in "${D_VPCS[@]}"; do
    if [[ "${D_VPC_DECISION[$v]}" == "ask" ]]; then
        x=$(prompt_with_default "Type $v to delete that VPC, or press Enter to keep it" "")
        if [[ "$x" == "$v" ]]; then D_VPC_DECISION[$v]="delete"; else cdx_cl_keep "$v" "no Cloudanix ownership tag; you chose to keep it"; fi
    fi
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

step "Security Groups (outside Cloudanix VPCs)"
for x in "${D_SGS[@]}"; do
    IFS='|' read -r a b cvpc <<< "$x"
    [[ -n "$cvpc" && "${D_VPC_DECISION[$cvpc]:-}" == "delete" ]] && continue   # removed with the VPC below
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
db_discover
REMAINING=0
for x in "${D_ALL[@]}"; do
    id="${x%%|*}"
    [[ -n "${CDX_CL_KEPT[$id]:-}" ]] && continue
    warn "Still present: ${x#*|}"
    REMAINING=$((REMAINING + 1))
done
(( REMAINING == 0 )) && ok "Nothing unexpected left in $AWS_REGION."

cdx_cl_print_summary "$_STATE" "JIT DB" "$REMAINING"
print_manual_leftovers
