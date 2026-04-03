#!/usr/bin/env bash
# =============================================================================
# 04-create-vm.sh - Create a RHEL 9 KubeVirt VM with Arc self-onboarding
#
# Steps:
#   1. Read Arc SP credentials from the creds file (created by 03-arc-sp.sh)
#   2. Inject SSH key + SP credentials into the cloud-init Secret
#   3. Apply the VirtualMachine manifest
#   4. Wait for VM to be running
#
# The VM will automatically install the Azure Arc agent and connect to Arc
# on first boot via cloud-init — no SSH-based onboarding needed.
#
# Prerequisites:
#   - ARO cluster with OpenShift Virtualization installed (02-openshift-virt.sh)
#   - Arc onboarding service principal created (03-arc-sp.sh)
#   - oc CLI logged in to the cluster
#   - SSH key pair (default: ~/.ssh/id_rsa.pub)
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

MANIFESTS_DIR="${SCRIPT_DIR}/../manifests"
CLOUDINIT_DIR="${SCRIPT_DIR}/../cloud-init"

echo "============================================="
echo " Phase 4: Create KubeVirt VM (RHEL 9)"
echo "============================================="

# -----------------------------------------------
# 1. Load Arc SP credentials
# -----------------------------------------------
log_info "Loading Arc SP credentials from $ARC_SP_CREDS_FILE..."

if [[ ! -f "$ARC_SP_CREDS_FILE" ]]; then
    log_error "Credentials file not found: $ARC_SP_CREDS_FILE"
    log_error "Run 03-arc-sp.sh first to create the service principal."
    exit 1
fi

check_command jq

ARC_SP_APPID=$(jq -r '.appId' "$ARC_SP_CREDS_FILE")
ARC_SP_SECRET=$(jq -r '.password' "$ARC_SP_CREDS_FILE")
ARC_TENANT_ID=$(jq -r '.tenant' "$ARC_SP_CREDS_FILE")

for _field_name in ARC_SP_APPID ARC_SP_SECRET ARC_TENANT_ID; do
    _field_val="${!_field_name}"
    if [[ -z "$_field_val" || "$_field_val" == "null" ]]; then
        log_error "Invalid credentials file — missing or null: $_field_name"
        exit 1
    fi
done
unset _field_name _field_val

log_ok "Credentials loaded (appId: $ARC_SP_APPID)"

# -----------------------------------------------
# 2. Ensure we're logged in to the OCP cluster
# -----------------------------------------------
log_info "Verifying OpenShift login..."
if ! oc whoami &>/dev/null; then
    log_info "Not logged in. Retrieving ARO credentials..."
    API_SERVER=$(az aro show --resource-group "$RESOURCEGROUP" --name "$CLUSTER" --query apiserverProfile.url -o tsv)
    KUBEADMIN_PASS=$(az aro list-credentials --resource-group "$RESOURCEGROUP" --name "$CLUSTER" --query kubeadminPassword -o tsv)
    oc login "$API_SERVER" --username kubeadmin --password "$KUBEADMIN_PASS" --insecure-skip-tls-verify=true
fi
log_ok "Logged in as: $(oc whoami)"

# -----------------------------------------------
# 3. Prepare SSH key
# -----------------------------------------------
SSH_PUB_KEY_FILE="${SSH_PUB_KEY_FILE:-$HOME/.ssh/id_rsa.pub}"

if [[ ! -f "$SSH_PUB_KEY_FILE" ]]; then
    log_warn "SSH public key not found at $SSH_PUB_KEY_FILE"
    log_info "Generating a new SSH key pair..."
    ssh-keygen -t rsa -b 4096 -f "$HOME/.ssh/id_rsa" -N "" -q
    SSH_PUB_KEY_FILE="$HOME/.ssh/id_rsa.pub"
fi

SSH_PUB_KEY=$(cat "$SSH_PUB_KEY_FILE")
log_ok "Using SSH public key from: $SSH_PUB_KEY_FILE"

# -----------------------------------------------
# 4. Create the cloud-init Secret with SSH key + SP credentials
# -----------------------------------------------
log_info "Creating cloud-init Secret with Arc onboarding credentials..."
CLOUDINIT_MANIFEST="${CLOUDINIT_DIR}/arc-agent-cloudinit-secret.yaml"

check_command envsubst

# Export variables for envsubst — uses CLOUD_INIT_ prefix to avoid collisions
# with other env vars that envsubst might expand in the template.
export CLOUD_INIT_SSH_PUBLIC_KEY="$SSH_PUB_KEY"
export CLOUD_INIT_ARC_SP_APPID="$ARC_SP_APPID"
export CLOUD_INIT_ARC_SP_SECRET="$ARC_SP_SECRET"
export CLOUD_INIT_ARC_TENANT_ID="$ARC_TENANT_ID"
export CLOUD_INIT_ARC_SUBSCRIPTION_ID="$SUBSCRIPTION_ID"
export CLOUD_INIT_ARC_RESOURCEGROUP="$ARC_RESOURCEGROUP"
export CLOUD_INIT_ARC_LOCATION="$LOCATION"

# Replace only the CLOUD_INIT_* placeholders (explicit list prevents envsubst
# from expanding unrelated shell variables that may appear in the template).
envsubst '${CLOUD_INIT_SSH_PUBLIC_KEY} ${CLOUD_INIT_ARC_SP_APPID} ${CLOUD_INIT_ARC_SP_SECRET} ${CLOUD_INIT_ARC_TENANT_ID} ${CLOUD_INIT_ARC_SUBSCRIPTION_ID} ${CLOUD_INIT_ARC_RESOURCEGROUP} ${CLOUD_INIT_ARC_LOCATION}' \
    < "$CLOUDINIT_MANIFEST" | oc apply -f -

# Clear the SP secret from the environment now that it's been injected
unset CLOUD_INIT_ARC_SP_SECRET ARC_SP_SECRET

log_ok "Cloud-init Secret created (includes Arc SP credentials)."

# -----------------------------------------------
# 5. Apply the VirtualMachine manifest
# -----------------------------------------------
log_info "Creating VirtualMachine: $VM_NAME..."
oc apply -f "${MANIFESTS_DIR}/rhel9-vm.yaml"
log_ok "VirtualMachine manifest applied."

# -----------------------------------------------
# 6. Wait for the VM to be running
# -----------------------------------------------
log_info "Waiting for VM to start..."
MAX_RETRIES=40
RETRY_INTERVAL=15

for i in $(seq 1 $MAX_RETRIES); do
    VM_STATUS=$(oc get vm "$VM_NAME" -n "$VM_NAMESPACE" \
        -o jsonpath='{.status.printableStatus}' 2>/dev/null || echo "Unknown")

    if [[ "$VM_STATUS" == "Running" ]]; then
        log_ok "VM is running!"
        break
    fi

    log_info "  Attempt $i/$MAX_RETRIES - VM status: $VM_STATUS"
    if [[ "$i" -eq "$MAX_RETRIES" ]]; then
        log_error "Timed out waiting for VM to start."
        log_error "Check: oc describe vm $VM_NAME -n $VM_NAMESPACE"
        exit 1
    fi
    sleep "$RETRY_INTERVAL"
done

# -----------------------------------------------
# 7. Get VM details
# -----------------------------------------------
log_info "VM details:"
oc get vmi "$VM_NAME" -n "$VM_NAMESPACE" -o wide 2>/dev/null || true

# Get the VMI IP address
VMI_IP=$(oc get vmi "$VM_NAME" -n "$VM_NAMESPACE" \
    -o jsonpath='{.status.interfaces[0].ipAddress}' 2>/dev/null || echo "pending")
log_info "VM IP address: $VMI_IP"

echo ""
log_ok "============================================="
log_ok " RHEL 9 VM is running!"
log_ok "============================================="
log_ok " VM Name:    $VM_NAME"
log_ok " Namespace:  $VM_NAMESPACE"
log_ok " IP Address: $VMI_IP"
log_ok ""
log_ok " The VM is self-onboarding to Azure Arc via cloud-init."
log_ok " This takes 2-3 minutes after the VM starts."
log_ok ""
log_ok " Check onboarding progress:"
log_ok "   virtctl ssh azureuser@vmi/$VM_NAME -n $VM_NAMESPACE \\"
log_ok "       -t \"-o StrictHostKeyChecking=no\" -t \"-o UserKnownHostsFile=/dev/null\""
log_ok "   # Then inside the VM:"
log_ok "   sudo cat /var/log/arc-onboarding.log"
log_ok ""
log_ok " Next: run 05-verify.sh (wait ~3 min for Arc onboarding)"
log_ok "============================================="
