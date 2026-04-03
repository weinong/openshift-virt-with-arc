#!/usr/bin/env bash
# =============================================================================
# 03-arc-sp.sh - Create a service principal for Azure Arc onboarding
#
# Steps:
#   1. Create (or reuse) a service principal with the
#      "Azure Connected Machine Onboarding" role
#   2. Save credentials to a temporary file for use by 04-create-vm.sh
#
# The credentials file is written to $ARC_SP_CREDS_FILE (default:
# .arc-sp-creds.json in the repo root) and is consumed by 04-create-vm.sh, which injects
# the values into the cloud-init Secret so the VM can self-onboard to Arc
# on first boot.
#
# Prerequisites:
#   - Azure CLI logged in with sufficient permissions
#   - Resource group exists (01-aro-infra.sh)
#
# Reference: https://learn.microsoft.com/azure/azure-arc/servers/onboard-service-principal
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

echo "============================================="
echo " Phase 3: Create Arc Onboarding Service Principal"
echo "============================================="

check_command jq

# -----------------------------------------------
# 1. Create or reuse the service principal
# -----------------------------------------------
log_info "Creating service principal for Arc onboarding..."

# Check if SP already exists
SP_EXISTS=$(az ad sp list --display-name "$ARC_SP_NAME" --query '[0].appId' -o tsv 2>/dev/null || echo "")

if [[ -n "$SP_EXISTS" ]]; then
    log_info "  Service principal '$ARC_SP_NAME' already exists (appId: $SP_EXISTS)"
    ARC_SP_APPID="$SP_EXISTS"
    log_warn "  Resetting credentials..."
    SP_CREDS=$(az ad sp credential reset --id "$ARC_SP_APPID" -o json)
    ARC_SP_SECRET=$(echo "$SP_CREDS" | jq -r '.password')
else
    log_info "  Creating new service principal: $ARC_SP_NAME"
    SP_CREDS=$(az ad sp create-for-rbac \
        --name "$ARC_SP_NAME" \
        --role "Azure Connected Machine Onboarding" \
        --scopes "/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${ARC_RESOURCEGROUP}" \
        -o json)
    ARC_SP_APPID=$(echo "$SP_CREDS" | jq -r '.appId')
    ARC_SP_SECRET=$(echo "$SP_CREDS" | jq -r '.password')
fi

TENANT_ID=$(az account show --query tenantId -o tsv)

# Raw JSON no longer needed — clear from memory
unset SP_CREDS

log_ok "Service principal ready."
log_info "  App ID:    $ARC_SP_APPID"
log_info "  Tenant ID: $TENANT_ID"

# -----------------------------------------------
# 2. Save credentials to a temporary file
# -----------------------------------------------
log_info "Saving credentials to $ARC_SP_CREDS_FILE..."

# Guard against symlink attacks on predictable /tmp path
if [[ -L "$ARC_SP_CREDS_FILE" ]]; then
    log_error "$ARC_SP_CREDS_FILE is a symlink — refusing to write credentials."
    exit 1
fi

# Use jq --arg to safely handle special characters in the SP password
(umask 077; jq -n \
  --arg appId "$ARC_SP_APPID" \
  --arg password "$ARC_SP_SECRET" \
  --arg tenant "$TENANT_ID" \
  '{ appId: $appId, password: $password, tenant: $tenant }' \
  > "$ARC_SP_CREDS_FILE")

# SP secret no longer needed in memory
unset ARC_SP_SECRET

log_ok "Credentials saved (mode 600)."

echo ""
log_ok "============================================="
log_ok " Arc Service Principal Ready!"
log_ok "============================================="
log_ok " SP Name:    $ARC_SP_NAME"
log_ok " App ID:     $ARC_SP_APPID"
log_ok " Creds file: $ARC_SP_CREDS_FILE"
log_ok ""
log_ok " Next: run 04-create-vm.sh to create the VM."
log_ok " The VM's cloud-init will use these credentials"
log_ok " to self-onboard to Azure Arc on first boot."
log_ok "============================================="
