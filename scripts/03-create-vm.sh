#!/usr/bin/env bash
# =============================================================================
# 03-create-vm.sh - Create a RHEL 9 KubeVirt VM on the ARO cluster
#
# Steps:
#   1. Prepare cloud-init Secret with SSH key
#   2. Apply the VirtualMachine manifest
#   3. Wait for VM to be running
#   4. Verify SSH access via virtctl
#
# Prerequisites:
#   - ARO cluster with OpenShift Virtualization installed (02-openshift-virt.sh)
#   - oc CLI logged in to the cluster
#   - SSH key pair (default: ~/.ssh/id_rsa.pub)
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

MANIFESTS_DIR="${SCRIPT_DIR}/../manifests"
CLOUDINIT_DIR="${SCRIPT_DIR}/../cloud-init"

echo "============================================="
echo " Phase 3: Create KubeVirt VM (RHEL 9)"
echo "============================================="

# -----------------------------------------------
# 1. Ensure we're logged in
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
# 2. Prepare cloud-init Secret with SSH key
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

# Create the cloud-init Secret with the actual SSH key injected
log_info "Creating cloud-init Secret..."
CLOUDINIT_MANIFEST="${CLOUDINIT_DIR}/arc-agent-cloudinit-secret.yaml"

# Apply the manifest with the SSH key replaced
sed "s|REPLACE_WITH_YOUR_SSH_PUBLIC_KEY|${SSH_PUB_KEY}|g" "$CLOUDINIT_MANIFEST" | oc apply -f -
log_ok "Cloud-init Secret created."

# -----------------------------------------------
# 3. Apply the VirtualMachine manifest
# -----------------------------------------------
log_info "Creating VirtualMachine: $VM_NAME..."
oc apply -f "${MANIFESTS_DIR}/rhel9-vm.yaml"
log_ok "VirtualMachine manifest applied."

# -----------------------------------------------
# 4. Wait for the VM to be running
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
# 5. Get VM details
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
log_ok " Access via virtctl:"
log_ok "   virtctl ssh azureuser@$VM_NAME -n $VM_NAMESPACE"
log_ok ""
log_ok " Or via oc port-forward + SSH:"
log_ok "   virtctl expose vmi $VM_NAME --port=22 --name=${VM_NAME}-ssh --type=NodePort -n $VM_NAMESPACE"
log_ok "============================================="
