#!/usr/bin/env bash
# =============================================================================
# 06-cleanup.sh - Tear down all demo resources
#
# Deletes (in reverse order):
#   1. Disconnect Arc agent from inside the VM (azcmagent disconnect)
#   2. Delete Arc-connected server resource from Azure
#   3. Delete Arc onboarding service principal
#   4. Delete the KubeVirt VM
#   5. Delete ARO cluster
#   6. Delete resource group (includes VNet, managed identities, etc.)
#
# WARNING: This is destructive! All resources will be permanently deleted.
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

echo "============================================="
echo " Phase 6: Cleanup"
echo "============================================="
echo ""
log_warn "This will DELETE all demo resources!"
log_warn "  Resource Group: $RESOURCEGROUP"
log_warn "  ARO Cluster:    $CLUSTER"
log_warn "  Service Principal: $ARC_SP_NAME"
echo ""
read -p "Are you sure? Type 'yes' to confirm: " CONFIRM
if [[ "$CONFIRM" != "yes" ]]; then
    log_info "Cleanup cancelled."
    exit 0
fi

# -----------------------------------------------
# 1. Disconnect Arc agent from inside the VM
# -----------------------------------------------
log_info "Disconnecting Arc agent from inside the VM..."

# virtctl ssh options to skip host key checking
# Host key checking disabled: VMs are ephemeral and regenerate keys on each boot.
# Do NOT use these options in production environments.
VIRTCTL_SSH_OPTS=(-t "-o StrictHostKeyChecking=no" -t "-o UserKnownHostsFile=/dev/null")

if oc get vmi "$VM_NAME" -n "$VM_NAMESPACE" &>/dev/null; then
    virtctl ssh "azureuser@vmi/${VM_NAME}" -n "$VM_NAMESPACE" "${VIRTCTL_SSH_OPTS[@]}" \
        -c "sudo azcmagent disconnect --force-local-only" 2>&1 || {
        log_warn "  Could not disconnect Arc agent from inside VM (VM may not be reachable)."
        log_warn "  The Azure-side resource will still be deleted."
    }
    log_ok "Arc agent disconnect attempted."
else
    log_info "  VM not running, skipping in-guest disconnect."
fi

# -----------------------------------------------
# 2. Delete Arc-connected server resource from Azure
# -----------------------------------------------
log_info "Deleting Arc-connected server resources..."

# Try possible machine names: VM_NAME, and the FQDN set by cloud-init
for MACHINE_NAME in "$VM_NAME" "${VM_NAME}.local"; do
    if az connectedmachine show --resource-group "$ARC_RESOURCEGROUP" --name "$MACHINE_NAME" &>/dev/null; then
        log_info "  Deleting Arc server: $MACHINE_NAME"
        az connectedmachine delete \
            --resource-group "$ARC_RESOURCEGROUP" \
            --name "$MACHINE_NAME" \
            --yes \
            --output none 2>/dev/null || true
        log_ok "  Deleted: $MACHINE_NAME"
    fi
done

# -----------------------------------------------
# 3. Delete the Arc onboarding service principal
# -----------------------------------------------
log_info "Deleting Arc onboarding service principal..."
SP_APPID=$(az ad sp list --display-name "$ARC_SP_NAME" --query '[0].appId' -o tsv 2>/dev/null || echo "")
if [[ -n "$SP_APPID" ]]; then
    az ad sp delete --id "$SP_APPID" 2>/dev/null || true
    log_ok "Service principal deleted: $ARC_SP_NAME"
else
    log_info "  Service principal not found, skipping."
fi

# -----------------------------------------------
# 4. Delete the KubeVirt VM
# -----------------------------------------------
log_info "Deleting KubeVirt VM: $VM_NAME..."
if oc get vm "$VM_NAME" -n "$VM_NAMESPACE" &>/dev/null; then
    oc delete vm "$VM_NAME" -n "$VM_NAMESPACE" --wait=true 2>/dev/null || true
    log_ok "KubeVirt VM deleted."
else
    log_info "  VM not found, skipping."
fi

# -----------------------------------------------
# 5. Delete the ARO cluster
# -----------------------------------------------
log_info "Deleting ARO cluster: $CLUSTER (this takes 15-20 minutes)..."
if az aro show --resource-group "$RESOURCEGROUP" --name "$CLUSTER" &>/dev/null; then
    az aro delete \
        --resource-group "$RESOURCEGROUP" \
        --name "$CLUSTER" \
        --yes \
        --output none
    log_ok "ARO cluster deleted."
else
    log_info "  ARO cluster not found, skipping."
fi

# -----------------------------------------------
# 6. Delete the resource group (VNet, identities, etc.)
# -----------------------------------------------
log_info "Deleting resource group: $RESOURCEGROUP..."
if az group show --name "$RESOURCEGROUP" &>/dev/null; then
    az group delete \
        --name "$RESOURCEGROUP" \
        --yes \
        --no-wait \
        --output none
    log_ok "Resource group deletion initiated (running in background)."
else
    log_info "  Resource group not found, skipping."
fi

echo ""
log_ok "============================================="
log_ok " Cleanup Complete!"
log_ok "============================================="
log_ok " Note: Resource group deletion may still be"
log_ok " in progress. Check the Azure portal."
log_ok "============================================="
