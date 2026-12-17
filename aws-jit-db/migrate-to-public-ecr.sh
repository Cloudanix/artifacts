#!/usr/bin/env bash
# =============================================================================
# Switch an existing JIT Database install from private ECR copies to the
# public ECR pull-through cache, then roll one image tag.
# =============================================================================
# Share this file on its own. It does not need the rest of the setup repo.
#
# Run it with credentials for the JIT workload account (the account that owns
# the ECS cluster):
#
#   bash migrate-to-public-ecr.sh
#
# What it changes
#   - Creates an ECR pull-through cache rule (prefix cdx-ecr -> public.ecr.aws)
#     if that rule is not already there.
#   - Attaches the pull-through IAM policy to each task execution role.
#   - Imports the chosen tag into the cache (this is the pull).
#   - Registers a new revision of each task definition. Only the image URI
#     changes. Environment, secrets, CPU, memory, and volumes stay as they are.
#   - Updates the ECS services and waits until they are stable.
#
# Services (all five when they are running):
#   proxyserver, proxysql, dam-server, postgresql, query-logging
#   query-logging is the logging manager.
#
# Private copies look like:
#   <account>.dkr.ecr.<region>.amazonaws.com/cloudanix/ecr-aws-jit-proxy-server:<tag>
# After this script they look like:
#   <account>.dkr.ecr.<region>.amazonaws.com/cdx-ecr/e7l2l5s1/cloudanix/aws-jit-proxy-server:<tag>
#
# Proxy server, proxy SQL, and the logging manager are published together.
# DAM and Postgres are published as their own tags. The script asks for both.
#
# Requires: bash 4+, aws, jq. Does not use Docker.
# =============================================================================
set -euo pipefail

if [[ "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "This script needs bash 4 or newer. On macOS: brew install bash, then run it with that bash." >&2
    exit 1
fi

export AWS_PAGER=""

# Same public registry and cache prefix the current installer uses.
PUBLIC_ALIAS="e7l2l5s1"
PUBLIC_HOST="public.ecr.aws"
PTC_PREFIX="cdx-ecr"
SERVICE_NAME_RE='^(proxysql|proxyserver|query-logging|postgresql|dam-server)(-[0-9]+)?$'

if [[ -t 1 ]]; then
    C_RED=$'\033[0;31m'
    C_GREEN=$'\033[0;32m'
    C_YELLOW=$'\033[0;33m'
    C_CYAN=$'\033[0;36m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_OFF=$'\033[0m'
else
    C_RED="" C_GREEN="" C_YELLOW="" C_CYAN="" C_BOLD="" C_DIM="" C_OFF=""
fi

ts() { date '+%H:%M:%S'; }
ok()    { echo -e "${C_DIM}[$(ts)]${C_OFF} ${C_GREEN}[OK]${C_OFF} $*"; }
info()  { echo -e "${C_DIM}[$(ts)]${C_OFF} ${C_CYAN}[INFO]${C_OFF} $*"; }
warn()  { echo -e "${C_DIM}[$(ts)]${C_OFF} ${C_YELLOW}[WARN]${C_OFF} $*"; }
error() { echo -e "${C_DIM}[$(ts)]${C_OFF} ${C_RED}[ERROR]${C_OFF} $*" >&2; }
step()  { echo ""; echo -e "${C_DIM}[$(ts)]${C_OFF} ${C_BOLD}${C_CYAN}[STEP]${C_OFF} ${C_BOLD}━━━ $* ━━━${C_OFF}"; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/cdx-ptc.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

for cmd in aws jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        error "Missing required tool: $cmd"
        exit 1
    fi
done

valid_tag() {
    local value="$1"
    [[ "$value" == "latest" ]] || [[ "$value" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.-]+)?$ ]]
}

# Sets REPLY_TAG. Logs stay on the terminal, so the tag is not captured with them.
prompt_tag() {
    local prompt="$1" value=""
    while true; do
        read -erp "$prompt " value
        value=$(printf '%s' "$value" | tr -d '[:space:]')
        if valid_tag "$value"; then
            REPLY_TAG="$value"
            return 0
        fi
        warn "Enter 'latest' or a version such as v0.3.30 or v0.3.27."
    done
}

prompt_yes_no() {
    local prompt="$1" default_value="${2:-n}" yn="" attempts=0
    while true; do
        read -erp "$prompt (y/n) [$default_value]: " yn
        yn="${yn:-$default_value}"
        case "$yn" in
            [Yy]*) return 0 ;;
            [Nn]*) return 1 ;;
            *)
                attempts=$((attempts + 1))
                if [[ "$attempts" -ge 3 ]]; then
                    error "Too many invalid attempts."
                    return 1
                fi
                warn "Please answer y or n."
                ;;
        esac
    done
}

service_base() {
    printf '%s' "$1" | sed -E 's/-[0-9]+$//'
}

# Container / service base name -> public image short name.
short_for() {
    case "$1" in
        proxysql) printf '%s' "proxy-sql" ;;
        proxyserver) printf '%s' "proxy-server" ;;
        query-logging|postgresql|dam-server) printf '%s' "$1" ;;
        *) return 1 ;;
    esac
}

friendly() {
    case "$(service_base "$1")" in
        proxyserver) printf '%s' "proxy server" ;;
        proxysql) printf '%s' "proxy SQL" ;;
        query-logging) printf '%s' "logging manager" ;;
        dam-server) printf '%s' "DAM" ;;
        postgresql) printf '%s' "Postgres" ;;
        *) printf '%s' "$1" ;;
    esac
}

is_core() {
    case "$(service_base "$1")" in
        proxysql|proxyserver|query-logging) return 0 ;;
        *) return 1 ;;
    esac
}

is_dam() {
    case "$(service_base "$1")" in
        postgresql|dam-server) return 0 ;;
        *) return 1 ;;
    esac
}

tag_for_service() {
    if is_dam "$1"; then
        printf '%s' "$DAM_TAG"
    else
        printf '%s' "$CORE_TAG"
    fi
}

cache_repo() {
    # <prefix>/<public alias>/cloudanix/aws-jit-<short>
    printf '%s/%s/cloudanix/aws-jit-%s' "$PTC_PREFIX" "$PUBLIC_ALIAS" "$1"
}

image_uri() {
    local short="$1" tag="$2"
    printf '%s.dkr.ecr.%s.amazonaws.com/%s:%s' \
        "$ACCOUNT_ID" "$AWS_REGION" "$(cache_repo "$short")" "$tag"
}

# -----------------------------------------------------------------------------
# Account and region
# -----------------------------------------------------------------------------

step "AWS account"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo "")
if [[ -z "$ACCOUNT_ID" || "$ACCOUNT_ID" == "None" ]]; then
    error "Current AWS credentials are not valid. Use the JIT workload account, then re-run."
    exit 1
fi

default_region="${AWS_REGION:-}"
if [[ -z "$default_region" ]]; then
    default_region=$(aws configure get region 2>/dev/null || true)
fi
[[ -z "$default_region" ]] && default_region="us-east-1"

while true; do
    read -erp "AWS Region [$default_region]: " AWS_REGION
    AWS_REGION="${AWS_REGION:-$default_region}"
    if [[ "$AWS_REGION" =~ ^[a-z]{2}(-[a-z0-9]+)+-[0-9]+$ ]]; then
        break
    fi
    warn "That does not look like a region (example: us-east-1)."
done
export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"
info "Account: $ACCOUNT_ID | Region: $AWS_REGION"

# -----------------------------------------------------------------------------
# Find the five services
# -----------------------------------------------------------------------------

ecs_list_clusters() {
    local token="" page
    while true; do
        if [[ -n "$token" ]]; then
            page=$(aws ecs list-clusters --no-paginate --next-token "$token" --output json)
        else
            page=$(aws ecs list-clusters --no-paginate --output json)
        fi
        echo "$page" | jq -r '.clusterArns[]?'
        token=$(echo "$page" | jq -r '.nextToken // empty')
        [[ -z "$token" ]] && break
    done
}

ecs_list_services() {
    local cluster="$1" token="" page
    while true; do
        if [[ -n "$token" ]]; then
            page=$(aws ecs list-services --no-paginate --cluster "$cluster" --next-token "$token" --output json)
        else
            page=$(aws ecs list-services --no-paginate --cluster "$cluster" --output json)
        fi
        echo "$page" | jq -r '.serviceArns[]?'
        token=$(echo "$page" | jq -r '.nextToken // empty')
        [[ -z "$token" ]] && break
    done
}

step "Discover ECS services"

CLUSTERS=()
SERVICES=()
IMAGES=()
TASKDEFS=()
ROLES=()

clusters_text=$(ecs_list_clusters) || {
    error "Could not list ECS clusters in $AWS_REGION."
    exit 1
}

while IFS= read -r cluster_arn; do
    [[ -z "$cluster_arn" ]] && continue
    cluster="${cluster_arn##*/}"
    status=$(aws ecs describe-clusters --clusters "$cluster" \
        --query 'clusters[0].status' --output text 2>/dev/null || echo "")
    [[ "$status" != "ACTIVE" ]] && continue

    services_text=$(ecs_list_services "$cluster") || {
        error "Could not list services in cluster $cluster."
        exit 1
    }
    while IFS= read -r service_arn; do
        [[ -z "$service_arn" ]] && continue
        service="${service_arn##*/}"
        [[ "$service" =~ $SERVICE_NAME_RE ]] || continue

        svc_json=$(aws ecs describe-services --cluster "$cluster" --services "$service" \
            --query 'services[0].{status:status,task:taskDefinition}' --output json 2>/dev/null || echo '{}')
        svc_status=$(echo "$svc_json" | jq -r '.status // empty')
        taskdef=$(echo "$svc_json" | jq -r '.task // empty')
        if [[ "$svc_status" != "ACTIVE" || -z "$taskdef" || "$taskdef" == "null" ]]; then
            warn "Skipping $cluster/$service — service is not active."
            continue
        fi

        described=$(aws ecs describe-task-definition --task-definition "$taskdef" --output json)
        base=$(service_base "$service")
        image=$(echo "$described" | jq -r --arg base "$base" '
            def base: if test("-[0-9]+$") then sub("-[0-9]+$"; "") else . end;
            [ .taskDefinition.containerDefinitions[]
              | select(.name == $base or ((.name | base) == $base))
              | .image ] | first // empty
        ')
        if [[ -z "$image" ]]; then
            warn "Skipping $cluster/$service — no matching container on the task."
            continue
        fi
        role_arn=$(echo "$described" | jq -r '.taskDefinition.executionRoleArn // empty')
        role_name="${role_arn##*/}"

        CLUSTERS+=("$cluster")
        SERVICES+=("$service")
        IMAGES+=("$image")
        TASKDEFS+=("$taskdef")
        ROLES+=("$role_name")
    done <<< "$services_text"
done <<< "$clusters_text"

COUNT=${#SERVICES[@]}
if [[ "$COUNT" -eq 0 ]]; then
    error "No JIT Database services in $AWS_REGION."
    error "Expected: proxyserver, proxysql, dam-server, postgresql, query-logging."
    exit 1
fi

info "Found $COUNT service(s)."
echo ""
for i in "${!SERVICES[@]}"; do
    printf '  %s / %s  (%s)\n' "${CLUSTERS[$i]}" "${SERVICES[$i]}" "$(friendly "${SERVICES[$i]}")"
    printf '      %s\n' "${IMAGES[$i]}"
done

MISSING=()
for name in proxysql proxyserver query-logging postgresql dam-server; do
    found=false
    for svc in "${SERVICES[@]}"; do
        [[ "$(service_base "$svc")" == "$name" ]] && found=true && break
    done
    [[ "$found" == false ]] && MISSING+=("$name")
done
if [[ ${#MISSING[@]} -gt 0 ]]; then
    echo ""
    warn "These services were not found: ${MISSING[*]}"
    warn "proxy server, proxy SQL, DAM, Postgres, and the logging manager are the full set."
    if ! prompt_yes_no "Continue with the services listed above?" "n"; then
        info "Cancelled. Nothing was changed."
        exit 0
    fi
fi

# -----------------------------------------------------------------------------
# Tags. Core images and DAM images are published on separate version lines.
# -----------------------------------------------------------------------------

step "Image tag"
HAS_CORE=false
HAS_DAM=false
for svc in "${SERVICES[@]}"; do
    is_core "$svc" && HAS_CORE=true
    is_dam "$svc" && HAS_DAM=true
done

CORE_TAG=""
DAM_TAG=""
if [[ "$HAS_CORE" == true ]]; then
    echo ""
    info "Tag for proxy server, proxy SQL, and the logging manager (query-logging)."
    prompt_tag "Image tag (example: v0.3.30):"
    CORE_TAG="$REPLY_TAG"
fi
if [[ "$HAS_DAM" == true ]]; then
    echo ""
    info "Tag for DAM and Postgres. These two images are published separately from the other three."
    if [[ -n "$CORE_TAG" ]]; then
        read -erp "DAM and Postgres tag [$CORE_TAG]: " DAM_TAG
        DAM_TAG=$(printf '%s' "$DAM_TAG" | tr -d '[:space:]')
        DAM_TAG="${DAM_TAG:-$CORE_TAG}"
        if ! valid_tag "$DAM_TAG"; then
            error "Invalid tag: $DAM_TAG"
            exit 1
        fi
    else
        prompt_tag "DAM and Postgres tag (example: v0.3.27):"
        DAM_TAG="$REPLY_TAG"
    fi
fi

# -----------------------------------------------------------------------------
# Review
# -----------------------------------------------------------------------------

step "Review"
echo ""
info "Account: $ACCOUNT_ID | Region: $AWS_REGION"
[[ -n "$CORE_TAG" ]] && info "Proxy server, proxy SQL, logging manager: $CORE_TAG"
[[ -n "$DAM_TAG" ]] && info "DAM and Postgres: $DAM_TAG"
echo ""
for i in "${!SERVICES[@]}"; do
    short=$(short_for "$(service_base "${SERVICES[$i]}")")
    tag=$(tag_for_service "${SERVICES[$i]}")
    printf '  %s / %s (%s)\n' "${CLUSTERS[$i]}" "${SERVICES[$i]}" "$(friendly "${SERVICES[$i]}")"
    printf '    now:  %s\n' "${IMAGES[$i]}"
    printf '    next: %s\n' "$(image_uri "$short" "$tag")"
done
echo ""
info "Postgres is rolled first. The other services roll after Postgres is stable."
echo ""
if ! prompt_yes_no "Create the pull-through cache, import these images, and roll the services?" "n"; then
    info "Cancelled. Nothing was changed."
    exit 0
fi

# -----------------------------------------------------------------------------
# Pull-through cache rule
# -----------------------------------------------------------------------------

step "Pull-through cache"
if aws ecr describe-pull-through-cache-rules --region "$AWS_REGION" \
    --ecr-repository-prefixes "$PTC_PREFIX" >/dev/null 2>&1; then
    ok "Pull-through cache rule already exists: ${PTC_PREFIX} -> ${PUBLIC_HOST}"
else
    if aws ecr create-pull-through-cache-rule --region "$AWS_REGION" \
        --ecr-repository-prefix "$PTC_PREFIX" \
        --upstream-registry-url "$PUBLIC_HOST" >/dev/null 2>"$WORK/ptc-err"; then
        ok "Pull-through cache rule created: ${PTC_PREFIX} -> ${PUBLIC_HOST}"
    elif aws ecr describe-pull-through-cache-rules --region "$AWS_REGION" \
        --ecr-repository-prefixes "$PTC_PREFIX" >/dev/null 2>&1; then
        ok "Pull-through cache rule already exists: ${PTC_PREFIX} -> ${PUBLIC_HOST}"
    else
        cat "$WORK/ptc-err" >&2
        error "Could not create the pull-through cache rule for prefix ${PTC_PREFIX}."
        error "The caller needs ecr:CreatePullThroughCacheRule in $AWS_REGION."
        error "No task definitions were changed."
        exit 1
    fi
fi

# -----------------------------------------------------------------------------
# IAM on each task execution role, so later pulls can fill the cache too
# -----------------------------------------------------------------------------

step "Execution role permissions"
POLICY_NAME="CdxEcrPullThroughCache"
POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"
POLICY_DOC='{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Sid": "CdxEcrPullThroughCache",
            "Effect": "Allow",
            "Action": [
                "ecr:GetAuthorizationToken",
                "ecr:BatchCheckLayerAvailability",
                "ecr:GetDownloadUrlForLayer",
                "ecr:BatchGetImage",
                "ecr:BatchImportUpstreamImage",
                "ecr:CreateRepository",
                "ecr:TagResource"
            ],
            "Resource": "*"
        }
    ]
}'

if aws iam get-policy --policy-arn "$POLICY_ARN" >/dev/null 2>&1; then
    ok "IAM policy already exists: $POLICY_NAME"
elif aws iam create-policy --policy-name "$POLICY_NAME" \
    --description "Allows ECS to pull images via the Cloudanix ECR pull-through cache" \
    --policy-document "$POLICY_DOC" >/dev/null 2>"$WORK/iam-err"; then
    ok "IAM policy created: $POLICY_NAME"
else
    cat "$WORK/iam-err" >&2
    error "Could not create IAM policy $POLICY_NAME."
    error "No task definitions were changed."
    exit 1
fi

SEEN_ROLES=()
for role_name in "${ROLES[@]}"; do
    [[ -z "$role_name" || "$role_name" == "None" ]] && continue
    already=false
    if [[ ${#SEEN_ROLES[@]} -gt 0 ]]; then
        for seen in "${SEEN_ROLES[@]}"; do
            [[ "$seen" == "$role_name" ]] && already=true && break
        done
    fi
    [[ "$already" == true ]] && continue
    SEEN_ROLES+=("$role_name")
    # A policy that was just created is not always visible to attach yet.
    attached=false
    for _attempt in 1 2 3 4 5; do
        if aws iam attach-role-policy --role-name "$role_name" --policy-arn "$POLICY_ARN" 2>"$WORK/attach-err"; then
            attached=true
            break
        fi
        sleep 3
    done
    if [[ "$attached" != true ]]; then
        cat "$WORK/attach-err" >&2
        error "Could not attach $POLICY_NAME to $role_name."
        error "No task definitions were changed."
        exit 1
    fi
    ok "Pull-through cache IAM attached to $role_name"
done
if [[ ${#SEEN_ROLES[@]} -eq 0 ]]; then
    warn "No execution role was found on the task definitions. The import below still fills the cache."
fi

# -----------------------------------------------------------------------------
# Import the tag into the cache. This is the pull. Fail before any rollout
# when a tag is not published.
# -----------------------------------------------------------------------------

step "Import images into the cache"
IMPORT_REPOS=()
IMPORT_TAGS=()
for i in "${!SERVICES[@]}"; do
    short=$(short_for "$(service_base "${SERVICES[$i]}")")
    tag=$(tag_for_service "${SERVICES[$i]}")
    repo=$(cache_repo "$short")
    already=false
    if [[ ${#IMPORT_REPOS[@]} -gt 0 ]]; then
        for j in "${!IMPORT_REPOS[@]}"; do
            [[ "${IMPORT_REPOS[$j]}" == "$repo" && "${IMPORT_TAGS[$j]}" == "$tag" ]] && already=true && break
        done
    fi
    [[ "$already" == true ]] && continue
    IMPORT_REPOS+=("$repo")
    IMPORT_TAGS+=("$tag")
done

for j in "${!IMPORT_REPOS[@]}"; do
    repo="${IMPORT_REPOS[$j]}"
    tag="${IMPORT_TAGS[$j]}"
    info "Pulling ${PUBLIC_HOST}/${repo#${PTC_PREFIX}/}:${tag}"
    imported=false
    last_code=""
    for attempt in 1 2 3 4 5; do
        err_file="$WORK/import-err"
        if resp=$(aws ecr batch-get-image --region "$AWS_REGION" \
            --repository-name "$repo" \
            --image-ids "imageTag=${tag}" \
            --output json 2>"$err_file"); then
            last_code=$(echo "$resp" | jq -r '.failures[0].failureCode // empty')
            if [[ -z "$last_code" ]] && echo "$resp" | jq -e '.images | length > 0' >/dev/null; then
                imported=true
                break
            fi
            if [[ "$last_code" == "ImageNotFound" ]]; then
                break
            fi
        else
            last_code=$(tr '\n' ' ' < "$err_file")
        fi
        [[ "$attempt" -lt 5 ]] && sleep 5
    done
    if [[ "$imported" != true ]]; then
        error "Could not import ${repo}:${tag}."
        if [[ "$last_code" == "ImageNotFound" ]]; then
            error "That tag is not published at ${PUBLIC_HOST}/${repo#${PTC_PREFIX}/}."
            error "DAM and Postgres are a separate release from proxy server, proxy SQL, and the logging manager."
        elif [[ -n "$last_code" ]]; then
            error "$last_code"
        fi
        error "No task definitions were changed."
        exit 1
    fi
    ok "Cached ${repo}:${tag}"
done

# -----------------------------------------------------------------------------
# Register task definitions and roll. Postgres first, then the rest.
# -----------------------------------------------------------------------------

register_and_roll() {
    local idx="$1"
    local cluster="${CLUSTERS[$idx]}"
    local service="${SERVICES[$idx]}"
    local taskdef="${TASKDEFS[$idx]}"
    local short tag new_image described rendered payload new_td changed
    short=$(short_for "$(service_base "$service")")
    tag=$(tag_for_service "$service")
    new_image=$(image_uri "$short" "$tag")
    info "Updating $cluster/$service"

    described=$(aws ecs describe-task-definition --task-definition "$taskdef" --include TAGS --output json)
    rendered=$(echo "$described" | jq --arg base "$(service_base "$service")" --arg image "$new_image" '
        def base: if test("-[0-9]+$") then sub("-[0-9]+$"; "") else . end;
        . as $root
        | $root.taskDefinition
        | del(
            .taskDefinitionArn, .revision, .status, .requiresAttributes,
            .compatibilities, .registeredAt, .registeredBy, .deregisteredAt
          )
        | .containerDefinitions |= map(
            if (.name == $base or ((.name | base) == $base)) then .image = $image else . end
          )
        | with_entries(select(.value != null))
        | if (($root.tags // []) | length) > 0 then . + {tags: $root.tags} else . end
    ')

    changed=$(echo "$rendered" | jq -r --argjson old "$(echo "$described" | jq '.taskDefinition.containerDefinitions')" '
        [ .containerDefinitions[].image ] as $new
        | [ $old[].image ] as $prev
        | if $new == $prev then "no" else "yes" end
    ')

    if [[ "$changed" == "yes" ]]; then
        payload="$WORK/td-${service}.json"
        printf '%s\n' "$rendered" > "$payload"
        if ! new_td=$(aws ecs register-task-definition --cli-input-json "file://${payload}" \
            --query 'taskDefinition.taskDefinitionArn' --output text); then
            error "Failed to register a new task definition for $cluster/$service"
            exit 1
        fi
        aws ecs update-service --cluster "$cluster" --service "$service" \
            --task-definition "$new_td" --force-new-deployment >/dev/null
        ok "$cluster/$service -> $new_image"
    else
        aws ecs update-service --cluster "$cluster" --service "$service" \
            --force-new-deployment >/dev/null
        ok "$cluster/$service already on $new_image — forced a new deployment"
    fi
}

wait_for() {
    local idx cluster previous seen j
    local seen_clusters=()
    local names=()
    [[ "$#" -eq 0 ]] && return 0
    for idx in "$@"; do
        cluster="${CLUSTERS[$idx]}"
        seen=false
        if [[ ${#seen_clusters[@]} -gt 0 ]]; then
            for previous in "${seen_clusters[@]}"; do
                [[ "$previous" == "$cluster" ]] && seen=true && break
            done
        fi
        [[ "$seen" == true ]] && continue
        seen_clusters+=("$cluster")

        names=()
        for j in "$@"; do
            [[ "${CLUSTERS[$j]}" == "$cluster" ]] && names+=("${SERVICES[$j]}")
        done
        info "Waiting until stable: $cluster (${names[*]})"
        if aws ecs wait services-stable --cluster "$cluster" --services "${names[@]}"; then
            ok "Stable: $cluster (${names[*]})"
        else
            error "Timed out waiting for $cluster (${names[*]})."
            error "The new task definition is registered. Check the service events in the ECS console."
            exit 1
        fi
    done
}

PG_IDX=()
REST_IDX=()
for i in "${!SERVICES[@]}"; do
    if [[ "$(service_base "${SERVICES[$i]}")" == "postgresql" ]]; then
        PG_IDX+=("$i")
    else
        REST_IDX+=("$i")
    fi
done

step "Roll Postgres"
if [[ ${#PG_IDX[@]} -gt 0 ]]; then
    for i in "${PG_IDX[@]}"; do
        register_and_roll "$i"
    done
    wait_for "${PG_IDX[@]}"
else
    info "No Postgres service in this account. Continuing with the others."
fi

step "Roll proxy server, proxy SQL, DAM, and the logging manager"
if [[ ${#REST_IDX[@]} -gt 0 ]]; then
    for i in "${REST_IDX[@]}"; do
        register_and_roll "$i"
    done
    wait_for "${REST_IDX[@]}"
fi

echo ""
ok "Rolled $COUNT service(s) onto the public ECR pull-through cache."
[[ -n "$CORE_TAG" ]] && ok "Proxy server, proxy SQL, logging manager: $CORE_TAG"
[[ -n "$DAM_TAG" ]] && ok "DAM and Postgres: $DAM_TAG"
