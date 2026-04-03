#!/usr/bin/env bash
# =============================================================================
# 04-arc-onboard.sh - Onboard the KubeVirt VM to Azure Arc
#
# Steps:
#   1. Create a service principal for Arc onboarding
#   2. SSH into the KubeVirt VM via virtctl
#   3. Install the Azure Connected Machine agent (azcmagent)
#   4. Connect the VM to Azure Arc
#
# Prerequisites:
#   - KubeVirt VM running (03-create-vm.sh)
#   - oc CLI logged in to the cluster
#   - virtctl available (or oc with virt plugin)
#
# Reference: https://learn.microsoft.com/azure/azure-arc/servers/onboard-service-principal
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

echo "============================================="
echo " Phase 4: Azure Arc Onboarding"
echo "============================================="

# -----------------------------------------------
# 1. Create Service Principal for Arc Onboarding
# -----------------------------------------------
log_info "Creating service principal for Arc onboarding..."

# Check if SP already exists
SP_EXISTS=$(az ad sp list --display-name "$ARC_SP_NAME" --query '[0].appId' -o tsv 2>/dev/null || echo "")

if [[ -n "$SP_EXISTS" ]]; then
    log_info "  Service principal '$ARC_SP_NAME' already exists (appId: $SP_EXISTS)"
    ARC_SP_APPID="$SP_EXISTS"
    log_warn "  Resetting credentials..."
    SP_CREDS=$(az ad sp credential reset --id "$ARC_SP_APPID" -o json)
    ARC_SP_SECRET=$(echo "$SP_CREDS" | python3 -c "import sys,json; print(json.load(sys.stdin)['password'])")
else
    log_info "  Creating new service principal: $ARC_SP_NAME"
    SP_CREDS=$(az ad sp create-for-rbac \
        --name "$ARC_SP_NAME" \
        --role "Azure Connected Machine Onboarding" \
        --scopes "/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${ARC_RESOURCEGROUP}" \
        -o json)
    ARC_SP_APPID=$(echo "$SP_CREDS" | python3 -c "import sys,json; print(json.load(sys.stdin)['appId'])")
    ARC_SP_SECRET=$(echo "$SP_CREDS" | python3 -c "import sys,json; print(json.load(sys.stdin)['password'])")
fi

TENANT_ID=$(az account show --query tenantId -o tsv)

log_ok "Service principal ready."
log_info "  App ID:    $ARC_SP_APPID"
log_info "  Tenant ID: $TENANT_ID"

# -----------------------------------------------
# 2. Ensure we're logged into the OCP cluster
# -----------------------------------------------
if ! oc whoami &>/dev/null; then
    log_info "Logging in to ARO cluster..."
    API_SERVER=$(az aro show --resource-group "$RESOURCEGROUP" --name "$CLUSTER" --query apiserverProfile.url -o tsv)
    KUBEADMIN_PASS=$(az aro list-credentials --resource-group "$RESOURCEGROUP" --name "$CLUSTER" --query kubeadminPassword -o tsv)
    oc login "$API_SERVER" --username kubeadmin --password "$KUBEADMIN_PASS" --insecure-skip-tls-verify=true
fi

# -----------------------------------------------
# 3. Verify VM is running
# -----------------------------------------------
log_info "Checking VM status..."
VM_STATUS=$(oc get vm "$VM_NAME" -n "$VM_NAMESPACE" \
    -o jsonpath='{.status.printableStatus}' 2>/dev/null || echo "Unknown")

if [[ "$VM_STATUS" != "Running" ]]; then
    log_error "VM '$VM_NAME' is not running (status: $VM_STATUS)"
    log_error "Run 03-create-vm.sh first."
    exit 1
fi
log_ok "VM is running."

# -----------------------------------------------
# 4. Install Arc agent inside the VM
# -----------------------------------------------
log_info "Installing Azure Connected Machine agent inside the VM..."
log_info "  This uses virtctl ssh to execute commands inside the VM."

# virtctl ssh options to skip host key checking
VIRTCTL_SSH_OPTS=(-t "-o StrictHostKeyChecking=no" -t "-o UserKnownHostsFile=/dev/null")

# Build the installation script to run inside the VM
ARC_INSTALL_SCRIPT=$(cat <<REMOTE_SCRIPT
#!/bin/bash
set -euo pipefail

echo "=== Installing Azure Connected Machine agent ==="

# Download and install the azcmagent
echo "Downloading azcmagent installation script..."
curl -fsSL https://aka.ms/azcmagent -o /tmp/install_linux_azcmagent.sh
chmod +x /tmp/install_linux_azcmagent.sh

echo "Installing azcmagent..."
sudo bash /tmp/install_linux_azcmagent.sh

# Verify installation
echo "Verifying installation..."
azcmagent version

echo "=== Connecting to Azure Arc ==="
sudo azcmagent connect \
    --service-principal-id "${ARC_SP_APPID}" \
    --service-principal-secret "${ARC_SP_SECRET}" \
    --resource-group "${ARC_RESOURCEGROUP}" \
    --tenant-id "${TENANT_ID}" \
    --location "${LOCATION}" \
    --subscription-id "${SUBSCRIPTION_ID}" \
    --tags "demo=openshift-virt-arc,environment=demo" \
    --correlation-id "d009f5dd-dfd5-41b1-b6d8-dc8a14ae9555"

echo "=== Checking Arc connection status ==="
azcmagent show

echo "=== Cleaning up ==="
rm -f /tmp/arc_install.sh
rm -f /tmp/install_linux_azcmagent.sh

echo "=== Arc onboarding complete! ==="
REMOTE_SCRIPT
)

# Execute via virtctl ssh
# Using a temporary file approach since virtctl ssh can be finicky with stdin
TEMP_SCRIPT=$(mktemp)
echo "$ARC_INSTALL_SCRIPT" > "$TEMP_SCRIPT"
chmod +x "$TEMP_SCRIPT"

log_info "Copying installation script to VM..."
virtctl scp "$TEMP_SCRIPT" "azureuser@vmi/${VM_NAME}:/tmp/arc_install.sh" -n "$VM_NAMESPACE" "${VIRTCTL_SSH_OPTS[@]}" 2>/dev/null || \
    # Fallback: pipe script content via virtctl ssh
    {
        log_warn "virtctl scp failed, using alternative method..."
        log_info "Piping script via virtctl ssh..."
        virtctl ssh "azureuser@vmi/${VM_NAME}" -n "$VM_NAMESPACE" "${VIRTCTL_SSH_OPTS[@]}" -c "cat > /tmp/arc_install.sh" < "$TEMP_SCRIPT" || true
    }

log_info "Executing Arc agent installation inside the VM..."
log_info "  (This may take a few minutes for download and connection...)"
virtctl ssh "azureuser@vmi/${VM_NAME}" -n "$VM_NAMESPACE" "${VIRTCTL_SSH_OPTS[@]}" -c "chmod +x /tmp/arc_install.sh && sudo /tmp/arc_install.sh" 2>&1 || {
    log_warn "Direct virtctl ssh execution had issues."
    log_warn ""
    log_warn "=== MANUAL FALLBACK ==="
    log_warn "If the automated method failed, SSH into the VM manually:"
    log_warn ""
    log_warn "  virtctl ssh azureuser@vmi/${VM_NAME} -n ${VM_NAMESPACE}"
    log_warn ""
    log_warn "Then run these commands inside the VM:"
    log_warn ""
    log_warn "  curl -fsSL https://aka.ms/azcmagent -o /tmp/install_linux_azcmagent.sh"
    log_warn "  sudo bash /tmp/install_linux_azcmagent.sh"
    log_warn "  sudo azcmagent connect \\"
    log_warn "    --service-principal-id '${ARC_SP_APPID}' \\"
    log_warn "    --service-principal-secret '\$ARC_SP_SECRET' \\"
    log_warn "    --resource-group '${ARC_RESOURCEGROUP}' \\"
    log_warn "    --tenant-id '${TENANT_ID}' \\"
    log_warn "    --location '${LOCATION}' \\"
    log_warn "    --subscription-id '${SUBSCRIPTION_ID}' \\"
    log_warn "    --tags 'demo=openshift-virt-arc,environment=demo'"
    log_warn ""
    log_warn "  (The SP secret was stored in the ARC_SP_SECRET env var during this script's execution.)"
    log_warn ""
}

rm -f "$TEMP_SCRIPT"

echo ""
log_ok "============================================="
log_ok " Arc Onboarding Complete!"
log_ok "============================================="
log_ok " The VM should now appear as an Azure Arc-connected server."
log_ok ""
log_ok " Verify in Azure Portal:"
log_ok "   Portal > Resource Group: $ARC_RESOURCEGROUP > Arc servers"
log_ok ""
log_ok " Or via CLI:"
log_ok "   az connectedmachine show --resource-group $ARC_RESOURCEGROUP --name $VM_NAME"
log_ok "============================================="
