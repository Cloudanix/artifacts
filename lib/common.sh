#!/usr/bin/env bash
# =============================================================================
# CDX JIT Setup Orchestrator — Shared Library
# =============================================================================
# This library is sourced by all orchestrators and step scripts. It provides:
#   - Logging functions (log, ok, info, warn, error, step)
#   - Prompt functions (prompt_with_default, prompt_yes_no, prompt_selection)
#   - State management (save_state, load_state, mark_step_complete, etc.)
#   - Account verification (verify_aws_account, verify_azure_subscription)
#   - Validation functions (validate_aws_account_id, validate_cidr, etc.)
#   - Error handling (handle_error trap)
#   - Progress display (show_progress)
#   - OUTPUT protocol parsing (parse_step_output)
#   - Sensitive value masking (mask_sensitive)
# =============================================================================

# macOS /bin/bash is 3.2 and rejects `declare -A`. Re-run this script with
# Homebrew Bash when it is installed. Otherwise stop with the install command.
if (( BASH_VERSINFO[0] < 4 )); then
    _cdx_bash=""
    for _cdx_candidate in /opt/homebrew/bin/bash /usr/local/bin/bash; do
        if [[ -x "$_cdx_candidate" ]]; then
            _cdx_major="$("$_cdx_candidate" -c 'printf %s "${BASH_VERSINFO[0]}"')"
            if [[ "$_cdx_major" -ge 4 ]]; then
                _cdx_bash="$_cdx_candidate"
                break
            fi
        fi
    done
    unset _cdx_candidate _cdx_major
    if [[ -n "$_cdx_bash" && -f "$0" ]]; then
        exec "$_cdx_bash" "$0" "$@"
    fi
    echo "[ERROR] This setup needs Bash 4 or newer. This shell is Bash ${BASH_VERSION}." >&2
    echo "        macOS includes Bash 3.2, which cannot run these scripts." >&2
    echo "        Install a current Bash, then run setup with that Bash:" >&2
    echo "          brew install bash" >&2
    echo "          /opt/homebrew/bin/bash ./setup.sh" >&2
    exit 1
fi

# Prevent double-sourcing
if [[ "${_CDX_COMMON_LOADED:-}" == "true" ]]; then
    return 0
fi
_CDX_COMMON_LOADED="true"

# =============================================================================
# STANDARD RESOURCE TAGS
# =============================================================================
# All created resources are tagged with a consistent set. The purpose value is
# product-specific and set via CDX_PURPOSE (e.g. jit_db, jit_k8s, jit_vm).
# Asset classification tags (asset-owner/asset-service/asset-purpose) are fixed.
#
# Different AWS CLI commands need different tag formats — these helpers emit
# the right shape:
#   cdx_tags_ec2   → for --tag-specifications inner Tags list (EC2/VPC/EFS specs)
#                    "{Key=asset-owner,Value=Cloudanix},{Key=asset-service,Value=CloudSecurity},..."
#   cdx_tags_kv    → for --tags on IAM/EFS/Secrets (space-separated Key=..,Value=..)
#                    "Key=asset-owner,Value=Cloudanix Key=asset-service,Value=CloudSecurity ..."
#   cdx_tags_ecs   → for ECS cluster/service --tags (lowercase key/value). ECS
#                    resources also carry owner=cloudanix, service=proxy-ecs,
#                    purpose=cdx-jit-<db|vm|k8s> on top of the asset-* set.
#   cdx_tags_json  → JSON array [{"Key":..,"Value":..}, ...]  (non-ECS APIs)
#   cdx_tags_json_lc → JSON array lowercase (ECS task-def "tags"; same ECS set)
# =============================================================================

cdx_purpose() { echo "${CDX_PURPOSE:-jit}"; }

# cdx_jump_purpose
#   ECS-resource "purpose" value: cdx-jit-<db|vm|k8s>. Derived from CDX_PURPOSE
#   (jit_db -> cdx-jit-db). Used only on ECS clusters/services/task defs, which
#   also carry owner=cloudanix and service=proxy-ecs in addition to the asset-*
#   tag set.
cdx_jump_purpose() { echo "cdx-$(cdx_purpose | tr '_' '-')"; }

# AWS Partner Network (APN) attribution tag applied to every created resource.
# The value contains a ':' which is valid in AWS tag values and is NOT a
# delimiter in the CLI shorthand (delimiters are ',' and '='), so it is safe
# in all tag formats below.
CDX_APN_ID="${CDX_APN_ID:-pc:2k1o8bijfwf7aykfulhgkc2uo}"

cdx_tags_ec2() {
    local extra="${1:-}"  # optional leading "{Key=Name,Value=x}," prefix caller can pass
    echo "${extra}{Key=asset-owner,Value=Cloudanix},{Key=asset-service,Value=CloudSecurity},{Key=asset-purpose,Value=Security-Monitoring},{Key=purpose,Value=$(cdx_purpose)},{Key=aws-apn-id,Value=${CDX_APN_ID}}"
}

cdx_tags_kv() {
    echo "Key=asset-owner,Value=Cloudanix Key=asset-service,Value=CloudSecurity Key=asset-purpose,Value=Security-Monitoring Key=purpose,Value=$(cdx_purpose) Key=aws-apn-id,Value=${CDX_APN_ID}"
}

cdx_tags_ecs() {
    echo "key=owner,value=cloudanix key=service,value=proxy-ecs key=purpose,value=$(cdx_jump_purpose) key=asset-owner,value=Cloudanix key=asset-service,value=CloudSecurity key=asset-purpose,value=Security-Monitoring key=aws-apn-id,value=${CDX_APN_ID}"
}

cdx_tags_json() {
    printf '[{"Key":"asset-owner","Value":"Cloudanix"},{"Key":"asset-service","Value":"CloudSecurity"},{"Key":"asset-purpose","Value":"Security-Monitoring"},{"Key":"purpose","Value":"%s"},{"Key":"aws-apn-id","Value":"%s"}]' "$(cdx_purpose)" "$CDX_APN_ID"
}

cdx_tags_json_lc() {
    printf '[{"key":"owner","value":"cloudanix"},{"key":"service","value":"proxy-ecs"},{"key":"purpose","value":"%s"},{"key":"asset-owner","value":"Cloudanix"},{"key":"asset-service","value":"CloudSecurity"},{"key":"asset-purpose","value":"Security-Monitoring"},{"key":"aws-apn-id","value":"%s"}]' "$(cdx_jump_purpose)" "$CDX_APN_ID"
}

# =============================================================================
# COLOR DETECTION
# =============================================================================

# Determine if we should use colors
_CDX_USE_COLOR="false"
if [[ -t 1 ]] && [[ "${TERM:-dumb}" != "dumb" ]] && [[ "${NO_COLOR:-}" == "" ]]; then
    _CDX_USE_COLOR="true"
fi

# Define color codes (empty if no color support)
if [[ "$_CDX_USE_COLOR" == "true" ]]; then
    _CLR_RESET="\033[0m"
    _CLR_RED="\033[0;31m"
    _CLR_GREEN="\033[0;32m"
    _CLR_YELLOW="\033[0;33m"
    _CLR_BLUE="\033[0;34m"
    _CLR_CYAN="\033[0;36m"
    _CLR_BOLD="\033[1m"
    _CLR_DIM="\033[2m"
else
    _CLR_RESET=""
    _CLR_RED=""
    _CLR_GREEN=""
    _CLR_YELLOW=""
    _CLR_BLUE=""
    _CLR_CYAN=""
    _CLR_BOLD=""
    _CLR_DIM=""
fi

# =============================================================================
# LOGGING FUNCTIONS
# =============================================================================
# Format: [HH:MM:SS] [SEVERITY] message
# Colors applied when stdout is a TTY and TERM is not "dumb"
# =============================================================================

_timestamp() {
    date +'%H:%M:%S'
}

log() {
    echo -e "${_CLR_DIM}[$(_timestamp)]${_CLR_RESET} ${_CLR_BLUE}[INFO]${_CLR_RESET} $*"
}

ok() {
    echo -e "${_CLR_DIM}[$(_timestamp)]${_CLR_RESET} ${_CLR_GREEN}[OK]${_CLR_RESET} $*"
}

info() {
    echo -e "${_CLR_DIM}[$(_timestamp)]${_CLR_RESET} ${_CLR_BLUE}[INFO]${_CLR_RESET} $*"
}

warn() {
    echo -e "${_CLR_DIM}[$(_timestamp)]${_CLR_RESET} ${_CLR_YELLOW}[WARN]${_CLR_RESET} $*"
}

error() {
    echo -e "${_CLR_DIM}[$(_timestamp)]${_CLR_RESET} ${_CLR_RED}[ERROR]${_CLR_RESET} $*" >&2
}

step() {
    echo ""
    echo -e "${_CLR_DIM}[$(_timestamp)]${_CLR_RESET} ${_CLR_BOLD}${_CLR_CYAN}[STEP]${_CLR_RESET} ${_CLR_BOLD}━━━ $* ━━━${_CLR_RESET}"
}

# =============================================================================
# PROMPT FUNCTIONS
# =============================================================================

# prompt_with_default PROMPT DEFAULT_VALUE
#   Displays: "PROMPT [DEFAULT_VALUE]: "
#   Returns: user input or default if empty
prompt_with_default() {
    local prompt="$1"
    local default_value="$2"
    local user_input
    # -e enables readline editing so Backspace/Delete/arrow keys work correctly
    # (without it, Backspace is captured literally as ^? / 0x7F)
    read -erp "$prompt [$default_value]: " user_input
    echo "${user_input:-$default_value}"
}

# prompt_yes_no PROMPT DEFAULT(y/n)
#   Returns: 0 for yes, 1 for no
prompt_yes_no() {
    local prompt="$1"
    local default_value="${2:-n}"
    local yn
    local attempts=0
    while true; do
        read -erp "$prompt (y/n) [$default_value]: " yn
        yn="${yn:-$default_value}"
        case "$yn" in
            [Yy]* ) return 0;;
            [Nn]* ) return 1;;
            * )
                attempts=$((attempts + 1))
                if [[ $attempts -ge 3 ]]; then
                    error "Too many invalid attempts. Defaulting to '$default_value'."
                    case "$default_value" in
                        [Yy]* ) return 0;;
                        * ) return 1;;
                    esac
                fi
                echo "Please answer yes (y) or no (n)."
                ;;
        esac
    done
}

# prompt_selection PROMPT OPTIONS_ARRAY_NAME
#   Displays numbered menu, returns selected value via global CDX_SELECTED
#   Retries up to 3 times on invalid input, then exits
#   NOTE: Sets CDX_SELECTED global variable (not stdout) to avoid capture issues
prompt_selection() {
    local prompt="$1"
    shift
    local options=("$@")
    local count=${#options[@]}
    local attempts=0

    echo ""
    echo "$prompt"
    echo ""
    for i in "${!options[@]}"; do
        echo "  $((i + 1))) ${options[$i]}"
    done
    echo ""

    while true; do
        local choice
        read -erp "Select option [1-$count]: " choice

        # Validate: must be a number in range
        if [[ "$choice" =~ ^[0-9]+$ ]] && [[ "$choice" -ge 1 ]] && [[ "$choice" -le "$count" ]]; then
            CDX_SELECTED="${options[$((choice - 1))]}"
            return 0
        fi

        attempts=$((attempts + 1))
        if [[ $attempts -ge 3 ]]; then
            error "Too many invalid attempts. Please enter a number between 1 and $count."
            return 1
        fi
        warn "Invalid selection. Please enter a number between 1 and $count."
    done
}

# =============================================================================
# CREDENTIAL CAPTURE
# =============================================================================
# Capturing AWS temporary credentials interactively is surprisingly hard: the
# session token is ~1KB and a single pasted line can exceed the terminal's
# canonical-mode input limit (~1024 bytes on macOS), silently truncating it.
# To be robust, we open a temp file in the user's editor so they can paste the
# full block with no length limit, then parse the saved file.
#
# capture_aws_creds_via_editor OUT_AK OUT_SK OUT_ST
#   Reads three variable NAMES and assigns the parsed values into them.
#   Returns 0 on success (access key + secret present), 1 otherwise.
# =============================================================================
# _cdx_strip_cred_value RAW
#   Normalizes a single pasted credential entry: removes a leading "export ",
#   strips an "AWS_...=" prefix if the whole export line was pasted, removes
#   surrounding quotes and CR/whitespace. Prints the cleaned value.
_cdx_strip_cred_value() {
    local _val="$1"
    _val="${_val#export }"
    if [[ "$_val" == AWS_*=* ]]; then
        _val="${_val#*=}"
    fi
    _val="${_val%$'\r'}"
    printf '%s' "$_val" | tr -d '"' | tr -d "'" | xargs
}

# capture_aws_creds_per_field OUT_AK OUT_SK OUT_ST
#   Prompts for each credential value on its own line and assigns the parsed
#   values into the named variables. Entering one value per prompt keeps each
#   input short enough to avoid the terminal's canonical-mode line-length limit
#   that truncates a pasted multi-line export block. Accepts either a bare value
#   or a full 'export KEY="value"' line. Returns 0 if AK+SK are present.
capture_aws_creds_per_field() {
    local _ak_var="$1" _sk_var="$2" _st_var="$3"
    local _ak_in _sk_in _st_in
    read -erp "  AWS_ACCESS_KEY_ID: " _ak_in
    read -erp "  AWS_SECRET_ACCESS_KEY: " _sk_in
    read -erp "  AWS_SESSION_TOKEN: " _st_in
    printf -v "$_ak_var" '%s' "$(_cdx_strip_cred_value "$_ak_in")"
    printf -v "$_sk_var" '%s' "$(_cdx_strip_cred_value "$_sk_in")"
    printf -v "$_st_var" '%s' "$(_cdx_strip_cred_value "$_st_in")"
    [[ -n "${!_ak_var}" && -n "${!_sk_var}" ]]
}

capture_aws_creds_via_editor() {
    local _ak_var="$1" _sk_var="$2" _st_var="$3"
    local _tmp
    _tmp="$(mktemp "${TMPDIR:-/tmp}/cdx-creds.XXXXXX")" || return 1
    # Ensure the temp file is removed even if the editor or parsing fails.
    chmod 600 "$_tmp" 2>/dev/null || true

    cat > "$_tmp" << 'TEMPLATE'
# Paste the three export lines from the AWS Access Portal below this comment,
# then SAVE and CLOSE this file to continue.
#   AWS Access Portal -> your account -> "Command line or programmatic access"
#   -> copy "Option 1: Set AWS environment variables" (all three lines).
#
# Lines starting with '#' are ignored. Example of what to paste:
#   export AWS_ACCESS_KEY_ID="ASIA..."
#   export AWS_SECRET_ACCESS_KEY="..."
#   export AWS_SESSION_TOKEN="..."

TEMPLATE

    local _editor="${EDITOR:-${VISUAL:-}}"
    if [[ -z "$_editor" ]]; then
        # Pick a sensible default that exists on the system.
        if command -v nano >/dev/null 2>&1; then _editor="nano"
        elif command -v vim  >/dev/null 2>&1; then _editor="vim"
        elif command -v vi   >/dev/null 2>&1; then _editor="vi"
        else _editor=""; fi
    fi

    if [[ -n "$_editor" ]]; then
        info "Opening an editor ($_editor). Paste the 3 lines, then save & close."
        # Give the user a moment to read the message.
        sleep 1
        "$_editor" "$_tmp" </dev/tty >/dev/tty 2>&1 || true
    else
        warn "No editor found. Edit this file, paste the 3 lines, save, then press Enter:"
        echo "    $_tmp"
        read -r _ </dev/tty || true
    fi

    local _content
    _content="$(cat "$_tmp" 2>/dev/null)"
    rm -f "$_tmp" 2>/dev/null || true

    # Strip comment lines, then extract each value.
    local _clean
    _clean="$(printf '%s\n' "$_content" | grep -v '^[[:space:]]*#')"
    local _ak _sk _st
    _ak=$(printf '%s\n' "$_clean" | grep 'AWS_ACCESS_KEY_ID'     | tail -n1 | sed 's/^[^=]*=//' | tr -d '"' | tr -d "'" | xargs)
    _sk=$(printf '%s\n' "$_clean" | grep 'AWS_SECRET_ACCESS_KEY' | tail -n1 | sed 's/^[^=]*=//' | tr -d '"' | tr -d "'" | xargs)
    _st=$(printf '%s\n' "$_clean" | grep 'AWS_SESSION_TOKEN'     | tail -n1 | sed 's/^[^=]*=//' | tr -d '"' | tr -d "'" | xargs)

    printf -v "$_ak_var" '%s' "$_ak"
    printf -v "$_sk_var" '%s' "$_sk"
    printf -v "$_st_var" '%s' "$_st"

    [[ -n "$_ak" && -n "$_sk" ]]
}

# =============================================================================
# STATE MANAGEMENT FUNCTIONS
# =============================================================================
# State is stored as JSON in .state.json using jq for manipulation.
# All writes are atomic: write to .state.json.tmp then mv.
# =============================================================================

# Initialize a new state file
# init_state STATE_FILE SETUP_TYPE SCOPE_MODE
init_state() {
    local state_file="$1"
    local setup_type="$2"
    local scope_mode="$3"
    local started_at
    started_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    jq -n \
        --arg version "1" \
        --arg setup_type "$setup_type" \
        --arg scope_mode "$scope_mode" \
        --arg started_at "$started_at" \
        '{
            version: ($version | tonumber),
            setup_type: $setup_type,
            scope_mode: $scope_mode,
            started_at: $started_at,
            config: {},
            steps: {}
        }' > "${state_file}.tmp" && mv "${state_file}.tmp" "$state_file"
}

# save_state STATE_FILE JSON_CONTENT
#   Atomic write: writes to temp file then renames
save_state() {
    local state_file="$1"
    local content="$2"
    echo "$content" > "${state_file}.tmp" && mv "${state_file}.tmp" "$state_file"
}

# load_state STATE_FILE
#   Reads and validates state file. Outputs JSON to stdout.
#   Returns 0 if valid, 1 if corrupt/missing
load_state() {
    local state_file="$1"

    if [[ ! -f "$state_file" ]]; then
        return 1
    fi

    local content
    content=$(cat "$state_file")

    # Validate it's valid JSON with required fields
    if ! echo "$content" | jq -e '.version and .setup_type and .scope_mode and .config and .steps' > /dev/null 2>&1; then
        return 1
    fi

    echo "$content"
    return 0
}

# mark_step_complete STATE_FILE STEP_ID OUTPUTS_JSON
#   Records step completion with timestamp and outputs
mark_step_complete() {
    local state_file="$1"
    local step_id="$2"
    local outputs_json="${3:-\{\}}"
    local completed_at
    completed_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    # Validate outputs_json is valid JSON, default to empty object if not
    if ! echo "$outputs_json" | jq . > /dev/null 2>&1; then
        outputs_json="{}"
    fi

    local current_state
    current_state=$(cat "$state_file")

    local new_state
    new_state=$(echo "$current_state" | jq \
        --arg step_id "$step_id" \
        --arg completed_at "$completed_at" \
        --argjson outputs "$outputs_json" \
        '.steps[$step_id] = {status: "complete", completed_at: $completed_at, outputs: $outputs}')

    save_state "$state_file" "$new_state"
}

# is_step_complete STATE_FILE STEP_ID
#   Returns 0 if step is marked complete, 1 otherwise
is_step_complete() {
    local state_file="$1"
    local step_id="$2"

    if [[ ! -f "$state_file" ]]; then
        return 1
    fi

    local status
    status=$(jq -r --arg step_id "$step_id" '.steps[$step_id].status // "incomplete"' "$state_file")

    if [[ "$status" == "complete" ]]; then
        return 0
    fi
    return 1
}

# get_step_output STATE_FILE STEP_ID KEY
#   Returns the output value for a completed step
get_step_output() {
    local state_file="$1"
    local step_id="$2"
    local key="$3"

    jq -r --arg step_id "$step_id" --arg key "$key" \
        '.steps[$step_id].outputs[$key] // ""' "$state_file"
}

# set_config_value STATE_FILE KEY VALUE
#   Stores a configuration value in the state file
set_config_value() {
    local state_file="$1"
    local key="$2"
    local value="$3"

    local current_state
    current_state=$(cat "$state_file")

    local new_state
    new_state=$(echo "$current_state" | jq \
        --arg key "$key" \
        --arg value "$value" \
        '.config[$key] = $value')

    save_state "$state_file" "$new_state"
}

# get_config_value STATE_FILE KEY
#   Retrieves a configuration value from state
get_config_value() {
    local state_file="$1"
    local key="$2"

    jq -r --arg key "$key" '.config[$key] // ""' "$state_file"
}

# get_any_step_output STATE_FILE KEY
#   Returns the first non-empty output value for KEY across all completed steps.
#   Useful when we don't want to hard-code which step produced an output.
get_any_step_output() {
    local state_file="$1"
    local key="$2"
    jq -r --arg key "$key" \
        '[.steps[]?.outputs[$key]? | select(. != null and . != "")] | .[0] // ""' \
        "$state_file"
}

# cdx_share_summary STATE_FILE SETUP_TYPE
#   Prints a JSON block containing exactly the infrastructure details the
#   Cloudanix onboarding team needs, read from the state file. Contains NO
#   secrets (tokens/keys are never included). Shape depends on the product.
cdx_share_summary() {
    local state_file="$1"
    local setup_type="$2"

    if [[ ! -f "$state_file" ]]; then
        error "No state file found. Run a setup first, then re-run --share."
        return 1
    fi

    local region jit_acct cluster ps_arn ps_name
    region=$(get_config_value "$state_file" "AWS_REGION")

    case "$setup_type" in
        aws-jit-db)
            jit_acct=$(get_config_value "$state_file" "JIT_ACCOUNT_ID")
            cluster=$(get_config_value "$state_file" "ECS_CLUSTER_NAME")
            [[ -z "$cluster" ]] && cluster="cdx-jit-db-cluster"
            ps_arn=$(get_any_step_output "$state_file" "PERMISSION_SET_ARN")
            ps_name=$(get_config_value "$state_file" "PERMISSION_SET_NAME")
            [[ -z "$ps_name" ]] && ps_name="cdx-EcsSsmAccess"
            jq -n \
                --arg acct "$jit_acct" --arg cl "$cluster" --arg region "$region" \
                --arg rarn "$ps_arn" --arg rname "$ps_name" \
                '[{
                    ssm_account: {account_identifier: $acct, domain_type: "AWS"},
                    ssm_cluster: {cluster_name: $cl, cluster_list: [$cl], cluster_region: $region},
                    ssm_role: {role_identifier: $rarn, role_name: $rname}
                }]'
            ;;
        aws-jit-vm)
            jit_acct=$(get_config_value "$state_file" "JIT_ACCOUNT_ID")
            cluster=$(get_config_value "$state_file" "CLUSTER_NAME")
            [[ -z "$cluster" ]] && cluster="cdx-jit-vm-cluster"
            ps_arn=$(get_any_step_output "$state_file" "PERMISSION_SET_ARN")
            ps_name=$(get_config_value "$state_file" "PERMISSION_SET_NAME")
            [[ -z "$ps_name" ]] && ps_name="cdx-EcsVmSsmAccess"
            jq -n \
                --arg acct "$jit_acct" --arg cl "$cluster" --arg region "$region" \
                --arg rarn "$ps_arn" --arg rname "$ps_name" \
                '[{
                    ssm_account: {account_identifier: $acct, domain_type: "AWS"},
                    ssm_cluster: {cluster_list: [$cl], cluster_region: $region},
                    ssm_role: {role_identifier: $rarn, role_name: $rname}
                }]'
            ;;
        aws-jit-eks)
            jit_acct=$(get_config_value "$state_file" "JIT_ACCOUNT_ID")
            jq -n \
                --arg acct "$jit_acct" --arg region "$region" \
                '[{
                    jump_server_account: {domain_type: "AWS", account_identifier: $acct},
                    jump_server_details: {
                        server_tags: {owner: "cloudanix", service: "bastion", purpose: "cdx-jit-k8s"},
                        server_region: $region
                    }
                }]'
            ;;
        azure-jit-vm)
            local sub prefix rg log_container read_id ssh_id
            sub=$(get_config_value "$state_file" "SUBSCRIPTION_ID")
            prefix=$(get_config_value "$state_file" "NAME_PREFIX")
            log_container=$(get_config_value "$state_file" "LOG_CONTAINER")
            [[ -z "$log_container" ]] && log_container="jit-vm-logs"
            if [[ -z "$sub" || -z "$prefix" ]]; then
                error "--share needs a finished hub setup. SUBSCRIPTION_ID or NAME_PREFIX is missing from the state file."
                return 1
            fi
            rg="${prefix}-jit-vm-rg"
            az account set --subscription "$sub" >/dev/null
            read_id=$(az role definition list --name "CDX JIT VM Read Access" \
                --scope "/subscriptions/${sub}" --query "[0].id" -o tsv)
            ssh_id=$(az role definition list --name "CDX JIT VM SSH Access" \
                --scope "/subscriptions/${sub}" --query "[0].id" -o tsv)
            if [[ -z "$read_id" || -z "$ssh_id" ]]; then
                error "CDX JIT VM roles were not found in subscription $sub. Run the hub setup first."
                return 1
            fi
            jq -n \
                --arg sub "$sub" --arg rg "$rg" --arg logs "$log_container" \
                --arg read_id "$read_id" --arg ssh_id "$ssh_id" \
                '[{
                    jump_server_access_roles: [
                        {role_name: "CDX JIT VM Read Access", scoped_access: false, role_identifier: $read_id},
                        {role_name: "CDX JIT VM SSH Access", scoped_access: true, role_identifier: $ssh_id}
                    ],
                    jump_server_account: {domain_type: "AZURE", account_identifier: $sub},
                    jump_server_details: {
                        server_tags: {owner: "cloudanix", service: "jump-box", purpose: "cdx-jit-vm"},
                        server_resource_group: $rg
                    },
                    jit_log_storage: $logs
                }]'
            ;;
        *)
            error "Unknown setup type '$setup_type' for --share."
            return 1
            ;;
    esac
}

# =============================================================================
# ACCOUNT VERIFICATION FUNCTIONS
# =============================================================================

# prompt_aws_credentials ACCOUNT_LABEL EXPECTED_ACCOUNT_ID
#   Prompts the user to paste temporary AWS credentials from the access portal.
#   Parses the pasted text for AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY,
#   and AWS_SESSION_TOKEN, exports them, then verifies the account ID.
#   Returns 0 on success, 1 on failure.
prompt_aws_credentials() {
    local account_label="$1"
    local expected_id="$2"

    echo ""
    echo -e "${_CLR_YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${_CLR_RESET}"
    echo -e "${_CLR_BOLD}  Paste credentials for: ${account_label} (${expected_id})${_CLR_RESET}"
    echo -e "${_CLR_DIM}  Go to AWS Access Portal → Select account → 'Command line or"
    echo -e "  programmatic access' → Copy Option 1 (environment variables)${_CLR_RESET}"
    echo -e "${_CLR_YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${_CLR_RESET}"
    echo ""
    echo -e "  Paste the export commands below (press Enter twice when done):"
    echo ""

    local pasted_text=""
    local empty_lines=0

    while IFS= read -r line; do
        if [[ -z "$line" ]]; then
            empty_lines=$((empty_lines + 1))
            if [[ $empty_lines -ge 1 ]]; then
                break
            fi
        else
            empty_lines=0
            pasted_text+="$line"$'\n'
        fi
    done

    # Parse credentials from pasted text
    local access_key secret_key session_token

    access_key=$(echo "$pasted_text" | grep -oP '(?<=AWS_ACCESS_KEY_ID=")[^"]+' 2>/dev/null || \
                 echo "$pasted_text" | grep 'AWS_ACCESS_KEY_ID' | sed 's/.*="\{0,1\}\([^"]*\)"\{0,1\}/\1/' | tr -d ' "' | head -1)

    secret_key=$(echo "$pasted_text" | grep -oP '(?<=AWS_SECRET_ACCESS_KEY=")[^"]+' 2>/dev/null || \
                 echo "$pasted_text" | grep 'AWS_SECRET_ACCESS_KEY' | sed 's/.*="\{0,1\}\([^"]*\)"\{0,1\}/\1/' | tr -d ' "' | head -1)

    session_token=$(echo "$pasted_text" | grep -oP '(?<=AWS_SESSION_TOKEN=")[^"]+' 2>/dev/null || \
                    echo "$pasted_text" | grep 'AWS_SESSION_TOKEN' | sed 's/.*="\{0,1\}\([^"]*\)"\{0,1\}/\1/' | tr -d ' "' | head -1)

    if [[ -z "$access_key" || -z "$secret_key" ]]; then
        error "Could not parse AWS credentials from pasted text."
        error "Expected format:"
        error '  export AWS_ACCESS_KEY_ID="AKIA..."'
        error '  export AWS_SECRET_ACCESS_KEY="..."'
        error '  export AWS_SESSION_TOKEN="..."'
        return 1
    fi

    # Export the credentials
    export AWS_ACCESS_KEY_ID="$access_key"
    export AWS_SECRET_ACCESS_KEY="$secret_key"
    export AWS_SESSION_TOKEN="${session_token:-}"

    # Verify we're in the right account
    local actual_id
    actual_id=$(aws sts get-caller-identity --query "Account" --output text 2>/dev/null) || {
        error "Credentials invalid — could not call AWS STS."
        return 1
    }

    if [[ "$actual_id" != "$expected_id" ]]; then
        error "Account mismatch!"
        error "  Expected: $expected_id ($account_label)"
        error "  Got:      $actual_id"
        error "  Please paste credentials for the correct account."
        return 1
    fi

    ok "Credentials verified: $account_label ($actual_id)"
    return 0
}

# switch_aws_account EXPECTED_ACCOUNT_ID ACCOUNT_LABEL
#   High-level account switch handler.
#   Checks if already in the right account, otherwise prompts for credentials.
#   Retries up to 3 times on failure.
switch_aws_account() {
    local expected_id="$1"
    local account_label="${2:-Account $expected_id}"

    # Check if we're already in the right account
    local current_id
    current_id=$(aws sts get-caller-identity --query "Account" --output text 2>/dev/null) || current_id=""

    if [[ "$current_id" == "$expected_id" ]]; then
        ok "Already in account: $account_label ($expected_id)"
        return 0
    fi

    # Prompt for credentials (retry up to 3 times)
    local attempts=0
    while [[ $attempts -lt 3 ]]; do
        if prompt_aws_credentials "$account_label" "$expected_id"; then
            return 0
        fi
        attempts=$((attempts + 1))
        if [[ $attempts -lt 3 ]]; then
            warn "Retry $attempts/3..."
        fi
    done

    error "Failed to switch to $account_label after 3 attempts."
    return 1
}

# verify_aws_account EXPECTED_ACCOUNT_ID
#   Returns 0 if current AWS account matches expected, 1 otherwise
#   Outputs actual account ID on mismatch
verify_aws_account() {
    local expected_id="$1"
    local actual_id

    actual_id=$(aws sts get-caller-identity --query "Account" --output text 2>/dev/null) || {
        error "Failed to get AWS caller identity. Are AWS credentials configured?"
        return 1
    }

    if [[ "$actual_id" == "$expected_id" ]]; then
        return 0
    fi

    echo "$actual_id"
    return 1
}

# verify_azure_subscription EXPECTED_SUBSCRIPTION_ID
#   Returns 0 if current Azure subscription matches expected, 1 otherwise
#   Outputs actual subscription ID on mismatch
verify_azure_subscription() {
    local expected_id="$1"
    local actual_id

    actual_id=$(az account show --query "id" --output tsv 2>/dev/null) || {
        error "Failed to get Azure subscription. Are you logged in with 'az login'?"
        return 1
    }

    if [[ "$actual_id" == "$expected_id" ]]; then
        return 0
    fi

    echo "$actual_id"
    return 1
}

# =============================================================================
# VALIDATION FUNCTIONS
# =============================================================================
# Each validator returns 0 on match, 1 on mismatch

validate_aws_account_id() {
    local value="$1"
    [[ "$value" =~ ^[0-9]{12}$ ]]
}

validate_azure_subscription_id() {
    local value="$1"
    [[ "$value" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]
}

validate_cidr() {
    local value="$1"
    [[ "$value" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/[0-9]{1,2}$ ]]
}

validate_arn() {
    local value="$1"
    [[ "$value" =~ ^arn:aws[a-zA-Z-]*:[a-zA-Z0-9-]+:[a-zA-Z0-9-]*:[0-9]*:.+ ]]
}

validate_region() {
    local value="$1"
    local known_regions="us-east-1 us-east-2 us-west-1 us-west-2 af-south-1 ap-east-1 ap-south-1 ap-south-2 ap-southeast-1 ap-southeast-2 ap-southeast-3 ap-northeast-1 ap-northeast-2 ap-northeast-3 ca-central-1 eu-central-1 eu-central-2 eu-west-1 eu-west-2 eu-west-3 eu-south-1 eu-south-2 eu-north-1 me-south-1 me-central-1 sa-east-1 il-central-1"
    [[ " $known_regions " == *" $value "* ]]
}

validate_alphanumeric_dash() {
    local value="$1"
    [[ "$value" =~ ^[a-zA-Z0-9-]+$ ]]
}

validate_semver_or_latest() {
    local value="$1"
    # Accept "latest" or a semver with an OPTIONAL leading "v" and an optional
    # pre-release/patch suffix, e.g. v0.3.27, 0.3.27, v0.3.9-patch-2.
    [[ "$value" == "latest" ]] || [[ "$value" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.-]+)?$ ]]
}

validate_boolean() {
    local value="$1"
    [[ "$value" == "true" || "$value" == "false" ]]
}

validate_nonempty() {
    local value="$1"
    [[ -n "$value" ]]
}

# Immutable registry tag. Rejects empty and "latest".
validate_image_tag() {
    local value="$1"
    [[ "$value" =~ ^[A-Za-z0-9._-]+$ && "$value" != "latest" ]]
}

# Azure storage account name: 3-24 lowercase letters and digits.
validate_storage_account_name() {
    local value="$1"
    [[ "$value" =~ ^[a-z0-9]{3,24}$ ]]
}

# Azure Key Vault name: 3-24 characters, letters/digits/hyphens, starts with a
# letter, ends with a letter or digit, no double hyphen.
validate_keyvault_name() {
    local value="$1"
    [[ "$value" =~ ^[A-Za-z][A-Za-z0-9-]{1,22}[A-Za-z0-9]$ && "$value" != *--* ]]
}

# Accepts any value, including empty — for genuinely optional fields.
validate_optional() {
    return 0
}

# Dispatcher: validate VALUE RULE
#   Calls the appropriate validator based on rule name
validate() {
    local value="$1"
    local rule="$2"

    case "$rule" in
        aws_account_id)         validate_aws_account_id "$value" ;;
        azure_subscription_id)  validate_azure_subscription_id "$value" ;;
        cidr)                   validate_cidr "$value" ;;
        arn)                    validate_arn "$value" ;;
        region)                 validate_region "$value" ;;
        alphanumeric_dash)      validate_alphanumeric_dash "$value" ;;
        semver_or_latest)       validate_semver_or_latest "$value" ;;
        boolean)                validate_boolean "$value" ;;
        nonempty)               validate_nonempty "$value" ;;
        image_tag)              validate_image_tag "$value" ;;
        storage_account_name)   validate_storage_account_name "$value" ;;
        keyvault_name)          validate_keyvault_name "$value" ;;
        optional)               validate_optional "$value" ;;
        *)                      validate_nonempty "$value" ;;  # fallback
    esac
}

# =============================================================================
# ERROR HANDLING
# =============================================================================

# handle_error LINE_NUMBER EXIT_CODE
#   ERR trap handler — logs line number and exit code, then exits
handle_error() {
    local line_number="${1:-unknown}"
    local exit_code="${2:-$?}"
    error "Script failed at line $line_number with exit code $exit_code"
    exit "$exit_code"
}

# =============================================================================
# PROGRESS DISPLAY
# =============================================================================

# show_progress CURRENT_STEP TOTAL_STEPS STEP_NAME
#   Displays: [Step N/M] (XX%) step_name
show_progress() {
    local current="$1"
    local total="$2"
    local step_name="$3"
    local pct=$(( (current * 100) / total ))

    echo ""
    echo -e "${_CLR_BOLD}[Step ${current}/${total}]${_CLR_RESET} (${pct}%) ${_CLR_CYAN}${step_name}${_CLR_RESET}"
    echo -e "${_CLR_DIM}$(printf '─%.0s' $(seq 1 60))${_CLR_RESET}"
}

# =============================================================================
# SENSITIVE VALUE MASKING
# =============================================================================

# mask_sensitive VALUE
#   Masks all but last 4 characters with asterisks
#   If value is 4 chars or fewer, shows all asterisks
mask_sensitive() {
    local value="$1"
    local len=${#value}

    if [[ $len -le 4 ]]; then
        printf '%*s' "$len" '' | tr ' ' '*'
    else
        local visible="${value: -4}"
        local masked_len=$((len - 4))
        printf '%*s' "$masked_len" '' | tr ' ' '*'
        echo -n "$visible"
    fi
    echo ""
}

# =============================================================================
# OUTPUT PROTOCOL PARSING
# =============================================================================

# parse_step_output STDOUT_CONTENT
#   Extracts valid OUTPUT:<KEY>=<VALUE> lines from step script stdout
#   Outputs JSON object of key-value pairs
#   Logs warnings for malformed OUTPUT: lines
parse_step_output() {
    local content="$1"
    local result="{}"

    while IFS= read -r line; do
        # Check if line starts with OUTPUT:
        if [[ "$line" == OUTPUT:* ]]; then
            local payload="${line#OUTPUT:}"
            # Extract KEY and VALUE from KEY=VALUE format
            if [[ "$payload" == *=* ]]; then
                local key="${payload%%=*}"
                local value="${payload#*=}"
                # Validate KEY format: starts with uppercase letter, alphanumeric + underscore, max 64 chars
                if [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] && [[ ${#key} -le 64 ]] && [[ ${#value} -le 256 ]]; then
                    result=$(echo "$result" | jq --arg k "$key" --arg v "$value" '. + {($k): $v}')
                else
                    warn "Malformed OUTPUT line: $line"
                fi
            else
                warn "Malformed OUTPUT line: $line"
            fi
        fi
    done <<< "$content"

    echo "$result"
}

# =============================================================================
# ACCOUNT SWITCH BANNER
# =============================================================================

# show_account_switch_banner ACCOUNT_LABEL ACCOUNT_ID NEXT_STEP_NAME
#   Displays a prominent colored banner for account context switches
show_account_switch_banner() {
    local account_label="$1"
    local account_id="$2"
    local next_step="$3"

    echo ""
    echo -e "${_CLR_YELLOW}╔══════════════════════════════════════════════════════════════════╗${_CLR_RESET}"
    echo -e "${_CLR_YELLOW}║${_CLR_RESET}  ${_CLR_BOLD}⚠  ACCOUNT SWITCH REQUIRED${_CLR_RESET}                                     ${_CLR_YELLOW}║${_CLR_RESET}"
    echo -e "${_CLR_YELLOW}╠══════════════════════════════════════════════════════════════════╣${_CLR_RESET}"
    echo -e "${_CLR_YELLOW}║${_CLR_RESET}                                                                  ${_CLR_YELLOW}║${_CLR_RESET}"
    echo -e "${_CLR_YELLOW}║${_CLR_RESET}  Switch to: ${_CLR_BOLD}${account_label}${_CLR_RESET}"
    echo -e "${_CLR_YELLOW}║${_CLR_RESET}  Account:   ${_CLR_CYAN}${account_id}${_CLR_RESET}"
    echo -e "${_CLR_YELLOW}║${_CLR_RESET}  Next step: ${next_step}"
    echo -e "${_CLR_YELLOW}║${_CLR_RESET}                                                                  ${_CLR_YELLOW}║${_CLR_RESET}"
    echo -e "${_CLR_YELLOW}╚══════════════════════════════════════════════════════════════════╝${_CLR_RESET}"
    echo ""
}

# =============================================================================
# PREREQUISITE CHECKS
# =============================================================================

# check_prerequisites COMMANDS...
#   Verifies all required commands are available
check_prerequisites() {
    local missing=()
    for cmd in "$@"; do
        if ! command -v "$cmd" &> /dev/null; then
            missing+=("$cmd")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        error "Missing required tools: ${missing[*]}"
        error "Please install them before proceeding."
        return 1
    fi
    return 0
}

# =============================================================================
# ECR IMAGE SOURCING (pull-through cache default + hidden docker sync)
# =============================================================================
# Cloudanix distributes container images from a PUBLIC ECR registry. Customers
# consume them one of two ways:
#
#   1. Pull-through cache (DEFAULT, silent) — a PTC rule in the customer's own
#      private registry lazily caches images from our public registry on first
#      pull. No Docker, no manual sync. Image URIs carry the PTC prefix:
#         <acct>.dkr.ecr.<region>.amazonaws.com/<PTC_PREFIX>/<PUB_ALIAS>/cloudanix/<name>:<tag>
#
#   2. Legacy docker sync (HIDDEN, --sync-ecr) — the old pull/tag/push flow,
#      but now sourcing FROM the public registry and pushing INTO the customer's
#      private ECR under the original repo names (cloudanix/ecr-aws-jit-<name>).
#      Image URIs then point at the synced private copy:
#         <acct>.dkr.ecr.<region>.amazonaws.com/cloudanix/ecr-aws-jit-<name>:<tag>
# =============================================================================

# Public ECR registry that hosts the distributable images.
CDX_PUBLIC_ECR_ALIAS="${CDX_PUBLIC_ECR_ALIAS:-e7l2l5s1}"
CDX_PUBLIC_ECR_HOST="${CDX_PUBLIC_ECR_HOST:-public.ecr.aws}"
# Repository prefix inside the customer's private registry used by the
# pull-through cache rule. Cached repos live under this namespace.
CDX_PTC_PREFIX="${CDX_PTC_PREFIX:-cdx-ecr}"

# cdx_public_repo SHORT_NAME
#   Maps a short image name (e.g. "proxy-server") to its public repo path
#   (cloudanix/aws-jit-proxy-server). VM images already carry the vm- prefix
#   in their short name (e.g. "vm-sshpiper").
cdx_public_repo() {
    echo "cloudanix/aws-jit-$1"
}

# cdx_private_repo SHORT_NAME
#   Maps a short image name to the ORIGINAL private repo path used as the
#   docker-sync target (cloudanix/ecr-aws-jit-proxy-server).
cdx_private_repo() {
    echo "cloudanix/ecr-aws-jit-$1"
}

# cdx_image_uri SHORT_NAME TAG
#   Returns the fully-qualified image URI for the current account/region for a
#   given short image name and tag, honoring the sourcing mode.
#   Requires: AWS account resolvable via STS, AWS_REGION set.
#   Mode is selected by CDX_ECR_MODE:
#     "sync"         -> private synced copy  (cloudanix/ecr-aws-jit-<name>)
#     "pull-through" -> PTC path             (default)
cdx_image_uri() {
    local short="$1" tag="$2"
    local account region prefix
    account=$(aws sts get-caller-identity --query "Account" --output text)
    region="${AWS_REGION:?AWS_REGION must be set}"
    prefix="${account}.dkr.ecr.${region}.amazonaws.com"

    if [[ "${CDX_ECR_MODE:-pull-through}" == "sync" ]]; then
        echo "${prefix}/$(cdx_private_repo "$short"):${tag}"
    else
        echo "${prefix}/${CDX_PTC_PREFIX}/${CDX_PUBLIC_ECR_ALIAS}/$(cdx_public_repo "$short"):${tag}"
    fi
}

# cdx_ensure_pull_through_cache
#   Idempotently creates the pull-through cache rule (CDX_PTC_PREFIX -> public
#   ECR) in the current account/region. Safe to call repeatedly.
#   Requires: AWS_REGION set.
cdx_ensure_pull_through_cache() {
    local region="${AWS_REGION:?AWS_REGION must be set}"

    # Already present?
    if aws ecr describe-pull-through-cache-rules --region "$region" \
        --ecr-repository-prefixes "$CDX_PTC_PREFIX" > /dev/null 2>&1; then
        ok "Pull-through cache rule exists: ${CDX_PTC_PREFIX} -> ${CDX_PUBLIC_ECR_HOST}"
        return 0
    fi

    if aws ecr create-pull-through-cache-rule --region "$region" \
        --ecr-repository-prefix "$CDX_PTC_PREFIX" \
        --upstream-registry-url "$CDX_PUBLIC_ECR_HOST" > /dev/null 2>&1; then
        ok "Pull-through cache rule created: ${CDX_PTC_PREFIX} -> ${CDX_PUBLIC_ECR_HOST}"
    else
        # Treat an "already exists" race as success; otherwise surface the error.
        if aws ecr describe-pull-through-cache-rules --region "$region" \
            --ecr-repository-prefixes "$CDX_PTC_PREFIX" > /dev/null 2>&1; then
            ok "Pull-through cache rule exists: ${CDX_PTC_PREFIX} -> ${CDX_PUBLIC_ECR_HOST}"
        else
            error "Failed to create pull-through cache rule for prefix ${CDX_PTC_PREFIX}"
            return 1
        fi
    fi
}

# cdx_pull_through_iam_policy_doc
#   Emits the IAM policy JSON granting the permissions ECS needs to pull
#   through the cache and auto-create the cached repositories on first pull.
cdx_pull_through_iam_policy_doc() {
    cat <<'EOF'
{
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
}
EOF
}

# cdx_attach_pull_through_iam ROLE_NAME
#   Idempotently creates + attaches the pull-through cache IAM policy to the
#   given role so ECS task execution can import upstream images on first pull.
cdx_attach_pull_through_iam() {
    local role_name="$1"
    local account policy_name policy_arn
    account=$(aws sts get-caller-identity --query "Account" --output text)
    policy_name="CdxEcrPullThroughCache"
    policy_arn="arn:aws:iam::${account}:policy/${policy_name}"

    if ! aws iam get-policy --policy-arn "$policy_arn" > /dev/null 2>&1; then
        aws iam create-policy --policy-name "$policy_name" \
            --description "Allows ECS to pull images via the Cloudanix ECR pull-through cache" \
            --policy-document "$(cdx_pull_through_iam_policy_doc)" > /dev/null
        ok "IAM policy created: $policy_name"
    fi
    aws iam attach-role-policy --role-name "$role_name" --policy-arn "$policy_arn" 2>/dev/null || true
    ok "Pull-through cache IAM attached to $role_name"
}

# =============================================================================
# REQUIRE ENVIRONMENT VARIABLES
# =============================================================================

# require_env VAR_NAME...
#   Checks that all named environment variables are set and non-empty
#   Exits with error if any are missing
require_env() {
    local missing=()
    for var_name in "$@"; do
        if [[ -z "${!var_name:-}" ]]; then
            missing+=("$var_name")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        error "Missing required environment variables: ${missing[*]}"
        return 1
    fi
    return 0
}

# =============================================================================
# CLEANUP HELPERS (used by aws-jit-*/cleanup/cleanup.sh)
# =============================================================================
# Shared building blocks for the discovery-based AWS JIT teardown scripts.
# The rules they follow:
#   - Only touch resources we can attribute to Cloudanix: fixed names, our
#     tags, or IDs recorded in state. Anything else is reported, never deleted.
#   - Never report success for a call that failed. Failures are collected in
#     CDX_CL_FAILURES and printed at the end.
#   - Wait on real AWS state (waiters / polling), not fixed sleeps.
# Callers run with `set +e`: every helper checks its own result.
# =============================================================================

CDX_CL_FAILURES=()
CDX_CL_NOTES=()
declare -gA CDX_CL_KEPT=()  # resource id -> reason it was deliberately kept

# CLI error text that means "already gone" (treated as success).
_CDX_CL_GONE_RE='NotFound|NoSuchBucket|NoSuchEntity|does not exist|InvalidVpcPeeringConnectionID|InvalidAllocationID|InvalidGroup\.NotFound|InvalidVpcID|InvalidSubnetID|InvalidRouteTableID|InvalidInternetGatewayID|InvalidNetworkInterfaceID|InvalidVpcEndpointId|InvalidNatGatewayID|ResourceNotFoundException|ClusterNotFoundException|ServiceNotFoundException|FileSystemNotFound|MountTargetNotFound|AccessPointNotFound|NamespaceNotFound|ServiceNotFound'
# CLI error text that means "still in use, try again shortly".
_CDX_CL_RETRY_RE='DependencyViolation|InUse|in use|ResourceInUse|has dependencies|ClusterContainsServices|ClusterContainsTasks|IncorrectState|ResourceInUseException'

_cdx_cl_fail() {
    local msg
    msg=$(printf '%s\n' "$2" | grep -v '^[[:space:]]*$' | tail -1)
    warn "FAILED: $1 — ${msg:-unknown error}"
    CDX_CL_FAILURES+=("$1 — ${msg:-unknown error}")
}

# cdx_cl_run DESCRIPTION CMD [ARGS...]
#   Runs CMD; prints ok on success or "already gone", records a failure otherwise.
cdx_cl_run() {
    local desc="$1"; shift
    local err
    if err=$("$@" 2>&1 >/dev/null); then ok "$desc"; return 0; fi
    if grep -qE "$_CDX_CL_GONE_RE" <<< "$err"; then ok "$desc (already gone)"; return 0; fi
    _cdx_cl_fail "$desc" "$err"
    return 1
}

# cdx_cl_run_retry TRIES DELAY_SECONDS DESCRIPTION CMD [ARGS...]
#   Like cdx_cl_run, but retries while AWS reports the resource is still in use.
cdx_cl_run_retry() {
    local tries="$1" delay="$2" desc="$3"; shift 3
    local i err=""
    for (( i = 1; i <= tries; i++ )); do
        if err=$("$@" 2>&1 >/dev/null); then ok "$desc"; return 0; fi
        if grep -qE "$_CDX_CL_GONE_RE" <<< "$err"; then ok "$desc (already gone)"; return 0; fi
        grep -qE "$_CDX_CL_RETRY_RE" <<< "$err" || break
        if (( i < tries )); then
            info "  still in use, retrying in ${delay}s ($i/$tries)..."
            sleep "$delay"
        fi
    done
    _cdx_cl_fail "$desc" "$err"
    return 1
}

# cdx_cl_keep ID REASON — record that a resource was deliberately left in place.
cdx_cl_keep() { CDX_CL_KEPT["$1"]="$2"; }

# cdx_cl_resolve_region STATE_REGION
#   Region precedence: state file → AWS_REGION / AWS_DEFAULT_REGION (CloudShell
#   sets these) → ~/.aws/config. `aws configure get region` reads only the
#   config file, so the environment must be checked first. Prints "" if unknown.
cdx_cl_resolve_region() {
    local r="${1:-}"
    [[ -z "$r" ]] && r="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
    [[ -z "$r" ]] && r="$(aws configure get region 2>/dev/null || true)"
    printf '%s' "$r"
}

# cdx_cl_tags_owned TAGS_JSON
#   True if a tag list ([{Key,Value}] or [{key,value}]) carries a Cloudanix
#   ownership marker used by the current or legacy setup scripts.
cdx_cl_tags_owned() {
    jq -e '
      [ .[]? | { k: ((.Key // .key // "") | ascii_downcase),
                 v: ((.Value // .value // "") | ascii_downcase) } ]
      | any(.[];
            (.k == "asset-owner" and .v == "cloudanix")
         or (.k == "owner"       and .v == "cloudanix")
         or (.k == "created_by"  and .v == "cloudanix")
         or (.k == "purpose" and (.v | IN("database-iam-jit","db-jit","jit_db","vm-jit","jit_vm",
                                           "eks-jit","jit_k8s","cdx-jit-k8s","cdx-jit-db","cdx-jit-vm"))))
    ' > /dev/null 2>&1 <<< "${1:-[]}"
}

# cdx_cl_foreign_enis VPC_ID SG_NAME_PREFIX
#   Prints one line per network interface in the VPC that JIT did not create:
#   anything except NAT gateway ENIs and ENIs whose security groups all start
#   with SG_NAME_PREFIX. Fails closed: if the ENIs cannot be listed, prints a
#   line so the caller keeps the VPC.
cdx_cl_foreign_enis() {
    local out
    if ! out=$(aws ec2 describe-network-interfaces --filters "Name=vpc-id,Values=$1" --output json 2>&1); then
        echo "unknown  -  could not list network interfaces: $(printf '%s' "$out" | tail -1)"
        return 0
    fi
    jq -r --arg p "$2" '.NetworkInterfaces[]?
        | select(.InterfaceType != "nat_gateway")
        | select(((.Groups // []) | length) == 0
                 or any(.Groups[]; (.GroupName | startswith($p)) | not))
        | "\(.NetworkInterfaceId)  \(.InterfaceType // "interface")  \(.Description // "")"' <<< "$out"
}

# cdx_cl_foreign_peerings VPC_ID [OUR_PCX_ID...]
#   Prints live peering connections on the VPC that are not in our list.
cdx_cl_foreign_peerings() {
    local vpc="$1"; shift
    local ours=" $* " side p
    for side in requester-vpc-info accepter-vpc-info; do
        for p in $(aws ec2 describe-vpc-peering-connections \
            --filters "Name=${side}.vpc-id,Values=$vpc" "Name=status-code,Values=active,pending-acceptance,provisioning" \
            --query 'VpcPeeringConnections[].VpcPeeringConnectionId' --output text 2>/dev/null); do
            [[ "$ours" == *" $p "* ]] || echo "$p"
        done
    done | sort -u
}

# cdx_cl_classify_vpc VPC_ID SG_NAME_PREFIX TAGS_JSON PRODUCT_LABEL [OUR_PCX_ID...]
#   Decides what cleanup may do with a VPC found by our Name tag. Prints:
#     line 1: delete | keep | ask
#     line 2: one-line reason (empty for delete)
#     line 3+: details (foreign ENIs / peerings)
#   keep  — something JIT did not create lives in or peers with the VPC
#   ask   — Name tag matches but no Cloudanix ownership tag
#   delete— ours and nothing foreign attached
cdx_cl_classify_vpc() {
    local vpc="$1" prefix="$2" tags="$3" label="$4"; shift 4
    local fe fp n
    fe=$(cdx_cl_foreign_enis "$vpc" "$prefix")
    fp=$(cdx_cl_foreign_peerings "$vpc" "$@")
    if [[ -n "$fe" || -n "$fp" ]]; then
        n=$( { [[ -n "$fe" ]] && printf '%s\n' "$fe"; [[ -n "$fp" ]] && printf '%s\n' $fp; } | grep -c . )
        echo "keep"
        echo "has $n network interface(s)/peering(s) not created by $label"
        [[ -n "$fe" ]] && printf '%s\n' "$fe"
        [[ -n "$fp" ]] && printf 'peering %s\n' $fp
    elif cdx_cl_tags_owned "$tags"; then
        echo "delete"; echo ""
    else
        echo "ask"
        echo "Name tag matches but it has no Cloudanix ownership tag"
    fi
}

# cdx_cl_delete_peering PCX_ID
#   Removes routes in THIS account that point at the peering (hub, existing
#   customer VPC, or a same-account DB/VM/EKS VPC), then deletes the peering.
#   Routes in other accounts must be removed there.
cdx_cl_delete_peering() {
    local pcx="$1" rt cidr cidr6
    while read -r rt cidr cidr6; do
        [[ -z "$rt" ]] && continue
        if [[ -n "$cidr" && "$cidr" != "-" ]]; then
            cdx_cl_run "Route removed: $rt $cidr → $pcx" \
                aws ec2 delete-route --route-table-id "$rt" --destination-cidr-block "$cidr"
        fi
        if [[ -n "$cidr6" && "$cidr6" != "-" ]]; then
            cdx_cl_run "Route removed: $rt $cidr6 → $pcx" \
                aws ec2 delete-route --route-table-id "$rt" --destination-ipv6-cidr-block "$cidr6"
        fi
    done < <(aws ec2 describe-route-tables --filters "Name=route.vpc-peering-connection-id,Values=$pcx" \
                --output json 2>/dev/null \
             | jq -r --arg p "$pcx" '.RouteTables[]? | .RouteTableId as $rt | .Routes[]?
                   | select(.VpcPeeringConnectionId == $p)
                   | "\($rt) \(.DestinationCidrBlock // "-") \(.DestinationIpv6CidrBlock // "-")"')
    cdx_cl_run "VPC peering deleted: $pcx" aws ec2 delete-vpc-peering-connection --vpc-peering-connection-id "$pcx"
}

# cdx_cl_cluster_services CLUSTER — prints the names of the cluster's ACTIVE services.
cdx_cl_cluster_services() {
    local arns i
    mapfile -t arns < <(aws ecs list-services --cluster "$1" --query 'serviceArns' --output text 2>/dev/null \
        | tr '\t' '\n' | awk 'NF && $0 != "None"')
    for (( i = 0; i < ${#arns[@]}; i += 10 )); do
        aws ecs describe-services --cluster "$1" --services "${arns[@]:i:10}" \
            --query 'services[?status==`ACTIVE`].serviceName' --output text 2>/dev/null
    done | tr '\t' '\n' | awk 'NF && $0 != "None"'
}

# cdx_cl_delete_services CLUSTER SERVICE...
#   Scales each service to 0, deletes it, and waits until it is INACTIVE so the
#   task ENIs are released before SGs/subnets/EFS are deleted.
cdx_cl_delete_services() {
    local cluster="$1"; shift
    local s deleted=()
    for s in "$@"; do
        aws ecs update-service --cluster "$cluster" --service "$s" --desired-count 0 > /dev/null 2>&1
        if cdx_cl_run "ECS service deleted: $cluster/$s" \
            aws ecs delete-service --cluster "$cluster" --service "$s" --force; then
            deleted+=("$s")
        fi
    done
    (( ${#deleted[@]} == 0 )) && return 0
    info "Waiting for ECS services in $cluster to stop (up to 10 min)..."
    aws ecs wait services-inactive --cluster "$cluster" --services "${deleted[@]}" 2>/dev/null \
        || warn "Some services in $cluster are still draining; later steps retry while resources are in use."
}

# cdx_cl_deregister_task_families FAMILY...
#   Deregisters ACTIVE revisions whose family is exactly FAMILY or FAMILY-<n>.
#   (--family-prefix alone would also match unrelated families like proxysql-prod.)
cdx_cl_deregister_task_families() {
    local fam arn f n=0
    for fam in "$@"; do
        for arn in $(aws ecs list-task-definitions --family-prefix "$fam" --status ACTIVE \
            --query 'taskDefinitionArns' --output text 2>/dev/null); do
            f="${arn##*/}"; f="${f%:*}"
            [[ "$f" == "$fam" || "$f" =~ ^"$fam"-[0-9]+$ ]] || continue
            if cdx_cl_run "Task definition deregistered: ${arn##*/}" \
                aws ecs deregister-task-definition --task-definition "$arn"; then
                n=$((n + 1))
            fi
        done
    done
    info "Task definition revisions deregistered: $n"
}

# cdx_cl_delete_namespace NAMESPACE_ID — deletes its services, then the namespace.
cdx_cl_delete_namespace() {
    local ns="$1" svc
    for svc in $(aws servicediscovery list-services --filters "Name=NAMESPACE_ID,Values=$ns,Condition=EQ" \
        --query 'Services[].Id' --output text 2>/dev/null); do
        cdx_cl_run_retry 6 10 "Service discovery service deleted: $svc" \
            aws servicediscovery delete-service --id "$svc"
    done
    local op out tries=0 st
    if ! out=$(aws servicediscovery delete-namespace --id "$ns" --query 'OperationId' --output text 2>&1); then
        if grep -qE "$_CDX_CL_GONE_RE" <<< "$out"; then ok "Service Connect namespace already gone: $ns"; return 0; fi
        _cdx_cl_fail "Service Connect namespace deleted: $ns" "$out"; return 1
    fi
    op="$out"
    # Namespace deletion is asynchronous; wait for the operation to finish.
    while (( tries < 30 )); do
        st=$(aws servicediscovery get-operation --operation-id "$op" --query 'Operation.Status' --output text 2>/dev/null)
        case "$st" in
            SUCCESS) ok "Service Connect namespace deleted: $ns"; return 0 ;;
            FAIL)    _cdx_cl_fail "Service Connect namespace deleted: $ns" \
                         "$(aws servicediscovery get-operation --operation-id "$op" --query 'Operation.ErrorMessage' --output text 2>/dev/null)"
                     return 1 ;;
        esac
        sleep 5; tries=$((tries + 1))
    done
    warn "Namespace $ns deletion still in progress (operation $op)"
}

# cdx_cl_delete_efs FILE_SYSTEM_ID — mount targets (waited), access points, file system.
cdx_cl_delete_efs() {
    local fs="$1" x n waited=0
    for x in $(aws efs describe-mount-targets --file-system-id "$fs" \
        --query 'MountTargets[].MountTargetId' --output text 2>/dev/null); do
        cdx_cl_run "EFS mount target deleted: $x" aws efs delete-mount-target --mount-target-id "$x"
    done
    while n=$(aws efs describe-mount-targets --file-system-id "$fs" \
              --query 'length(MountTargets)' --output text 2>/dev/null) && [[ "$n" != "0" ]]; do
        if (( waited >= 300 )); then warn "EFS $fs still has $n mount target(s) after 5 min"; break; fi
        sleep 10; waited=$((waited + 10))
    done
    for x in $(aws efs describe-access-points --file-system-id "$fs" \
        --query 'AccessPoints[].AccessPointId' --output text 2>/dev/null); do
        cdx_cl_run "EFS access point deleted: $x" aws efs delete-access-point --access-point-id "$x"
    done
    cdx_cl_run_retry 6 15 "EFS deleted: $fs" aws efs delete-file-system --file-system-id "$fs"
}

# cdx_cl_wait_sg_free SG_ID [TIMEOUT_SECONDS]
#   Waits until no network interface uses the security group.
cdx_cl_wait_sg_free() {
    local sg="$1" timeout="${2:-300}" waited=0 n
    while n=$(aws ec2 describe-network-interfaces --filters "Name=group-id,Values=$sg" \
              --query 'length(NetworkInterfaces)' --output text 2>/dev/null) && [[ "$n" != "0" ]]; do
        if (( waited >= timeout )); then
            warn "$n network interface(s) still use $sg after ${timeout}s"
            return 1
        fi
        info "  waiting for $n network interface(s) to release $sg..."
        sleep 15; waited=$((waited + 15))
    done
    return 0
}

# cdx_cl_delete_sg SG_ID LABEL — waits until unused, then deletes.
cdx_cl_delete_sg() {
    cdx_cl_wait_sg_free "$1" 300
    cdx_cl_run_retry 4 15 "Security group deleted: $2 ($1)" aws ec2 delete-security-group --group-id "$1" \
        || CDX_CL_NOTES+=("Security group $2 ($1) could not be deleted. If another security group references it in a rule, remove that rule and re-run cleanup.")
}

# cdx_cl_delete_nat_gateways VPC_ID
#   Deletes the VPC's NAT gateways, waits until they are gone, then releases
#   ONLY the Elastic IPs those NAT gateways used (and only if still unattached).
#   Other Elastic IPs in the account are never touched.
cdx_cl_delete_nat_gateways() {
    local vpc="$1" live allocs a assoc n
    # All NATs in the VPC, including ones deleted by an earlier partial run,
    # so their EIPs are still released.
    allocs=$(aws ec2 describe-nat-gateways --filter "Name=vpc-id,Values=$vpc" \
        --query 'NatGateways[].NatGatewayAddresses[].AllocationId' --output text 2>/dev/null | tr '\t' '\n' | sort -u)
    live=$(aws ec2 describe-nat-gateways --filter "Name=vpc-id,Values=$vpc" "Name=state,Values=pending,available,deleting" \
        --query 'NatGateways[].NatGatewayId' --output text 2>/dev/null)
    for n in $live; do
        cdx_cl_run "NAT gateway deletion started: $n" aws ec2 delete-nat-gateway --nat-gateway-id "$n"
    done
    if [[ -n "$live" ]]; then
        info "Waiting for NAT gateway(s) to finish deleting (usually 1–5 min)..."
        local waited=0 pending
        # Poll instead of `aws ec2 wait nat-gateway-deleted`, which older CLIs lack.
        # shellcheck disable=SC2086
        while pending=$(aws ec2 describe-nat-gateways --nat-gateway-ids $live \
                  --query 'NatGateways[?State!=`deleted`].NatGatewayId' --output text 2>/dev/null) \
              && [[ -n "$pending" && "$pending" != "None" ]]; do
            if (( waited >= 600 )); then
                warn "NAT gateway(s) $pending not deleted after 10 min; Elastic IP release may fail — re-run cleanup."
                break
            fi
            sleep 15; waited=$((waited + 15))
        done
    fi
    for a in $allocs; do
        [[ -z "$a" || "$a" == "None" ]] && continue
        if ! assoc=$(aws ec2 describe-addresses --allocation-ids "$a" \
            --query 'Addresses[0].AssociationId' --output text 2>/dev/null); then
            continue   # already released
        fi
        if [[ -n "$assoc" && "$assoc" != "None" ]]; then
            cdx_cl_keep "$a" "Elastic IP is now attached to something else"
            info "Kept Elastic IP $a — it is attached to another resource"
            continue
        fi
        cdx_cl_run "Elastic IP released: $a (was used by the NAT gateway)" \
            aws ec2 release-address --allocation-id "$a"
    done
}

# cdx_cl_teardown_vpc VPC_ID SG_NAME_PREFIX
#   Deletes a VPC that Cloudanix created, and everything left inside it.
#   The caller must already have decided the VPC is ours; this re-checks for
#   foreign network interfaces first and refuses if any appeared.
cdx_cl_teardown_vpc() {
    local vpc="$1" prefix="$2" foreign x ids sg rules waited
    step "Cloudanix VPC $vpc"

    foreign=$(cdx_cl_foreign_enis "$vpc" "$prefix")
    if [[ -n "$foreign" ]]; then
        warn "Keeping VPC $vpc — it now has network interfaces JIT did not create:"
        printf '      %s\n' "$foreign"
        cdx_cl_keep "$vpc" "has network interfaces not created by JIT"
        return 1
    fi

    # 1. VPC endpoints (they hold ENIs)
    ids=$(aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=$vpc" \
        --query 'VpcEndpoints[?State!=`deleted` && State!=`deleting`].VpcEndpointId' --output text 2>/dev/null)
    for x in $ids; do
        cdx_cl_run "VPC endpoint deleted: $x" aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$x"
    done

    # 2. NAT gateways + their Elastic IPs only
    cdx_cl_delete_nat_gateways "$vpc"

    # 3. Wait for ENIs (ECS tasks, EFS, endpoints) to detach, then remove leftovers
    waited=0
    while x=$(aws ec2 describe-network-interfaces --filters "Name=vpc-id,Values=$vpc" "Name=status,Values=in-use" \
              --query 'length(NetworkInterfaces)' --output text 2>/dev/null) && [[ "$x" != "0" ]]; do
        if (( waited >= 600 )); then warn "$x network interface(s) still in use in $vpc after 10 min"; break; fi
        info "  waiting for $x network interface(s) in $vpc to detach..."
        sleep 15; waited=$((waited + 15))
    done
    for x in $(aws ec2 describe-network-interfaces --filters "Name=vpc-id,Values=$vpc" "Name=status,Values=available" \
        --query 'NetworkInterfaces[].NetworkInterfaceId' --output text 2>/dev/null); do
        cdx_cl_run "Network interface deleted: $x" aws ec2 delete-network-interface --network-interface-id "$x"
    done

    # 4. Security groups: drop group-to-group rules first so SGs that reference
    #    each other can be deleted, then delete every non-default SG.
    for sg in $(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc" \
        --query 'SecurityGroups[].GroupId' --output text 2>/dev/null); do
        rules=$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$sg" \
            --query 'SecurityGroupRules[?ReferencedGroupInfo.GroupId!=null && !IsEgress].SecurityGroupRuleId' --output text 2>/dev/null)
        # shellcheck disable=SC2086
        [[ -n "$rules" ]] && aws ec2 revoke-security-group-ingress --group-id "$sg" --security-group-rule-ids $rules > /dev/null 2>&1
        rules=$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$sg" \
            --query 'SecurityGroupRules[?ReferencedGroupInfo.GroupId!=null && IsEgress].SecurityGroupRuleId' --output text 2>/dev/null)
        # shellcheck disable=SC2086
        [[ -n "$rules" ]] && aws ec2 revoke-security-group-egress --group-id "$sg" --security-group-rule-ids $rules > /dev/null 2>&1
    done
    ids=$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc" \
        --query "SecurityGroups[?GroupName!='default'].GroupId" --output text 2>/dev/null)
    for sg in $ids; do
        cdx_cl_run_retry 6 15 "Security group deleted: $sg" aws ec2 delete-security-group --group-id "$sg"
    done

    # 5. Subnets
    for x in $(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc" \
        --query 'Subnets[].SubnetId' --output text 2>/dev/null); do
        cdx_cl_run_retry 6 15 "Subnet deleted: $x" aws ec2 delete-subnet --subnet-id "$x"
    done

    # 6. Internet gateways
    for x in $(aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=$vpc" \
        --query 'InternetGateways[].InternetGatewayId' --output text 2>/dev/null); do
        cdx_cl_run_retry 4 15 "Internet gateway detached: $x" \
            aws ec2 detach-internet-gateway --internet-gateway-id "$x" --vpc-id "$vpc" \
            && cdx_cl_run "Internet gateway deleted: $x" aws ec2 delete-internet-gateway --internet-gateway-id "$x"
    done

    # 7. Route tables (all except the main one, which goes with the VPC)
    while read -r x; do
        [[ -z "$x" ]] && continue
        local assoc
        for assoc in $(aws ec2 describe-route-tables --route-table-ids "$x" \
            --query 'RouteTables[0].Associations[?!Main].RouteTableAssociationId' --output text 2>/dev/null); do
            aws ec2 disassociate-route-table --association-id "$assoc" > /dev/null 2>&1
        done
        cdx_cl_run "Route table deleted: $x" aws ec2 delete-route-table --route-table-id "$x"
    done < <(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$vpc" --output json 2>/dev/null \
             | jq -r '.RouteTables[]? | select(any(.Associations[]?; .Main == true) | not) | .RouteTableId')

    # 8. The VPC itself
    cdx_cl_run_retry 6 15 "VPC deleted: $vpc" aws ec2 delete-vpc --vpc-id "$vpc"
}

# cdx_cl_delete_role ROLE_NAME
#   Detaches managed policies, deletes inline policies, removes the role from
#   instance profiles, then deletes the role. Managed policies are NOT deleted
#   here — use cdx_cl_delete_policy_if_unused for policies we created.
cdx_cl_delete_role() {
    local role="$1" x
    aws iam get-role --role-name "$role" > /dev/null 2>&1 || return 0
    for x in $(aws iam list-attached-role-policies --role-name "$role" \
        --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null); do
        cdx_cl_run "Detached ${x##*/} from $role" aws iam detach-role-policy --role-name "$role" --policy-arn "$x"
    done
    for x in $(aws iam list-role-policies --role-name "$role" --query 'PolicyNames' --output text 2>/dev/null); do
        cdx_cl_run "Inline policy deleted: $role/$x" aws iam delete-role-policy --role-name "$role" --policy-name "$x"
    done
    for x in $(aws iam list-instance-profiles-for-role --role-name "$role" \
        --query 'InstanceProfiles[].InstanceProfileName' --output text 2>/dev/null); do
        cdx_cl_run "Removed $role from instance profile $x" \
            aws iam remove-role-from-instance-profile --instance-profile-name "$x" --role-name "$role"
    done
    cdx_cl_run "IAM role deleted: $role" aws iam delete-role --role-name "$role"
}

# cdx_cl_delete_policy_if_unused POLICY_ARN
#   Deletes a customer-managed policy only when nothing is attached to it any
#   more. Shared policies (e.g. CdxEcrPullThroughCache used by another JIT
#   product) are kept automatically.
cdx_cl_delete_policy_if_unused() {
    local arn="$1" name="${1##*/}" n v
    aws iam get-policy --policy-arn "$arn" > /dev/null 2>&1 || return 0
    n=$(aws iam list-entities-for-policy --policy-arn "$arn" \
        --query '[length(PolicyRoles), length(PolicyUsers), length(PolicyGroups)] | sum(@)' --output text 2>/dev/null || echo "?")
    if [[ "$n" != "0" ]]; then
        info "Kept IAM policy $name — still attached to $n other role/user/group"
        cdx_cl_keep "$name" "still attached to $n other role/user/group"
        return 0
    fi
    for v in $(aws iam list-policy-versions --policy-arn "$arn" \
        --query 'Versions[?IsDefaultVersion==`false`].VersionId' --output text 2>/dev/null); do
        aws iam delete-policy-version --policy-arn "$arn" --version-id "$v" > /dev/null 2>&1
    done
    cdx_cl_run "IAM policy deleted: $name" aws iam delete-policy --policy-arn "$arn"
}

# cdx_cl_delete_instance_profile NAME — removes remaining roles, then deletes it.
cdx_cl_delete_instance_profile() {
    local ip="$1" r
    aws iam get-instance-profile --instance-profile-name "$ip" > /dev/null 2>&1 || return 0
    for r in $(aws iam get-instance-profile --instance-profile-name "$ip" \
        --query 'InstanceProfile.Roles[].RoleName' --output text 2>/dev/null); do
        aws iam remove-role-from-instance-profile --instance-profile-name "$ip" --role-name "$r" > /dev/null 2>&1
    done
    cdx_cl_run "Instance profile deleted: $ip" aws iam delete-instance-profile --instance-profile-name "$ip"
}

# cdx_cl_bucket_region BUCKET — prints the bucket's region; fails if it doesn't exist.
cdx_cl_bucket_region() {
    local r
    r=$(aws s3api get-bucket-location --bucket "$1" --query 'LocationConstraint' --output text 2>/dev/null) || return 1
    case "$r" in ""|None|null) r="us-east-1" ;; EU) r="eu-west-1" ;; esac
    printf '%s' "$r"
}

# cdx_cl_find_buckets NAME_PREFIX REGION — buckets starting with the prefix in REGION.
cdx_cl_find_buckets() {
    local b
    for b in $(aws s3api list-buckets --query "Buckets[?starts_with(Name, '$1')].Name" --output text 2>/dev/null); do
        [[ "$(cdx_cl_bucket_region "$b" 2>/dev/null)" == "$2" ]] && echo "$b"
    done
}

# cdx_cl_bucket_owned BUCKET — true if the bucket carries a Cloudanix tag.
cdx_cl_bucket_owned() {
    cdx_cl_tags_owned "$(aws s3api get-bucket-tagging --bucket "$1" --query 'TagSet' --output json 2>/dev/null || echo '[]')"
}

# cdx_cl_delete_bucket BUCKET
#   Deletes every object version and delete marker (works for versioned
#   buckets, unlike `aws s3 rb --force`), then deletes the bucket.
cdx_cl_delete_bucket() {
    local b="$1" region page tmp n out total=0
    if ! region=$(cdx_cl_bucket_region "$b"); then ok "S3 bucket already gone: $b"; return 0; fi
    tmp=$(mktemp)
    while :; do
        if ! page=$(aws s3api list-object-versions --bucket "$b" --region "$region" --max-items 500 --output json 2>&1); then
            _cdx_cl_fail "Empty S3 bucket $b" "$page"; rm -f "$tmp"; return 1
        fi
        [[ -z "$page" ]] && break
        jq '{Objects: ([(.Versions // [])[], (.DeleteMarkers // [])[]] | map({Key, VersionId})), Quiet: true}' \
            <<< "$page" > "$tmp" 2>/dev/null
        n=$(jq '.Objects | length' "$tmp" 2>/dev/null)
        [[ -z "$n" || "$n" == "0" ]] && break
        if ! out=$(aws s3api delete-objects --bucket "$b" --region "$region" --delete "file://$tmp" --output json 2>&1); then
            _cdx_cl_fail "Empty S3 bucket $b" "$out"; rm -f "$tmp"; return 1
        fi
        if jq -e '(.Errors // []) | length > 0' <<< "$out" > /dev/null 2>&1; then
            _cdx_cl_fail "Empty S3 bucket $b" "$(jq -r '.Errors[0] | "\(.Code): \(.Message) (\(.Key))"' <<< "$out")"
            rm -f "$tmp"; return 1
        fi
        total=$((total + n))
        info "  removed $total object version(s) from $b..."
    done
    rm -f "$tmp"
    cdx_cl_run "S3 bucket deleted: $b" aws s3api delete-bucket --bucket "$b" --region "$region"
}

# cdx_cl_secret_exists NAME — true if the secret exists and is not scheduled for deletion.
cdx_cl_secret_exists() {
    local d
    d=$(aws secretsmanager describe-secret --secret-id "$1" --query 'DeletedDate' --output text 2>/dev/null) || return 1
    [[ "$d" == "None" ]]
}

# cdx_cl_print_summary STATE_FILE DISPLAY_NAME REMAINING_COUNT
#   Prints failures/notes. Removes the state file only when nothing failed
#   and nothing unexpected is left, so hints survive for a re-run.
cdx_cl_print_summary() {
    local state="$1" name="$2" remaining="${3:-0}" x
    echo ""
    if (( ${#CDX_CL_FAILURES[@]} == 0 && remaining == 0 )); then
        ok "$name cleanup complete."
        if [[ -n "$state" && -f "$state" ]]; then rm -f "$state" && ok "State file removed"; fi
    else
        warn "$name cleanup finished with problems. These steps failed:"
        for x in "${CDX_CL_FAILURES[@]}"; do warn "  • $x"; done
        warn "Re-run ./setup.sh --cleanup to retry. It is safe to repeat."
        [[ -n "$state" && -f "$state" ]] && info "State file kept so the re-run has the same hints."
    fi
    if (( ${#CDX_CL_KEPT[@]} > 0 )); then
        echo ""
        info "Kept on purpose:"
        for x in "${!CDX_CL_KEPT[@]}"; do info "  • $x — ${CDX_CL_KEPT[$x]}"; done
    fi
    if (( ${#CDX_CL_NOTES[@]} > 0 )); then
        echo ""
        for x in "${CDX_CL_NOTES[@]}"; do warn "$x"; done
    fi
}

# =============================================================================
# EXPORT ALL FUNCTIONS
# =============================================================================

export -f _timestamp log ok info warn error step
export -f prompt_with_default prompt_yes_no prompt_selection
export -f init_state save_state load_state mark_step_complete is_step_complete
export -f get_step_output set_config_value get_config_value
export -f get_any_step_output cdx_share_summary
export -f verify_aws_account verify_azure_subscription
export -f prompt_aws_credentials switch_aws_account
export -f validate_aws_account_id validate_azure_subscription_id validate_cidr
export -f validate_arn validate_region validate_alphanumeric_dash
export -f validate_semver_or_latest validate_boolean validate_nonempty validate
export -f validate_storage_account_name validate_keyvault_name
export -f handle_error show_progress mask_sensitive parse_step_output
export -f show_account_switch_banner check_prerequisites require_env
export -f cdx_public_repo cdx_private_repo cdx_image_uri
export -f cdx_ensure_pull_through_cache cdx_pull_through_iam_policy_doc cdx_attach_pull_through_iam
