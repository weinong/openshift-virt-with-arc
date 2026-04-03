#!/usr/bin/env bash
# =============================================================================
# 02-openshift-virt.sh - Install OpenShift Virtualization on the ARO cluster
#
# Steps:
#   1. Log in to the ARO cluster
#   2. Apply the OpenShift Virtualization operator subscription
#   3. Wait for the operator to become available
#   4. Apply the HyperConverged CR to activate virtualization
#   5. Verify installation
#
# Prerequisites:
#   - ARO cluster created (01-aro-infra.sh)
#   - oc CLI installed
#   - Pull secret with access to Red Hat operators (recommended)
#
# Reference: https://learn.microsoft.com/azure/openshift/howto-create-openshift-virtualization
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

MANIFESTS_DIR="${SCRIPT_DIR}/../manifests"

echo "============================================="
echo " Phase 2: OpenShift Virtualization Setup"
echo "============================================="

# -----------------------------------------------
# 1. Log in to the ARO cluster
# -----------------------------------------------
log_info "Retrieving ARO cluster credentials..."
API_SERVER=$(az aro show \
    --resource-group "$RESOURCEGROUP" \
    --name "$CLUSTER" \
    --query apiserverProfile.url -o tsv)

KUBEADMIN_PASS=$(az aro list-credentials \
    --resource-group "$RESOURCEGROUP" \
    --name "$CLUSTER" \
    --query kubeadminPassword -o tsv)

log_info "Logging in to ARO cluster at $API_SERVER..."
oc login "$API_SERVER" \
    --username kubeadmin \
    --password "$KUBEADMIN_PASS" \
    --insecure-skip-tls-verify=true

log_ok "Logged in to ARO cluster."

# -----------------------------------------------
# 2. Verify cluster version supports OpenShift Virtualization
# -----------------------------------------------
log_info "Checking cluster version..."
CLUSTER_VERSION=$(oc get clusterversion version -o jsonpath='{.status.desired.version}')
log_info "  Cluster version: $CLUSTER_VERSION"

# Extract major.minor
MAJOR=$(echo "$CLUSTER_VERSION" | cut -d. -f1)
MINOR=$(echo "$CLUSTER_VERSION" | cut -d. -f2)

if [[ "$MAJOR" -lt 4 ]] || { [[ "$MAJOR" -eq 4 ]] && [[ "$MINOR" -lt 18 ]]; }; then
    log_error "OpenShift Virtualization requires OCP >= 4.18, but cluster is $CLUSTER_VERSION"
    exit 1
fi
log_ok "Cluster version $CLUSTER_VERSION supports OpenShift Virtualization."

# -----------------------------------------------
# 3. Apply the OpenShift Virtualization operator
# -----------------------------------------------
log_info "Applying OpenShift Virtualization operator subscription..."
oc apply -f "${MANIFESTS_DIR}/openshift-virt-operator.yaml"
log_ok "Operator subscription applied."

# -----------------------------------------------
# 4. Wait for the operator to be installed
# -----------------------------------------------
log_info "Waiting for the OpenShift Virtualization operator to install..."
log_info "  This can take 5-10 minutes..."

# Wait for the CSV (ClusterServiceVersion) to appear and succeed
MAX_RETRIES=60
RETRY_INTERVAL=15
for i in $(seq 1 $MAX_RETRIES); do
    CSV_STATUS=$(oc get csv -n openshift-cnv \
        -l "operators.coreos.com/kubevirt-hyperconverged.openshift-cnv=" \
        -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "Waiting")

    if [[ "$CSV_STATUS" == "Succeeded" ]]; then
        CSV_NAME=$(oc get csv -n openshift-cnv \
            -l "operators.coreos.com/kubevirt-hyperconverged.openshift-cnv=" \
            -o jsonpath='{.items[0].metadata.name}')
        log_ok "Operator installed: $CSV_NAME (phase: $CSV_STATUS)"
        break
    fi

    log_info "  Attempt $i/$MAX_RETRIES - CSV phase: $CSV_STATUS"
    if [[ "$i" -eq "$MAX_RETRIES" ]]; then
        log_error "Timed out waiting for OpenShift Virtualization operator."
        log_error "Check: oc get csv -n openshift-cnv"
        exit 1
    fi
    sleep "$RETRY_INTERVAL"
done

# -----------------------------------------------
# 5. Create the HyperConverged CR
# -----------------------------------------------
log_info "Applying HyperConverged custom resource..."
oc apply -f "${MANIFESTS_DIR}/hyperconverged.yaml"
log_ok "HyperConverged CR applied."

# -----------------------------------------------
# 6. Wait for HyperConverged to be ready
# -----------------------------------------------
log_info "Waiting for HyperConverged to become available..."
MAX_RETRIES=60
for i in $(seq 1 $MAX_RETRIES); do
    HC_AVAILABLE=$(oc get hyperconverged kubevirt-hyperconverged -n openshift-cnv \
        -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || echo "Unknown")

    if [[ "$HC_AVAILABLE" == "True" ]]; then
        log_ok "HyperConverged is available!"
        break
    fi

    log_info "  Attempt $i/$MAX_RETRIES - Available: $HC_AVAILABLE"
    if [[ "$i" -eq "$MAX_RETRIES" ]]; then
        log_error "Timed out waiting for HyperConverged to become available."
        log_error "Check: oc get hyperconverged -n openshift-cnv -o yaml"
        exit 1
    fi
    sleep "$RETRY_INTERVAL"
done

# -----------------------------------------------
# 7. Verify installation
# -----------------------------------------------
log_info "Verifying OpenShift Virtualization installation..."

echo ""
log_info "KubeVirt pods:"
oc get pods -n openshift-cnv --no-headers | head -20

echo ""
log_info "VirtualMachine CRD:"
oc get crd virtualmachines.kubevirt.io -o jsonpath='{.metadata.name}' 2>/dev/null && echo " - OK" || echo " - NOT FOUND"

echo ""
log_ok "============================================="
log_ok " OpenShift Virtualization installed!"
log_ok "============================================="
log_ok " You can now create VirtualMachine resources."
log_ok "============================================="
