#!/usr/bin/env bash
# =============================================================================
# AWS JIT Database — Master Orchestrator
# =============================================================================
# Usage:
#   ./setup.sh                      — Run the setup wizard
#   ./setup.sh --cleanup            — Tear down resources created by a previous setup
#   ./setup.sh --cleanup --dry-run  — Show what cleanup would delete, delete nothing
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/../lib" && pwd)"

# Source shared library
if [[ ! -f "$LIB_DIR/common.sh" ]]; then
    echo "[ERROR] Shared library not found: $LIB_DIR/common.sh" >&2
    echo "        Expected at: $LIB_DIR/common.sh" >&2
    exit 1
fi
source "$LIB_DIR/common.sh"

# Source configuration schema
source "$SCRIPT_DIR/config.sh"

# State file location
STATE_FILE="$SCRIPT_DIR/.state.json"

# =============================================================================
# ARGUMENT PARSING
# =============================================================================
# Supported (customer-facing): --cleanup [--dry-run], --share
# Hidden (internal/ops):        --sync-ecr
#   --sync-ecr switches image sourcing from the default ECR pull-through cache
#   to the legacy docker pull/tag/push sync (sourcing from public ECR, pushing
#   into the customer's private ECR). It is deliberately NOT shown in help or
#   the menu.
# =============================================================================

MODE_ARG=""
CDX_ECR_MODE="pull-through"   # default: silent pull-through cache
for _arg in "$@"; do
    case "$_arg" in
        --sync-ecr)
            CDX_ECR_MODE="sync"
            ;;
        --cleanup|--share)
            MODE_ARG="$_arg"
            ;;
        --dry-run)
            # With --cleanup: show the cleanup plan without deleting anything
            export CDX_CL_DRY_RUN=true
            ;;
        *)
            # ignore unknown/positional args (kept for backward compatibility)
            ;;
    esac
done
export CDX_ECR_MODE

# =============================================================================
# CLEANUP MODE
# =============================================================================

if [[ "$MODE_ARG" == "--cleanup" ]]; then
    echo ""
    echo -e "${_CLR_BOLD}=== Cleanup: $SETUP_DISPLAY_NAME ===${_CLR_RESET}"
    echo ""

    if [[ -f "$STATE_FILE" ]]; then
        info "State file found — will use it for resource hints."
        if load_state "$STATE_FILE" > /dev/null 2>&1; then
            scope_mode=$(jq -r '.scope_mode // "unknown"' "$STATE_FILE" 2>/dev/null)
            info "Recorded scope: $scope_mode"
        fi
    else
        warn "No state file found — cleanup will DISCOVER resources by name/tag."
        info "This finds JIT DB resources (cluster, services, EFS, VPC, roles) automatically."
    fi
    # cleanup.sh prints the plan (region, account, every resource) and asks
    # for confirmation before deleting anything.

    if [[ -f "$SCRIPT_DIR/cleanup/cleanup.sh" ]]; then
        source "$SCRIPT_DIR/cleanup/cleanup.sh"
    else
        error "No cleanup script found at $SCRIPT_DIR/cleanup/cleanup.sh"
        error "Re-install to fetch it: curl ... | bash -s -- $SETUP_TYPE"
        exit 1
    fi
    exit 0
fi

# =============================================================================
# SHARE MODE — print the infra details Cloudanix needs (no secrets)
# =============================================================================

if [[ "$MODE_ARG" == "--share" ]]; then
    cdx_share_summary "$STATE_FILE" "$SETUP_TYPE"
    exit $?
fi

# =============================================================================
# MAIN SETUP FLOW
# =============================================================================

echo ""
echo -e "${_CLR_BOLD}╔══════════════════════════════════════════════════════════════════╗${_CLR_RESET}"
echo -e "${_CLR_BOLD}║            $SETUP_DISPLAY_NAME Setup                            ║${_CLR_RESET}"
echo -e "${_CLR_BOLD}╚══════════════════════════════════════════════════════════════════╝${_CLR_RESET}"
echo ""

# Check prerequisites
check_prerequisites "${PREREQUISITES[@]}" || exit 1
ok "All prerequisites available: ${PREREQUISITES[*]}"

# =============================================================================
# STATE: RESUME OR FRESH
# =============================================================================

RESUME_MODE=false
SELECTED_SCOPE_MODE=""

if [[ -f "$STATE_FILE" ]]; then
    local_state=$(load_state "$STATE_FILE")
    if [[ $? -eq 0 ]]; then
        existing_scope=$(echo "$local_state" | jq -r '.scope_mode')
        existing_label=""
        for i in "${!SCOPE_MODES[@]}"; do
            if [[ "${SCOPE_MODES[$i]}" == "$existing_scope" ]]; then
                existing_label="${SCOPE_MODE_LABELS[$i]}"
                break
            fi
        done

        echo ""
        info "Found existing setup state (scope: ${existing_label:-$existing_scope})"
        echo ""

        prompt_selection "What do you want to do?" \
            "Resume from where you left off" \
            "Update image version on existing ECS services" \
            "Switch private ECR images to public pull-through cache" \
            "Start fresh (deletes the existing state)" || {
            error "No option selected."
            exit 1
        }

        case "$CDX_SELECTED" in
            "Resume from where you left off")
                RESUME_MODE=true
                SELECTED_SCOPE_MODE="$existing_scope"
                ;;
            "Update image version on existing ECS services")
                SELECTED_SCOPE_MODE="update-images"
                ;;
            "Switch private ECR images to public pull-through cache")
                SELECTED_SCOPE_MODE="migrate-pull-through"
                ;;
            *)
                rm -f "$STATE_FILE"
                info "Previous state cleared."
                ;;
        esac
    else
        warn "State file exists but is corrupted."
        if prompt_yes_no "Start fresh? (This will delete the corrupted state)" "n"; then
            rm -f "$STATE_FILE"
        else
            error "Cannot proceed with corrupted state file. Exiting."
            exit 1
        fi
    fi
fi

# =============================================================================
# SCOPE MODE SELECTION
# =============================================================================

if [[ -z "$SELECTED_SCOPE_MODE" ]]; then
    prompt_selection "Select deployment scope:" "${SCOPE_MODE_LABELS[@]}" || {
        error "Failed to select scope mode."
        exit 1
    }

    # Map label back to mode identifier
    for i in "${!SCOPE_MODE_LABELS[@]}"; do
        if [[ "${SCOPE_MODE_LABELS[$i]}" == "$CDX_SELECTED" ]]; then
            SELECTED_SCOPE_MODE="${SCOPE_MODES[$i]}"
            break
        fi
    done
fi

info "Scope mode: $SELECTED_SCOPE_MODE"

# Image updates run against the credentials already in this shell. They must
# not rewrite .state.json or walk the install steps.
if [[ "$SELECTED_SCOPE_MODE" == "update-images" ]]; then
    info "This updates the image tag on services that are already running. It does not create infrastructure."
    _update_script="$SCRIPT_DIR/steps/11-update-images.sh"
    if [[ ! -f "$_update_script" ]]; then
        error "Update script not found: $_update_script"
        error "Re-run the installer so this step is downloaded."
        exit 1
    fi
    bash "$_update_script"
    exit $?
fi

# Customers onboarded with the old private ECR sync keep image copies under
# cloudanix/ecr-aws-jit-*. This points those services at the public pull-through
# cache and rolls a tag. It does not read or write .state.json.
if [[ "$SELECTED_SCOPE_MODE" == "migrate-pull-through" ]]; then
    info "This switches existing services from private ECR copies to the public pull-through cache and rolls out an image tag."
    _migrate_script="$SCRIPT_DIR/migrate-to-public-ecr.sh"
    if [[ ! -f "$_migrate_script" ]]; then
        error "Migration script not found: $_migrate_script"
        error "Re-run the installer so this script is downloaded."
        exit 1
    fi
    bash "$_migrate_script"
    exit $?
fi

# =============================================================================
# DETERMINE STEPS FOR SELECTED MODE
# =============================================================================

STEPS_STR="${STEPS_FOR_MODE[$SELECTED_SCOPE_MODE]}"
ALL_STEPS=($STEPS_STR)

# Is this scope one that installs ECS workloads (and thus needs images)?
_MODE_IS_SYNC_ELIGIBLE=false
for _m in ${SYNC_ELIGIBLE_MODES:-}; do
    [[ "$_m" == "$SELECTED_SCOPE_MODE" ]] && _MODE_IS_SYNC_ELIGIBLE=true && break
done

# In --sync-ecr mode, prepend the (hidden) docker sync step so images land in
# the customer's private ECR before workloads are installed.
if [[ "$CDX_ECR_MODE" == "sync" && "$_MODE_IS_SYNC_ELIGIBLE" == true && -n "${SYNC_STEP_ID:-}" ]]; then
    if [[ " ${ALL_STEPS[*]} " != *" ${SYNC_STEP_ID} "* ]]; then
        ALL_STEPS=("$SYNC_STEP_ID" "${ALL_STEPS[@]}")
    fi
    info "ECR mode: docker sync (--sync-ecr) — images will be pushed to your private ECR"
else
    info "ECR mode: pull-through cache (default)"
fi

TOTAL_STEPS=${#ALL_STEPS[@]}

# =============================================================================
# CONFIGURATION COLLECTION
# =============================================================================

if [[ "$RESUME_MODE" == false ]]; then
    init_state "$STATE_FILE" "$SETUP_TYPE" "$SELECTED_SCOPE_MODE"

    # Auto-detect values for smart defaults
    _CURRENT_ACCOUNT_ID=$(aws sts get-caller-identity --query "Account" --output text 2>/dev/null || echo "")
    _SSO_INSTANCE_ARN=$(aws sso-admin list-instances --query "Instances[0].InstanceArn" --output text 2>/dev/null || echo "")
    # Discover existing hub VPC (for onboard scopes) via the ECS security group
    _HUB_ECS_SG=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=cdx-jit-db-ecs-sg" --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo "")
    _HUB_VPC=""; _HUB_CIDR=""
    if [[ -n "$_HUB_ECS_SG" && "$_HUB_ECS_SG" != "None" ]]; then
        _HUB_VPC=$(aws ec2 describe-security-groups --group-ids "$_HUB_ECS_SG" --query 'SecurityGroups[0].VpcId' --output text 2>/dev/null || echo "")
        [[ -n "$_HUB_VPC" && "$_HUB_VPC" != "None" ]] && _HUB_CIDR=$(aws ec2 describe-vpcs --vpc-ids "$_HUB_VPC" --query 'Vpcs[0].CidrBlock' --output text 2>/dev/null || echo "")
    fi

    step "Configuration"
    echo ""
    info "Please provide the following values. Press Enter to accept defaults."
    echo ""

    for field_def in "${CONFIG_FIELDS[@]}"; do
        IFS='|' read -r field_name field_rule field_default field_prompt field_scopes field_sensitive <<< "$field_def"

        # Check if this field applies to the selected scope mode
        if [[ "$field_scopes" != "*" ]]; then
            IFS=',' read -ra applicable_modes <<< "$field_scopes"
            applies=false
            for mode in "${applicable_modes[@]}"; do
                if [[ "$mode" == "$SELECTED_SCOPE_MODE" ]]; then
                    applies=true
                    break
                fi
            done
            if [[ "$applies" == false ]]; then
                continue
            fi
        fi

        # Skip peering-only fields when SETUP_PEERING=false
        if [[ "$field_name" == "DB_VPC_ID" || "$field_name" == "DB_VPC_CIDR" ]]; then
            _sp=$(get_config_value "$STATE_FILE" "SETUP_PEERING" 2>/dev/null || echo "true")
            if [[ "$_sp" == "false" ]]; then
                continue
            fi
        fi

        # Resolve auto-defaults
        if [[ "$field_default" == "__AUTO_SSO__" ]]; then
            field_default="${_SSO_INSTANCE_ARN:-}"
        elif [[ "$field_default" == "__AUTO_HUB_VPC__" ]]; then
            field_default="${_HUB_VPC:-}"
        elif [[ "$field_default" == "__AUTO_HUB_CIDR__" ]]; then
            field_default="${_HUB_CIDR:-}"
        elif [[ "$field_default" == "__AUTO_BUCKET__" ]]; then
            # Use JIT account ID if already collected, otherwise current account
            _jit_id=$(get_config_value "$STATE_FILE" "JIT_ACCOUNT_ID" 2>/dev/null || echo "")
            field_default="cdx-jit-db-logs-${_jit_id:-${_CURRENT_ACCOUNT_ID:-unknown}}"
        fi

        # Prompt for value with validation
        while true; do
            value=$(prompt_with_default "$field_prompt" "$field_default")
            if validate "$value" "$field_rule"; then
                set_config_value "$STATE_FILE" "$field_name" "$value"
                break
            else
                warn "Invalid format. Expected: $field_rule"
            fi
        done
    done

    # Display configuration summary
    echo ""
    step "Configuration Summary"
    echo ""

    for field_def in "${CONFIG_FIELDS[@]}"; do
        IFS='|' read -r field_name field_rule field_default field_prompt field_scopes field_sensitive <<< "$field_def"

        if [[ "$field_scopes" != "*" ]]; then
            IFS=',' read -ra applicable_modes <<< "$field_scopes"
            applies=false
            for mode in "${applicable_modes[@]}"; do
                if [[ "$mode" == "$SELECTED_SCOPE_MODE" ]]; then
                    applies=true
                    break
                fi
            done
            if [[ "$applies" == false ]]; then
                continue
            fi
        fi

        if [[ "$field_name" == "DB_VPC_ID" || "$field_name" == "DB_VPC_CIDR" ]]; then
            _sp=$(get_config_value "$STATE_FILE" "SETUP_PEERING" 2>/dev/null || echo "true")
            [[ "$_sp" == "false" ]] && continue
        fi

        stored_value=$(get_config_value "$STATE_FILE" "$field_name")
        if [[ "$field_sensitive" == "true" ]]; then
            masked=$(mask_sensitive "$stored_value")
            echo "  $field_prompt: $masked"
        else
            echo "  $field_prompt: $stored_value"
        fi
    done

    echo ""
    if ! prompt_yes_no "Proceed with these values?" "y"; then
        info "You can re-run the script to change values. State has been saved."
        exit 0
    fi
fi

# =============================================================================
# RE-PROMPT MISSING CONFIG ON RESUME
# =============================================================================

if [[ "$RESUME_MODE" == true ]]; then
    _CURRENT_ACCOUNT_ID=$(aws sts get-caller-identity --query "Account" --output text 2>/dev/null || echo "")
    _SSO_INSTANCE_ARN=$(aws sso-admin list-instances --query "Instances[0].InstanceArn" --output text 2>/dev/null || echo "")
    _HUB_ECS_SG=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=cdx-jit-db-ecs-sg" --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo "")
    _HUB_VPC=""; _HUB_CIDR=""
    if [[ -n "$_HUB_ECS_SG" && "$_HUB_ECS_SG" != "None" ]]; then
        _HUB_VPC=$(aws ec2 describe-security-groups --group-ids "$_HUB_ECS_SG" --query 'SecurityGroups[0].VpcId' --output text 2>/dev/null || echo "")
        [[ -n "$_HUB_VPC" && "$_HUB_VPC" != "None" ]] && _HUB_CIDR=$(aws ec2 describe-vpcs --vpc-ids "$_HUB_VPC" --query 'Vpcs[0].CidrBlock' --output text 2>/dev/null || echo "")
    fi

    MISSING_CONFIG=false
    for field_def in "${CONFIG_FIELDS[@]}"; do
        IFS='|' read -r field_name field_rule field_default field_prompt field_scopes field_sensitive <<< "$field_def"

        if [[ "$field_scopes" != "*" ]]; then
            IFS=',' read -ra applicable_modes <<< "$field_scopes"
            applies=false
            for mode in "${applicable_modes[@]}"; do
                if [[ "$mode" == "$SELECTED_SCOPE_MODE" ]]; then applies=true; break; fi
            done
            [[ "$applies" == false ]] && continue
        fi

        if [[ "$field_name" == "DB_VPC_ID" || "$field_name" == "DB_VPC_CIDR" ]]; then
            _sp=$(get_config_value "$STATE_FILE" "SETUP_PEERING" 2>/dev/null || echo "true")
            [[ "$_sp" == "false" ]] && continue
        fi

        stored=$(get_config_value "$STATE_FILE" "$field_name")
        if [[ -z "$stored" ]]; then
            if [[ "$MISSING_CONFIG" == false ]]; then
                echo ""
                info "Some configuration values are missing. Please provide them:"
                echo ""
                MISSING_CONFIG=true
            fi

            if [[ "$field_default" == "__AUTO_SSO__" ]]; then
                field_default="${_SSO_INSTANCE_ARN:-}"
            elif [[ "$field_default" == "__AUTO_HUB_VPC__" ]]; then
                field_default="${_HUB_VPC:-}"
            elif [[ "$field_default" == "__AUTO_HUB_CIDR__" ]]; then
                field_default="${_HUB_CIDR:-}"
            elif [[ "$field_default" == "__AUTO_BUCKET__" ]]; then
                _jit_id=$(get_config_value "$STATE_FILE" "JIT_ACCOUNT_ID" 2>/dev/null || echo "")
                field_default="cdx-jit-db-logs-${_jit_id:-${_CURRENT_ACCOUNT_ID:-unknown}}"
            fi

            while true; do
                value=$(prompt_with_default "$field_prompt" "$field_default")
                if validate "$value" "$field_rule"; then
                    set_config_value "$STATE_FILE" "$field_name" "$value"
                    break
                else
                    warn "Invalid format. Expected: $field_rule"
                fi
            done
        fi
    done
fi

# =============================================================================
# OPTIONAL VPC PEERING (new-vpc, onboard-new-account)
# =============================================================================
# When the operator opts out of VPC peering (SETUP_PEERING=false), drop the
# peering-creation step (03-setup-vpc-peering / 10-onboard-peering). The
# acceptance step (04-accept-peering) stays but runs in SG-whitelist-only mode.
# This lets a customer using Transit Gateway (or existing connectivity) skip
# peering while still whitelisting the RDS security groups and setting up roles.
if [[ "$SELECTED_SCOPE_MODE" == "new-vpc" || "$SELECTED_SCOPE_MODE" == "onboard-new-account" ]]; then
    _setup_peering=$(get_config_value "$STATE_FILE" "SETUP_PEERING")
    if [[ "$_setup_peering" == "false" ]]; then
        info "VPC peering disabled — skipping peering creation (role + SG whitelist only)"
        _filtered=()
        for _s in "${ALL_STEPS[@]}"; do
            [[ "$_s" == "03-setup-vpc-peering" || "$_s" == "10-onboard-peering" ]] && continue
            _filtered+=("$_s")
        done
        ALL_STEPS=("${_filtered[@]}")
        TOTAL_STEPS=${#ALL_STEPS[@]}
        # Ensure the accept step knows to run SG-only.
        export SETUP_PEERING="false"
    fi
fi

# =============================================================================
# COLLECT CREDENTIALS FOR ALL ACCOUNTS UP FRONT
# =============================================================================
# We determine which unique accounts are needed for the remaining steps,
# then ask for credentials for each one before any infrastructure work starts.
# This way the user does all the access-portal work at the beginning.
# =============================================================================

step "Account Credentials"
echo ""
info "We need credentials for each AWS account involved in this setup."
info "For each account, paste the temporary credentials from your AWS Access Portal."
echo ""

# Determine unique accounts needed for remaining (incomplete) steps
declare -A ACCOUNT_CREDS_COLLECTED
ACCOUNTS_NEEDED=()

for step_id in "${ALL_STEPS[@]}"; do
    # Skip already completed steps
    if is_step_complete "$STATE_FILE" "$step_id"; then
        continue
    fi

    step_account="${STEP_ACCOUNT[$step_id]:-unknown}"
    if [[ -z "${ACCOUNT_CREDS_COLLECTED[$step_account]:-}" ]]; then
        ACCOUNTS_NEEDED+=("$step_account")
        ACCOUNT_CREDS_COLLECTED["$step_account"]="pending"
    fi
done

if [[ ${#ACCOUNTS_NEEDED[@]} -eq 0 ]]; then
    info "All steps already complete!"
else
    # Store credentials in associative arrays keyed by account context
    declare -A CREDS_ACCESS_KEY
    declare -A CREDS_SECRET_KEY
    declare -A CREDS_SESSION_TOKEN
    # Cache collected creds keyed by AWS account ID so multiple step contexts
    # that resolve to the same account are only prompted for once.
    declare -A CREDS_BY_ID_AK
    declare -A CREDS_BY_ID_SK
    declare -A CREDS_BY_ID_ST

    for acct_context in "${ACCOUNTS_NEEDED[@]}"; do
        account_label="${ACCOUNT_LABELS[$acct_context]:-$acct_context}"
        account_id_field="${ACCOUNT_ID_FIELD[$acct_context]:-}"
        expected_id=""
        if [[ -n "$account_id_field" ]]; then
            expected_id=$(get_config_value "$STATE_FILE" "$account_id_field")
        fi

        # If we already collected creds for this same account ID (another
        # context maps to the same account), reuse them without re-prompting.
        if [[ -n "$expected_id" && -n "${CREDS_BY_ID_AK[$expected_id]:-}" ]]; then
            ok "$account_label ($expected_id) — reusing credentials already provided for this account"
            CREDS_ACCESS_KEY["$acct_context"]="${CREDS_BY_ID_AK[$expected_id]}"
            CREDS_SECRET_KEY["$acct_context"]="${CREDS_BY_ID_SK[$expected_id]}"
            CREDS_SESSION_TOKEN["$acct_context"]="${CREDS_BY_ID_ST[$expected_id]}"
            continue
        fi

        # Check if current creds already match this account
        current_id=$(aws sts get-caller-identity --query "Account" --output text 2>/dev/null) || current_id=""
        if [[ "$current_id" == "$expected_id" && -n "$expected_id" ]]; then
            ok "$account_label ($expected_id) — using current credentials"
            CREDS_ACCESS_KEY["$acct_context"]="${AWS_ACCESS_KEY_ID:-__current__}"
            CREDS_SECRET_KEY["$acct_context"]="${AWS_SECRET_ACCESS_KEY:-__current__}"
            CREDS_SESSION_TOKEN["$acct_context"]="${AWS_SESSION_TOKEN:-}"
            CREDS_BY_ID_AK["$expected_id"]="${AWS_ACCESS_KEY_ID:-__current__}"
            CREDS_BY_ID_SK["$expected_id"]="${AWS_SECRET_ACCESS_KEY:-__current__}"
            CREDS_BY_ID_ST["$expected_id"]="${AWS_SESSION_TOKEN:-}"
            continue
        fi

        # Prompt for credentials
        while true; do
            echo ""
            echo -e "${_CLR_YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${_CLR_RESET}"
            echo -e "${_CLR_BOLD}  ${account_label}${_CLR_RESET} (${expected_id})"
            echo -e "${_CLR_DIM}  AWS Access Portal → Select this account → 'Command line or"
            echo -e "  programmatic access' → Copy Option 1 (environment variables)${_CLR_RESET}"
            echo -e "${_CLR_YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${_CLR_RESET}"
            echo ""
            echo "  How would you like to provide credentials?"
            echo "    1) Enter each value one at a time (recommended — paste each, press Enter)"
            echo "    2) Paste all 3 lines at once, then Enter + Ctrl-D (fine on CloudShell)"
            echo "    3) Open an editor and paste the 3 lines there"
            echo ""
            cred_method=""
            read -erp "  Select [1-3] (default 1): " cred_method
            cred_method="${cred_method:-1}"

            access_key=""; secret_key=""; session_token=""
            if [[ "$cred_method" == "2" ]]; then
                echo ""
                echo "  Paste the 3 export commands below, then press Enter and Ctrl-D:"
                echo ""
                pasted_text="$(cat || true)"
                access_key=$(echo "$pasted_text" | grep 'AWS_ACCESS_KEY_ID' | sed 's/^[^=]*=//' | tr -d '"' | tr -d "'" | xargs)
                secret_key=$(echo "$pasted_text" | grep 'AWS_SECRET_ACCESS_KEY' | sed 's/^[^=]*=//' | tr -d '"' | tr -d "'" | xargs)
                session_token=$(echo "$pasted_text" | grep 'AWS_SESSION_TOKEN' | sed 's/^[^=]*=//' | tr -d '"' | tr -d "'" | xargs)
            elif [[ "$cred_method" == "3" ]]; then
                capture_aws_creds_via_editor access_key secret_key session_token || true
            else
                echo ""
                echo -e "${_CLR_DIM}  Paste each value (or the full 'export KEY=...' line) and press Enter.${_CLR_RESET}"
                capture_aws_creds_per_field access_key secret_key session_token || true
            fi

            if [[ -z "$access_key" || -z "$secret_key" ]]; then
                error "Could not read credentials (need at least access key + secret key). Please try again."
                continue
            fi

            # Verify these creds point to the right account
            # CloudShell uses container credentials (AWS_CONTAINER_CREDENTIALS_RELATIVE_URI)
            # which override env vars. We must unset it to force env var usage.
            _ORIG_AK="${AWS_ACCESS_KEY_ID:-}"
            _ORIG_SK="${AWS_SECRET_ACCESS_KEY:-}"
            _ORIG_ST="${AWS_SESSION_TOKEN:-}"
            _ORIG_CONTAINER_CREDS="${AWS_CONTAINER_CREDENTIALS_RELATIVE_URI:-}"
            export AWS_ACCESS_KEY_ID="$access_key"
            export AWS_SECRET_ACCESS_KEY="$secret_key"
            export AWS_SESSION_TOKEN="$session_token"
            export AWS_EC2_METADATA_DISABLED=true
            unset AWS_CONTAINER_CREDENTIALS_RELATIVE_URI 2>/dev/null || true

            actual_id=$(aws sts get-caller-identity --query "Account" --output text 2>/dev/null) || actual_id=""

            # Restore original creds and container URI
            export AWS_ACCESS_KEY_ID="$_ORIG_AK"
            export AWS_SECRET_ACCESS_KEY="$_ORIG_SK"
            export AWS_SESSION_TOKEN="$_ORIG_ST"
            if [[ -n "$_ORIG_CONTAINER_CREDS" ]]; then
                export AWS_CONTAINER_CREDENTIALS_RELATIVE_URI="$_ORIG_CONTAINER_CREDS"
            fi
            unset AWS_EC2_METADATA_DISABLED

            if [[ "$actual_id" != "$expected_id" ]]; then
                error "Account mismatch! Expected: $expected_id, Got: ${actual_id:-<auth failed>}"
                error "Please paste credentials for the correct account."
                continue
            fi

            ok "$account_label ($expected_id) — verified ✓"
            CREDS_ACCESS_KEY["$acct_context"]="$access_key"
            CREDS_SECRET_KEY["$acct_context"]="$secret_key"
            CREDS_SESSION_TOKEN["$acct_context"]="$session_token"
            # Cache by account ID so other contexts on the same account reuse these.
            CREDS_BY_ID_AK["$expected_id"]="$access_key"
            CREDS_BY_ID_SK["$expected_id"]="$secret_key"
            CREDS_BY_ID_ST["$expected_id"]="$session_token"
            break
        done
    done

    echo ""
    ok "All account credentials collected and verified"
fi

# =============================================================================
# STEP EXECUTION LOOP
# =============================================================================

step "Executing Setup Steps"
echo ""
info "Total steps: $TOTAL_STEPS"

CURRENT_ACCOUNT=""
STEP_NUM=0

for step_id in "${ALL_STEPS[@]}"; do
    STEP_NUM=$((STEP_NUM + 1))

    # Skip completed steps
    if is_step_complete "$STATE_FILE" "$step_id"; then
        info "[Step ${STEP_NUM}/${TOTAL_STEPS}] ${STEP_LABELS[$step_id]:-$step_id} — already complete, skipping"
        continue
    fi

    step_label="${STEP_LABELS[$step_id]:-$step_id}"
    step_account="${STEP_ACCOUNT[$step_id]:-unknown}"

    # Switch credentials if account context changed
    if [[ "$step_account" != "$CURRENT_ACCOUNT" ]]; then
        account_label="${ACCOUNT_LABELS[$step_account]:-$step_account}"

        # Apply stored credentials for this account
        if [[ "${CREDS_ACCESS_KEY[$step_account]:-}" == "__current__" ]]; then
            # Restore container credentials for current account
            # Must unset explicit creds so container/instance profile takes over
            unset AWS_ACCESS_KEY_ID 2>/dev/null || true
            unset AWS_SECRET_ACCESS_KEY 2>/dev/null || true
            unset AWS_SESSION_TOKEN 2>/dev/null || true
            if [[ -n "${_ORIG_CONTAINER_CREDS:-}" ]]; then
                export AWS_CONTAINER_CREDENTIALS_RELATIVE_URI="$_ORIG_CONTAINER_CREDS"
            fi
            unset AWS_EC2_METADATA_DISABLED 2>/dev/null || true
            info "Using current credentials for $account_label"
        elif [[ -n "${CREDS_ACCESS_KEY[$step_account]:-}" ]]; then
            export AWS_ACCESS_KEY_ID="${CREDS_ACCESS_KEY[$step_account]}"
            export AWS_SECRET_ACCESS_KEY="${CREDS_SECRET_KEY[$step_account]}"
            export AWS_SESSION_TOKEN="${CREDS_SESSION_TOKEN[$step_account]}"
            export AWS_EC2_METADATA_DISABLED=true
            unset AWS_CONTAINER_CREDENTIALS_RELATIVE_URI 2>/dev/null || true
            info "Switched to: $account_label"
        fi

        CURRENT_ACCOUNT="$step_account"
    fi

    # Display progress
    show_progress "$STEP_NUM" "$TOTAL_STEPS" "$step_label"

    # Build environment for step script
    step_script="$SCRIPT_DIR/steps/${step_id}.sh"
    if [[ ! -f "$step_script" ]]; then
        error "Step script not found: $step_script"
        exit 1
    fi

    # Export all config values as environment variables
    config_json=$(jq -r '.config' "$STATE_FILE")
    while IFS='=' read -r key value; do
        export "$key=$value"
    done < <(echo "$config_json" | jq -r 'to_entries[] | "\(.key)=\(.value)"')

    # Export outputs from all previous completed steps
    steps_json=$(jq -r '.steps' "$STATE_FILE")
    while IFS='=' read -r key value; do
        if [[ -n "$key" ]] && [[ "$key" != "null" ]]; then
            export "$key=$value"
        fi
    done < <(echo "$steps_json" | jq -r '[.[] | select(.status == "complete") | .outputs // {} | to_entries[]] | .[] | "\(.key)=\(.value)"')

    # Execute step script, streaming output live so long-running waits don't
    # look like a hang. Tee to a temp file, hide OUTPUT: from the live view,
    # then parse OUTPUT: from the file afterward. PIPESTATUS[0] captures the
    # step script's real exit code (not tee's).
    step_exit_code=0
    step_output_file=$(mktemp "${TMPDIR:-/tmp}/cdx-step.XXXXXX")
    set +e
    bash "$step_script" 2>&1 | tee "$step_output_file" | grep -v "^OUTPUT:"
    step_exit_code=${PIPESTATUS[0]}
    set -e
    step_output=$(cat "$step_output_file")
    rm -f "$step_output_file"

    if [[ $step_exit_code -ne 0 ]]; then
        error "Step '$step_label' failed with exit code $step_exit_code"
        error "Progress has been saved. Re-run to resume from this step."
        exit $step_exit_code
    fi

    # Parse OUTPUT lines and save to state
    outputs_json=$(parse_step_output "$step_output")
    mark_step_complete "$STATE_FILE" "$step_id" "$outputs_json"
    ok "$step_label — complete"
done

# =============================================================================
# COMPLETION SUMMARY
# =============================================================================

echo ""
echo -e "${_CLR_BOLD}╔══════════════════════════════════════════════════════════════════╗${_CLR_RESET}"
echo -e "${_CLR_BOLD}║  ✅  Setup Complete!                                             ║${_CLR_RESET}"
echo -e "${_CLR_BOLD}╚══════════════════════════════════════════════════════════════════╝${_CLR_RESET}"
echo ""
echo "  Setup Type: $SETUP_DISPLAY_NAME"
echo "  Scope Mode: $SELECTED_SCOPE_MODE"
echo ""
echo "  Steps completed:"
for step_id in "${ALL_STEPS[@]}"; do
    echo "    ✓ ${STEP_LABELS[$step_id]:-$step_id}"
done
echo ""
echo "  To tear down: ./setup.sh --cleanup"
echo ""
