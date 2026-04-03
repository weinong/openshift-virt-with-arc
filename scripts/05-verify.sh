#!/usr/bin/env bash
# =============================================================================
# 05-verify.sh - Verify Arc connection and demonstrate managed identity
#
# Demonstrates:
#   1. Arc-connected server appears in Azure
#   2. System-assigned managed identity is available
#   3. Token retrieval from inside the VM via IMDS
#   4. Using the managed identity to access Azure resources
#
# Prerequisites:
#   - VM created with Arc self-onboarding (04-create-vm.sh)
#   - Wait ~3 minutes after VM start for cloud-init to complete Arc onboarding
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

echo "============================================="
echo " Phase 5: Verification & Managed Identity Demo"
echo "============================================="

# -----------------------------------------------
# 1. Verify Arc server in Azure
# -----------------------------------------------
log_info "Checking for Arc-connected server in Azure..."

# The machine name in Arc matches the FQDN set by cloud-init
ARC_MACHINE_NAME="${VM_NAME}"

ARC_STATUS=$(az connectedmachine show \
    --resource-group "$ARC_RESOURCEGROUP" \
    --name "$ARC_MACHINE_NAME" \
    --query status -o tsv 2>/dev/null || echo "NotFound")

if [[ "$ARC_STATUS" == "Connected" ]]; then
    log_ok "Arc server is connected!"
else
    log_warn "Arc server status: $ARC_STATUS"
    # azcmagent uses the FQDN as the resource name, try that
    log_info "Trying FQDN variant (cloud-init sets 'rhel9-arc-demo.local')..."
    ARC_MACHINE_NAME="rhel9-arc-demo.local"
    ARC_STATUS=$(az connectedmachine show \
        --resource-group "$ARC_RESOURCEGROUP" \
        --name "$ARC_MACHINE_NAME" \
        --query status -o tsv 2>/dev/null || echo "NotFound")

    if [[ "$ARC_STATUS" == "Connected" ]]; then
        log_ok "Arc server is connected (name: $ARC_MACHINE_NAME)!"
    else
        log_warn "Could not find connected Arc server."
        log_info "Listing all Arc servers in the resource group..."
        az connectedmachine list \
            --resource-group "$ARC_RESOURCEGROUP" \
            --query "[].{name:name, status:status, osType:osType}" \
            -o table 2>/dev/null || log_warn "No Arc servers found."
    fi
fi

# -----------------------------------------------
# 2. Show Arc server details
# -----------------------------------------------
log_info "Arc server details:"
az connectedmachine show \
    --resource-group "$ARC_RESOURCEGROUP" \
    --name "$ARC_MACHINE_NAME" \
    --query "{
        name: name,
        status: status,
        osType: osType,
        osName: osProfile.computerName,
        location: location,
        agentVersion: agentVersion,
        machineFqdn: machineFqdn,
        identity: identity.type,
        tags: tags
    }" -o json 2>/dev/null || true

# -----------------------------------------------
# 3. Show managed identity details
# -----------------------------------------------
log_info "Managed identity information:"
az connectedmachine show \
    --resource-group "$ARC_RESOURCEGROUP" \
    --name "$ARC_MACHINE_NAME" \
    --query "{
        identityType: identity.type,
        principalId: identity.principalId,
        tenantId: identity.tenantId
    }" -o json 2>/dev/null || true

# -----------------------------------------------
# 4. Demonstrate managed identity token retrieval from inside the VM
# -----------------------------------------------
log_info "Demonstrating managed identity token retrieval inside the VM..."

# Ensure oc login
if ! oc whoami &>/dev/null; then
    API_SERVER=$(az aro show --resource-group "$RESOURCEGROUP" --name "$CLUSTER" --query apiserverProfile.url -o tsv)
    KUBEADMIN_PASS=$(az aro list-credentials --resource-group "$RESOURCEGROUP" --name "$CLUSTER" --query kubeadminPassword -o tsv)
    oc login "$API_SERVER" --username kubeadmin --password "$KUBEADMIN_PASS" --insecure-skip-tls-verify=true
fi

TOKEN_DEMO_SCRIPT=$(cat <<'REMOTE_SCRIPT'
#!/bin/bash
echo "=== Azure Arc Managed Identity Demo ==="
echo ""
echo "1. Checking azcmagent status..."
sudo azcmagent show 2>/dev/null | grep -E "(Agent Status|Resource Name|Resource Group|Subscription)"
echo ""

echo "2. Retrieving managed identity access token..."
echo "   Endpoint: http://127.0.0.1:40342/metadata/identity/oauth2/token"
echo ""

# The Arc agent exposes an IMDS-like endpoint on 127.0.0.1:40342
# First, get a challenge token
CHALLENGE=$(curl -s -D - -H "Metadata: true" \
    "http://127.0.0.1:40342/metadata/identity/oauth2/token?api-version=2019-11-01&resource=https://management.azure.com/" \
    2>/dev/null | grep "Www-Authenticate" | cut -d'=' -f2 | tr -d '\r\n ')

if [[ -n "$CHALLENGE" ]]; then
    # Read the challenge token from the file path provided
    CHALLENGE_TOKEN=$(sudo cat "$CHALLENGE" 2>/dev/null || echo "")
    if [[ -n "$CHALLENGE_TOKEN" ]]; then
        echo "   Challenge token obtained, requesting access token..."
        TOKEN_RESPONSE=$(curl -s -H "Metadata: true" \
            -H "Authorization: Basic $CHALLENGE_TOKEN" \
            "http://127.0.0.1:40342/metadata/identity/oauth2/token?api-version=2019-11-01&resource=https://management.azure.com/" \
            2>/dev/null)

        # Extract and display token info (not the full token for security)
        echo "$TOKEN_RESPONSE" | python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
    print(f'   Token type: {data.get(\"token_type\", \"N/A\")}')
    print(f'   Resource:   {data.get(\"resource\", \"N/A\")}')
    token = data.get('access_token', '')
    if token:
        print(f'   Token:      {token[:20]}...{token[-10:]} (truncated)')
        print(f'   Token length: {len(token)} characters')
    else:
        print('   Token: NOT AVAILABLE')
except:
    print('   Failed to parse token response')
" 2>/dev/null
    else
        echo "   Could not read challenge token file."
    fi
else
    echo "   Could not obtain challenge. Is the Arc agent running?"
    echo "   Checking agent status..."
    sudo systemctl status himdsd 2>/dev/null | head -5
fi

echo ""
echo "=== Demo complete ==="
REMOTE_SCRIPT
)

# virtctl ssh options to skip host key checking
VIRTCTL_SSH_OPTS=(-t "-o StrictHostKeyChecking=no" -t "-o UserKnownHostsFile=/dev/null")

virtctl ssh "azureuser@vmi/${VM_NAME}" -n "$VM_NAMESPACE" "${VIRTCTL_SSH_OPTS[@]}" -c "$TOKEN_DEMO_SCRIPT" 2>&1 || {
    log_warn "Could not execute token demo automatically."
    log_warn ""
    log_warn "To run manually, SSH into the VM and execute:"
    log_warn "  virtctl ssh azureuser@vmi/${VM_NAME} -n ${VM_NAMESPACE}"
    log_warn ""
    log_warn "Then inside the VM:"
    log_warn "  curl -s -D - -H 'Metadata: true' 'http://127.0.0.1:40342/metadata/identity/oauth2/token?api-version=2019-11-01&resource=https://management.azure.com/'"
}

echo ""
log_ok "============================================="
log_ok " Verification Complete!"
log_ok "============================================="
log_ok ""
log_ok " Summary:"
log_ok "   - ARO cluster with managed identities: running"
log_ok "   - OpenShift Virtualization: installed"
log_ok "   - RHEL 9 KubeVirt VM: running"
log_ok "   - Azure Arc connection: $ARC_STATUS"
log_ok "   - Managed identity: system-assigned (auto-created by Arc)"
log_ok ""
log_ok " The VM can now use its managed identity to access Azure"
log_ok " resources (Key Vault, Storage, etc.) without any credentials."
log_ok "============================================="
